//! Photos from a phone, for places that the headset saw badly. Nobody knows where they were taken, so COLMAP looks for the
//! details of the headset photos in them. These stay where they are, a phone photo that does not fit is left out. Afterwards
//! the lens is straightened and the colours are matched to those of the headset, so the computation takes them like any other.

use crate::backend::Job;
use crate::draw::on_all_cores;
use crate::photos::{self, limits, read_model, to_colmap, Model, Same, Shares, Shot};
use crate::recording::{ImageFrame, Pose, Recording, Shade};
use anyhow::{ensure, Context, Result};
use glam::{Vec2, Vec3};
use image::{ImageDecoder, ImageReader, RgbImage};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

/// Most photos of a phone in one recording.
pub const MOST: usize = 200;
/// Shortest side in pixels, and most pixels of all. More would take gigabytes when all cores read one.
const SMALLEST: u32 = 480;
const LARGEST: u64 = 64_000_000;
/// Longest side after shrinking. With the main lens of a phone, a pixel is then as fine as one of the headset.
const LONGEST: u32 = 2160;
/// Pairs with headset photos from everywhere: for each phone photo, and for all of them together.
const EACH: usize = 400;
const ALL: usize = 12_000;
/// Phone photos taken one after the other often show the same.
const NEXT: usize = 8;
/// The headset photos that fit best bring so many of their neighbours for a closer look.
const BEST: usize = 3;
const NEIGHBOURS: usize = 16;
/// Details that a phone photo has to share with others. Below that its place is a guess.
const MIN_DETAILS: usize = 40;
/// Parts of a picture in each direction, and details in one of them that are enough to judge it.
const PARTS: f32 = 8.0;
const PER_PART: usize = 3;
/// Pixels between where a detail is and where it should be.
const NEAR_ENOUGH: f32 = 25.0;
/// Share of the parts that may speak against a place. In a room with stone wallpaper it was 0.45 for a photo that landed
/// one repeat of the pattern away, and at most 0.12 for the 24 others.
const MOST_AGAINST: f32 = 0.25;
/// Metres outside of where the headset was that a phone can still have been.
const REACH: f32 = 3.0;
/// How often each photo is given to the computation, because a few phone photos among a thousand hardly count.
const TIMES: usize = 3;
/// Spots that outweigh the assumption that a photo has the same colours as the others from the phone.
const TRUST: f64 = 20.0;

/// One detail in a phone photo, and where headset photos show it.
struct Spot {
    at: Vec2,
    others: Vec<(usize, Vec2)>,
}

/// A photo whose place was found. `k` bends the picture towards the corners.
pub struct Placed {
    picture: PathBuf,
    w: u32,
    h: u32,
    f: f32,
    c: Vec2,
    k: f32,
    pose: Pose,
    spots: Vec<Spot>,
}

/// Where a recording keeps them.
pub fn folder(recording: &Path) -> PathBuf {
    recording.join("phone")
}

/// The photos in a folder, for that of a recording in the order in which they were added.
pub fn files(folder: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(folder) else { return vec![] };
    let photo = |p: &PathBuf| p.extension().is_some_and(|x| x.eq_ignore_ascii_case("jpg") || x.eq_ignore_ascii_case("jpeg"));
    let mut all: Vec<PathBuf> = entries.filter_map(|e| Some(e.ok()?.path())).filter(photo).collect();
    all.sort();
    all.truncate(MOST);
    all
}

/// Whether this is a photo that can be used. Tells what is wrong with it, for the person who chose it.
pub fn check(photo: &[u8]) -> Result<()> {
    ensure!(photo.starts_with(&[0xff, 0xd8, 0xff]), "Not a JPEG photo");
    let size = image::codecs::jpeg::JpegDecoder::new(std::io::Cursor::new(photo)).context("Not a readable photo")?;
    let (w, h) = size.dimensions();
    ensure!(w.min(h) >= SMALLEST, "Too small, {w} x {h} pixels");
    ensure!(w as u64 * h as u64 <= LARGEST, "Too many pixels, use the normal 12 or 50 megapixels");
    Ok(())
}

/// Adds a photo to the folder of a recording. False if it is there already, for example because the answer got lost.
pub fn add(folder: &Path, photo: &[u8]) -> Result<bool> {
    let there = files(folder);
    let same = |p: &PathBuf| {
        std::fs::metadata(p).is_ok_and(|m| m.len() == photo.len() as u64) && std::fs::read(p).is_ok_and(|b| b == photo)
    };
    if there.iter().any(same) {
        return Ok(false);
    }
    ensure!(there.len() < MOST, "a recording takes at most {MOST} photos from a phone");
    let number = |p: &PathBuf| p.file_stem()?.to_str()?.parse::<u32>().ok();
    let next = there.iter().filter_map(number).max().unwrap_or(0) + 1;
    std::fs::create_dir_all(folder)?;
    // Under another name first, so there is never half a photo.
    let part = folder.join("upload.part");
    std::fs::write(&part, photo)?;
    std::fs::rename(&part, folder.join(format!("{next:04}.jpg")))?;
    Ok(true)
}

