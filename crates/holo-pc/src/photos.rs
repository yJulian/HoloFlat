//! Fine correction of the camera positions from the photos themselves. The headset misjudges its position by some
//! millimetres to centimetres, which already blurs the result. COLMAP finds the same details in many photos, and all
//! positions are moved until those details meet in one point. At times the headset loses its place altogether. Then the
//! details also tell how the parts before and after belong together. The distance between its two cameras finally tells
//! how large the room is.

use crate::backend::{brief, run_watched, Job};
use crate::recording::{ImageFrame, Pose, Recording};
use anyhow::{anyhow, ensure, Context, Result};
use glam::{DMat3, DQuat, DVec3, Vec2};
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// The oldest NVIDIA driver that can run CUDA 13, which COLMAP 4.2 is built with.
const DRIVER: u32 = 580;
/// On the graphics card COLMAP names a photo or a block of pairs every few seconds. Only the first start takes longer,
/// while the driver translates the program for the card. If nothing comes for this time, it hangs.
const QUIET: Duration = Duration::from_secs(180);

/// Photos compared with each photo.
const PARTNERS: usize = 24;
/// Allowed distance in pixels between a detail and where it should be, first for finding the points and then round by
/// round, and how often COLMAP goes over all positions in a round.
const ROUNDS: [(f32, u32); 3] = [(12.0, 0), (4.0, 2), (2.0, 5)];
/// COLMAP stops moving the photos once a step makes the errors smaller by less than this share. Without it, it always
/// takes 50 steps, of which the last 40 change nothing: with 1493 photos 27 instead of 5 minutes. The positions
/// are 0.7 mm apart (median), and both are equally close to those after 200 more steps. Ten times this share is not as
/// close any more.
const ENOUGH: &str = "0.000001";
/// Uncertainty of the recorded positions in metres. They hold what photos cannot know, above all the scale.
/// Between 0.01 and 0.2 the results are nearly the same.
const ANCHOR: f64 = 0.05;
/// COLMAP ignores pairs of photos with fewer matches.
const MIN_MATCHES: i64 = 15;
/// With fewer details in common with others, a photo keeps the correction of its neighbours in time.
const MIN_DETAILS: usize = 40;
/// Metres and radians that the headset is hardly off while it knows its place.
const LOST: f64 = 0.03;
const LOST_ANGLE: f64 = 0.015;
/// So many details in common tell how two parts of a recording belong together, if so many percent of them then lie at
/// the same place, to these metres. Wrong matches give 24 details at most, real ones some hundred, and 50 to 80% fit.
const MIN_COMMON: usize = 50;
const COMMON_PERCENT: usize = 40;
const SAME_PLACE: f64 = 0.05;
/// Metres that a part has to move for this to count as a jump. Parts that are in place already move less than 1 mm.
const JUMP: f64 = 0.005;
/// How often COLMAP starts again after parts were joined.
const MORE: usize = 2;
/// Both cameras take a photo within this time, 55 to 70 ms apart. So many pairs of photos tell the size of the room to
/// about 0.7%.
const PAIR_NS: i64 = 100_000_000;
const MIN_PAIRS: usize = 20;

/// Share of the time after which the details are found, and after which they are compared. On the processor this was
/// measured with some hundred photos. On the graphics card it is only estimated.
const SHARES: (f32, f32) = (0.2, 0.65);
const CARD_SHARES: (f32, f32) = (0.1, 0.3);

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
    /// How many times larger the room is than the headset believed.
    pub larger: f64,
}

/// Nothing if COLMAP is not installed.
pub fn program() -> Option<PathBuf> {
    let given = std::env::var_os("HOLOFLAT_COLMAP").map(PathBuf::from).filter(|p| p.is_file());
    given.and_then(|p| std::path::absolute(p).ok()).or_else(|| crate::find_program("tools/colmap/bin/colmap"))
}

/// What a program prints. It has to answer within seconds.
fn ask(program: &Path, args: &[&str], job: &Job) -> Result<String> {
    let mut cmd = Command::new(program);
    cmd.args(args);
    crate::hide_console(&mut cmd);
    let text = Arc::new(Mutex::new(String::new()));
    let all = text.clone();
    let take = move |line: &str| writeln!(all.lock().unwrap(), "{line}").is_ok();
    run_watched(cmd, &program.to_string_lossy(), job, Duration::from_secs(30), take)?;
    let text = text.lock().unwrap().clone();
    Ok(text)
}

/// The name in "NVIDIA GeForce RTX 5070 Ti, 591.59" if the driver behind it is new enough.
fn usable(cards: &str) -> Result<String> {
    let (name, driver) = cards.lines().next().and_then(|l| l.rsplit_once(", ")).context("no usable NVIDIA card")?;
    let version: u32 = driver.split('.').next().unwrap_or_default().trim().parse().context("no usable NVIDIA card")?;
    ensure!(version >= DRIVER, "the driver {driver} of the {name} is too old, COLMAP needs {DRIVER} or newer");
    Ok(name.into())
}

/// Whether COLMAP is built with CUDA, from what it says about itself: "COLMAP 4.2.1 (Commit ... with CUDA, ...)".
fn has_cuda(about: &str) -> bool {
    about.lines().any(|l| l.starts_with("COLMAP ") && l.contains("with CUDA"))
}

/// The graphics card that COLMAP can use, or why there is none. It has to be certain: told to use the graphics card
/// without CUDA, COLMAP takes OpenGL, and that opens an error window if files for windows are missing.
fn card(smi: &Path, colmap: &Path, job: &Job) -> Result<String> {
    // To compare the results of both.
    ensure!(std::env::var("HOLOFLAT_COLMAP_GPU").as_deref() != Ok("0"), "the graphics card is switched off");
    let cards = ask(smi, &["--query-gpu=name,driver_version", "--format=csv,noheader"], job);
    let name = usable(&cards.map_err(|_| anyhow!("no usable NVIDIA card"))?)?;
    ensure!(has_cuda(&ask(colmap, &["-h"], job)?), "this COLMAP is built without CUDA");
    Ok(name)
}

/// Does something on the graphics card if there is one, and once more on the processor if that fails. Cancelling is no
/// failure. Returns whether the graphics card did it.
fn try_card(card: bool, job: &Job, step: impl Fn(bool) -> Result<()>) -> Result<bool> {
    if card {
        let Err(e) = step(true) else { return Ok(true) };
        job.check()?;
        (job.note)(&format!("The graphics card did not work, again on the processor: {}", brief(&e)));
    }
    step(false).map(|()| false)
}

