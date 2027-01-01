//! Views beside the way that was walked while recording. No photo was taken there, so streaks and blur that every photo
//! hides stay unnoticed. NVIDIA Fixer repairs drawings of such views, and the computation goes on with them as with
//! photos, only that they count less: they are guesses.

use crate::backend::Job;
use crate::draw::{on_all_cores, trace, View};
use crate::fixer::{Repairer, HEIGHT, WIDTH};
use crate::recording::{Pose, Recording};
use anyhow::{Context, Result};
use glam::{Mat3, Quat, Vec2, Vec3};
use holo_format::Splat;
use image::imageops::{resize, FilterType::Triangle};
use image::{GrayImage, Luma, Rgb, Rgb32FImage, RgbImage};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// How much a repaired pixel counts, compared with one of a photo.
const WEIGHT: f32 = 0.3;
/// One view for this many photos, but not more or fewer than this.
const PHOTOS_PER_VIEW: usize = 4;
const VIEWS: std::ops::RangeInclusive<usize> = 8..=120;
/// Metres to the right, up and forward of a photo.
const STEPS: [[f32; 3]; 8] = [
    [0.4, 0.0, 0.0], [-0.4, 0.0, 0.0], [0.7, 0.0, 0.0], [-0.7, 0.0, 0.0],
    [0.4, 0.25, 0.0], [-0.4, -0.25, 0.0], [0.3, 0.0, -0.5], [-0.3, 0.0, -0.5],
];
/// A photo that looks in about the same direction from closer than this shows the same.
const SAME_PLACE: f32 = 0.3;
const SAME_DIRECTION: f32 = 0.8; // cosine
/// Metres of a head, and depth maps that have to look through a place to call it free.
const HEAD: f32 = 0.2;
const LOOKS: i32 = 3;
/// A view needs this share of its picture to show something that was seen by the depth sensor.
const KNOWN: f32 = 0.7;
/// And at most this share closer than so many metres.
const CLOSE: (f32, f32) = (0.05, 0.4);
/// Pixels of 1024. The repair keeps the brightness and colour of larger squares, as in viewer/desktop/repair.gd.
const SQUARE: u32 = 64;
/// Points on each side at which is asked whether something was ever seen there.
const GRID: (u32, u32) = (32, 18);

/// A repaired view, with what each of its pixels counts.
#[derive(Clone, Debug)]
pub struct Beside {
    pub view: View,
    pub picture: PathBuf,
    pub weight: PathBuf,
}

/// Whether depth maps look through each point, and whether they find a surface there: the numbers of both.
fn votes(rec: &Recording, points: &[Vec3]) -> Vec<(i32, i32)> {
    let all = Mutex::new(vec![(0, 0); points.len()]);
    on_all_cores(rec.depths.len(), |i| {
        let d = &rec.depths[i];
        let Ok(depth) = rec.read_depth(d) else { return };
        let mine: Vec<(i32, i32)> = View::depth(d, d.w, d.h).points(points.iter().copied()).map(|p| match p {
            Some((at, z)) if z > 0.25 && depth[at] > 0 => {
                let (here, margin) = (depth[at] as f32 / 1000.0, 0.05 + 0.025 * z);
                ((here > z + margin) as i32, ((here - z).abs() <= margin) as i32)
            }
            _ => (0, 0),
        }).collect();
        all.lock().unwrap().iter_mut().zip(mine).for_each(|(a, m)| *a = (a.0 + m.0, a.1 + m.1));
    });
    all.into_inner().unwrap()
}

/// Level like the view of somebody who walks through the scan.
fn look(from: Vec3, to: Vec3) -> Option<Pose> {
    let back = (from - to).try_normalize().filter(|b| b.y.abs() < 0.9)?;
    let right = Vec3::Y.cross(back).normalize();
    let rot = Quat::from_mat3(&Mat3::from_cols(right, back.cross(right), back));
    Some(Pose { pos: from.to_array(), rot: rot.to_array() })
}

fn forward(p: &Pose) -> Vec3 {
    p.rotation() * Vec3::NEG_Z
}