/// Focal length as if the film were 35 mm wide, from the EXIF data of a photo.
fn focal_35(exif: &[u8]) -> Option<f32> {
    let little = exif.starts_with(b"II");
    let number = |at: usize, n: usize| -> Option<usize> {
        let bytes = exif.get(at..at.checked_add(n)?)?;
        let add = |sum: usize, b: &u8| sum << 8 | *b as usize;
        Some(if little { bytes.iter().rev().fold(0, add) } else { bytes.iter().fold(0, add) })
    };
    let entry = |list: usize, tag: usize| {
        let all = (0..number(list, 2)?).map(|i| list + 2 + i * 12);
        all.take_while(|at| *at < exif.len()).find(|at| number(*at, 2) == Some(tag))
    };
    let details = number(entry(number(4, 4)?, 0x8769)? + 8, 4)?;
    let mm = number(entry(details, 0xa405)? + 8, 2)? as f32;
    (8.0..400.0).contains(&mm).then_some(mm)
}

/// The photo upright and small, and its focal length in pixels if it says so.
fn open(file: &Path) -> Result<(RgbImage, Option<f32>)> {
    check(&std::fs::read(file)?)?;
    let mut decoder = ImageReader::open(file)?.with_guessed_format()?.into_decoder()?;
    let turn = decoder.orientation()?;
    let mm = decoder.exif_metadata().ok().flatten().and_then(|e| focal_35(&e));
    let mut img = image::DynamicImage::from_decoder(decoder)?;
    img.apply_orientation(turn);
    if img.width().max(img.height()) > LONGEST {
        img = img.resize(LONGEST, LONGEST, image::imageops::FilterType::Triangle);
    }
    let diagonal = (img.width() as f32).hypot(img.height() as f32);
    Ok((img.to_rgb8(), mm.map(|mm| mm / 43.27 * diagonal)))
}

fn save(img: &RgbImage, file: &Path) -> Result<()> {
    let mut data = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut data, 96).encode_image(img)?;
    Ok(std::fs::write(file, data.into_inner())?)
}

