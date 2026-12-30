use axum::body::{to_bytes, Body};
use axum::http::{Request, StatusCode};
use axum::Router;
use glam::Vec3;
use holo_format::{ply, Splat};
use holo_pc::backend::{load_all, Backend, Job, Preview, ProcessBackend};
use holo_pc::fixer::{Going, Repairer, Repairs};
use holo_pc::recording::{allowed_file, DepthFrame, ImageFrame, Recording};
use holo_pc::server::{router, App, Effort, Quality};
use std::path::{Path, PathBuf};
use std::sync::{atomic::{AtomicBool, Ordering}, Arc};
use tower::ServiceExt;

struct Temp(PathBuf);
impl Temp {
    fn new(name: &str) -> Self {
        let p = std::env::temp_dir().join(format!("holoflat-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn job(rec: &Path, work: PathBuf) -> Job {
    Job {
        recording: rec.into(),
        work_dir: work,
        max_splats: 60_000,
        steps: 10,
        correct: true,
        holdout: 0,
        phone: None,
        note: Arc::new(|_| {}),
        progress: Arc::new(|_, _| {}),
        cancel: Default::default(),
    }
}

#[test]
fn preview_rebuilds_the_demo_room_in_place_and_in_colour() {
    let t = Temp::new("preview");
    let rec = t.0.join("rec");
    holo_pc::demo::write(&rec, 45).unwrap();
    let out = t.0.join("room.holo");
    let m = holo_pc::process(&Preview, &job(&rec, t.0.join("work")), &out).unwrap();
    assert!(m.splat_count > 10_000 && m.splat_count <= 60_000);
    // The room is 5 x 2.6 x 4 m.
    let (lo, hi) = (Vec3::from(m.min), Vec3::from(m.max));
    assert!(lo.distance(Vec3::new(-2.5, 0.0, -2.0)) < 0.1, "{lo}");
    assert!(hi.distance(Vec3::new(2.5, 2.6, 2.0)) < 0.1, "{hi}");
    assert!(!m.walkable.is_empty() && m.walkable.iter().all(|c| c[1] == 0.0));

    // Surfaces must carry their own colour, which fails if any axis or image row is flipped.
    let (_, splats) = holo_format::read_splats(std::fs::File::open(&out).unwrap()).unwrap();
    let mean = |lo: [f32; 3], hi: [f32; 3]| {
        let (lo, hi) = (Vec3::from(lo), Vec3::from(hi));
        let c: Vec<Vec3> = splats
            .iter()
            .filter(|s| s.position.cmpge(lo).all() && s.position.cmple(hi).all())
            .map(|s| s.color)
            .collect();
        assert!(c.len() > 20, "region is empty");
        c.iter().sum::<Vec3>() / c.len() as f32
    };
    let sofa = mean([-2.2, 0.40, -1.5], [-0.6, 0.5, -1.1]);
    assert!(sofa.z > sofa.x + 0.2, "sofa should be blue: {sofa}");
    let ceiling = mean([-1.0, 2.55, -1.0], [1.0, 2.65, 1.0]);
    assert!(ceiling.min_element() > 0.8, "ceiling should be white: {ceiling}");
    let window = mean([2.45, 1.1, -0.6], [2.55, 1.9, 0.6]);
    assert!(window.z > window.x + 0.15, "window should be light blue: {window}");
    // Splats lie flat on the surface.
    let floor = splats.iter().filter(|s| s.position.y < 0.01 && s.position.x.abs() < 0.3 && s.position.z.abs() < 0.3);
    for s in floor {
        assert!((s.rotation * Vec3::Z).y.abs() > 0.95);
    }
}

/// How far a cell is off the true floor of the stairs: above the top of its step, or below the floor. The recording has
/// two floors on top of each other in places, so the one that fits better counts.
fn stairs_error(cell: &[f32; 3]) -> f32 {
    use holo_pc::demo::{stairs_floor, RISE, SUNKEN, UPSTAIRS};
    let off = |upstairs: bool| {
        let f = stairs_floor(cell[0], cell[2], upstairs);
        let on_steps = f != 0.0 && f != UPSTAIRS && f != SUNKEN;
        let top = if on_steps { f + RISE } else { f };
        if cell[1] > top { cell[1] - top } else { (cell[1] - f).min(0.0) }
    };
    [off(false), off(true)].into_iter().min_by(|a, b| a.abs().total_cmp(&b.abs())).unwrap()
}

fn stairs(t: &Temp) -> (Recording, Vec<holo_pc::demo::Step>) {
    let dir = t.0.join("stairs");
    let way = holo_pc::demo::write_stairs(&dir).unwrap();
    (Recording::load(&dir).unwrap(), way)
}

#[test]
fn the_floor_follows_stairs_and_a_sunken_part() {
    let t = Temp::new("stairs");
    let (rec, way) = stairs(&t);
    assert!(!rec.depths.is_empty());
    let (cells, spawn) = holo_pc::floor::walkable(&rec, 0.25);
    let off = cells.iter().filter(|c| stairs_error(c).abs() > 0.1).count();
    assert!(off * 50 < cells.len(), "{off} of {} cells are more than 10 cm off", cells.len());
    // Every place that was walked has a cell at about its height, within a step and a bit of slope.
    for s in &way {
        let near = cells.iter().filter(|c| (c[0] - s.foot.x).hypot(c[2] - s.foot.z) < 0.2);
        let best = near.map(|c| (c[1] - s.foot.y).abs()).fold(f32::MAX, f32::min);
        assert!(best < 0.3, "no cell at {} which is {best} off", s.foot);
    }
    let sunken: Vec<_> = cells.iter().filter(|c| c[0] < -1.2).collect();
    assert!(!sunken.is_empty() && sunken.iter().all(|c| (c[1] + 0.9).abs() < 0.1), "{sunken:?}");
    // The first photo is on the flat floor.
    assert!(spawn.position[1].abs() < 0.01 && (spawn.position[0] - way[0].foot.x).abs() < 0.2, "{spawn:?}");
}

#[test]
fn a_gallery_above_the_way_has_its_own_cells() {
    let t = Temp::new("gallery");
    let (rec, _) = stairs(&t);
    let (cells, _) = holo_pc::floor::walkable(&rec, 0.25);
    // Below the gallery at 2.88 m and on it, at the same place.
    let here: Vec<f32> = cells.iter().filter(|c| (c[0] - 4.1).abs() < 0.15 && (c[2] - 0.4).abs() < 0.15).map(|c| c[1]).collect();
    assert!(here.iter().any(|y| y.abs() < 0.1) && here.iter().any(|y| (y - 2.88).abs() < 0.1), "{here:?}");
}

#[test]
fn no_cells_in_the_air_beside_the_stairs() {
    let t = Temp::new("air");
    let (rec, _) = stairs(&t);
    let (cells, _) = holo_pc::floor::walkable(&rec, 0.25);
    // Between the flight and the gallery there is nothing from 0 to 2.6 m, but the cells of the way reach into it.
    let air: Vec<_> = cells.iter().filter(|c| c[0] > 2.1 && c[0] < 6.2 && c[2] > -0.95 && c[2] < -0.05 && c[1] > 0.5).collect();
    assert!(air.is_empty(), "{air:?}");
}

#[test]
fn the_flat_floor_stays_exactly_zero_with_the_depth_maps_of_the_rough_room() {
    let t = Temp::new("rough-floor");
    let rec = t.0.join("rec");
    holo_pc::demo::write_rough(&rec, 24).unwrap();
    let rec = Recording::load(&rec).unwrap();
    let (cells, spawn) = holo_pc::floor::walkable(&rec, 0.25);
    assert!(!cells.is_empty() && cells.iter().all(|c| c[1] == 0.0) && spawn.position[1] == 0.0);
}

#[test]
fn a_desk_is_no_floor_for_somebody_who_sits_there() {
    let t = Temp::new("desk");
    let dir = t.0.join("desk");
    holo_pc::demo::write_desk(&dir, 24).unwrap();
    let rec = Recording::load(&dir).unwrap();
    assert!(!rec.depths.is_empty());
    // The table top is 0.75 m high, and below the head all the time.
    let (cells, spawn) = holo_pc::floor::walkable(&rec, 0.25);
    assert!(!cells.is_empty() && cells.iter().all(|c| c[1] == 0.0) && spawn.position[1] == 0.0, "{cells:?}");
}

/// Moves everything the headset measured up or down, as a tracking that is off does.
fn shifted(rec: &Recording, dy: f32) -> Recording {
    let mut rec = rec.clone();
    rec.images.iter_mut().for_each(|f| f.pose.pos[1] += dy);
    rec.depths.iter_mut().for_each(|f| f.pose.pos[1] += dy);
    rec
}

fn heights(cells: &[[f32; 3]]) -> usize {
    let mut all: Vec<i32> = cells.iter().map(|c| (c[1] * 100.0).round() as i32).collect();
    all.sort();
    all.dedup();
    all.len()
}

fn flat_room(t: &Temp) -> Recording {
    let dir = t.0.join("flat");
    holo_pc::demo::write_rough(&dir, 24).unwrap();
    Recording::load(&dir).unwrap()
}

fn share_off(cells: &[[f32; 3]]) -> f32 {
    cells.iter().filter(|c| stairs_error(c).abs() > 0.1).count() as f32 / cells.len() as f32
}

#[test]
fn a_flat_room_has_one_height_whatever_the_tracking_and_the_depth_maps() {
    let t = Temp::new("flat-one");
    let rec = flat_room(&t);
    let mut blind = rec.clone();
    blind.depths.clear();
    // The sensor stopped early, and the few maps there are do not fit.
    let mut few = shifted(&rec, 0.15);
    few.images = rec.images.clone();
    few.depths.truncate(rec.images.len() / 5);
    assert!(!few.depths.is_empty());
    assert!(holo_pc::floor::walkable(&few, 0.25).0.iter().all(|c| c[1] == 0.0), "too few depth maps");
    for dy in [-0.3, -0.09, 0.07, 0.2] {
        let (cells, _) = holo_pc::floor::walkable(&shifted(&rec, dy), 0.25);
        assert_eq!(heights(&cells), 1, "with depth maps, shifted by {dy}: {cells:?}");
        assert!((cells[0][1] - dy).abs() < 0.05);
        // Without them the floor is where the headset tracks from.
        let (cells, _) = holo_pc::floor::walkable(&shifted(&blind, dy), 0.25);
        assert!(cells.iter().all(|c| c[1] == 0.0), "blind, shifted by {dy}");
    }
}

#[test]
fn sitting_at_the_start_or_crouching_does_not_lift_the_floor() {
    let t = Temp::new("flat-sit");
    let rec = flat_room(&t);
    let lower = |from: usize, to: usize| {
        let mut r = rec.clone();
        r.images[from..to].iter_mut().for_each(|f| f.pose.pos[1] -= 0.5);
        r
    };
    // Starts sitting, with the floor measured below 1.1 m; and a crouch in the middle, which lasts long.
    for (name, r) in [("sitting", lower(0, 10)), ("crouching", lower(30, 42))] {
        let mut blind = r.clone();
        blind.depths.clear();
        for r in [r, blind] {
            let (cells, spawn) = holo_pc::floor::walkable(&r, 0.25);
            assert!(cells.iter().all(|c| c[1] == 0.0) && spawn.position[1] == 0.0, "{name}: {cells:?}");
        }
    }
}

#[test]
fn stairs_stay_right_when_the_recording_starts_sitting_or_is_mostly_upstairs() {
    let t = Temp::new("stairs-variants");
    let (rec, way) = stairs(&t);
    let mut sitting = rec.clone();
    for (f, s) in sitting.images.iter_mut().zip(&way).take(20) {
        f.pose.pos[1] = s.foot.y + 1.1;
    }
    let (cells, _) = holo_pc::floor::walkable(&sitting, 0.25);
    assert!(share_off(&cells) < 0.02, "sitting: {}", share_off(&cells));
    // The part upstairs, three times more.
    let (lo, hi) = (way.iter().position(|s| s.upstairs).unwrap(), way.iter().rposition(|s| s.upstairs).unwrap());
    let (t0, t1) = (rec.images[lo].t_ns, rec.images[hi].t_ns);
    let mut up = rec.clone();
    for k in 1..=3 {
        let later = 1_000_000_000_000 * k;
        let part = |t_ns: i64| (t0..=t1).contains(&t_ns);
        let images = rec.images.iter().filter(|f| part(f.t_ns));
        up.images.extend(images.cloned().map(|f| ImageFrame { t_ns: f.t_ns + later, ..f }));
        let depths = rec.depths.iter().filter(|f| part(f.t_ns));
        up.depths.extend(depths.cloned().map(|f| DepthFrame { t_ns: f.t_ns + later, ..f }));
    }
    up.images.sort_by_key(|f| f.t_ns);
    up.depths.sort_by_key(|f| f.t_ns);
    let (cells, _) = holo_pc::floor::walkable(&up, 0.25);
    assert!(share_off(&cells) < 0.02, "upstairs: {}", share_off(&cells));
}

#[test]
fn without_depth_maps_the_floor_is_0_until_the_head_is_a_storey_higher() {
    let t = Temp::new("stairs-blind");
    let (mut rec, _) = stairs(&t);
    rec.depths.clear();
    let (cells, spawn) = holo_pc::floor::walkable(&rec, 0.25);
    assert!(cells.iter().any(|c| c[1] > 2.0) && spawn.position[1] == 0.0);
}

#[test]
fn a_finished_scan_gets_its_floor_again_or_stays_as_it_was() {
    let t = Temp::new("again");
    let (rec, _) = stairs(&t);
    let out = t.0.join("stairs.holo");
    let mut m = holo_pc::process(&Preview, &job(&rec.dir, t.0.join("work")), &out).unwrap();
    let (cells, spawn) = holo_pc::floor::walkable(&rec, m.walk_cell);
    // As older versions wrote it: whole storeys.
    m.walkable = cells.iter().map(|c| [c[0], 0.0, c[2]]).collect();
    m.spawn.position[1] = 5.0;
    holo_pc::floor::again(&rec.dir, &mut m).unwrap();
    assert_eq!(m.walkable, cells);
    assert_eq!(m.spawn.position, spawn.position);

    let empty = t.0.join("empty");
    std::fs::create_dir_all(&empty).unwrap();
    std::fs::write(empty.join("session.json"), r#"{"version":1,"title":"x"}"#).unwrap();
    std::fs::write(empty.join("frames.jsonl"), "").unwrap();
    let before = serde_json::to_string(&m).unwrap();
    for folder in [empty, t.0.join("missing")] {
        let e = holo_pc::floor::again(&folder, &mut m).unwrap_err();
        assert!(!format!("{e:#}").is_empty());
        assert_eq!(serde_json::to_string(&m).unwrap(), before);
    }
}

#[test]
fn the_stairs_recording_can_be_computed() {
    let t = Temp::new("stairs-scan");
    let (rec, _) = stairs(&t);
    let m = holo_pc::process(&Preview, &job(&rec.dir, t.0.join("work")), &t.0.join("stairs.holo")).unwrap();
    assert!(m.splat_count > 5_000);
    assert!(m.walkable.iter().any(|c| c[1] < -0.6) && m.walkable.iter().any(|c| c[1] > 2.3));
}

/// Returns the merged depth maps, and at first some splats in the middle of the room.
struct Sloppy {
    runs: std::sync::Mutex<Vec<(u32, u32, Option<usize>)>>,
    fails_later: bool,
}

const FLOATING: usize = 500;

impl Backend for Sloppy {
    fn id(&self) -> &str {
        "sloppy"
    }
    fn label(&self) -> &str {
        "Sloppy"
    }
    fn compute(&self) -> &str {
        "cpu"
    }
    fn probe(&self) -> anyhow::Result<()> {
        Ok(())
    }
    fn run(&self, rec: &Recording, job: &Job, start: Option<&[Splat]>) -> anyhow::Result<PathBuf> {
        (job.progress)(1.0, "Computing");
        self.runs.lock().unwrap().push((job.steps, job.max_splats, start.map(<[Splat]>::len)));
        anyhow::ensure!(start.is_none() || !self.fails_later, "no more memory");
        let file = Preview.run(rec, job, None)?;
        let mut splats = match start {
            Some(s) => s.to_vec(),
            None => ply::read(std::io::BufReader::new(std::fs::File::open(&file)?))?,
        };
        if start.is_none() {
            let one = splats[0];
            splats.extend((0..FLOATING).map(|i| Splat { position: Vec3::new(0.4, 1.4 + i as f32 * 1e-4, 0.2), ..one }));
        }
        ply::write(std::fs::File::create(&file)?, &splats)?;
        Ok(file)
    }
}

#[test]
fn haze_is_removed_before_the_last_steps() {
    let t = Temp::new("floating");
    let rec = t.0.join("rec");
    holo_pc::demo::write(&rec, 45).unwrap();
    let out = t.0.join("room.holo");
    let floating = || {
        let (_, splats) = holo_format::read_splats(std::fs::File::open(&out).unwrap()).unwrap();
        (splats.iter().filter(|s| s.position.distance(Vec3::new(0.4, 1.42, 0.2)) < 0.1).count(), splats.len())
    };
    let go = |max_splats: u32, correct: bool, fails_later: bool| {
        let b = Sloppy { runs: Default::default(), fails_later };
        let (notes, bar) = (Arc::new(std::sync::Mutex::new(vec![])), Arc::new(std::sync::Mutex::new(vec![])));
        let (n, p) = (notes.clone(), bar.clone());
        let j = Job {
            max_splats,
            steps: 100,
            correct,
            note: Arc::new(move |t| n.lock().unwrap().push(t.to_string())),
            progress: Arc::new(move |v, t| if t == "Computing" { p.lock().unwrap().push((v * 100.0).round()) }),
            ..job(&rec, t.0.join("work"))
        };
        holo_pc::process(&b, &j, &out).unwrap();
        let notes = notes.lock().unwrap().join("\n");
        let bar = bar.lock().unwrap().clone();
        (b.runs.into_inner().unwrap(), notes, bar)
    };

    let (runs, notes, bar) = go(60_000, true, false);
    let (left, all) = floating();
    assert_eq!(left, 0, "{notes}");
    assert_eq!(runs, [(70, 60_000, None), (30, 60_000, Some(all))]);
    assert_eq!(bar, [70.0, 100.0]);
    // The walls, the floor and the furniture stay.
    let removed = notes.split_once("of the light, ").unwrap_or_else(|| panic!("{notes}")).1;
    let removed: usize = removed.split(' ').next().unwrap().parse().unwrap();
    assert!((FLOATING..FLOATING + all / 50).contains(&removed), "{removed} of {all}");

    let (runs, notes, bar) = go(300_000, true, false);
    assert_eq!(notes.matches("Haze: ").count(), 2, "again before it grows: {notes}");
    assert_eq!(runs.iter().map(|r| (r.0, r.1)).collect::<Vec<_>>(), [(70, 200_000), (30, 200_000), (50, 300_000)]);
    assert_eq!(bar, [47.0, 67.0, 100.0]);

    let (runs, notes, _) = go(60_000, true, true);
    assert_eq!((runs.len(), floating().0), (2, FLOATING), "a failure costs only the repair");
    assert!(notes.contains("keeps its haze: no more memory"), "{notes}");

    let (runs, _, _) = go(60_000, false, false);
    assert_eq!((runs, floating().0), (vec![(100, 60_000, None)], FLOATING), "exactly as recorded");
}

/// In place of NVIDIA Fixer: every picture gets a dark line, until something happens.
struct Line {
    then: Then,
    /// Pictures so far, and helpers that are running.
    count: Arc<std::sync::Mutex<(usize, i32)>>,
    cancel: Arc<AtomicBool>,
}

#[derive(Clone, Copy, PartialEq)]
enum Then {
    Goes,
    NeverStarts,
    Fails,
    IsCancelled,
}

struct Running(Then, Arc<std::sync::Mutex<(usize, i32)>>, Arc<AtomicBool>);

impl Repairer for Line {
    fn start(&self, _: Going) -> anyhow::Result<Box<dyn Repairs>> {
        anyhow::ensure!(self.then != Then::NeverStarts, "no graphics card");
        self.count.lock().unwrap().1 += 1;
        Ok(Box::new(Running(self.then, self.count.clone(), self.cancel.clone())))
    }
}

impl Repairs for Running {
    fn repair(&mut self, w: u32, h: u32, rgb: &[u8], going: Going) -> anyhow::Result<Vec<u8>> {
        assert_eq!((w, h, rgb.len()), (1024, 576, 1024 * 576 * 3));
        let mut count = self.1.lock().unwrap();
        count.0 += 1;
        if count.0 == 3 && self.0 != Then::Goes {
            self.2.store(self.0 == Then::IsCancelled, Ordering::Relaxed);
            anyhow::ensure!(going(), "cancelled");
            anyhow::bail!("the program ended unexpectedly");
        }
        let mut out = rgb.to_vec();
        out.chunks_mut(1024 * 3).for_each(|row| row[1500..1512].fill(0));
        Ok(out)
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        self.1.lock().unwrap().1 -= 1;
    }
}

/// Keeps what it is given, and returns the start or the merged depth maps.
struct Curious {
    seen: std::sync::Mutex<Vec<(Vec<String>, usize)>>,
    helpers: Arc<std::sync::Mutex<(usize, i32)>>,
}

impl Backend for Curious {
    fn id(&self) -> &str {
        "curious"
    }
    fn label(&self) -> &str {
        "Curious"
    }
    fn compute(&self) -> &str {
        "cpu"
    }
    fn probe(&self) -> anyhow::Result<()> {
        Ok(())
    }
    fn run(&self, rec: &Recording, job: &Job, start: Option<&[Splat]>) -> anyhow::Result<PathBuf> {
        assert_eq!(self.helpers.lock().unwrap().1, 0, "the graphics card must be free again");
        let dataset = job.work_dir.join("dataset");
        rec.write_dataset(&dataset)?;
        let doc: serde_json::Value = serde_json::from_slice(&std::fs::read(dataset.join("transforms.json"))?)?;
        let names = doc["frames"].as_array().unwrap().iter().map(|f| f["file_path"].as_str().unwrap().to_string());
        let names: Vec<String> = names.collect();
        for n in names.iter().filter(|n| n.contains("beside")) {
            let picture = image::open(dataset.join(n))?.to_rgb8();
            let weight = image::open(dataset.join(n.replace("images", "masks")))?.to_luma8();
            assert_eq!((picture.dimensions(), weight.dimensions()), ((480, 270), (480, 270)));
            let most = *weight.iter().max().unwrap();
            assert!(most > 0 && most < 128, "counts less than a photo: {most}");
        }
        self.seen.lock().unwrap().push((names, rec.beside.len()));
        let file = Preview.run(rec, job, None)?;
        if let Some(s) = start {
            ply::write(std::fs::File::create(&file)?, s)?;
        }
        Ok(file)
    }
}

#[test]
fn repaired_views_only_help_with_the_last_steps() {
    let t = Temp::new("fixer");
    let rec = t.0.join("rec");
    holo_pc::demo::write(&rec, 48).unwrap();
    let out = t.0.join("room.holo");
    let held_back: Vec<String> = Recording::load(&rec).unwrap().hold_out(8).into_iter().map(|f| f.file).collect();
    assert_eq!(held_back.len(), 6);
    let go = |then: Then, max_splats: u32| {
        let line = Line { then, count: Default::default(), cancel: Default::default() };
        let b = Curious { seen: Default::default(), helpers: line.count.clone() };
        let notes = Arc::new(std::sync::Mutex::new(vec![]));
        let n = notes.clone();
        let j = Job {
            max_splats,
            holdout: 8,
            phone: None,
            cancel: line.cancel.clone(),
            note: Arc::new(move |t| n.lock().unwrap().push(t.to_string())),
            ..job(&rec, t.0.join("work"))
        };
        let result = holo_pc::process_with(&b, &j, Some(&line), &out).map(|m| m.splat_count);
        let notes = notes.lock().unwrap().join("\n");
        assert_eq!(line.count.lock().unwrap().1, 0, "no helper is left");
        (b.seen.into_inner().unwrap(), notes, result)
    };

    let (seen, notes, result) = go(Then::Goes, 60_000);
    result.unwrap();
    assert_eq!(seen.iter().map(|s| (s.0.len(), s.1)).collect::<Vec<_>>(), [(42, 0), (42, 0), (52, 10)], "{notes}");
    assert!(seen.iter().all(|s| !s.0.iter().any(|n| held_back.contains(n))), "the photos to measure with stay out");
    assert!(notes.contains("NVIDIA Fixer: 10 views"), "{notes}");
    assert!(!t.0.join("work/beside").exists() && !t.0.join("work/dataset/masks").exists());

    let (seen, _, result) = go(Then::Goes, 300_000);
    result.unwrap();
    assert_eq!(seen.iter().map(|s| s.1).collect::<Vec<_>>(), [0, 0, 10, 0], "growing takes only photos");

    for (then, why) in [(Then::NeverStarts, "no graphics card"), (Then::Fails, "ended unexpectedly")] {
        let (seen, notes, result) = go(then, 60_000);
        result.unwrap();
        assert_eq!(seen.iter().map(|s| (s.0.len(), s.1)).collect::<Vec<_>>(), [(42, 0); 3]);
        assert!(notes.contains(&format!("NVIDIA Fixer left out: {why}")) || notes.contains(why), "{notes}");
    }
    let preview = Line { then: Then::Goes, count: Default::default(), cancel: Default::default() };
    let told = Arc::new(AtomicBool::new(false));
    let t2 = told.clone();
    let note = Arc::new(move |s: &str| {
        t2.fetch_or(s.contains("Fixer left out"), Ordering::Relaxed);
    });
    holo_pc::process_with(&Preview, &Job { note, ..job(&rec, t.0.join("work")) }, Some(&preview), &out).unwrap();
    assert!(told.load(Ordering::Relaxed) && preview.count.lock().unwrap().0 == 0, "said, not ignored");
    let (seen, notes, result) = go(Then::IsCancelled, 60_000);
    assert!(result.unwrap_err().to_string().contains("cancelled") && seen.len() == 2 && !notes.contains("Fixer"), "{notes}");
}

fn external(script: &str) -> ProcessBackend {
    let (program, flag) = if cfg!(windows) { ("cmd", "/C") } else { ("sh", "-c") };
    ProcessBackend {
        id: "test".into(),
        label: "Test".into(),
        compute: "cpu".into(),
        program: program.into(),
        args: vec![flag.into(), script.into()],
        result: "result.ply".into(),
        probe_args: vec![],
        env: [("HOLO_STEP".into(), "5".into())].into(),
        step_prefix: Some("Eval iter ".into()),
    }
}

#[test]
fn external_backend_reports_progress() {
    let t = Temp::new("progress");
    let rec = t.0.join("rec");
    holo_pc::demo::write(&rec, 3).unwrap();
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let log = seen.clone();
    let j = Job { progress: Arc::new(move |p, _| log.lock().unwrap().push(p)), ..job(&rec, t.0.join("work")) };
    let step = if cfg!(windows) { "%HOLO_STEP%" } else { "$HOLO_STEP" };
    // The missing result makes both calls fail, but only after their output was read.
    external("echo HOLO_PROGRESS 0.25 quarter").run(&Recording::load(&j.recording).unwrap(), &j, None).unwrap_err();
    external(&format!("echo [INFO] Eval iter {step}: PSNR 20.7")).run(&Recording::load(&j.recording).unwrap(), &j, None).unwrap_err();
    assert_eq!(*seen.lock().unwrap(), [0.0, 0.25, 0.0, 0.5]);
}

#[test]
fn external_backend_reports_missing_result_failure_and_cancel() {
    let t = Temp::new("external");
    let rec = t.0.join("rec");
    holo_pc::demo::write(&rec, 3).unwrap();
    let j = job(&rec, t.0.join("work"));

    let e = external("echo HOLO_PROGRESS 0.5 half").run(&Recording::load(&j.recording).unwrap(), &j, None).unwrap_err();
    assert!(e.to_string().contains("without writing"), "{e:#}");
    assert!(t.0.join("work/dataset/transforms.json").is_file());
    assert!(t.0.join("work/dataset/init.ply").is_file());

    let smallest = std::fs::read_dir(t.0.join("work/dataset/images")).unwrap();
    assert!(smallest.map(|e| e.unwrap().metadata().unwrap().len()).min().unwrap() >= 20_000);

    // The view for the evaluation is an extra one, so no photo is lost for the training.
    let json = |f: &str| -> serde_json::Value {
        serde_json::from_slice(&std::fs::read(t.0.join("work/dataset").join(f)).unwrap()).unwrap()
    };
    assert_eq!(json("transforms.json")["frames"].as_array().unwrap().len(), 3);
    let view = json("transforms_val.json")["frames"][0]["file_path"].as_str().unwrap().to_string();
    let view = t.0.join("work/dataset").join(view);
    assert!(view.metadata().unwrap().len() >= 20_000);
    assert_eq!(image::open(view).unwrap().width(), 64);

    let e = external("echo broken&& exit 3").run(&Recording::load(&j.recording).unwrap(), &j, None).unwrap_err();
    assert!(e.to_string().contains("broken"), "{e:#}");

    j.cancel.store(true, Ordering::Relaxed);
    assert!(external("echo x").run(&Recording::load(&j.recording).unwrap(), &j, None).unwrap_err().to_string().contains("cancelled"));
}

#[test]
fn shipped_backend_files_parse() {
    load_all(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../backends")).unwrap();
    // The same ones are part of the program. Tests run in the folder of the crate, which has none.
    let list = holo_pc::backend::load(None).unwrap();
    assert_eq!(list.iter().map(|b| b.id()).collect::<Vec<_>>(), ["preview", "brush"]);
}

#[test]
fn upload_names_cannot_escape() {
    assert!(allowed_file("images/000001.jpg") && allowed_file("depth/a_1.bin"));
    for n in ["../x", "images/../../x.jpg", "images/a/b.jpg", "images\\a.jpg", "images/.jpg", "C:/x.jpg", "images/a.exe"] {
        assert!(!allowed_file(n), "{n}");
    }
}

async fn call(r: &Router, method: &str, uri: &str, token: &str, range: Option<&str>, body: Vec<u8>) -> (StatusCode, Vec<u8>) {
    let mut req = Request::builder()
        .method(method)
        .uri(uri)
        .header("authorization", format!("Bearer {token}"))
        .header("content-type", "application/json");
    if let Some(v) = range {
        req = req.header("range", v);
    }
    let res = r.clone().oneshot(req.body(Body::from(body)).unwrap()).await.unwrap();
    (res.status(), to_bytes(res.into_body(), usize::MAX).await.unwrap().to_vec())
}

#[test]
fn numbers_chosen_by_hand_last_until_a_quality_is_chosen() {
    let t = Temp::new("effort");
    let data = t.0.join("data");
    let open = || App::start(data.clone(), "secret".into(), vec![Arc::new(Preview)]).unwrap();
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(data.join("settings.json"), r#"{"quality":"best"}"#).unwrap(); // from an earlier version
    let app = open();
    assert_eq!((app.quality(), app.effort()), (Quality::Best, Quality::Best.effort()));
    let mine = Effort { max_splats: 2_000_000, steps: 40_000 };
    app.set_effort(mine);
    assert_eq!((open().quality(), open().effort()), (Quality::Best, mine));
    app.set_quality(Quality::Best);
    assert_eq!(open().effort(), Quality::Best.effort());
    assert!(!open().fixer(), "only if somebody wants it");
    app.set_fixer(true);
    app.set_quality(Quality::Fast);
    assert_eq!((open().fixer(), open().quality()), (true, Quality::Fast), "one does not change the other");
}

#[tokio::test]
async fn server_takes_a_recording_computes_it_and_streams_the_scan() {
    let t = Temp::new("server");
    let rec = t.0.join("rec");
    holo_pc::demo::write(&rec, 6).unwrap();
    let app = App::start(t.0.join("data"), "secret".into(), vec![Arc::new(Preview)]).unwrap();
    let code = app.pairing_code();
    let r = router(app.clone());
    let json = |b: &[u8]| serde_json::from_slice::<serde_json::Value>(b).unwrap();

    assert_eq!(call(&r, "GET", "/api/scans", "wrong!", None, vec![]).await.0, StatusCode::UNAUTHORIZED);

    let ask = |c: &str| format!(r#"{{"code":"{c}"}}"#).into_bytes();
    let (st, body) = call(&r, "POST", "/api/pair", "", None, ask(&code)).await;
    assert_eq!((st, json(&body)["key"].as_str()), (StatusCode::OK, Some("secret")));
    for _ in 0..5 {
        assert_eq!(call(&r, "POST", "/api/pair", "", None, ask("x")).await.0, StatusCode::UNAUTHORIZED);
    }
    assert_ne!(app.pairing_code(), code, "guessing must invalidate the code");

    let session = std::fs::read(rec.join("session.json")).unwrap();
    // 6 photos, 6 depth maps and frames.jsonl
    let (st, body) = call(&r, "POST", "/api/recordings?files=13", "secret", None, session).await;
    assert_eq!(st, StatusCode::CREATED);
    let id = json(&body)["id"].as_str().unwrap().to_string();

    let evil = format!("/api/recordings/{id}/files/images/..%2F..%2Fevil.jpg");
    assert_eq!(call(&r, "PUT", &evil, "secret", None, vec![1]).await.0, StatusCode::BAD_REQUEST);
    let start = format!("/api/recordings/{id}/job");
    let req = br#"{"backend":"preview"}"#.to_vec();
    assert_eq!(call(&r, "POST", &start, "secret", None, req.clone()).await.0, StatusCode::NOT_FOUND);

    for dir in ["images", "depth"] {
        for e in std::fs::read_dir(rec.join(dir)).unwrap() {
            let e = e.unwrap();
            let uri = format!("/api/recordings/{id}/files/{dir}/{}", e.file_name().to_string_lossy());
            let st = call(&r, "PUT", &uri, "secret", None, std::fs::read(e.path()).unwrap()).await.0;
            assert_eq!(st, StatusCode::NO_CONTENT);
        }
    }
    let uri = format!("/api/recordings/{id}/files/frames.jsonl");
    let lines = std::fs::read(rec.join("frames.jsonl")).unwrap();
    for _ in 0..2 {
        call(&r, "PUT", &uri, "secret", None, lines.clone()).await;
    }
    let up = app.snapshot().upload.unwrap();
    assert_eq!((up.received, up.total), (13, Some(13)), "a repeated file must count once");
    app.set_effort(Effort { max_splats: 1_500, steps: 100 });
    assert_eq!(call(&r, "POST", &start, "secret", None, req).await.0, StatusCode::ACCEPTED);

    let mut state = String::new();
    for _ in 0..600 {
        let s = json(&call(&r, "GET", &start, "secret", None, vec![]).await.1);
        state = s["state"].as_str().unwrap().into();
        assert_ne!(state, "failed", "{s}");
        if state == "done" {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    assert_eq!(state, "done");
    let snap = app.snapshot();
    assert!(snap.upload.is_none() && snap.contact.unwrap().paired);
    assert!(snap.jobs[0].ended.is_some());

    let scans = json(&call(&r, "GET", "/api/scans", "secret", None, vec![]).await.1);
    assert_eq!(scans[0]["id"], id.as_str());
    let uri = format!("/api/scans/{id}");
    let (st, all) = call(&r, "GET", &uri, "secret", None, vec![]).await;
    assert_eq!(st, StatusCode::OK);
    let (m, _) = holo_format::read_splats(std::io::Cursor::new(&all)).unwrap();
    assert_eq!(m.splat_count, 1_500, "the numbers chosen by hand count");
    let (st, part) = call(&r, "GET", &uri, "secret", Some("bytes=100-199"), vec![]).await;
    assert_eq!(st, StatusCode::PARTIAL_CONTENT);
    assert_eq!(part, all[100..200]);
}

fn jpeg(w: u32, h: u32, light: u8) -> Vec<u8> {
    let mut data = vec![];
    let img = image::RgbImage::from_pixel(w, h, image::Rgb([light; 3]));
    image::codecs::jpeg::JpegEncoder::new(&mut data).encode_image(&img).unwrap();
    data
}

#[tokio::test]
async fn phone_adds_photos_to_one_recording_while_the_code_is_shown() {
    let t = Temp::new("phone-page");
    let (id, other) = ("0123456789abcdef", "fedcba9876543210");
    let recordings = t.0.join("recordings");
    holo_pc::demo::write(&recordings.join(id), 2).unwrap();
    holo_pc::demo::write(&recordings.join(other), 2).unwrap();
    let app = App::start(t.0.clone(), "secret".into(), vec![Arc::new(Preview)]).unwrap();
    let r = router(app.clone());
    let send = |key: &str, body: Vec<u8>| {
        let (r, key) = (r.clone(), key.to_string());
        async move { call(&r, "POST", "/api/phone", &key, None, body).await.0 }
    };
    let there = |id: &str| holo_pc::phone::files(&recordings.join(id).join("phone")).len();

    let (status, page) = call(&r, "GET", "/phone", "", None, vec![]).await;
    let page = String::from_utf8(page).unwrap();
    assert_eq!(status, StatusCode::OK);
    assert!(!page.contains("http://") && !page.contains("https://"), "nothing from the internet");

    // Without a code on the screen nobody gets in, not even with an empty key or that of the headset.
    for key in ["", "secret", "x"] {
        assert_eq!(send(key, jpeg(640, 480, 1)).await, StatusCode::UNAUTHORIZED);
    }
    let door = app.open_door(id).unwrap();
    for key in ["", "secret"] {
        assert_eq!(send(key, jpeg(640, 480, 1)).await, StatusCode::UNAUTHORIZED);
    }
    assert_eq!(send(&door.key, jpeg(640, 480, 1)).await, StatusCode::CREATED);
    assert_eq!(send(&door.key, jpeg(640, 480, 1)).await, StatusCode::OK, "sent again after a lost answer");
    assert_eq!(send(&door.key, jpeg(4000, 3000, 9)).await, StatusCode::CREATED, "larger than the usual limit of a request");
    assert_eq!(send(&door.key, b"<html>".to_vec()).await, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!(send(&door.key, jpeg(200, 200, 1)).await, StatusCode::UNPROCESSABLE_ENTITY);
    assert_eq!((there(id), there(other), app.door().unwrap().received), (2, 0, 2));
    let about = call(&r, "GET", "/api/phone", &door.key, None, vec![]).await.1;
    assert_eq!(serde_json::from_slice::<serde_json::Value>(&about).unwrap()["photos"], 2);

    // The key is good for nothing else.
    for uri in ["/api/scans", "/api/backends", "/api/recordings/0123456789abcdef/files"] {
        assert_eq!(call(&r, "GET", uri, &door.key, None, vec![]).await.0, StatusCode::UNAUTHORIZED);
    }
    let next = app.open_door(other).unwrap();
    assert_eq!(send(&door.key, jpeg(640, 480, 2)).await, StatusCode::UNAUTHORIZED, "the code of another recording");
    assert_eq!(send(&next.key, jpeg(640, 480, 2)).await, StatusCode::CREATED);
    app.close_door();
    assert_eq!(send(&next.key, jpeg(640, 480, 3)).await, StatusCode::UNAUTHORIZED, "after the code is closed");
    app.remove_phone_photos(id).unwrap();
    assert_eq!((there(id), there(other)), (0, 1));
    assert!(app.open_door("../../etc").is_err());
}