/// COLMAP reports success even if it could not use the graphics card at all, so the results are counted.
fn check_details(database: &Path, photos: usize) -> Result<()> {
    let db = rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let count = "SELECT count(*) FROM keypoints JOIN descriptors USING (image_id) WHERE keypoints.rows > 0";
    let found: usize = db.query_row(count, [], |r| r.get(0))?;
    // A photo of a bare wall may show nothing, but not many do.
    ensure!(found * 2 > photos, "details in only {found} of {photos} photos");
    Ok(())
}

fn check_matches(database: &Path, pairs: usize) -> Result<()> {
    let db = rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let count = "SELECT count(*), coalesce(sum(rows >= ?1), 0) FROM two_view_geometries";
    let (compared, good): (usize, usize) = db.query_row(count, [MIN_MATCHES], |r| Ok((r.get(0)?, r.get(1)?)))?;
    ensure!(compared >= pairs && good > 0, "{compared} of {pairs} pairs compared, {good} fit");
    Ok(())
}

/// COLMAP cameras look along +Z with +Y down.
fn flip() -> DQuat {
    DQuat::from_xyzw(1.0, 0.0, 0.0, 0.0)
}

pub(crate) fn to_colmap(p: &Pose) -> (DQuat, DVec3) {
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

/// A photo as COLMAP places it.
pub(crate) struct Shot {
    pub number: i64,
    pub lens: u32,
    pub rot: DQuat,
    pub pos: DVec3,
    /// For each spot that stands out in the photo the number of its detail. Nothing if no other photo shows it.
    pub spots: Vec<Option<u32>>,
    /// Where they are in the picture.
    pub at: Vec<Vec2>,
}

impl Shot {
    pub fn details(&self) -> impl Iterator<Item = u32> + '_ {
        self.spots.iter().flatten().copied()
    }

    /// Whether enough details hold it.
    fn is_good(&self) -> bool {
        self.details().count() >= MIN_DETAILS
    }
}

#[derive(Default)]
pub(crate) struct Model {
    /// By file name.
    pub photos: BTreeMap<String, Shot>,
    pub lenses: BTreeMap<u32, [f64; 4]>,
    /// Where each detail is.
    pub details: HashMap<u32, DVec3>,
    error: f64,
}

pub(crate) fn read_model(dir: &Path) -> Result<Model> {
    let read = |name: &str| std::fs::read_to_string(dir.join(name)).with_context(|| format!("{name} is missing"));
    let numbers = |w: &[&str]| w.iter().map(|v| v.parse::<f64>().map_err(Into::into)).collect::<Result<Vec<f64>>>();
    let mut m = Model::default();
    let text = read("images.txt")?;
    let mut lines = text.lines().filter(|l| !l.starts_with('#'));
    while let Some(head) = lines.next().filter(|l| !l.trim().is_empty()) {
        let w: Vec<&str> = head.split_whitespace().collect();
        ensure!(w.len() >= 10, "unexpected line in images.txt");
        let n = numbers(&w[1..8])?;
        let (rot, pos) = from_colmap(DQuat::from_xyzw(n[1], n[2], n[3], n[0]), DVec3::new(n[4], n[5], n[6]));
        // Those without a match have the number -1.
        let line: Vec<&str> = lines.next().unwrap_or("").split_whitespace().collect();
        let spots = line.iter().skip(2).step_by(3).map(|p| p.parse().ok()).collect();
        let at = line.as_chunks::<3>().0.iter().map(|[x, y, _]| Ok(Vec2::new(x.parse()?, y.parse()?)));
        let at = at.collect::<Result<_>>()?;
        m.photos.insert(w[9].into(), Shot { number: w[0].parse()?, lens: w[8].parse()?, rot, pos, spots, at });
    }
    for l in read("cameras.txt")?.lines().filter(|l| !l.starts_with('#')) {
        let w: Vec<&str> = l.split_whitespace().collect();
        ensure!(w.len() == 8, "unexpected line in cameras.txt");
        let n = numbers(&w[4..8])?;
        m.lenses.insert(w[0].parse()?, [n[0], n[1], n[2], n[3]]);
    }
    let (mut sum, mut seen) = (0.0, 0.0);
    for l in read("points3D.txt")?.lines().filter(|l| !l.starts_with('#')) {
        let w: Vec<&str> = l.split_whitespace().collect();
        ensure!(w.len() >= 8, "unexpected line in points3D.txt");
        let (error, views) = (w[7].parse::<f64>()?, ((w.len() - 8) / 2) as f64);
        m.details.insert(w[0].parse()?, DVec3::from_slice(&numbers(&w[1..4])?));
        (sum, seen) = (sum + error * views, seen + views);
    }
    m.error = sum / f64::max(seen, 1.0);
    Ok(m)
}

/// Axis and angle of a turn, the short way round: a quaternion and its negative are the same turn.
fn short(q: DQuat) -> DVec3 {
    let q = q.normalize();
    if q.w < 0.0 { -q } else { q }.to_scaled_axis()
}

/// Turn, then scale, then shift.
#[derive(Clone, Copy)]
struct Place(DQuat, f64, DVec3);

impl Place {
    /// Where everything is anyway.
    const HERE: Self = Self(DQuat::IDENTITY, 1.0, DVec3::ZERO);

    fn at(&self, p: DVec3) -> DVec3 {
        self.0 * p * self.1 + self.2
    }

    /// Turn and position of a photo.
    fn of(&self, s: &Shot) -> (DQuat, DVec3) {
        ((self.0 * s.rot).normalize(), self.at(s.pos))
    }
}

/// Lays `from` onto `to`. The headset loses its place at times and is far off for some seconds. So what does not fit
/// counts less from round to round, otherwise the whole room would tilt.
fn fit(from: &[DVec3], to: &[DVec3], turns: &[DQuat]) -> Place {
    let mut weights = vec![1.0; from.len()];
    let mut best = Place(turns[0], 1.0, DVec3::ZERO);
    for _ in 0..30 {
        let all: f64 = weights.iter().sum();
        let mean = |v: &[DVec3]| v.iter().zip(&weights).map(|(v, w)| *v * *w).sum::<DVec3>() / all;
        let (ca, cb) = (mean(from), mean(to));
        // The cameras know their own turn, which is better determined than one from a short walk.
        let first = best.0;
        let sum = turns.iter().zip(&weights).map(|(q, w)| short(*q * first.inverse()) * *w).sum::<DVec3>();
        let turn = (DQuat::from_scaled_axis(sum / all) * first).normalize();
        let (mut ab, mut aa) = (0.0, 1e-12);
        for ((a, b), w) in from.iter().zip(to).zip(&weights) {
            let a = turn * (*a - ca);
            ab += a.dot(*b - cb) * w;
            aa += a.dot(a) * w;
        }
        let scale = ab / aa;
        best = Place(turn, scale, cb - turn * ca * scale);
        for (i, w) in weights.iter_mut().enumerate() {
            let shift = best.at(from[i]).distance(to[i]);
            let angle = short(turns[i] * turn.inverse()).length();
            *w = (1.0 + (shift / LOST).powi(2) + (angle / LOST_ANGLE).powi(2)).powi(-2);
        }
    }
    best
}