/// Finds out where the photos were taken, with the database that `photos::refine` left.
pub fn place(rec: &Recording, files: &[PathBuf], colmap: &Path, job: &Job) -> Result<Vec<Placed>> {
    let database = std::path::absolute(job.work_dir.join("photos/database.db"))?;
    ensure!(database.is_file(), "the photos of the headset could not be compared");
    let dir = std::path::absolute(job.work_dir.join("phone"))?;
    if dir.exists() {
        std::fs::remove_dir_all(&dir)?;
    }
    std::fs::create_dir_all(dir.join("phone"))?;
    let run = |command: &str, share: Shares, add: &dyn Fn(&mut std::process::Command)| {
        photos::run(colmap, job, "Finding the places of the phone photos", command, share, Duration::MAX, add)
    };

    // One lens for each picture size and focal length. Upright and lying photos count as two.
    let opened = Mutex::new(BTreeMap::new());
    on_all_cores(files.len(), |i| {
        let name = format!("phone/{i:04}.jpg");
        let done = open(&files[i]).and_then(|(img, f)| {
            save(&img, &dir.join(&name))?;
            Ok((name, img.width(), img.height(), f))
        });
        if let Ok(done) = done {
            opened.lock().unwrap().insert(i, done);
        }
    });
    job.check()?;
    let opened: Vec<_> = opened.into_inner().unwrap().into_values().collect();
    ensure!(!opened.is_empty(), "none of the {} phone photos can be read", files.len());
    let mut lenses: BTreeMap<(u32, u32, u32), Vec<&str>> = BTreeMap::new();
    for (name, w, h, f) in &opened {
        lenses.entry((*w, *h, f.unwrap_or(0.0).round() as u32)).or_default().push(name);
    }
    for (i, ((w, h, f), names)) in lenses.iter().enumerate() {
        let list = dir.join(format!("lens{i}.txt"));
        std::fs::write(&list, names.join("\n"))?;
        let share = |i: usize| 0.1 * i as f32 / lenses.len() as f32;
        run("feature_extractor", (share(i), share(i + 1)), &|c| {
            c.arg("--database_path").arg(&database).arg("--image_path").arg(&dir).arg("--image_list_path").arg(&list);
            c.args(["--ImageReader.camera_model", "SIMPLE_RADIAL", "--ImageReader.single_camera", "1"]);
            if *f > 0 {
                c.args(["--ImageReader.camera_params", &format!("{f},{},{},0", *w as f32 / 2.0, *h as f32 / 2.0)]);
            }
            c.args(["--FeatureExtraction.use_gpu", "0", "--SiftExtraction.max_num_features", "8192"]);
        })?;
    }

    // First with photos from all over the recording, then more closely where something fits.
    let numbers = photos::numbers(&database)?;
    let compare = |pairs: &BTreeSet<(&str, &str)>, round: usize, share: Shares| -> Result<()> {
        let list = dir.join(format!("pairs{round}.txt"));
        std::fs::write(&list, pairs.iter().map(|(a, b)| format!("{a} {b}\n")).collect::<String>())?;
        run("matches_importer", share, &|c| {
            c.arg("--database_path").arg(&database).arg("--match_list_path").arg(&list);
            c.args(["--match_type", "pairs", "--FeatureMatching.use_gpu", "0"]);
        })
    };
    let every = rec.images.len().div_ceil((ALL / opened.len()).clamp(1, EACH));
    let mut pairs = BTreeSet::new();
    for (i, (name, ..)) in opened.iter().enumerate() {
        pairs.extend(rec.images.iter().skip(i % every).step_by(every).map(|f| (f.file.as_str(), name.as_str())));
        pairs.extend(opened[i + 1..].iter().take(NEXT).map(|next| (name.as_str(), next.0.as_str())));
    }
    compare(&pairs, 0, (0.1, 0.5))?;
    let by_number: HashMap<i64, usize> =
        rec.images.iter().enumerate().filter_map(|(i, f)| Some((*numbers.get(&f.file)?, i))).collect();
    let phone: HashMap<i64, &str> =
        opened.iter().filter_map(|(name, ..)| Some((*numbers.get(name)?, name.as_str()))).collect();
    let mut fitting: BTreeMap<&str, Vec<(usize, usize)>> = BTreeMap::new();
    for s in photos::matches(&database)? {
        for [a, b] in [s.photos, [s.photos[1], s.photos[0]]] {
            if let (Some(name), Some(i)) = (phone.get(&a), by_number.get(&b)) {
                fitting.entry(name).or_default().push((s.spots.len(), *i));
            }
        }
    }
    ensure!(!fitting.is_empty(), "the phone photos show nothing that the headset saw");
    let look = |f: &ImageFrame| (f.pose.position(), f.pose.rotation() * -Vec3::Z);
    let mut closer = BTreeSet::new();
    for (name, list) in &mut fitting {
        list.sort_by_key(|(n, i)| (std::cmp::Reverse(*n), *i));
        for (_, i) in list.iter().take(BEST) {
            let (at, to) = look(&rec.images[*i]);
            let far = |f: &ImageFrame| look(f).0.distance(at) / 1.5 + look(f).1.angle_between(to) / 0.5;
            let mut near: Vec<&ImageFrame> = rec.images.iter().collect();
            near.sort_by(|a, b| far(a).total_cmp(&far(b)));
            closer.extend(near.iter().take(NEIGHBOURS).map(|f| (f.file.as_str(), *name)).filter(|p| !pairs.contains(p)));
        }
    }
    if !closer.is_empty() {
        compare(&closer, 1, (0.5, 0.6))?;
    }

    // The room as the headset photos show it. They stay where they are.
    let connected: BTreeSet<i64> = photos::matches(&database)?.iter().flat_map(|s| s.photos).collect();
    let lens_of = photos::lens_numbers(&database)?;
    let (mut cameras, mut images) = (BTreeMap::new(), String::new());
    let mut names: Vec<&str> = opened.iter().map(|o| o.0.as_str()).collect();
    for f in &rec.images {
        let Some(n) = numbers.get(&f.file).filter(|n| connected.contains(n)) else { continue };
        let lens = lens_of[n];
        names.push(&f.file);
        cameras.insert(lens, format!("{lens} PINHOLE {} {} {} {} {} {}\n", f.w, f.h, f.fx, f.fy, f.cx, f.cy));
        let (r, t) = to_colmap(&f.pose);
        writeln!(images, "{n} {} {} {} {} {} {} {} {lens} {}\n", r.w, r.x, r.y, r.z, t.x, t.y, t.z, f.file)?;
    }
    let steps = ["start", "room", "all", "result"].map(|n| dir.join(n));
    steps.iter().try_for_each(std::fs::create_dir_all)?;
    let [start, room, all, result] = &steps;
    std::fs::write(start.join("cameras.txt"), cameras.values().cloned().collect::<String>())?;
    std::fs::write(start.join("images.txt"), images)?;
    std::fs::write(start.join("points3D.txt"), "")?;
    let list = dir.join("all.txt");
    std::fs::write(&list, names.join("\n"))?;
    let constant = dir.join("constant.txt");
    std::fs::write(&constant, cameras.keys().map(|n| format!("{n}\n")).collect::<String>())?;
    run("point_triangulator", (0.6, 0.7), &|c| {
        c.arg("--database_path").arg(&database).arg("--image_path").arg(&rec.dir);
        c.arg("--input_path").arg(start).arg("--output_path").arg(room);
        limits(c, 4.0);
    })?;
    run("mapper", (0.7, 1.0), &|c| {
        c.arg("--database_path").arg(&database).arg("--image_path").arg(&dir);
        c.arg("--input_path").arg(room).arg("--output_path").arg(all);
        limits(c, 4.0);
        c.args(["--Mapper.fix_existing_frames", "1", "--Mapper.multiple_models", "0"]);
        c.arg("--Mapper.image_list_path").arg(&list);
        c.arg("--Mapper.constant_camera_list_path").arg(&constant);
        c.args(["--Mapper.ba_global_max_refinements", "1", "--Mapper.ba_global_function_tolerance", "0.000001"]);
    })?;
    run("model_converter", (1.0, 1.0), &|c| {
        c.arg("--input_path").arg(all).arg("--output_path").arg(result).args(["--output_type", "TXT"]);
    })?;
    let sizes: Vec<_> = opened.iter().map(|(name, w, h, _)| (name.clone(), *w, *h)).collect();
    let placed = take(rec, &sizes, &database, &dir)?;
    ensure!(!placed.is_empty(), "none of the {} phone photos fits into the room", files.len());
    Ok(placed)
}