/// Beside the photos, looking at the same things, where a head has room and no photo was taken.
fn candidates(rec: &Recording) -> Vec<Pose> {
    let every = rec.images.len().div_ceil(400);
    let mut list = vec![];
    for f in rec.images.iter().step_by(every) {
        let (at, ahead) = (f.pose.position(), forward(&f.pose));
        let Some(level) = look(at, at + ahead) else { continue };
        for step in STEPS {
            let from = at + level.rotation() * Vec3::from(step);
            let taken = rec.images.iter().any(|g| {
                g.pose.position().distance(from) < SAME_PLACE && forward(&g.pose).dot(ahead) > SAME_DIRECTION
            });
            if !taken {
                list.extend(look(from, at + ahead * 2.0));
            }
        }
    }
    let around = [Vec3::ZERO, Vec3::X, -Vec3::X, Vec3::Y, -Vec3::Y, Vec3::Z, -Vec3::Z].map(|v| v * HEAD);
    let points: Vec<Vec3> = list.iter().flat_map(|p| around.map(|a| p.position() + a)).collect();
    let votes = votes(rec, &points);
    let mut votes = votes.chunks(around.len());
    list.retain(|_| {
        let v = votes.next().unwrap();
        v[0].0 >= LOOKS && v.iter().all(|(through, surface)| through >= surface)
    });
    list
}

struct Drawn {
    colors: Vec<Vec3>,
    /// Where half of the light is taken. 0 where most of it gets through.
    depth: Vec<f32>,
    /// Whether nearly all of the light is taken. Everywhere else is a hole, or its edge.
    whole: Vec<bool>,
}

fn draw(splats: &[Splat], v: &View) -> Drawn {
    let n = (v.w * v.h) as usize;
    let (mut colors, mut depth, mut taken) = (vec![Vec3::ZERO; n], vec![0.0; n], vec![0.0f32; n]);
    trace(splats, v, |pixel, splat, z, light| {
        colors[pixel] += splats[splat].color * light;
        taken[pixel] += light;
        if depth[pixel] == 0.0 && taken[pixel] >= 0.5 {
            depth[pixel] = z;
        }
    });
    Drawn { colors, depth, whole: taken.into_iter().map(|t| t > 0.9).collect() }
}

/// The lens of the photos, cut to the shape that Fixer was trained with.
fn view(rec: &Recording, pose: Pose, w: u32) -> View {
    let f = &rec.images[0];
    let h = w * HEIGHT / WIDTH;
    View { w, h, f: Vec2::splat(f.fx * w as f32 / f.w as f32), c: Vec2::new(w as f32, h as f32) * 0.5, pose }
}

/// For a grid over the picture whether the depth sensor ever looked there, at a surface or through the air.
fn known(rec: &Recording, v: &View, depth: &[f32]) -> Vec<bool> {
    let mut points = vec![];
    for i in 0..GRID.0 * GRID.1 {
        let at = Vec2::new((i % GRID.0) as f32 + 0.5, (i / GRID.0) as f32 + 0.5) * Vec2::new(v.w as f32, v.h as f32)
            / Vec2::new(GRID.0 as f32, GRID.1 as f32);
        let z = depth[at.y as usize * v.w as usize + at.x as usize];
        points.push(if z > 0.0 { v.point(at, z) } else { Vec3::splat(f32::NAN) });
    }
    votes(rec, &points).into_iter().map(|(through, surface)| through + surface > 0).collect()
}

/// What each pixel counts. The edges of holes would stay dark, although the photos may still fill them.
fn weight(rec: &Recording, v: &View, d: &Drawn) -> GrayImage {
    let known = known(rec, v, &d.depth);
    let mut holes = vec![0; known.len()];
    for (i, _) in d.whole.iter().enumerate().filter(|(_, whole)| !**whole) {
        let (x, y) = (i as u32 % v.w * GRID.0 / v.w, i as u32 / v.w * GRID.1 / v.h);
        holes[(y * GRID.0 + x) as usize] += 1;
    }
    let few = d.whole.len() / known.len() / 50; // cracks are everywhere
    let grid = GrayImage::from_fn(GRID.0, GRID.1, |x, y| {
        let i = (y * GRID.0 + x) as usize;
        Luma([if known[i] && holes[i] <= few { (WEIGHT * 255.0) as u8 } else { 0 }])
    });
    resize(&grid, v.w, v.h, Triangle)
}

