//! Fine correction of the camera positions from the photos themselves. Depth maps cannot see a
//! sideways slip along a bare wall, and a few millimetres already blur the result. COLMAP finds the
//! same details in many photos, and all positions are moved until those details meet in one point.

use crate::backend::{run_tool, Job};
use crate::recording::{ImageFrame, Pose, Recording};
use anyhow::{ensure, Context, Result};
use glam::{DMat3, DQuat, DVec3};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

/// Photos compared with each photo.
const PARTNERS: usize = 24;
/// Allowed distance in pixels between a detail and where it should be, at the start and round by round.
const START: f32 = 12.0;
const ROUNDS: [f32; 2] = [4.0, 2.0];
/// Uncertainty of the recorded positions in metres. They hold what photos cannot know, above all the scale.
/// Between 0.01 and 0.2 the results are nearly the same.
const ANCHOR: f64 = 0.05;
/// COLMAP ignores pairs of photos with fewer matches.
const MIN_MATCHES: i64 = 15;
/// With fewer details a photo keeps the correction of its neighbours in time.
const MIN_DETAILS: usize = 40;

/// Share of the time after which the details are found, and after which they are compared.
const DETAILS: f32 = 0.2;
const MATCHES: f32 = 0.65;

/// Finished share when COLMAP says "Processed file [12/240]" or "Processing block [3/18]". It names a block when it
/// starts with it.
fn started(line: &str) -> Option<f32> {
    let (a, b) = line.split_once('[')?.1.split(']').next()?.split_once('/')?;
    let (a, b) = (a.trim().parse::<f32>().ok()?, b.trim().parse::<f32>().ok()?);
    (b > 0.0).then(|| ((a - 1.0) / b).clamp(0.0, 1.0))
}

pub struct Report {
    pub photos: usize,
    pub details: usize,
    /// Mean distance in pixels between the details and where they should be.
    pub error: f64,
    pub largest_shift: f64,
}

/// Nothing if COLMAP is not installed.
pub fn program() -> Option<PathBuf> {
    let given = std::env::var_os("HOLOFLAT_COLMAP").map(PathBuf::from).filter(|p| p.is_file());
    given.and_then(|p| std::path::absolute(p).ok()).or_else(|| crate::find_program("tools/colmap/bin/colmap"))
}

/// COLMAP cameras look along +Z with +Y down.
fn flip() -> DQuat {
    DQuat::from_xyzw(1.0, 0.0, 0.0, 0.0)
}

fn to_colmap(p: &Pose) -> (DQuat, DVec3) {
    let r = flip() * p.rotation().as_dquat().normalize().inverse();
    (r, -(r * p.position().as_dvec3()))
}

fn from_colmap(r: DQuat, t: DVec3) -> (DQuat, DVec3) {
    let r = r.normalize();
    ((flip().inverse() * r).inverse(), -(r.inverse() * t))
}

/// Photos that probably show the same things.
fn pairs(images: &[ImageFrame]) -> Vec<(usize, usize)> {
    let look: Vec<_> = images.iter().map(|f| (f.pose.position(), f.pose.rotation() * -glam::Vec3::Z)).collect();
    let mut all = std::collections::BTreeSet::new();
    for (a, (pa, da)) in look.iter().enumerate() {
        let mut near: Vec<(f32, usize)> = look
            .iter()
            .enumerate()
            .filter(|(b, _)| *b != a)
            .filter_map(|(b, (pb, db))| {
                let (angle, way) = (da.angle_between(*db), pa.distance(*pb));
                (angle < 0.9 && way < 3.0).then_some((angle / 0.5 + way / 1.5, b))
            })
            .collect();
        near.sort_by(|x, y| x.0.total_cmp(&y.0));
        // The closest ones hold the chain together, some of the others see from further aside.
        let step = (near.len() as f32 / (PARTNERS * 2 / 3) as f32).max(1.0);
        let far = (0..PARTNERS * 2 / 3).filter_map(|i| near.get((i as f32 * step) as usize));
        for (_, b) in near.iter().take(PARTNERS / 3).chain(far) {
            all.insert((a.min(*b), a.max(*b)));
        }
    }
    all.into_iter().collect()
}