/// The photos for which COLMAP found a place that can be true.
fn take(rec: &Recording, opened: &[(String, u32, u32)], database: &Path, dir: &Path) -> Result<Vec<Placed>> {
    let m = read_model(&dir.join("result"))?;
    let against = contradictions(&m, opened, &photos::matches(database)?);

    // Where each detail shows up in the photos of the headset.
    let index: HashMap<&str, usize> = rec.images.iter().enumerate().map(|(i, f)| (f.file.as_str(), i)).collect();
    let mut seen: HashMap<u32, Vec<(usize, Vec2)>> = HashMap::new();
    for (name, shot) in &m.photos {
        let Some(i) = index.get(name.as_str()) else { continue };
        for (detail, at) in shot.spots.iter().zip(&shot.at) {
            if let Some(d) = detail {
                seen.entry(*d).or_default().push((*i, *at));
            }
        }
    }
    let start = (Vec3::MAX, Vec3::MIN);
    let at = rec.images.iter().map(|f| f.pose.position());
    let (lo, hi) = at.fold(start, |(lo, hi), p| (lo.min(p), hi.max(p)));
    let mut placed = vec![];
    for (name, w, h) in opened {
        let Some(shot) = m.photos.get(name) else { continue };
        let Some([f, cx, cy, k]) = m.lenses.get(&shot.lens).copied() else { continue };
        let pos = shot.pos.as_vec3();
        let outside = (lo - pos).max(pos - hi).max_element();
        let usual = f / *w.max(h) as f64;
        if shot.details().count() < MIN_DETAILS || outside > REACH || !(0.3..4.0).contains(&usual) || k.abs() > 0.5 {
            continue;
        }
        let spots = shot.spots.iter().zip(&shot.at);
        let spots = spots.filter_map(|(d, at)| Some(Spot { at: *at, others: seen.get(d.as_ref()?)?.clone() }));
        let spots: Vec<Spot> = spots.collect();
        if spots.len() < MIN_DETAILS / 2 {
            continue; // it only hangs on other phone photos
        }
        let (cells, wrong) = against.get(name).copied().unwrap_or_default();
        if wrong as f32 > MOST_AGAINST * cells as f32 {
            continue;
        }
        let pose = Pose { pos: pos.to_array(), rot: shot.rot.as_quat().to_array() };
        let c = Vec2::new(cx as f32, cy as f32);
        placed.push(Placed { picture: dir.join(name), w: *w, h: *h, f: f as f32, c, k: k as f32, pose, spots });
    }
    Ok(placed)
}

