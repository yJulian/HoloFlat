//! cargo run --release --example coverage -- <recording> <scan.holo>
//! Tells when a spot was photographed often enough, for ENOUGH, NEED and APART in viewer/record/coverage.gd. The scan has to
//! come from the same recording with `holoflat process --holdout 8`: the photos kept back are compared with it
//! cell by cell, sorted by how many photos showed the cell and from how many directions.
use glam::{IVec3, Vec3};
use holo_pc::{backend::Job, prepare, recording::{DepthFrame, ImageFrame, Recording}, score};
use std::{collections::{BTreeMap, HashMap}, f32::consts::PI, fs::File, path::{Path, PathBuf}, sync::{Arc, Mutex}};

// As in viewer/record/coverage.gd.
const ENOUGH: usize = 3;
const NEED: usize = 2;
const APART: f32 = 8.0;
const CELL: f32 = 0.15;
const EVERY: usize = 4;
const LEAST_SAMPLES: usize = 2;
const LEAST_AREA: f32 = 0.5;
const NEAR: f32 = 0.6;
const FAR: f32 = 4.0;
const SLANT: f32 = 0.3;
/// Pixels of a photo around a sample that are compared, to each side.
const PATCH: i32 = 5;
/// Bare walls look right with any photo. Only patches whose brightness varies this much tell something.
const TEXTURE: f64 = 0.02;

/// "images/000012_left.jpg" and "depth/000012.bin" belong together.
fn number(file: &str) -> u32 {
    let name = file.rsplit('/').next().unwrap();
    name[..name.find(['_', '.']).unwrap()].parse().unwrap()
}

/// Position in the photo, if it is in there.
fn pixel(f: &ImageFrame, world: Vec3) -> Option<(f32, f32)> {
    let p = f.pose.rotation().inverse() * (world - f.pose.position());
    let (x, y) = (f.cx - f.fx * p.x / p.z, f.cy + f.fy * p.y / p.z);
    let edge = PATCH as f32 + 1.0;
    (p.z < 0.0 && x > edge && y > edge && x < f.w as f32 - edge && y < f.h as f32 - edge).then_some((x, y))
}

/// Cells of a photo with the points of the surface in them.
fn cells(rec: &Recording, d: &DepthFrame, f: &ImageFrame) -> anyhow::Result<HashMap<IVec3, Vec<Vec3>>> {
    let depth = rec.read_depth(d)?;
    let (w, h) = (d.w as usize, d.h as usize);
    let point = |x: usize, y: usize| {
        let z = depth[y * w + x] as f32 / 1000.0;
        let [l, r, u, b] = d.tan;
        let (tx, ty) = ((x as f32 + 0.5) / w as f32, (y as f32 + 0.5) / h as f32);
        Vec3::new((l + tx * (r - l)) * z, (u + ty * (b - u)) * z, -z)
    };
    let step = EVERY as f32 * (d.tan[1] - d.tan[0]) / w as f32 / CELL;
    let mut out: HashMap<IVec3, (Vec<Vec3>, f32)> = HashMap::new();
    for y in (EVERY..h - EVERY).step_by(EVERY) {
        for x in (EVERY..w - EVERY).step_by(EVERY) {
            let p = point(x, y);
            let (a, b, c, e) = (point(x - EVERY, y), point(x + EVERY, y), point(x, y - EVERY), point(x, y + EVERY));
            let flat = 0.04 - 0.04 * p.z;
            let edge = (a.z + b.z - 2.0 * p.z).abs() > flat || (c.z + e.z - 2.0 * p.z).abs() > flat;
            let n = (e - c).cross(b - a).normalize_or_zero();
            if edge || !(NEAR..=FAR).contains(&-p.z) || n.dot(-p.normalize()) < SLANT {
                continue;
            }
            let world = d.pose.rotation() * p + d.pose.position();
            if pixel(f, world).is_some() {
                let cell = out.entry((world / CELL).floor().as_ivec3()).or_default();
                cell.0.push(world);
                cell.1 += step * step * p.z.powi(3) / n.dot(p); // area, as a share of a full cell
            }
        }
    }
    out.retain(|_, (points, area)| points.len() >= LEAST_SAMPLES && *area >= LEAST_AREA);
    Ok(out.into_iter().map(|(key, cell)| (key, cell.0)).collect())
}

/// Mean distance to the positions the scan was computed with. COLMAP does not always find the same ones.
fn difference(rec: &Recording, dataset: &Path) -> anyhow::Result<f32> {
    let doc: serde_json::Value = serde_json::from_slice(&std::fs::read(dataset)?)?;
    let frames = doc["frames"].as_array().unwrap();
    let place = |f: &serde_json::Value, row: usize| f["transform_matrix"][row][3].as_f64().unwrap() as f32;
    let there: HashMap<&str, Vec3> = frames
        .iter()
        .map(|f| (f["file_path"].as_str().unwrap(), Vec3::new(place(f, 0), place(f, 1), place(f, 2))))
        .collect();
    let all: Vec<f32> =
        rec.images.iter().filter_map(|f| there.get(f.file.as_str()).map(|p| p.distance(f.pose.position()))).collect();
    Ok(all.iter().sum::<f32>() / all.len() as f32)
}