/// Lays the first point of each pair onto the second. Some pairs are wrong, so what is far off counts less and less.
fn lay(pairs: &[(DVec3, DVec3)]) -> Place {
    let mut best = Place::HERE;
    let mut limit = 1.0;
    for _ in 0..60 {
        let weight = |(a, b): &(DVec3, DVec3)| (1.0 + (best.at(*a).distance(*b) / limit).powi(2)).powi(-2);
        let weights: Vec<f64> = pairs.iter().map(weight).collect();
        let list = || pairs.iter().zip(&weights);
        let all: f64 = weights.iter().sum();
        let ca = list().map(|(p, w)| p.0 * *w).sum::<DVec3>() / all;
        let cb = list().map(|(p, w)| p.1 * *w).sum::<DVec3>() / all;
        let (mut m, mut v, mut ab, mut aa) = (DMat3::IDENTITY * 1e-9, DVec3::ZERO, 0.0, 1e-12);
        for ((a, b), w) in list() {
            let (a, b) = (best.0 * (*a - ca), *b - cb);
            m += (DMat3::IDENTITY * a.length_squared() - DMat3::from_cols(a * a.x, a * a.y, a * a.z)) * *w;
            v += a.cross(b) * *w;
            ab += a.dot(b) * w;
            aa += a.length_squared() * w;
        }
        let (turn, scale) = ((DQuat::from_scaled_axis(m.inverse() * v) * best.0).normalize(), ab / aa);
        best = Place(turn, scale, cb - turn * ca * scale);
        limit = f64::max(limit * 0.85, 0.03);
    }
    best
}

/// Photos that hang together, the largest group first. Each shows enough details that others of its group show as well.
fn groups(photos: &[&Shot]) -> Vec<Vec<usize>> {
    let mut left: Vec<usize> = (0..photos.len()).collect();
    let mut all = vec![];
    while let Some(first) = left.pop() {
        let (mut group, mut new) = (vec![], vec![first]);
        let mut known: HashSet<u32> = HashSet::new();
        while !new.is_empty() {
            known.extend(new.iter().flat_map(|i| photos[*i].details()));
            group.append(&mut new);
            let tied = |i: &usize| photos[*i].details().filter(|d| known.contains(d)).count() >= MIN_DETAILS;
            (new, left) = left.into_iter().partition(tied);
        }
        all.push(group);
    }
    all.sort_by_key(|g| std::cmp::Reverse(g.len()));
    all
}

/// Two photos by number, and which spots of theirs show the same.
pub(crate) struct Same {
    pub photos: [i64; 2],
    pub spots: Vec<[u32; 2]>,
}

/// Where the headset loses its place, the recording has a jump. Each part between two jumps is right in itself, but
/// COLMAP does not always notice that they show the same room. Two photos of different parts that show the same details
/// have them at different places then, and that tells how the parts belong together. Returns the numbers of the photos
/// that belong together, the largest part first, and whether there was a jump.
fn join(m: &mut Model, same: &[Same]) -> (Vec<Vec<i64>>, bool) {
    let good: Vec<&Shot> = m.photos.values().filter(|s| s.is_good()).collect();
    let parts = groups(&good);
    if parts.is_empty() {
        return (vec![], false);
    }
    let mut part_of = HashMap::new();
    for (part, list) in parts.iter().enumerate() {
        part_of.extend(list.iter().map(|i| (good[*i].number, (part, good[*i]))));
    }
    // The same details as two parts see them.
    let mut common: BTreeMap<(usize, usize), BTreeSet<(u32, u32)>> = BTreeMap::new();
    for s in same {
        let [Some((a, one)), Some((b, other))] = s.photos.map(|n| part_of.get(&n)) else { continue };
        if a == b {
            continue;
        }
        for [i, j] in &s.spots {
            let detail = |shot: &Shot, spot: u32| shot.spots.get(spot as usize).copied().flatten();
            if let (Some(x), Some(y)) = (detail(one, *i), detail(other, *j)) {
                common.entry((*a, *b)).or_default().insert((x, y));
                common.entry((*b, *a)).or_default().insert((y, x));
            }
        }
    }
    // The largest part stays. The others follow, first the one that has most in common with those that are in place.
    let mut places: Vec<Option<Place>> = vec![None; parts.len()];
    places[0] = Some(Place::HERE);
    let mut left: Vec<usize> = (1..parts.len()).collect();
    let mut jump = false;
    while !left.is_empty() {
        // Where the details of a part are, and where the others see them.
        let shared = |part: &usize| {
            let mut pairs = vec![];
            for (other, place) in places.iter().enumerate() {
                if let (Some(place), Some(list)) = (place, common.get(&(*part, other))) {
                    pairs.extend(list.iter().map(|(x, y)| (m.details[x], place.at(m.details[y]))));
                }
            }
            pairs
        };
        let most = left.iter().map(shared).enumerate().max_by_key(|(_, pairs)| pairs.len());
        let Some((i, pairs)) = most.filter(|(_, pairs)| pairs.len() >= MIN_COMMON) else { break };
        let part = left.remove(i);
        let place = lay(&pairs);
        let fit = pairs.iter().filter(|(a, b)| place.at(*a).distance(*b) < SAME_PLACE).count();
        if fit * 100 < pairs.len() * COMMON_PERCENT || !(0.7..1.4).contains(&place.1) {
            continue;
        }
        let far = pairs.iter().map(|(a, _)| place.at(*a).distance(*a)).sum::<f64>() / pairs.len() as f64;
        places[part] = Some(if far > JUMP { place } else { Place::HERE });
        jump |= far > JUMP;
    }
    let mut all = vec![vec![]];
    let mut moved = HashMap::new();
    for (list, place) in parts.iter().zip(places) {
        let list = list.iter().map(|i| good[*i].number);
        match place {
            Some(place) => list.for_each(|n| {
                all[0].push(n);
                moved.insert(n, place);
            }),
            None => all.push(list.collect()),
        }
    }
    for s in m.photos.values_mut() {
        if let Some(place) = moved.get(&s.number) {
            (s.rot, s.pos) = place.of(s);
        }
    }
    (all, jump)
}