/// At most `most` views that are far from each other, so that they cover the whole room.
fn choose(rec: &Recording, splats: &[Splat], most: usize, job: &Job) -> Result<Vec<Pose>> {
    let mut left: Vec<(Pose, f32)> = candidates(rec).into_iter().map(|p| (p, f32::MAX)).collect();
    let mut chosen = vec![];
    while chosen.len() < most {
        job.check()?;
        let Some(i) = (0..left.len()).max_by(|a, b| left[*a].1.total_cmp(&left[*b].1)) else { break };
        let (pose, _) = left.swap_remove(i);
        let v = view(rec, pose, 128);
        let depth = draw(splats, &v).depth;
        let seen = known(rec, &v, &depth);
        let close = depth.iter().filter(|z| **z > 0.0 && **z < CLOSE.1).count();
        if (seen.iter().filter(|s| **s).count() as f32) < KNOWN * seen.len() as f32 || close as f32 > CLOSE.0 * depth.len() as f32 {
            continue;
        }
        for (p, far) in &mut left {
            let turned = forward(p).dot(forward(&pose)).clamp(-1.0, 1.0).acos();
            *far = far.min(p.position().distance(pose.position()) + turned);
        }
        chosen.push(pose);
    }
    Ok(chosen)
}

fn floats(w: u32, h: u32, at: impl Fn(usize) -> Vec3) -> Rgb32FImage {
    Rgb32FImage::from_fn(w, h, |x, y| Rgb(at((y * w + x) as usize).to_array()))
}

fn bytes(colors: &[Vec3]) -> Vec<u8> {
    colors.iter().flat_map(|c| c.to_array()).map(|v| (v.clamp(0.0, 1.0) * 255.0 + 0.5) as u8).collect()
}

/// Lays what changed between `before` and `after` over the drawing, which may have more pixels. The brightness of large
/// areas stays that of the drawing.
fn lay_over(drawn: &[Vec3], w: u32, h: u32, before: &[u8], after: &[u8]) -> Vec<Vec3> {
    // Pictures are cut off below 0, so everything is moved to the middle.
    let at = |i: usize, c: usize| 0.5 + (after[i * 3 + c] as f32 - before[i * 3 + c] as f32) / 510.0;
    let change = floats(WIDTH, HEIGHT, |i| Vec3::new(at(i, 0), at(i, 1), at(i, 2)));
    let tone = resize(&change, WIDTH / SQUARE, HEIGHT / SQUARE, Triangle);
    let (change, tone) = (resize(&change, w, h, Triangle), resize(&tone, w, h, Triangle));
    let each = change.pixels().zip(tone.pixels()).zip(drawn);
    each.map(|((c, t), d)| (*d + (Vec3::from(c.0) - Vec3::from(t.0)) * 2.0).clamp(Vec3::ZERO, Vec3::ONE)).collect()
}