/// How many directions a cell keeps if each has to be this far from the others.
fn directions(views: &[Vec3], apart: f32) -> usize {
    let mut kept: Vec<Vec3> = vec![];
    for v in views {
        if kept.iter().all(|k| k.angle_between(*v) >= apart) {
            kept.push(*v);
        }
    }
    kept.len()
}

/// One cell in one photo that was kept back.
struct Sample {
    views: Vec<Vec3>,
    /// Direction it was looked at from.
    from: Vec3,
    photo: usize,
    error: f64,
    /// Error without a uniform shift of the colour, and the variation of the photo itself.
    detail: f64,
    texture: f64,
}

fn table(what: &str, all: &[Sample], group: impl Fn(&Sample) -> String) {
    let mut rows: BTreeMap<String, Vec<&Sample>> = BTreeMap::new();
    for s in all {
        rows.entry(group(s)).or_default().push(s);
    }
    println!("\n{what:>24}   cells  photos    error     lost");
    for (name, v) in rows {
        // Per photo, since cells next to each other do well or badly together.
        let mut photos: BTreeMap<usize, [f64; 2]> = BTreeMap::new();
        for s in &v {
            let p = photos.entry(s.photo).or_default();
            *p = [p[0] + s.detail, p[1] + s.texture];
        }
        let [d, t] = photos.values().fold([0.0; 2], |a, p| [a[0] + p[0], a[1] + p[1]]);
        let m = photos.len() as f64;
        let without: Vec<f64> = photos.values().map(|p| (d - p[0]) / (t - p[1]).max(1e-9)).collect();
        let mean = without.iter().sum::<f64>() / m;
        let doubt = ((m - 1.0) / m * without.iter().map(|w| (w - mean).powi(2)).sum::<f64>()).sqrt();
        let error = v.iter().map(|s| s.error).sum::<f64>() / v.len() as f64;
        let [db, lost, doubt] = [-10.0 * error.log10(), 100.0 * d / t, 100.0 * doubt];
        println!("{name:>24} {:7} {m:7} {db:5.1} dB {lost:4.0}% +-{doubt:.0}", v.len());
    }
}