/// COLMAP numbers the photos in the order in which its threads finish them.
pub(crate) fn numbers(database: &Path) -> Result<HashMap<String, i64>> {
    let db = rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut query = db.prepare("SELECT name, image_id FROM images")?;
    let rows = query.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// COLMAP's numbers for the photos and the lens of each.
pub(crate) fn lens_numbers(database: &Path) -> Result<HashMap<i64, u32>> {
    let db = rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut query = db.prepare("SELECT image_id, camera_id FROM images")?;
    let rows = query.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// What COLMAP found in two photos at once.
pub(crate) fn matches(database: &Path) -> Result<Vec<Same>> {
    let db = rusqlite::Connection::open_with_flags(database, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut query = db.prepare("SELECT pair_id, data FROM two_view_geometries WHERE rows >= ?1")?;
    let same = query.query_map([MIN_MATCHES], |r| {
        let (pair, data): (i64, Vec<u8>) = (r.get(0)?, r.get(1)?);
        let spots: Vec<u32> = data.as_chunks().0.iter().map(|b| u32::from_le_bytes(*b)).collect();
        Ok(Same { photos: [pair / 2147483647, pair % 2147483647], spots: spots.as_chunks().0.to_vec() })
    })?;
    Ok(same.collect::<rusqlite::Result<_>>()?)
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

/// From and to which share of the time something takes.
pub(crate) type Shares = (f32, f32);

/// Runs a command of COLMAP. Each of them starts at 0 again, so the shares tell where it is among all of them.
pub(crate) fn run(
    colmap: &Path,
    job: &Job,
    what: &'static str,
    command: &str,
    (from, to): Shares,
    quiet: Duration,
    add: &dyn Fn(&mut Command),
) -> Result<()> {
    let say = move |job: &Job, p: f32| (job.progress)(0.0, &format!("{what}, {:.0}%", 100.0 * p));
    say(job, from);
    let mut cmd = Command::new(colmap);
    cmd.arg(command).args(["--log_target", "stderr", "--log_color", "0"]);
    add(&mut cmd);
    crate::hide_console(&mut cmd);
    let shown = job.clone();
    run_watched(cmd, "COLMAP", job, quiet, move |line| {
        if let Some(p) = started(line) {
            say(&shown, from + p * (to - from));
        }
        false
    })
}

/// How far a detail may be from where it should be, in pixels.
pub(crate) fn limits(c: &mut Command, limit: f32) {
    let (px, angle) = (limit.to_string(), (limit / 4.0).max(1.0).to_string());
    for o in ["tri_merge_max_reproj_error", "tri_complete_max_reproj_error", "filter_max_reproj_error"] {
        c.arg(format!("--Mapper.{o}")).arg(&px);
    }
    for o in ["tri_create_max_angle_error", "tri_continue_max_angle_error"] {
        c.arg(format!("--Mapper.{o}")).arg(&angle);
    }
    c.args(["--Mapper.extract_colors", "0"]);
}

/// Leaves the folder `photos` with what COLMAP found, some hundred megabytes, for those who go on with it.
pub fn refine(rec: &mut Recording, colmap: &Path, job: &Job) -> Result<Report> {
    let dir = std::path::absolute(job.work_dir.join("photos"))?;
    if dir.exists() {
        std::fs::remove_dir_all(&dir)?;
    }
    std::fs::create_dir_all(&dir)?;
    let photos = std::path::absolute(&rec.dir)?;
    let database = dir.join("database.db");
    let doing = Cell::new("Comparing the photos");
    let run = |command: &str, share: Shares, quiet: Duration, add: &dyn Fn(&mut Command)| -> Result<()> {
        run(colmap, job, doing.get(), command, share, quiet, add)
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
    let pairs = pairs(&rec.images);
    let mut text = String::new();
    for (a, b) in &pairs {
        writeln!(text, "{} {}", rec.images[*a].file, rec.images[*b].file)?;
    }
    let list = dir.join("pairs.txt");
    std::fs::write(&list, text)?;
    let card = card(Path::new("nvidia-smi"), colmap, job);
    job.check()?;
    (job.note)(&match &card {
        Ok(name) => format!("Comparing the photos on the {name}"),
        Err(why) => format!("Comparing the photos on the processor: {}", brief(why)),
    });
    let card = try_card(card.is_ok(), job, |card| {
        // What the card and the processor find does not mix well, so a second try starts from nothing.
        for name in ["database.db", "database.db-wal", "database.db-shm"] {
            let file = dir.join(name);
            if file.exists() {
                std::fs::remove_file(file)?;
            }
        }
        let (use_gpu, quiet) = if card { ("1", QUIET) } else { ("0", Duration::MAX) };
        let (details, matches) = if card { CARD_SHARES } else { SHARES };
        for (i, l) in lenses.iter().enumerate() {
            let names: Vec<&str> =
                rec.images.iter().zip(&lens_of).filter(|(_, n)| **n == i).map(|(f, _)| f.file.as_str()).collect();
            let list = dir.join(format!("lens{i}.txt"));
            std::fs::write(&list, names.join("\n"))?;
            let k = l.k.map(|v| v.to_string()).join(",");
            let share = |i: usize| details * i as f32 / lenses.len() as f32;
            run("feature_extractor", (share(i), share(i + 1)), quiet, &|c| {
                c.arg("--database_path").arg(&database).arg("--image_path").arg(&photos);
                c.arg("--image_list_path").arg(&list);
                c.args(["--ImageReader.camera_model", "PINHOLE", "--ImageReader.single_camera", "1"]);
                c.args(["--ImageReader.camera_params", &k, "--FeatureExtraction.use_gpu", use_gpu]);
                c.args(["--SiftExtraction.max_num_features", "4096"]);
            })?;
        }
        if card {
            check_details(&database, rec.images.len())?;
        }
        run("matches_importer", (details, matches), quiet, &|c| {
            c.arg("--database_path").arg(&database).arg("--match_list_path").arg(&list);
            c.args(["--match_type", "pairs", "--FeatureMatching.use_gpu", use_gpu]);
        })?;
        if card { check_matches(&database, pairs.len()) } else { Ok(()) }
    })?;

    let (numbers, same) = (numbers(&database)?, matches(&database)?);
    ensure!(!same.is_empty(), "the photos have nothing in common");
    let connected: HashSet<i64> = same.iter().flat_map(|s| s.photos).collect();
    let mut cameras = String::new();
    for (i, l) in lenses.iter().enumerate() {
        let [fx, fy, cx, cy] = l.k;
        writeln!(cameras, "{} PINHOLE {} {} {fx} {fy} {cx} {cy}", i + 1, l.w, l.h)?;
    }
    // Moves all photos until their details meet, starting where they are now.
    let improve = |name: &str, now: &[Pose], from: f32| -> Result<Model> {
        let dir = dir.join(name);
        let mut last = dir.join("start");
        std::fs::create_dir_all(&last)?;
        let (mut images, mut places) = (String::new(), vec![]);
        for ((f, pose), lens) in rec.images.iter().zip(now).zip(&lens_of) {
            let ((r, t), name) = (to_colmap(pose), &f.file);
            let n = numbers.get(name).with_context(|| format!("COLMAP cannot read {name}"))?;
            // COLMAP gives up without a message if a photo matches no other.
            if connected.contains(n) {
                places.push((*n, *lens, pose.position().as_dvec3()));
                writeln!(images, "{n} {} {} {} {} {} {} {} {} {name}\n", r.w, r.x, r.y, r.z, t.x, t.y, t.z, lens + 1)?;
            }
        }
        for (name, text) in [("cameras.txt", &cameras), ("images.txt", &images), ("points3D.txt", &String::new())] {
            std::fs::write(last.join(name), text)?;
        }
        anchor(&database, &places)?;
        for (i, (limit, goes)) in ROUNDS.iter().enumerate() {
            let next = dir.join(i.to_string());
            std::fs::create_dir_all(&next)?;
            let share = |i: usize| from + (1.0 - from) * i as f32 / ROUNDS.len() as f32;
            let command = if i == 0 { "point_triangulator" } else { "pose_prior_mapper" };
            run(command, (share(i), share(i + 1)), Duration::MAX, &|c| {
                c.arg("--database_path").arg(&database).arg("--image_path").arg(&photos);
                c.arg("--input_path").arg(&last).arg("--output_path").arg(&next);
                limits(c, *limit);
                if i > 0 {
                    // The lens is measured at the factory, so it may only give way once the positions fit.
                    let lens = if i + 1 == ROUNDS.len() { "1" } else { "0" };
                    c.args(["--Mapper.multiple_models", "0", "--Mapper.min_num_matches", &MIN_MATCHES.to_string()]);
                    c.args(["--Mapper.ba_refine_focal_length", lens, "--Mapper.ba_refine_extra_params", "0"]);
                    c.args(["--Mapper.ba_global_max_refinements", &goes.to_string()]);
                    c.args(["--Mapper.ba_global_function_tolerance", ENOUGH]);
                    // A jump of the tracking must not pull the photos around it along.
                    c.args(["--use_robust_loss_on_prior_position", "1"]);
                }
            })?;
            last = next;
        }
        let result = dir.join("result");
        std::fs::create_dir_all(&result)?;
        run("model_converter", (1.0, 1.0), Duration::MAX, &|c| {
            c.arg("--input_path").arg(&last).arg("--output_path").arg(&result).args(["--output_type", "TXT"]);
        })?;
        read_model(&result)
    };
    let recorded: Vec<Pose> = rec.images.iter().map(|f| f.pose).collect();
    let mut model = improve("first", &recorded, if card { CARD_SHARES.1 } else { SHARES.1 })?;
    let mut parts = join(&mut model, &same);
    for more in 0..MORE {
        if !parts.1 {
            break;
        }
        doing.set("Comparing the photos again");
        let good = rec.images.iter().filter_map(|f| model.photos.get(&f.file).filter(|s| s.is_good()).map(|s| (f, s)));
        let mut moves: Vec<Move> = good.map(|(f, s)| Move::new(f, (s.rot, s.pos))).collect();
        moves.sort_by_key(|m| m.t_ns);
        let now: Vec<Pose> = rec.images.iter().map(|f| moved(&moves, f.t_ns, Some(&f.cam), &f.pose)).collect();
        model = improve(&format!("joined{more}"), &now, 0.0)?;
        parts = join(&mut model, &same);
    }
    apply(rec, &model, &parts.0, &lens_of)
}

/// Takes the corrected positions over into the recording. `parts` are the numbers of the photos that belong together,
/// from `join`.
fn apply(rec: &mut Recording, m: &Model, parts: &[Vec<i64>], lens_of: &[usize]) -> Result<Report> {
    let shots: HashMap<i64, (&ImageFrame, &Shot)> =
        rec.images.iter().filter_map(|f| m.photos.get(&f.file).map(|s| (s.number, (f, s)))).collect();
    let good = parts.iter().map(Vec::len).sum::<usize>();
    ensure!(good >= 6 && good * 2 > rec.images.len(), "too few photos show enough details");
    // The anchors only hold on average, so the result is laid back onto the recording as a whole. Photos that have
    // nothing in common with the rest are right among each other, but nothing tells COLMAP which way they look. So each
    // part is laid back on its own, the largest onto what the headset says, the others onto what follows from that.
    let mut moves: Vec<Move> = vec![];
    // The size of the room compared with what the headset believes, and with `moves`.
    let (mut larger, mut grow) = (1.0, 1.0);
    for part in parts {
        let part: Vec<_> = part.iter().map(|number| shots[number]).collect();
        let there = |f: &ImageFrame| if moves.is_empty() { f.pose } else { moved(&moves, f.t_ns, None, &f.pose) };
        let there: Vec<Pose> = part.iter().map(|(f, _)| there(f)).collect();
        let from: Vec<DVec3> = part.iter().map(|(_, s)| s.pos).collect();
        let to: Vec<DVec3> = there.iter().map(|p| p.position().as_dvec3()).collect();
        let turns: Vec<DQuat> =
            part.iter().zip(&there).map(|((_, s), p)| p.rotation().as_dquat() * s.rot.inverse()).collect();
        let place = fit(&from, &to, &turns);
        let first = moves.is_empty();
        if !(0.5..2.0).contains(&place.1) {
            ensure!(!first, "the photos contradict the size of the room ({:.3})", place.1);
            continue; // a photo on its own, for example
        }
        moves.extend(part.iter().map(|(f, s)| Move::new(f, place.of(s))));
        moves.sort_by_key(|m| m.t_ns);
        if first {
            let believed = size(&moves, false).unwrap_or(1.0);
            if let Some(right) = size(&moves, true).filter(|k| (0.9..1.1).contains(&(k / believed))) {
                (larger, grow) = (right / believed, right);
            }
        }
    }
    let largest_shift = moves.iter().map(|m| m.old.1.distance(m.new.1)).fold(0.0, f64::max);
    let report = Report { photos: moves.len(), details: m.details.len(), error: m.error, largest_shift, larger };
    ensure!(largest_shift < 1.0, "a position would move by {:.0} cm", largest_shift * 100.0);
    // The headset may lose its place at times, but usually it is right about the way from one photo to the next.
    let mut steps: Vec<f64> =
        moves.windows(2).map(|w| apart(&w[0].old, &w[1].old).distance(apart(&w[0].new, &w[1].new))).collect();
    let middle = steps.len() / 2;
    let usual = *steps.select_nth_unstable_by(middle, f64::total_cmp).1;
    ensure!(usual < 0.03, "the photos contradict the way of the headset by {:.0} cm at each step", usual * 100.0);

    for f in &mut rec.images {
        f.pose = moved(&moves, f.t_ns, Some(&f.cam), &f.pose);
    }
    for f in &mut rec.depths {
        f.pose = moved(&moves, f.t_ns, None, &f.pose);
    }
    // From the middle of the walk, where the eyes stay as high above the floor as the headset measured.
    let middle = (moves.iter().map(|m| m.new.1).sum::<DVec3>() / moves.len() as f64).as_vec3();
    let poses = rec.images.iter_mut().map(|f| &mut f.pose).chain(rec.depths.iter_mut().map(|f| &mut f.pose));
    poses.for_each(|p| p.pos = (middle + (p.position() - middle) * grow as f32).to_array());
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

impl Move {
    fn new(f: &ImageFrame, new: (DQuat, DVec3)) -> Self {
        let old = (f.pose.rotation().as_dquat(), f.pose.position().as_dvec3());
        Self { t_ns: f.t_ns, cam: f.cam.clone(), old, new }
    }
}

/// Where a camera is, seen from another one.
fn apart(a: &(DQuat, DVec3), b: &(DQuat, DVec3)) -> DVec3 {
    a.0.inverse() * (b.1 - a.1)
}

/// How many times larger the room is than in the new positions. The photos alone fit to any size. How far it went from
/// one photo to the next the headset knows to some percent, even if it lost its place at times. But the distance
/// between its two cameras, which take their photos at the same moment, is exact. Nothing if there are too few pairs.
fn size(moves: &[Move], same_moment: bool) -> Option<f64> {
    let mut all = vec![];
    for (i, a) in moves.iter().enumerate() {
        let next = moves[i + 1..].iter().find(|b| (b.cam != a.cam) == same_moment);
        let Some(b) = next.filter(|b| !same_moment || b.t_ns - a.t_ns < PAIR_NS) else { continue };
        let (known, found) = (apart(&a.old, &b.old), apart(&a.new, &b.new));
        if known.length() > 0.05 {
            // The one that is exact comes in twice, since noise would count as length there.
            let exact = if same_moment { known } else { found };
            all.push(known.dot(exact) / found.dot(exact));
        }
    }
    let middle = all.len() / 2;
    (all.len() >= MIN_PAIRS).then(|| *all.select_nth_unstable_by(middle, f64::total_cmp).1)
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
    let Place(turn, ..) = fit(&pa, &pb, &turns);
    let n = a.len() as f64;
    let (ca, cb) = (pa.iter().sum::<DVec3>() / n, pb.iter().sum::<DVec3>() / n);
    let r = DMat3::from_quat(turn);
    let far = pa.iter().zip(&pb).map(|(a, b)| (r * (*a - ca) + cb).distance(*b)).sum::<f64>() / n;
    let off = turns.iter().map(|q| short(*q * turn.inverse()).length()).sum::<f64>() / n;
    (off, far)
}

#[cfg(test)]
mod tests {
    use super::*;
    use glam::Vec3;

    #[test]
    fn reads_the_progress_of_colmap() {
        assert_eq!(started("I20261226 21:39:23.006612 51832 pairing.cc:938] Processing block [1/4]"), Some(0.0));
        assert_eq!(started("Processed file [13/24]"), Some(0.5));
        for line in ["in 7.947s", "Elapsed time: 0.458 [minutes]", "Processing block [1/4, 2/4]", "[0/0]", ""] {
            assert_eq!(started(line), None, "{line}");
        }
    }

    /// The job, what it notes, and an empty folder of its own.
    fn job(name: &str) -> (Job, Arc<Mutex<Vec<String>>>, PathBuf) {
        let dir = std::env::temp_dir().join(format!("holoflat-card-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let notes = Arc::new(Mutex::new(vec![]));
        let to = notes.clone();
        let job = Job {
            recording: dir.clone(),
            work_dir: dir.clone(),
            max_splats: 0,
            steps: 0,
            correct: true,
            holdout: 0,
            phone: None,
            progress: Arc::new(|_, _| {}),
            note: Arc::new(move |t| to.lock().unwrap().push(t.into())),
            cancel: Default::default(),
        };
        (job, notes, dir)
    }

    /// A program that prints this text and ends with this code.
    fn fake(dir: &Path, name: &str, text: &str, code: i32) -> PathBuf {
        std::fs::write(dir.join(format!("{name}.txt")), text).unwrap();
        let file = dir.join(if cfg!(windows) { format!("{name}.cmd") } else { name.into() });
        let script = if cfg!(windows) {
            format!("@type \"%~dp0{name}.txt\"\r\n@exit /b {code}\r\n")
        } else {
            format!("#!/bin/sh\ncat \"$(dirname \"$0\")/{name}.txt\"\nexit {code}\n")
        };
        std::fs::write(&file, script).unwrap();
        #[cfg(unix)]
        std::fs::set_permissions(&file, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        file
    }

    const WITH: &str = "COLMAP 4.2.1 (Commit bd1fcf6 on 2026-09-29 with CUDA, boost hash maps)\nUsage:\n";
    const WITHOUT: &str = "COLMAP 4.2.1 (Commit bd1fcf6 on 2026-09-29 without GPU support, boost hash maps)\nUsage:\n";

    #[test]
    fn takes_the_graphics_card_only_if_everything_fits() {
        let (job, _, dir) = job("fits");
        let smi = |name: &str, text: &str, code| fake(&dir, name, text, code);
        let good = smi("good", "NVIDIA GeForce RTX 5070 Ti, 591.59\nNVIDIA GeForce GTX 1650, 591.59\n", 0);
        let old = smi("old", "NVIDIA GeForce RTX 5070 Ti, 572.16\n", 0);
        let broken = smi("broken", "NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver.\n", 9);
        let empty = smi("empty", "No devices were found\n", 0);
        let (with, without) = (fake(&dir, "with", WITH, 0), fake(&dir, "without", WITHOUT, 0));
        let old_colmap = fake(&dir, "older", "COLMAP 3.11 (Commit 682ea9a on 2024-11-22 without CUDA)\n", 0);
        let ask = |smi: &Path, colmap: &Path| card(smi, colmap, &job).map_err(|e| format!("{e:#}"));
        assert_eq!(ask(&good, &with).unwrap(), "NVIDIA GeForce RTX 5070 Ti");
        let why = |smi: &Path, colmap: &Path| ask(smi, colmap).unwrap_err();
        assert!(why(&good, &without).contains("without CUDA") && why(&good, &old_colmap).contains("without CUDA"));
        assert!(why(&old, &with).contains("572.16"), "{}", why(&old, &with));
        for smi in [&broken, &empty, &dir.join("missing")] {
            assert_eq!(why(smi, &with), "no usable NVIDIA card");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn goes_on_with_the_processor_if_the_graphics_card_fails() {
        let (job, notes, dir) = job("fails");
        let tries = std::cell::RefCell::new(vec![]);
        let step = |card: bool| {
            tries.borrow_mut().push(card);
            ensure!(!card, "COLMAP failed (exit code: 1):\nmany lines\nCheck failed: num_cuda_devices > 0");
            Ok(())
        };
        assert!(!try_card(true, &job, step).unwrap());
        assert_eq!(tries.take(), [true, false]);
        let note = notes.lock().unwrap().pop().unwrap();
        assert!(note.contains("num_cuda_devices") && !note.contains("many lines"), "{note}");
        assert!(!try_card(false, &job, step).unwrap());
        assert_eq!(tries.take(), [false]);
        assert!(try_card(true, &job, |card| { tries.borrow_mut().push(card); Ok(()) }).unwrap());
        assert_eq!(tries.take(), [true]);
        // Cancelling also ends the program with an error, but then nothing starts again.
        job.cancel.store(true, std::sync::atomic::Ordering::Relaxed);
        assert!(try_card(true, &job, step).is_err());
        assert_eq!(tries.take(), [true]);
        assert!(notes.lock().unwrap().is_empty());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn ends_a_program_that_waits_for_something() {
        let (job, _, dir) = job("waits");
        let mut cmd = if cfg!(windows) { Command::new("ping") } else { Command::new("sleep") };
        cmd.args(if cfg!(windows) { &["-n", "30", "127.0.0.1"][..] } else { &["30"] });
        let t = std::time::Instant::now();
        // ping prints one line per second, which is not often enough here.
        let e = run_watched(cmd, "the program", &job, Duration::from_millis(300), |_| true).unwrap_err();
        assert!(e.to_string().contains("said nothing") && t.elapsed().as_secs() < 10, "{e}");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// COLMAP ends without an error if it cannot set up the graphics card, and leaves an empty database.
    #[test]
    fn notices_that_the_graphics_card_found_nothing() {
        let (_, _, dir) = job("nothing");
        let file = dir.join("database.db");
        let db = rusqlite::Connection::open(&file).unwrap();
        db.execute_batch(
            "CREATE TABLE keypoints (image_id INTEGER, rows INTEGER); CREATE TABLE descriptors (image_id INTEGER);
             CREATE TABLE two_view_geometries (pair_id INTEGER, rows INTEGER);",
        )
        .unwrap();
        assert!(check_details(&file, 4).is_err() && check_matches(&file, 2).is_err());
        db.execute_batch("INSERT INTO keypoints VALUES (1, 9), (2, 9), (3, 0), (4, 9);").unwrap();
        assert!(check_details(&file, 4).is_err(), "places without what is there");
        db.execute_batch("INSERT INTO descriptors VALUES (1), (2), (3), (4);").unwrap();
        check_details(&file, 4).unwrap();
        db.execute_batch("INSERT INTO two_view_geometries VALUES (1, 0), (2, 14);").unwrap();
        assert!(check_matches(&file, 2).is_err(), "nothing fits");
        db.execute_batch("UPDATE two_view_geometries SET rows = 15 WHERE pair_id = 2;").unwrap();
        check_matches(&file, 2).unwrap();
        assert!(check_matches(&file, 3).is_err(), "one pair is missing");
        drop(db);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A photo with a hundred other spots, shown by no other photo, before these details.
    fn shot(number: i64, (rot, pos): (DQuat, DVec3), details: impl IntoIterator<Item = u32>) -> Shot {
        let spots = vec![None; 100].into_iter().chain(details.into_iter().map(Some)).collect();
        Shot { number, lens: 1, rot, pos, spots, at: vec![] }
    }

    #[test]
    fn a_turn_and_its_negative_are_the_same() {
        let turn = DQuat::from_rotation_y(0.1);
        assert!(short(turn).distance(short(-turn)) < 1e-9 && (short(-turn).length() - 0.1).abs() < 1e-9);
    }

    /// The headset believes to have walked 4% less than it did, but its cameras are 63 mm apart.
    #[test]
    fn the_two_cameras_know_how_large_the_room_is() {
        let dir = std::env::temp_dir().join(format!("holoflat-size-{}", std::process::id()));
        crate::demo::write(&dir, 40).unwrap();
        let mut rec = Recording::load(&dir).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
        let middle = rec.images.iter().map(|f| f.pose.position()).sum::<Vec3>() / rec.images.len() as f32;
        let (mut m, mut truth, mut images) = (Model::default(), vec![], vec![]);
        for f in &rec.images {
            for (cam, x, t_ns) in [("left", -0.0315, f.t_ns), ("right", 0.0315, f.t_ns + 60_000_000)] {
                let (file, side) = (format!("{cam} {t_ns}"), f.pose.rotation() * Vec3::X * x);
                let at = f.pose.position() + side;
                let there = (f.pose.rotation().as_dquat(), at.as_dvec3());
                m.photos.insert(file.clone(), shot(images.len() as i64, there, [0; 500]));
                truth.push(at);
                let pose = Pose { pos: (middle + (f.pose.position() - middle) / 1.04 + side).to_array(), ..f.pose };
                images.push(ImageFrame { file, t_ns, cam: cam.into(), pose, ..f.clone() });
            }
        }
        rec.images = images;
        let lens_of = vec![0; rec.images.len()];
        let (parts, _) = join(&mut m, &[]);
        let r = apply(&mut rec, &m, &parts, &lens_of).unwrap();
        let off = rec.images.iter().zip(&truth).map(|(f, t)| f.pose.position().distance(*t)).fold(0.0, f32::max);
        assert!((r.larger - 1.04).abs() < 0.002 && off < 0.003, "{} times larger, {off} m off", r.larger);
    }

    #[test]
    fn photos_that_share_details_hang_together() {
        let photo = |details: &mut dyn Iterator<Item = u32>| shot(0, (DQuat::IDENTITY, DVec3::ZERO), details);
        let (a, b, c) = (photo(&mut (0..100)), photo(&mut (50..150)), photo(&mut (110..210)));
        let few = photo(&mut (0..39).chain(900..990));
        let (other, twin) = (photo(&mut (300..400)), photo(&mut (310..420)));
        let all = groups(&[&other, &a, &few, &c, &twin, &b]);
        let sorted = all.into_iter().map(|mut g| { g.sort(); g }).collect::<Vec<_>>();
        assert_eq!(sorted, [vec![1, 3, 5], vec![0, 4], vec![2]], "a and c have only b in common");
    }

    /// Three parts of a walk past the same wall. The headset lost its place before the second one. The third one has
    /// too little in common with the others.
    #[test]
    fn joins_the_parts_before_and_after_a_jump() {
        let detail = |i: u32| DVec3::new(i as f64 * 0.013 % 4.0, i as f64 * 0.37 % 2.5, -3.0 - (i % 7) as f64 * 0.1);
        let camera = |i: i64| (DQuat::from_rotation_y(i as f64 * 0.02), DVec3::new(i as f64 * 0.1, 1.5, 0.0));
        let jump = Place(DQuat::from_euler(glam::EulerRot::YXZ, 0.2, 0.03, 0.0), 1.03, DVec3::new(0.4, -0.05, 0.3));
        let build = |jump: Place| {
            let (mut m, mut same) = (Model::default(), vec![]);
            // All see the same wall, but each part has its own numbers for the details.
            for i in 0..14 {
                let part = if i < 8 { 0 } else if i < 12 { 1 } else { 2 };
                let place = if part == 1 { jump } else { Place::HERE };
                let (rot, pos) = camera(i);
                let there = ((place.0 * rot).normalize(), place.at(pos));
                m.photos.insert(format!("{i:02}"), shot(i, there, (0..300).map(|d| d + part * 1000)));
                m.details.extend((0..300).map(|d| (d + part * 1000, place.at(detail(d)))));
            }
            // Every fifth match between the first two parts is wrong. With the third there are only 30.
            let match_of = |s: u32| if s.is_multiple_of(5) { (s * 7) % 300 + 100 } else { s };
            let spots = |n: u32| (100..100 + n).map(|s| [s, match_of(s)]).collect();
            same.extend([(0, 9), (3, 10), (7, 8)].map(|(a, b)| Same { photos: [a, b], spots: spots(300) }));
            same.push(Same { photos: [12, 2], spots: spots(30) });
            (m, same)
        };
        let all = [(0..12).collect::<Vec<i64>>(), vec![12, 13]];
        let sorted = |mut parts: Vec<Vec<i64>>| { parts.iter_mut().for_each(|p| p.sort()); parts };
        let (mut m, same) = build(jump);
        let (parts, found) = join(&mut m, &same);
        assert!(found && sorted(parts) == all);
        for (i, s) in m.photos.values().enumerate() {
            let (rot, pos) = camera(i as i64);
            let off = short(s.rot * rot.inverse()).length();
            assert!(s.pos.distance(pos) < 1e-3 && off < 1e-3, "photo {i} is at {} and {off} off", s.pos);
        }
        let (mut m, same) = build(Place::HERE);
        let (parts, found) = join(&mut m, &same);
        assert!(!found && sorted(parts) == all, "without a jump they belong together as they are");
        assert!(join(&mut Model::default(), &same).0.is_empty());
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
        let mut m = Model::default();
        for (i, f) in rec.images.iter_mut().enumerate() {
            // Four photos have nothing in common with the others, so COLMAP does not know where they look.
            let alone = (30..34).contains(&i);
            let lost = if alone { DQuat::from_rotation_y(0.7) } else { DQuat::IDENTITY };
            let centre = truth[31].position().as_dvec3();
            let at = lost * (f.pose.position().as_dvec3() - centre) + centre;
            let there = Pose {
                pos: ((turn * at + shift) * 1.02).as_vec3().to_array(),
                rot: (turn * lost * f.pose.rotation().as_dquat()).as_quat().to_array(),
            };
            let (r, t) = to_colmap(&there);
            let (r, t) = from_colmap(r, t);
            // One photo shows a bare wall and has to follow its neighbours.
            m.photos.insert(f.file.clone(), shot(i as i64, (r, t), vec![alone as u32; if i == 20 { 3 } else { 500 }]));
            let side = if i % 2 == 0 { 0.01 } else { -0.01 };
            if i != 20 {
                f.pose.pos[0] += side;
            }
            // For some seconds the headset did not know where it was.
            if (6..14).contains(&i) {
                f.pose.pos = (f.pose.position() + Vec3::new(0.4, 0.0, 0.3)).to_array();
                f.pose.rot = (glam::Quat::from_rotation_y(0.14) * f.pose.rotation()).to_array();
            }
        }
        m.lenses.insert(1, [261.0, 261.0, 240.0, 240.0]);
        let lens_of = vec![0; rec.images.len()];
        let (parts, _) = join(&mut m, &[]);
        let r = apply(&mut rec, &m, &parts, &lens_of).unwrap();
        let now: Vec<Pose> = rec.images.iter().map(|f| f.pose).collect();
        assert!(r.photos == 39 && (0.49..0.52).contains(&r.largest_shift), "{} {}", r.photos, r.largest_shift);
        for (i, (now, truth)) in now.iter().zip(&truth).enumerate() {
            let far = now.position().distance(truth.position());
            let off = now.rotation().angle_between(truth.rotation());
            // Those that only have their neighbours to go by get their noise of 1 cm.
            let most = if i == 20 || (30..34).contains(&i) { 0.015 } else { 0.001 };
            assert!(far < most && off < 1e-3, "photo {i} is {far} m and {off} off");
        }
        assert_eq!(rec.images[0].fx, 261.0);
    }
}