/// Draws views beside the photos, has them repaired and writes them into `dir`. The splats must not come from photos
/// that are missing in the recording, if there are any to measure with.
pub fn run(rec: &Recording, splats: &[Splat], job: &Job, fixer: &dyn Repairer, dir: &Path) -> Result<Vec<Beside>> {
    let most = (rec.images.len() / PHOTOS_PER_VIEW).clamp(*VIEWS.start(), *VIEWS.end());
    let poses = choose(rec, splats, most, job)?;
    if poses.is_empty() {
        return Ok(vec![]);
    }
    let going = || job.check().is_ok();
    let mut helper = fixer.start(&going)?;
    let _ = std::fs::remove_dir_all(dir);
    std::fs::create_dir_all(dir)?;
    let w = rec.images[0].w.next_multiple_of(16);
    let mut list = vec![];
    // Some at once: drawing keeps all cores busy, and the pictures would not fit into the memory together.
    for (n, some) in poses.chunks(8).enumerate() {
        let drawn = Mutex::new(vec![]);
        on_all_cores(some.len(), |i| {
            if going() {
                let v = view(rec, some[i], w);
                drawn.lock().unwrap().push((i, v, draw(splats, &v)));
            }
        });
        job.check()?;
        let mut drawn = drawn.into_inner().unwrap();
        drawn.sort_by_key(|d| d.0);
        for (i, v, d) in drawn {
            let i = n * 8 + i;
            let small = resize(&floats(v.w, v.h, |i| d.colors[i]), WIDTH, HEIGHT, Triangle);
            let before = bytes(&small.pixels().map(|p| Vec3::from(p.0)).collect::<Vec<_>>());
            let after = helper.repair(WIDTH, HEIGHT, &before, &going)?;
            let repaired = lay_over(&d.colors, v.w, v.h, &before, &after);
            let b = Beside { view: v, picture: dir.join(format!("beside_{i:03}.png")), weight: dir.join(format!("weight_{i:03}.png")) };
            RgbImage::from_raw(v.w, v.h, bytes(&repaired)).context("size")?.save(&b.picture)?;
            weight(rec, &v, &d).save(&b.weight)?;
            list.push(b);
            (job.progress)(0.0, &format!("Repairing views with NVIDIA Fixer, {:.0}%", list.len() as f32 / poses.len() as f32 * 100.0));
        }
    }
    Ok(list)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend::surfaces;
    use std::sync::Arc;

    fn job() -> Job {
        Job {
            recording: PathBuf::new(),
            work_dir: PathBuf::new(),
            max_splats: 60_000,
            steps: 0,
            correct: true,
            holdout: 0,
            phone: None,
            progress: Arc::new(|_, _| {}),
            note: Arc::new(|_| {}),
            cancel: Default::default(),
        }
    }

    #[test]
    fn views_are_where_a_head_has_room_and_no_photo_was_taken() {
        let dir = std::env::temp_dir().join(format!("holoflat-beside-{}", std::process::id()));
        crate::demo::write(&dir, 45).unwrap();
        let rec = Recording::load(&dir).unwrap();
        let splats = surfaces(&rec, &job()).unwrap();
        let all = candidates(&rec);
        let some = choose(&rec, &splats, 12, &job()).unwrap();
        let inside = votes(&rec, &[Vec3::new(-1.4, 0.2, -1.5), Vec3::new(0.0, 1.5, 0.0), Vec3::new(0.0, 1.5, -2.3)]);
        let stopped = Job { cancel: Arc::new(true.into()), ..job() };
        let stopped = choose(&rec, &splats, 12, &stopped);
        std::fs::remove_dir_all(&dir).unwrap();

        assert_eq!(some.len(), 12, "of {} possible ones", all.len());
        for p in &some {
            let at = p.position();
            let (lo, hi) = (Vec3::new(-2.5, 0.0, -2.0) + HEAD * 0.5, Vec3::new(2.5, 2.6, 2.0) - HEAD * 0.5);
            assert!(at.cmpgt(lo).all() && at.cmplt(hi).all(), "in the room: {at}");
            let same = |f: &crate::recording::ImageFrame| {
                f.pose.position().distance(at) < SAME_PLACE * 0.9 && forward(&f.pose).dot(forward(p)) > 0.95
            };
            assert!(!rec.images.iter().any(same), "a photo shows the same: {at}");
            assert!((p.rotation() * Vec3::X).y.abs() < 1e-4, "level");
        }
        for (i, p) in some.iter().enumerate() {
            let far = |q: &Pose| p.position().distance(q.position()) + forward(p).dot(forward(q)).clamp(-1.0, 1.0).acos();
            assert!(some[..i].iter().all(|q| far(q) > 0.2), "all over the room");
        }
        assert!(inside[1].0 >= LOOKS, "the middle of the room is free");
        assert!(inside[0].0 < LOOKS && inside[2].0 < LOOKS, "the sofa and the space behind the wall are not: {inside:?}");
        assert!(stopped.is_err());
    }

    #[test]
    fn only_the_repair_is_taken_and_large_areas_keep_their_tone() {
        let (w, h) = (WIDTH / 2, HEIGHT / 2);
        let drawn = vec![Vec3::splat(0.5); (w * h) as usize];
        let before = vec![128u8; (WIDTH * HEIGHT * 3) as usize];
        // Everything gets brighter, and one thin line appears.
        let mut after = vec![148u8; before.len()];
        for y in 0..HEIGHT {
            for x in 500..504 {
                after[((y * WIDTH + x) * 3) as usize] = 28;
            }
        }
        let out = lay_over(&drawn, w, h, &before, &after);
        let at = |x: u32, y: u32| out[(y * w + x) as usize];
        assert!((at(20, 20) - 0.5).abs().max_element() < 0.01, "{}", at(20, 20));
        assert!(at(250, 100).x < 0.2 && (at(250, 100).y - 0.5).abs() < 0.01, "{}", at(250, 100));
        let mean = out.iter().sum::<Vec3>() / out.len() as f32;
        assert!((mean - 0.5).abs().max_element() < 0.01, "{mean}");
    }
}