struct Lens {
    w: u32,
    h: u32,
    k: [f32; 4],
}

struct Model {
    /// By file name: position, details that were found and matched.
    images: HashMap<String, (DQuat, DVec3, usize)>,
    lenses: BTreeMap<u32, [f64; 4]>,
    points: usize,
    error: f64,
}

fn read_model(dir: &Path) -> Result<Model> {
    let read = |name: &str| std::fs::read_to_string(dir.join(name)).with_context(|| format!("{name} is missing"));
    let numbers = |w: &[&str]| w.iter().map(|v| v.parse::<f64>().map_err(Into::into)).collect::<Result<Vec<f64>>>();
    let mut m = Model { images: HashMap::new(), lenses: BTreeMap::new(), points: 0, error: 0.0 };
    let text = read("images.txt")?;
    let mut lines = text.lines().filter(|l| !l.starts_with('#'));
    while let Some(head) = lines.next().filter(|l| !l.trim().is_empty()) {
        let w: Vec<&str> = head.split_whitespace().collect();
        ensure!(w.len() >= 10, "unexpected line in images.txt");
        let n = numbers(&w[1..8])?;
        let (rot, pos) = from_colmap(DQuat::from_xyzw(n[1], n[2], n[3], n[0]), DVec3::new(n[4], n[5], n[6]));
        let details = lines.next().unwrap_or("").split_whitespace().skip(2).step_by(3).filter(|p| *p != "-1").count();
        m.images.insert(w[9].into(), (rot, pos, details));
    }
    for l in read("cameras.txt")?.lines().filter(|l| !l.starts_with('#')) {
        let w: Vec<&str> = l.split_whitespace().collect();
        ensure!(w.len() == 8, "unexpected line in cameras.txt");
        let n = numbers(&w[4..8])?;
        m.lenses.insert(w[0].parse()?, [n[0], n[1], n[2], n[3]]);
    }
    let (mut sum, mut seen) = (0.0, 0.0);
    for l in read("points3D.txt")?.lines().filter(|l| !l.starts_with('#')) {
        let mut w = l.split_whitespace().skip(7);
        let error: f64 = w.next().context("unexpected line in points3D.txt")?.parse()?;
        let views = w.count() as f64 / 2.0;
        m.points += 1;
        (sum, seen) = (sum + error * views, seen + views);
    }
    m.error = sum / f64::max(seen, 1.0);
    Ok(m)
}

/// Turn, scale and shift that lay `from` onto `to` best (Horn). Outliers are not expected here.
fn fit(from: &[DVec3], to: &[DVec3], turns: &[DQuat]) -> (DQuat, f64, DVec3) {
    let n = from.len() as f64;
    let (ca, cb) = (from.iter().sum::<DVec3>() / n, to.iter().sum::<DVec3>() / n);
    // The cameras know their own turn, which is better determined than one from a short walk.
    let first = turns[0];
    let sum = turns.iter().fold(DVec3::ZERO, |s, q| s + (*q * first.inverse()).normalize().to_scaled_axis());
    let turn = (DQuat::from_scaled_axis(sum / n) * first).normalize();
    let (mut ab, mut aa) = (0.0, 1e-12);
    for (a, b) in from.iter().zip(to) {
        let a = turn * (*a - ca);
        ab += a.dot(*b - cb);
        aa += a.dot(a);
    }
    let scale = ab / aa;
    (turn, scale, cb - turn * ca * scale)
}