/// Wallpaper and tiles look the same a metre further on, so a photo can fit well at a wrong place. What stands in front
/// of them does not fit there. For each photo: parts of the picture that can tell something, and those of them in which
/// everything speaks against the place.
fn contradictions(m: &Model, opened: &[(String, u32, u32)], matches: &[Same]) -> HashMap<String, (usize, usize)> {
    let shots: HashMap<i64, &Shot> = m.photos.values().map(|s| (s.number, s)).collect();
    let phone: HashMap<i64, (&str, Vec2)> = opened
        .iter()
        .filter_map(|(name, w, h)| Some((m.photos.get(name)?.number, (name.as_str(), Vec2::new(*w as f32, *h as f32)))))
        .collect();
    // For each detail of a phone photo whether any of the headset photos agrees with it.
    let mut agree: HashMap<(i64, u32), bool> = HashMap::new();
    for same in matches {
        let [a, b] = same.photos;
        for (a, b, turned) in [(a, b, false), (b, a, true)] {
            if !phone.contains_key(&a) || phone.contains_key(&b) {
                continue;
            }
            let (Some(shot), Some(other)) = (shots.get(&a), shots.get(&b)) else { continue };
            let Some([f, cx, cy, k]) = m.lenses.get(&shot.lens).map(|l| l.map(|v| v as f32)) else { continue };
            for spots in &same.spots {
                let (here, there) = if turned { (spots[1], spots[0]) } else { (spots[0], spots[1]) };
                let at = shot.at.get(here as usize);
                let detail = other.spots.get(there as usize).copied().flatten().and_then(|d| m.details.get(&d));
                let (Some(at), Some(detail)) = (at, detail) else { continue };
                let p = (shot.rot.inverse() * (*detail - shot.pos)).as_vec3();
                let seen = bent(Vec2::new(p.x, -p.y) / -p.z, f, Vec2::new(cx, cy), k);
                *agree.entry((a, here)).or_default() |= p.z < 0.0 && seen.distance(*at) < NEAR_ENOUGH;
            }
        }
    }
    let mut cells: HashMap<(i64, [u32; 2]), [usize; 2]> = HashMap::new();
    for ((photo, spot), yes) in agree {
        let part = shots[&photo].at[spot as usize] / phone[&photo].1 * PARTS;
        cells.entry((photo, part.as_uvec2().to_array())).or_default()[yes as usize] += 1;
    }
    let mut result: HashMap<String, (usize, usize)> = HashMap::new();
    for ((photo, _), [no, yes]) in cells {
        if no + yes >= PER_PART {
            let r = result.entry(phone[&photo].0.into()).or_default();
            *r = (r.0 + 1, r.1 + (yes * 4 < no) as usize);
        }
    }
    result
}

/// Turns the logarithm of a phone colour into that of the headset: for each channel a factor, all three channels and a bend.
type Curve = [[f64; 5]; 3];

const SAME: Curve = [[0.0, 1.0, 0.0, 0.0, 0.0], [0.0, 0.0, 1.0, 0.0, 0.0], [0.0, 0.0, 0.0, 1.0, 0.0]];

fn log(c: Vec3) -> Vec3 {
    c.max(Vec3::splat(0.02)).map(f32::ln)
}

fn terms(x: Vec3, c: usize) -> [f64; 5] {
    let middle = (x[c] + 1.0) as f64; // the bend is around a medium brightness
    [1.0, x.x as f64, x.y as f64, x.z as f64, middle * middle]
}

fn change(curve: &Curve, x: Vec3) -> Vec3 {
    let at = |c: usize| terms(x, c).iter().zip(&curve[c]).map(|(a, b)| a * b).sum::<f64>() as f32;
    Vec3::new(at(0), at(1), at(2))
}

/// Solves a small system of equations.
fn solve(mut m: [[f64; 6]; 5]) -> [f64; 5] {
    for i in 0..5 {
        let best = (i..5).max_by(|a, b| m[*a][i].abs().total_cmp(&m[*b][i].abs())).unwrap();
        m.swap(i, best);
        let row = m[i];
        for (_, other) in m.iter_mut().enumerate().filter(|(j, _)| *j != i) {
            let by = other[i] / row[i];
            other.iter_mut().zip(row).for_each(|(a, b)| *a -= by * b);
        }
    }
    std::array::from_fn(|i| m[i][5] / m[i][i])
}

/// The curve that brings the first colour of each pair to the second. What is far off is a reflection or a wrong match.
fn curve(pairs: &[(Vec3, Vec3)], usual: &Curve) -> Curve {
    let mut now = *usual;
    for _ in 0..12 {
        now = std::array::from_fn(|c| {
            let mut m = [[0.0; 6]; 5];
            for (i, row) in m.iter_mut().enumerate() {
                (row[i], row[5]) = (TRUST, TRUST * usual[c][i]);
            }
            for (x, y) in pairs {
                let off = (change(&now, *x)[c] - y[c]) as f64;
                let weight = (1.0 + (off / 0.15).powi(2)).powi(-2);
                let t = terms(*x, c);
                for (row, a) in m.iter_mut().zip(t) {
                    row.iter_mut().zip(t).for_each(|(v, b)| *v += weight * a * b);
                    row[5] += weight * a * y[c] as f64;
                }
            }
            solve(m)
        });
    }
    now
}