fn main() -> anyhow::Result<()> {
    let args: Vec<PathBuf> = std::env::args().skip(1).map(PathBuf::from).collect();
    let [dir, scan] = args.as_slice() else { anyhow::bail!("coverage <recording> <scan.holo>") };
    let mut rec = Recording::load(dir)?;
    let job = Job {
        recording: dir.clone(),
        work_dir: std::env::temp_dir().join("holoflat-coverage"),
        max_splats: 0,
        steps: 0,
        correct: true,
        holdout: 8,
        phone: None,
        progress: Arc::new(|_, _| {}),
        note: Arc::new(|t| println!("{t}")),
        cancel: Default::default(),
    };
    prepare::run(&mut rec, &job)?; // the scan was computed with these positions
    let off = difference(&rec, &scan.with_extension("work").join("dataset/transforms.json"))?;
    println!("Positions are {:.1} mm off those the scan was computed with", off * 1e3);
    anyhow::ensure!(off < 0.02, "COLMAP came to another result this time, please run it again");
    let unseen = rec.hold_out(job.holdout);
    let (_, splats) = holo_format::read_splats(File::open(scan)?)?;
    let db = score::score(&splats, &rec, &unseen)?;
    println!("{} splats, {db:.2} dB on {} unseen photos", splats.len(), unseen.len());

    let depths: HashMap<u32, &DepthFrame> = rec.depths.iter().map(|d| (number(&d.file), d)).collect();
    let mut views: HashMap<IVec3, Vec<Vec3>> = HashMap::new();
    let mut last = None;
    for f in &rec.images {
        let n = number(&f.file);
        let Some(d) = depths.get(&n).filter(|_| last != Some(n)) else { continue }; // left and right count once
        last = Some(n);
        for (key, points) in cells(&rec, d, f)? {
            let centre = points.iter().sum::<Vec3>() / points.len() as f32;
            views.entry(key).or_default().push((f.pose.position() - centre).normalize());
        }
    }
    let done = |need, apart: f32| views.values().filter(|v| directions(v, apart.to_radians()) >= need).count();
    println!("\n{} cells. Share with at least 2, 3, 4 directions:", views.len());
    for apart in [4.0, 6.0, 8.0, 10.0, 12.0, 15.0] {
        let [a, b, c] = [2, 3, 4].map(|n| 100.0 * done(n, apart) as f64 / views.len() as f64);
        println!("  {apart:4.0} degrees apart: {a:3.0}% {b:3.0}% {c:3.0}%");
    }

    let all = Mutex::new(vec![]);
    let mean = |v: Vec3| v.element_sum() as f64 / 3.0;
    let next = std::sync::atomic::AtomicUsize::new(0);
    let work = || -> anyhow::Result<()> {
        loop {
            let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let Some(f) = unseen.get(i) else { return Ok(()) };
            let Some(d) = depths.get(&number(&f.file)) else { continue };
            let photo = image::open(rec.dir.join(&f.file))?.to_rgb8();
            let photo: Vec<Vec3> = photo.pixels().map(|p| Vec3::from(p.0.map(f32::from)) / 255.0).collect();
            let mut drawn = score::draw(&splats, f);
            // The camera changes its brightness on its own.
            let none = (Vec3::ZERO, Vec3::splat(1e-6));
            let (dp, dd) = drawn.iter().zip(&photo).fold(none, |s, (d, p)| (s.0 + d * p, s.1 + d * d));
            drawn.iter_mut().for_each(|d| *d *= dp / dd);
            for (key, points) in cells(&rec, d, f)? {
                let ([mut off, mut off2, mut sum, mut sum2], mut n) = ([Vec3::ZERO; 4], 0.0);
                for (x, y) in points.iter().filter_map(|p| pixel(f, *p)) {
                    for (dx, dy) in (-PATCH..=PATCH).flat_map(|y| (-PATCH..=PATCH).map(move |x| (x, y))) {
                        let i = (y as i32 + dy) as usize * f.w as usize + (x as i32 + dx) as usize;
                        let (p, o) = (photo[i], drawn[i] - photo[i]);
                        (off, off2, sum, sum2, n) = (off + o, off2 + o * o, sum + p, sum2 + p * p, n + 1.0);
                    }
                }
                let centre = points.iter().sum::<Vec3>() / points.len() as f32;
                all.lock().unwrap().push(Sample {
                    views: views.get(&key).cloned().unwrap_or_default(),
                    from: (f.pose.position() - centre).normalize(),
                    photo: i,
                    error: mean(off2 / n),
                    detail: mean(off2 / n - (off / n).powf(2.0)),
                    texture: mean(sum2 / n - (sum / n).powf(2.0)),
                });
            }
        }
    };
    std::thread::scope(|s| {
        let threads: Vec<_> =
            (0..std::thread::available_parallelism().map_or(4, |n| n.get())).map(|_| s.spawn(work)).collect();
        threads.into_iter().try_for_each(|t| t.join().unwrap())
    })?;
    let mut all = all.into_inner().unwrap();
    let before = all.len();
    all.retain(|s| s.texture > TEXTURE * TEXTURE);
    println!("\n{before} cells in the unseen photos, {} of them with texture. Below, `lost` is the error as a share", all.len());
    println!("of the variation in the photo, uniform shifts of the colour aside: 100% is as bad as a grey patch.");

    let count = |n: usize| if n < 8 { format!("{n}") } else { ["8 to 15", "more than 15"][(n > 15) as usize].into() };
    table("photos", &all, |s| count(s.views.len()));
    for apart in [4.0f32, 6.0, 8.0, 10.0, 12.0, 15.0] {
        let k = |s: &Sample| directions(&s.views, apart.to_radians());
        table(&format!("directions at {apart}°"), &all, |s| k(s).min(6).to_string());
    }
    table("the headset says", &all, |s| {
        let done = s.views.len() >= ENOUGH && directions(&s.views, APART.to_radians()) >= NEED;
        ["missing", "done"][done as usize].into()
    });
    // Whether it is the directions that help, and not merely the number of photos that comes with them.
    table(&format!("photos, directions at {APART}°"), &all, |s| {
        let photos = [" 0", " 1", " 2 to 3", " 4 to 6", " 7 to 12", "13 or more"];
        let n = [0, 1, 3, 6, 12].partition_point(|m| *m < s.views.len());
        format!("{}, {}", photos[n], directions(&s.views, APART.to_radians()).min(4))
    });
    let from = |steps: &[f32], v: f32| format!("from {:2}", steps[steps.partition_point(|m| *m <= v) - 1]);
    table("largest angle", &all, |s| {
        let pairs = s.views.iter().flat_map(|a| s.views.iter().map(|b| a.angle_between(*b)));
        from(&[0.0, 5.0, 10.0, 15.0, 20.0, 30.0, 45.0, 60.0], pairs.fold(0.0, f32::max).to_degrees())
    });
    table("angle to closest photo", &all, |s| {
        let near = s.views.iter().map(|v| v.angle_between(s.from)).fold(PI, f32::min);
        from(&[0.0, 2.0, 4.0, 8.0], near.to_degrees())
    });
    Ok(())
}