/// COLMAP numbers the photos in the order in which its threads finish them.
fn numbers(database: &Path) -> Result<HashMap<String, i64>> {
    let db = rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut query = db.prepare("SELECT name, image_id FROM images")?;
    let rows = query.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// The photos that match at least one other. COLMAP gives up without a message if a model has more than these.
fn connected(database: &Path) -> Result<HashSet<i64>> {
    let db = rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut query = db.prepare("SELECT pair_id FROM two_view_geometries WHERE rows >= ?1")?;
    let pairs = query.query_map([MIN_MATCHES], |r| r.get::<_, i64>(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(pairs.iter().flat_map(|p| [p / 2147483647, p % 2147483647]).collect())
}

/// Stores where the photos were taken from: number, lens and position.
fn anchor(database: &Path, places: &[(i64, usize, DVec3)]) -> Result<()> {
    let blob = |v: &[f64]| v.iter().flat_map(|x| x.to_le_bytes()).collect::<Vec<u8>>();
    let mut db = rusqlite::Connection::open(database)?;
    let all = db.transaction()?;
    all.execute("DELETE FROM pose_priors", [])?;
    for (n, lens, at) in places {
        let spread = DMat3::from_diagonal(DVec3::splat(ANCHOR * ANCHOR)).to_cols_array();
        // 0 stands for a camera, 1 for coordinates in metres. There is no measured gravity.
        all.execute(
            "INSERT INTO pose_priors (corr_data_id, corr_sensor_id, corr_sensor_type, position, position_covariance, gravity,
             coordinate_system) VALUES (?1, ?2, 0, ?3, ?4, ?5, 1)",
            rusqlite::params![n, *lens as i64 + 1, blob(&at.to_array()), blob(&spread), blob(&[f64::NAN; 3])],
        )?;
    }
    Ok(all.commit()?)
}

pub fn refine(rec: &mut Recording, colmap: &Path, job: &Job) -> Result<Report> {
    let dir = std::path::absolute(job.work_dir.join("photos"))?;
    if dir.exists() {
        std::fs::remove_dir_all(&dir)?;
    }
    std::fs::create_dir_all(&dir)?;
    let photos = std::path::absolute(&rec.dir)?;
    let database = dir.join("database.db");
    // One number for all steps, because each of COLMAP's own starts at 0 again. `from` and `to` are the shares
    // of the time that were measured with some hundred photos.
    let run = |command: &str, (from, to): (f32, f32), add: &dyn Fn(&mut Command)| -> Result<()> {
        let say = |job: &Job, p: f32| (job.progress)(0.0, &format!("Comparing the photos, {:.0}%", 100.0 * p));
        say(job, from);
        let mut cmd = Command::new(colmap);
        cmd.arg(command).args(["--log_target", "stderr", "--log_color", "0"]);
        add(&mut cmd);
        crate::hide_console(&mut cmd);
        let shown = job.clone();
        run_tool(cmd, "COLMAP", job, move |line| {
            if let Some(p) = started(line) {
                say(&shown, from + p * (to - from));
            }
            false
        })
    };

    // One lens per eye and picture size.
    let mut lenses: Vec<Lens> = vec![];
    let mut lens_of = vec![];
    for f in &rec.images {
        let k = [f.fx, f.fy, f.cx, f.cy];
        let known = lenses.iter().position(|l| (l.w, l.h, l.k) == (f.w, f.h, k));
        lens_of.push(known.unwrap_or_else(|| {
            lenses.push(Lens { w: f.w, h: f.h, k });
            lenses.len() - 1
        }));
    }
    ensure!(lenses.len() <= 8, "the lens changes from photo to photo");
    for (i, l) in lenses.iter().enumerate() {
        let names: Vec<&str> =
            rec.images.iter().zip(&lens_of).filter(|(_, n)| **n == i).map(|(f, _)| f.file.as_str()).collect();
        let list = dir.join(format!("lens{i}.txt"));
        std::fs::write(&list, names.join("\n"))?;
        let k = l.k.map(|v| v.to_string()).join(",");
        let share = |i: usize| DETAILS * i as f32 / lenses.len() as f32;
        run("feature_extractor", (share(i), share(i + 1)), &|c| {
            c.arg("--database_path").arg(&database).arg("--image_path").arg(&photos).arg("--image_list_path").arg(&list);
            c.args(["--ImageReader.camera_model", "PINHOLE", "--ImageReader.single_camera", "1"]);
            c.args(["--ImageReader.camera_params", &k, "--FeatureExtraction.use_gpu", "0"]);
            c.args(["--SiftExtraction.max_num_features", "4096"]);
        })?;
    }
    let mut text = String::new();
    for (a, b) in pairs(&rec.images) {
        writeln!(text, "{} {}", rec.images[a].file, rec.images[b].file)?;
    }
    let list = dir.join("pairs.txt");
    std::fs::write(&list, text)?;
    run("matches_importer", (DETAILS, MATCHES), &|c| {
        c.arg("--database_path").arg(&database).arg("--match_list_path").arg(&list);
        c.args(["--match_type", "pairs", "--FeatureMatching.use_gpu", "0"]);
    })?;

    let start = dir.join("start");
    std::fs::create_dir_all(&start)?;
    let mut text = String::new();
    for (i, l) in lenses.iter().enumerate() {
        let [fx, fy, cx, cy] = l.k;
        writeln!(text, "{} PINHOLE {} {} {fx} {fy} {cx} {cy}", i + 1, l.w, l.h)?;
    }
    std::fs::write(start.join("cameras.txt"), text)?;
    let (numbers, connected) = (numbers(&database)?, connected(&database)?);
    let (mut text, mut places) = (String::new(), vec![]);
    for (f, lens) in rec.images.iter().zip(&lens_of) {
        let ((r, t), name) = (to_colmap(&f.pose), &f.file);
        let n = numbers.get(name).with_context(|| format!("COLMAP cannot read {name}"))?;
        if !connected.contains(n) {
            continue;
        }
        places.push((*n, *lens, f.pose.position().as_dvec3()));
        writeln!(text, "{n} {} {} {} {} {} {} {} {} {name}\n", r.w, r.x, r.y, r.z, t.x, t.y, t.z, lens + 1)?;
    }
    std::fs::write(start.join("images.txt"), text)?;
    std::fs::write(start.join("points3D.txt"), "")?;
    ensure!(!places.is_empty(), "the photos have nothing in common");
    anchor(&database, &places)?;

    let limits = |c: &mut Command, limit: f32| {
        let (px, angle) = (limit.to_string(), (limit / 4.0).max(1.0).to_string());
        for o in ["tri_merge_max_reproj_error", "tri_complete_max_reproj_error", "filter_max_reproj_error"] {
            c.arg(format!("--Mapper.{o}")).arg(&px);
        }
        for o in ["tri_create_max_angle_error", "tri_continue_max_angle_error"] {
            c.arg(format!("--Mapper.{o}")).arg(&angle);
        }
        c.args(["--Mapper.extract_colors", "0"]);
    };
    let mut last = dir.join("points");
    std::fs::create_dir_all(&last)?;
    let share = |i: usize| MATCHES + (1.0 - MATCHES) * i as f32 / (ROUNDS.len() + 1) as f32;
    run("point_triangulator", (share(0), share(1)), &|c| {
        c.arg("--database_path").arg(&database).arg("--image_path").arg(&photos);
        c.arg("--input_path").arg(&start).arg("--output_path").arg(&last);
        limits(c, START);
    })?;
    for (i, limit) in ROUNDS.iter().enumerate() {
        let moved = dir.join(format!("moved{i}"));
        std::fs::create_dir_all(&moved)?;
        // The lens is measured at the factory, so it may only give way once the positions fit.
        let lens = if i + 1 == ROUNDS.len() { "1" } else { "0" };
        run("pose_prior_mapper", (share(i + 1), share(i + 2)), &|c| {
            c.arg("--database_path").arg(&database).arg("--image_path").arg(&photos);
            c.arg("--input_path").arg(&last).arg("--output_path").arg(&moved);
            c.args(["--Mapper.multiple_models", "0", "--Mapper.min_num_matches", &MIN_MATCHES.to_string()]);
            c.args(["--Mapper.ba_refine_focal_length", lens, "--Mapper.ba_refine_extra_params", "0"]);
            // A jump of the tracking must not pull the photos around it along.
            c.args(["--use_robust_loss_on_prior_position", "1"]);
            limits(c, *limit);
        })?;
        last = moved;
    }
    let result = dir.join("result");
    std::fs::create_dir_all(&result)?;
    run("model_converter", (1.0, 1.0), &|c| {
        c.arg("--input_path").arg(&last).arg("--output_path").arg(&result).args(["--output_type", "TXT"]);
    })?;
    let report = apply(rec, &read_model(&result)?, &lens_of)?;
    let _ = std::fs::remove_dir_all(&dir); // hundreds of megabytes that nobody needs again
    Ok(report)
}

/// Takes the corrected positions over into the recording.
fn apply(rec: &mut Recording, m: &Model, lens_of: &[usize]) -> Result<Report> {
    // The anchors only hold on average, so the result is laid back onto the recording as a whole.
    let good: Vec<_> = rec
        .images
        .iter()
        .filter_map(|f| m.images.get(&f.file).filter(|i| i.2 >= MIN_DETAILS).map(|i| (f, i)))
        .collect();
    ensure!(good.len() >= 6 && good.len() * 2 > rec.images.len(), "too few photos show enough details");
    let from: Vec<DVec3> = good.iter().map(|(_, i)| i.1).collect();
    let to: Vec<DVec3> = good.iter().map(|(f, _)| f.pose.position().as_dvec3()).collect();
    let turns: Vec<DQuat> = good.iter().map(|(f, i)| f.pose.rotation().as_dquat() * i.0.inverse()).collect();
    let (turn, scale, shift) = fit(&from, &to, &turns);
    ensure!((0.95..1.05).contains(&scale), "the photos contradict the size of the room ({scale:.3})");

    let mut moves: Vec<Move> = good
        .iter()
        .map(|(f, i)| Move {
            t_ns: f.t_ns,
            cam: f.cam.clone(),
            old: (f.pose.rotation().as_dquat(), f.pose.position().as_dvec3()),
            new: ((turn * i.0).normalize(), turn * i.1 * scale + shift),
        })
        .collect();
    moves.sort_by_key(|m| m.t_ns);
    let largest_shift = moves.iter().map(|m| m.old.1.distance(m.new.1)).fold(0.0, f64::max);
    let report = Report { photos: good.len(), details: m.points, error: m.error, largest_shift };
    ensure!(largest_shift < 0.3, "a position would move by {:.0} cm", largest_shift * 100.0);

    for f in &mut rec.images {
        f.pose = moved(&moves, f.t_ns, Some(&f.cam), &f.pose);
    }
    for f in &mut rec.depths {
        f.pose = moved(&moves, f.t_ns, None, &f.pose);
    }
    for (f, lens) in rec.images.iter_mut().zip(lens_of) {
        if let Some(k) = m.lenses.get(&(*lens as u32 + 1)) {
            let (fx, fy) = (k[0] as f32, k[1] as f32);
            ensure!((fx / f.fx - 1.0).abs() < 0.03, "the photos contradict the lens ({fx:.0} instead of {:.0})", f.fx);
            (f.fx, f.fy) = (fx, fy);
        }
    }
    Ok(report)
}

struct Move {
    t_ns: i64,
    cam: String,
    old: (DQuat, DVec3),
    new: (DQuat, DVec3),
}

/// Applies the corrections right before and after, or exactly the one of the photo itself.
fn moved(moves: &[Move], t_ns: i64, cam: Option<&str>, pose: &Pose) -> Pose {
    let (rot, pos) = (pose.rotation().as_dquat(), pose.position().as_dvec3());
    let by = |m: &Move| {
        let turn = m.new.0 * m.old.0.inverse();
        (turn * rot, turn * (pos - m.old.1) + m.new.1)
    };
    let own = moves.iter().find(|m| m.t_ns == t_ns && Some(m.cam.as_str()) == cam);
    let i = moves.partition_point(|m| m.t_ns <= t_ns);
    let (a, b) = match own {
        Some(m) => (m, m),
        None => (&moves[i.saturating_sub(1)], &moves[i.min(moves.len() - 1)]),
    };
    let k = if a.t_ns == b.t_ns { 0.0 } else { (t_ns - a.t_ns) as f64 / (b.t_ns - a.t_ns) as f64 };
    let ((ra, pa), (rb, pb)) = (by(a), by(b));
    let rot = ra.slerp(rb, k.clamp(0.0, 1.0)).normalize().as_quat();
    Pose { pos: pa.lerp(pb, k.clamp(0.0, 1.0)).as_vec3().to_array(), rot: rot.to_array() }
}

/// Mean turn and shift between two sets of poses after laying one onto the other, for tests and tools.
pub fn difference(a: &[Pose], b: &[Pose]) -> (f64, f64) {
    let at = |p: &[Pose]| p.iter().map(|p| p.position().as_dvec3()).collect::<Vec<_>>();
    let (pa, pb) = (at(a), at(b));
    let turns: Vec<DQuat> =
        a.iter().zip(b).map(|(a, b)| b.rotation().as_dquat() * a.rotation().as_dquat().inverse()).collect();
    let (turn, _, _) = fit(&pa, &pb, &turns);
    let n = a.len() as f64;
    let (ca, cb) = (pa.iter().sum::<DVec3>() / n, pb.iter().sum::<DVec3>() / n);
    let r = DMat3::from_quat(turn);
    let far = pa.iter().zip(&pb).map(|(a, b)| (r * (*a - ca) + cb).distance(*b)).sum::<f64>() / n;
    let off = turns.iter().map(|q| (*q * turn.inverse()).normalize().to_scaled_axis().length()).sum::<f64>() / n;
    (off, far)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_progress_of_colmap() {
        assert_eq!(started("I20261226 21:39:23.006612 51832 pairing.cc:938] Processing block [1/4]"), Some(0.0));
        assert_eq!(started("Processed file [13/24]"), Some(0.5));
        for line in ["in 7.947s", "Elapsed time: 0.458 [minutes]", "Processing block [1/4, 2/4]", "[0/0]", ""] {
            assert_eq!(started(line), None, "{line}");
        }
    }

    /// What COLMAP returns lies somewhere else, is turned and has its own scale.
    #[test]
    fn lays_the_result_back_onto_the_recording() {
        let dir = std::env::temp_dir().join(format!("holoflat-photos-{}", std::process::id()));
        crate::demo::write(&dir, 40).unwrap();
        let mut rec = Recording::load(&dir).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
        let truth: Vec<Pose> = rec.images.iter().map(|f| f.pose).collect();
        let (turn, shift) = (DQuat::from_rotation_y(0.4), DVec3::new(3.0, -1.0, 2.0));
        let mut m = Model { images: HashMap::new(), lenses: BTreeMap::new(), points: 0, error: 0.3 };
        for (i, f) in rec.images.iter_mut().enumerate() {
            let there = Pose {
                pos: ((turn * f.pose.position().as_dvec3() + shift) * 1.02).as_vec3().to_array(),
                rot: (turn * f.pose.rotation().as_dquat()).as_quat().to_array(),
            };
            let (r, t) = to_colmap(&there);
            let (r, t) = from_colmap(r, t);
            // One photo shows a bare wall and has to follow its neighbours.
            m.images.insert(f.file.clone(), (r, t, if i == 20 { 3 } else { 500 }));
            let side = if i % 2 == 0 { 0.01 } else { -0.01 };
            if i != 20 {
                f.pose.pos[0] += side;
            }
        }
        m.lenses.insert(1, [261.0, 261.0, 240.0, 240.0]);
        let lens_of = vec![0; rec.images.len()];
        let r = apply(&mut rec, &m, &lens_of).unwrap();
        let now: Vec<Pose> = rec.images.iter().map(|f| f.pose).collect();
        let (off, far) = difference(&now, &truth);
        assert!(r.photos == 39 && off < 1e-3 && far < 1e-3, "{off} {far}");
        assert!(now[20].position().distance(truth[20].position()) < 0.011);
        assert_eq!(rec.images[0].fx, 261.0);
    }
}