/// Mean colour around a spot, if the camera could measure it.
fn patch(img: &RgbImage, at: Vec2) -> Option<Vec3> {
    const HALF: i32 = 4;
    let (x, y) = (at.x as i32, at.y as i32);
    if x < HALF || y < HALF || x + HALF > img.width() as i32 || y + HALF > img.height() as i32 {
        return None;
    }
    let mut sum = Vec3::ZERO;
    for (dx, dy) in (-HALF..HALF).flat_map(|dy| (-HALF..HALF).map(move |dx| (dx, dy))) {
        sum += Vec3::from(img.get_pixel((x + dx) as u32, (y + dy) as u32).0.map(|v| v as f32 / 255.0));
    }
    let mean = sum / (4 * HALF * HALF) as f32;
    (mean.min_element() > 0.02 && mean.max_element() < 0.96).then_some(mean)
}

/// Colour between the pixels.
fn between(img: &RgbImage, at: Vec2) -> Vec3 {
    let most = Vec2::new(img.width() as f32 - 1.0, img.height() as f32 - 1.0);
    let at = (at - 0.5).clamp(Vec2::ZERO, most);
    let (x, y, part) = (at.x as u32, at.y as u32, at.fract());
    let p = |dx: u32, dy: u32| {
        let p = img.get_pixel((x + dx).min(img.width() - 1), (y + dy).min(img.height() - 1)).0;
        Vec3::from(p.map(|v| v as f32 / 255.0))
    };
    p(0, 0).lerp(p(1, 0), part.x).lerp(p(0, 1).lerp(p(1, 1), part.x), part.y)
}

/// Where a direction, seen through a straight lens, ends in the picture.
fn bent(d: Vec2, f: f32, c: Vec2, k: f32) -> Vec2 {
    c + d * (1.0 + k * d.length_squared()) * f
}

/// Focal length with which the straight picture has no empty edges.
fn straight(size: Vec2, f: f32, c: Vec2, k: f32) -> f32 {
    let inside = |new: f32| {
        let along = (0..=40).map(|i| i as f32 / 40.0);
        let mut edges =
            along.flat_map(|t| [Vec2::new(t, 0.0), Vec2::new(t, 1.0), Vec2::new(0.0, t), Vec2::new(1.0, t)]);
        edges.all(|e| {
            let p = bent((e * size - c) / new, f, c, k);
            p.cmpge(Vec2::splat(-0.5)).all() && p.cmple(size + 0.5).all()
        })
    };
    (0..100).map(|i| f * (0.95 + i as f32 * 0.01)).find(|f| inside(*f)).unwrap_or(f * 1.95)
}

pub struct Report {
    /// Typical difference between the colours of phone and headset, 0.1 for 10 percent.
    pub before: f32,
    pub after: f32,
}

/// Straightens the photos, gives them the colours of the headset and puts them into the recording.
pub fn finish(rec: &mut Recording, placed: Vec<Placed>, job: &Job) -> Result<Report> {
    // Each headset photo is opened once.
    let mut wanted: BTreeMap<usize, Vec<(usize, usize, Vec2)>> = BTreeMap::new();
    for (p, photo) in placed.iter().enumerate() {
        for (s, spot) in photo.spots.iter().enumerate() {
            spot.others.iter().for_each(|(i, at)| wanted.entry(*i).or_default().push((p, s, *at)));
        }
    }
    let wanted: Vec<_> = wanted.into_iter().collect();
    let colors: Mutex<HashMap<(usize, usize), Vec<Vec3>>> = Mutex::default();
    on_all_cores(wanted.len(), |n| {
        let (i, spots) = &wanted[n];
        let f = &rec.images[*i];
        let Some(img) = job.check().ok().and_then(|()| image::open(rec.dir.join(&f.file)).ok()) else { return };
        let img = img.to_rgb8();
        let color = |at: Vec2| Some(log(patch(&img, at)? * f.evened(at.x, at.y)));
        let found: Vec<_> = spots.iter().filter_map(|(p, s, at)| Some(((*p, *s), color(*at)?))).collect();
        let mut colors = colors.lock().unwrap();
        found.into_iter().for_each(|(k, c)| colors.entry(k).or_default().push(c));
    });
    job.check()?;
    let colors = colors.into_inner().unwrap();
    let (mut pictures, mut pairs) = (vec![], vec![]);
    for (p, photo) in placed.iter().enumerate() {
        let img = image::open(&photo.picture)?.to_rgb8();
        let spots = photo.spots.iter().enumerate().filter_map(|(s, spot)| {
            let there = colors.get(&(p, s))?;
            Some((log(patch(&img, spot.at)?), there.iter().sum::<Vec3>() / there.len() as f32))
        });
        pairs.push(spots.collect::<Vec<(Vec3, Vec3)>>());
        pictures.push(img);
    }
    let all: Vec<_> = pairs.iter().flatten().copied().collect();
    ensure!(all.len() >= 50, "too few spots to compare the colours of the phone photos");
    let usual = curve(&all, &SAME);
    let curves: Vec<Curve> = pairs.iter().map(|p| curve(p, &usual)).collect();
    let typical = |curve_of: &dyn Fn(usize) -> Curve| {
        let mut off = vec![];
        for (i, list) in pairs.iter().enumerate() {
            let curve = curve_of(i);
            off.extend(list.iter().map(|(x, y)| (change(&curve, *x) - *y).abs().element_sum() / 3.0));
        }
        let middle = off.len() / 2;
        *off.select_nth_unstable_by(middle, f32::total_cmp).1
    };
    let report = Report { before: typical(&|_| SAME), after: typical(&|i| curves[i]) };

    let done = Mutex::new(BTreeMap::new());
    on_all_cores(placed.len(), |i| {
        let (p, img, curve) = (&placed[i], &pictures[i], &curves[i]);
        let f = straight(Vec2::new(p.w as f32, p.h as f32), p.f, p.c, p.k);
        let new = RgbImage::from_fn(p.w, p.h, |x, y| {
            let color = between(img, bent((Vec2::new(x as f32, y as f32) + 0.5 - p.c) / f, p.f, p.c, p.k));
            // Below what the curve knows it goes on in proportion.
            let new = change(curve, log(color)).map(f32::exp) * (color.max_element() / 0.02).min(1.0);
            image::Rgb(new.to_array().map(|v| (v * 255.0 + 0.5) as u8))
        });
        let file = p.picture.with_file_name(format!("straight_{i:04}.jpg"));
        let saved = save(&new, &file).map(|()| ImageFrame {
            file: file.to_string_lossy().into(),
            t_ns: i as i64,
            cam: "phone".into(),
            w: p.w,
            h: p.h,
            fx: f,
            fy: f,
            cx: p.c.x,
            cy: p.c.y,
            pose: p.pose,
            gain: [1.0; 3],
            shade: Shade::default(),
        });
        done.lock().unwrap().insert(i, saved);
    });
    let done = done.into_inner().unwrap().into_values().collect::<Result<Vec<_>>>();
    rec.phone = done.context("cannot save a phone photo")?;
    Ok(report)
}

/// How often each photo goes into the dataset. Together they stay below a third of it.
pub fn times(phone: usize, headset: usize) -> usize {
    (headset / 2 / phone.max(1)).clamp(1, TIMES)
}

#[cfg(test)]
mod tests {
    use super::*;
    use glam::{DQuat, DVec3};

    #[test]
    fn photo_one_repeat_of_the_wallpaper_away_is_noticed() {
        // A wall at z = -3 whose pattern repeats every metre, and things in front of its lower half.
        let detail = |i: usize| {
            let (x, y) = ((i % 20) as f64 * 0.1 - 1.0, (i / 20) as f64 * 0.1 - 0.5);
            DVec3::new(x, y, if y < 0.0 { -2.0 } else { -3.0 })
        };
        let see = |from: DVec3, p: DVec3| {
            let p = (p - from).as_vec3();
            bent(Vec2::new(p.x, -p.y) / -p.z, 1000.0, Vec2::new(800.0, 600.0), 0.0)
        };
        let against = |found: DVec3| {
            let mut m = Model::default();
            m.lenses.insert(1, [1000.0, 800.0, 600.0, 0.0]);
            m.details = (0..200).map(|i| (i as u32, detail(i))).collect();
            let shot = |number, pos, spots, at| Shot { number, lens: 1, rot: DQuat::IDENTITY, pos, spots, at };
            m.photos.insert("headset".into(), shot(1, DVec3::ZERO, (0..200).map(Some).collect(), vec![]));
            // The phone really was where the headset was.
            let at = (0..200).map(|i| see(DVec3::ZERO, detail(i))).collect();
            m.photos.insert("phone".into(), shot(2, found, vec![None; 200], at));
            // On the wall every detail also looks like the one a metre further on.
            let mut spots: Vec<[u32; 2]> = (0..200).map(|i| [i, i]).collect();
            spots.extend((100..200).filter(|i| i % 20 < 10).map(|i| [i + 10, i]));
            contradictions(&m, &[("phone".into(), 1600, 1200)], &[Same { photos: [1, 2], spots }])["phone"]
        };
        let (cells, wrong) = against(DVec3::ZERO);
        assert!(cells >= 10 && wrong == 0, "{wrong} of {cells}");
        let (cells, wrong) = against(DVec3::X);
        assert!(wrong as f32 > MOST_AGAINST * cells as f32, "{wrong} of {cells}");
    }

    /// EXIF data with the focal length, in either order of the bytes.
    fn exif(little: bool, mm: u16) -> Vec<u8> {
        let two = |v: u16| if little { v.to_le_bytes() } else { v.to_be_bytes() };
        let four = |v: u32| if little { v.to_le_bytes() } else { v.to_be_bytes() };
        let mut e = if little { b"II".to_vec() } else { b"MM".to_vec() };
        e.extend([&two(42)[..], &four(8)].concat());
        e.extend([&two(1)[..], &two(0x8769), &two(4), &four(1), &four(26), &four(0)].concat());
        e.extend([&two(1)[..], &two(0xa405), &two(3), &four(1), &two(mm), &two(0), &four(0)].concat());
        e
    }

    #[test]
    fn focal_length_comes_from_the_exif_data() {
        assert_eq!(focal_35(&exif(true, 24)), Some(24.0));
        assert_eq!(focal_35(&exif(false, 24)), Some(24.0));
        assert_eq!(focal_35(&exif(true, 0)), None, "0 means unknown");
        // Whatever is in a file must not stop the program.
        for n in 0..exif(true, 24).len() {
            focal_35(&exif(true, 24)[..n]);
            let mut broken = exif(false, 24);
            broken[n] = 0xff;
            focal_35(&broken);
        }
    }

    #[test]
    fn colours_of_the_phone_become_those_of_the_headset() {
        // Contrast, warmth and stronger colours, as phones do it.
        let phone = |c: Vec3| {
            let c = c.powf(0.8) * Vec3::new(1.2, 1.1, 0.95);
            Vec3::splat(c.element_sum() / 3.0).lerp(c, 1.2)
        };
        let at = |i: usize, n: usize| 0.08 + 0.6 * ((i * n) % 97) as f32 / 97.0;
        let real: Vec<Vec3> = (0..400).map(|i| Vec3::new(at(i, 31), at(i, 57), at(i, 83))).collect();
        let mut pairs: Vec<_> = real.iter().map(|c| (log(phone(*c)), log(*c))).collect();
        // Every tenth is a wrong match.
        for i in (0..400).step_by(10) {
            pairs[i].1 = log(real[(i + 7) % 400]);
        }
        let found = curve(&pairs, &SAME);
        let off = |curve: &Curve| {
            let mut all: Vec<f32> =
                real.iter().map(|c| (change(curve, log(phone(*c))) - log(*c)).abs().max_element()).collect();
            all.sort_by(f32::total_cmp);
            all[200]
        };
        assert!(off(&SAME) > 0.2, "{}", off(&SAME));
        assert!(off(&found) < 0.05, "{}", off(&found));
        // Without anything to go by, it stays as it is with the other photos.
        assert!(curve(&[], &found).iter().flatten().zip(found.iter().flatten()).all(|(a, b)| (a - b).abs() < 1e-9));
    }

    #[test]
    fn straight_photo_has_no_empty_edges_and_hardly_loses_anything() {
        let (size, c) = (Vec2::new(1600.0, 1200.0), Vec2::new(805.0, 595.0));
        for k in [-0.1, -0.03, 0.0, 0.05] {
            let f = straight(size, 1250.0, c, k);
            assert!((0.8..1.2).contains(&(f / 1250.0)), "{k}: {f}");
            for corner in [Vec2::ZERO, size, Vec2::new(size.x, 0.0), Vec2::new(0.0, size.y)] {
                let p = bent((corner - c) / f, 1250.0, c, k);
                assert!(p.cmpge(Vec2::splat(-1.0)).all() && p.cmple(size + 1.0).all(), "{k}: {p}");
            }
        }
    }

    #[test]
    fn dataset_contains_them_several_times_and_the_room_does_not_change() {
        let dir = std::env::temp_dir().join(format!("holoflat-phone-{}", std::process::id()));
        crate::demo::write(&dir.join("rec"), 12).unwrap();
        let mut rec = Recording::load(&dir.join("rec")).unwrap();
        let before = crate::floor::walkable(&rec, 0.25);
        let photo = dir.join("straight.jpg");
        save(&RgbImage::from_pixel(640, 480, image::Rgb([90; 3])), &photo).unwrap();
        let pose = Pose { pos: [50.0, 9.0, 50.0], rot: [0.0, 0.0, 0.0, 1.0] };
        let f = ImageFrame { file: photo.to_string_lossy().into(), w: 640, h: 480, pose, ..rec.images[0].clone() };
        rec.phone = vec![f; 2];
        rec.write_dataset(&dir.join("set")).unwrap();
        let after = crate::floor::walkable(&rec, 0.25);
        let list = std::fs::read(dir.join("set/transforms.json")).unwrap();
        let list: serde_json::Value = serde_json::from_slice(&list).unwrap();
        let names: BTreeSet<String> =
            list["frames"].as_array().unwrap().iter().map(|f| f["file_path"].as_str().unwrap().into()).collect();
        let complete = names.iter().all(|n| dir.join("set").join(n).is_file());
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(names.len(), 12 + 2 * times(2, 12));
        assert!(complete);
        assert_eq!(format!("{before:?}"), format!("{after:?}"));
        assert_eq!((times(2, 12), times(30, 1493), times(100, 150), times(0, 0)), (3, 3, 1, 1));
    }
}
