//! Levels of detail: the chunks of a scan once more with fewer splats, for devices that cannot draw all of them.
//! Neighbours that look alike are merged. Leaving splats out instead makes holes: with half of them the flat looks like
//! the whole scan to 29.7 dB, merged to 38.7 dB.

use crate::draw::on_all_cores;
use crate::raw::Watch;
use anyhow::{anyhow, ensure, Result};
use glam::{Mat3, Quat, Vec3};
use holo_format::{pack, ChunkInfo, Level, Splat};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::Duration;

/// Each has half the splats of the one before.
pub const LEVELS: usize = 3;
/// So many of the nearest splats are compared with each one.
const NEAR: usize = 10;
/// How much a different colour counts against a different shape. 100 is no better.
const COLOR: f32 = 30.0;
/// Variance of a millimetre. A splat may be as thin as it likes, but that does not make it special.
const THIN: f32 = 1e-6;
/// Points that are not divided any further.
const LEAF: usize = 8;

/// A splat, or what several of them became.
#[derive(Clone, Copy)]
struct Blob {
    at: Vec3,
    /// Covariance, so shape and rotation in one.
    shape: Mat3,
    color: Vec3,
    /// Opacity times area. May be more than one splat can show, and still counts in full for the next merging.
    weight: f32,
    /// Logarithm of the squared volume.
    volume: f32,
}

fn area(s: Vec3) -> f32 {
    (s.x * s.y).max(s.y * s.z).max(s.x * s.z)
}

fn volume(shape: Mat3) -> f32 {
    (shape + Mat3::from_diagonal(Vec3::splat(THIN))).determinant().max(1e-30).ln()
}

impl Blob {
    fn new(s: &Splat) -> Self {
        let m = Mat3::from_quat(s.rotation.normalize()) * Mat3::from_diagonal(s.scale);
        let shape = m * m.transpose();
        Self { at: s.position, shape, color: s.color, weight: s.importance().max(1e-12), volume: volume(shape) }
    }

    /// Both together have the same weight, centre and extent as before, and the mean colour.
    fn with(&self, o: &Self) -> Self {
        let weight = self.weight + o.weight;
        let (a, b, d) = (self.weight / weight, o.weight / weight, self.at - o.at);
        let apart = Mat3::from_cols(d * d.x, d * d.y, d * d.z) * (a * b);
        let shape = self.shape * a + o.shape * b + apart;
        Self { at: self.at * a + o.at * b, shape, color: self.color * a + o.color * b, weight, volume: volume(shape) }
    }

    /// How much is lost by merging the two: volume that nothing filled before, and colour.
    fn loss(&self, o: &Self) -> f32 {
        let both = self.with(o);
        let filled = both.weight * both.volume - self.weight * self.volume - o.weight * o.volume;
        let color = self.weight * o.weight / both.weight * self.color.distance_squared(o.color);
        0.5 * filled + COLOR * color
    }

    fn splat(&self) -> Splat {
        let (size, turn) = axes(self.shape);
        // What is more than 1 is lost. Making the splat larger for it was no better: real scans have many layers.
        let opacity = (self.weight / area(size)).min(1.0);
        Splat { position: self.at, scale: size, rotation: Quat::from_mat3(&turn).normalize(), color: self.color, opacity }
    }
}

/// Standard deviations along the axes of a covariance, and these axes, with Jacobi rotations. Thin splats need f64.
fn axes(shape: Mat3) -> (Vec3, Mat3) {
    let mut a = shape.to_cols_array_2d().map(|c| c.map(f64::from));
    let mut v = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0f64]];
    for _ in 0..12 {
        for (p, q) in [(0, 1), (0, 2), (1, 2)] {
            if a[p][q].abs() < 1e-18 {
                continue;
            }
            let half = (a[q][q] - a[p][p]) / (2.0 * a[p][q]);
            let tan = 1f64.copysign(half) / (half.abs() + half.hypot(1.0));
            let cos = 1.0 / tan.hypot(1.0);
            let turn = |x: f64, y: f64| (cos * (x - tan * y), cos * (tan * x + y));
            for row in a.iter_mut().chain(&mut v) {
                (row[p], row[q]) = turn(row[p], row[q]);
            }
            for k in 0..3 {
                (a[p][k], a[q][k]) = turn(a[p][k], a[q][k]);
            }
        }
    }
    let axis = |i: usize| Vec3::from([0, 1, 2].map(|k| v[k][i] as f32));
    let (x, y) = (axis(0), axis(1));
    // Not the third one as it is, which may be a mirror image.
    (Vec3::from([0, 1, 2].map(|i| a[i][i].max(1e-10).sqrt() as f32)), Mat3::from_cols(x, y, x.cross(y)))
}

/// Points with their numbers, sorted to find neighbours: the one in the middle divides its range along the longest side,
/// and so on in both halves.
struct Neighbours {
    points: Vec<(Vec3, u32)>,
    /// The side that the point in this place divides.
    side: Vec<u8>,
}

impl Neighbours {
    fn new(points: impl Iterator<Item = Vec3>) -> Self {
        let mut points: Vec<_> = points.zip(0..).collect();
        let mut side = vec![0; points.len()];
        divide(&mut points, &mut side);
        Self { points, side }
    }

    /// The nearest ones to a point of these, without itself, with their squared distance.
    fn of(&self, point: Vec3, number: u32, found: &mut Vec<(f32, u32)>) {
        found.clear();
        search(&self.points, &self.side, point, number, found);
    }
}

fn divide(points: &mut [(Vec3, u32)], side: &mut [u8]) {
    if points.len() <= LEAF {
        return;
    }
    let (lo, hi) = points.iter().fold((points[0].0, points[0].0), |(lo, hi), p| (lo.min(p.0), hi.max(p.0)));
    let long = (0..3).max_by(|&a, &b| (hi - lo)[a].total_cmp(&(hi - lo)[b])).unwrap();
    let mid = points.len() / 2;
    points.select_nth_unstable_by(mid, |a, b| a.0[long].total_cmp(&b.0[long]));
    side[mid] = long as u8;
    let ((p, q), (s, t)) = (points.split_at_mut(mid), side.split_at_mut(mid));
    divide(p, s);
    divide(&mut q[1..], &mut t[1..]);
}

fn search(points: &[(Vec3, u32)], side: &[u8], to: Vec3, number: u32, found: &mut Vec<(f32, u32)>) {
    let too_far = |d: f32, found: &Vec<(f32, u32)>| found.len() == NEAR && d >= found[NEAR - 1].0;
    let look = |p: &(Vec3, u32), found: &mut Vec<(f32, u32)>| {
        let d = p.0.distance_squared(to);
        if p.1 != number && !too_far(d, found) {
            found.truncate(NEAR - 1);
            found.insert(found.partition_point(|f| f.0 <= d), (d, p.1));
        }
    };
    if points.len() <= LEAF {
        return points.iter().for_each(|p| look(p, found));
    }
    let mid = points.len() / 2;
    look(&points[mid], found);
    let d = to[side[mid] as usize] - points[mid].0[side[mid] as usize];
    let (before, after) = ((&points[..mid], &side[..mid]), (&points[mid + 1..], &side[mid + 1..]));
    let (first, second) = if d < 0.0 { (before, after) } else { (after, before) };
    search(first.0, first.1, to, number, found);
    if !too_far(d * d, found) {
        search(second.0, second.1, to, number, found);
    }
}

/// Merges the pairs that lose the least until `target` are left, or until it shall `stop`.
fn reduce(mut blobs: Vec<Blob>, target: usize, stop: &AtomicBool) -> Vec<Blob> {
    while blobs.len() > target && !stop.load(Ordering::Relaxed) {
        let tree = Neighbours::new(blobs.iter().map(|b| b.at));
        let mut pairs = Vec::with_capacity(blobs.len() * NEAR);
        let mut near = Vec::with_capacity(NEAR + 1);
        // In the order of the tree, whose neighbours are still in the cache.
        for &(at, i) in &tree.points {
            tree.of(at, i, &mut near);
            pairs.extend(near.iter().map(|&(_, j)| (blobs[i as usize].loss(&blobs[j as usize]), i, j)));
        }
        pairs.sort_unstable_by(|a, b| a.0.total_cmp(&b.0));
        // A quarter at a time, so that what was merged is compared with the rest again.
        let most = (blobs.len() - target).min(blobs.len().div_ceil(4));
        let mut gone = vec![false; blobs.len()];
        let mut merged = Vec::with_capacity(blobs.len());
        for (_, i, j) in pairs {
            let (i, j) = (i as usize, j as usize);
            if merged.len() < most && !gone[i] && !gone[j] {
                (gone[i], gone[j]) = (true, true);
                merged.push(blobs[i].with(&blobs[j]));
            }
        }
        // Many in exactly the same place all have the same few neighbours, so hardly any pairs are found among them.
        if merged.len() * 10 < most {
            let rest: Vec<_> = tree.points.iter().filter(|p| !gone[p.1 as usize]).collect();
            for two in rest.chunk_by(|a, b| a.0 == b.0).flat_map(|same| same.chunks_exact(2)).take(most - merged.len()) {
                let (i, j) = (two[0].1 as usize, two[1].1 as usize);
                (gone[i], gone[j]) = (true, true);
                merged.push(blobs[i].with(&blobs[j]));
            }
        }
        if merged.is_empty() {
            break; // no distances between them, which `levels` notices
        }
        merged.extend(blobs.iter().zip(&gone).filter(|(_, gone)| !**gone).map(|(b, _)| *b));
        blobs = merged;
    }
    blobs
}

/// The levels of each chunk, the finest first. Level n has 1/2^n of the splats, but at least one.
pub fn levels(chunks: &[&[Splat]], watch: Watch) -> Result<Vec<Vec<Vec<Splat>>>> {
    // The largest first, so that at the end nobody waits for it.
    let mut order: Vec<usize> = (0..chunks.len()).collect();
    order.sort_by_key(|&i| std::cmp::Reverse(chunks[i].len()));
    let all: usize = chunks.iter().map(|c| c.len()).sum();
    let (done, stop) = (AtomicUsize::new(0), AtomicBool::new(false));
    let out = Mutex::new(vec![vec![]; chunks.len()]);
    let work = |i: usize| {
        let chunk = chunks[order[i]];
        let mut blobs: Vec<Blob> = chunk.iter().map(Blob::new).collect();
        let mut list = vec![];
        for n in 1..=LEVELS {
            if stop.load(Ordering::Relaxed) {
                return;
            }
            blobs = reduce(blobs, (chunk.len() >> n).max(1), &stop);
            list.push(blobs.iter().map(Blob::splat).collect());
        }
        out.lock().unwrap()[order[i]] = list;
        done.fetch_add(chunk.len(), Ordering::Relaxed);
    };
    std::thread::scope(|scope| {
        let busy = scope.spawn(|| on_all_cores(chunks.len(), work));
        while !busy.is_finished() {
            if !watch(done.load(Ordering::Relaxed) as f32 / all.max(1) as f32) {
                stop.store(true, Ordering::Relaxed);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        busy.join().map_err(|_| anyhow!("merging the splats failed"))
    })?;
    ensure!(!stop.into_inner(), "cancelled");
    let out = out.into_inner().unwrap();
    for (chunk, list) in chunks.iter().zip(&out) {
        let right = |(n, l): (usize, &Vec<Splat>)| l.len() == (chunk.len() >> n).max(1) && l.iter().all(Splat::is_finite);
        ensure!(list.len() == LEVELS && (1..).zip(list).all(right), "the splats cannot be merged");
    }
    Ok(out)
}

/// Notes new levels in the list of chunks and returns their files. `splats` are those of all chunks one after another.
pub fn add(chunks: &mut [ChunkInfo], splats: &[Splat], watch: Watch) -> Result<Vec<(String, Vec<u8>)>> {
    let mut rest = splats;
    let parts: Vec<&[Splat]> = chunks
        .iter()
        .map(|c| {
            let (part, more) = rest.split_at(c.count as usize);
            rest = more;
            part
        })
        .collect();
    let mut files = vec![];
    for (i, (chunk, list)) in chunks.iter_mut().zip(levels(&parts, watch)?).enumerate() {
        chunk.levels.clear();
        for (n, level) in list.into_iter().enumerate() {
            let file = format!("levels/{}/{i:05}.hsp", n + 1);
            chunk.levels.push(Level { file: file.clone(), count: level.len() as u32 });
            files.push((file, pack(level)));
        }
    }
    Ok(files)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::draw::{picture, View};
    use crate::recording::Pose;
    use glam::Vec2;

    /// Numbers from 0 to 1 that are the same every time.
    fn dice() -> impl FnMut() -> f32 {
        let mut state = 1u32;
        move || {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            (state >> 8) as f32 / (1 << 24) as f32
        }
    }

    /// Flat splats on two walls that meet in a corner, a red and a blue one.
    fn corner(n: usize) -> Vec<Splat> {
        let mut dice = dice();
        let one = |i: usize| {
            let (u, v, red) = (dice() * 2.0, dice() * 2.0, i % 2 == 0);
            Splat {
                position: if red { Vec3::new(u, v, 0.0) } else { Vec3::new(0.0, v, u) },
                scale: Vec3::new(0.05 + dice() * 0.04, 0.05, 0.001),
                rotation: if red { Quat::IDENTITY } else { Quat::from_rotation_y(std::f32::consts::FRAC_PI_2) },
                color: if red { Vec3::new(0.9, 0.1, 0.1) } else { Vec3::new(0.1, 0.1, 0.9) },
                opacity: 0.4 + dice() * 0.4,
            }
        };
        (0..n).map(one).collect()
    }

    #[test]
    fn neighbours_are_the_nearest_ones() {
        let mut dice = dice();
        // With some in the same place, and all of them flat.
        let points: Vec<Vec3> = (0..700).map(|i| Vec3::new(dice(), (dice() * 20.0).floor(), if i % 3 == 0 { 0.0 } else { dice() })).collect();
        let tree = Neighbours::new(points.iter().copied());
        let mut found = vec![];
        for (i, p) in points.iter().enumerate() {
            tree.of(*p, i as u32, &mut found);
            let mut all: Vec<f32> = (0..points.len()).filter(|j| *j != i).map(|j| p.distance_squared(points[j])).collect();
            all.sort_by(f32::total_cmp);
            assert_eq!(found.iter().map(|f| f.0).collect::<Vec<_>>(), all[..NEAR]);
            assert!(found.iter().all(|f| f.1 != i as u32 && points[f.1 as usize].distance_squared(*p) == f.0));
        }
    }

    #[test]
    fn axes_give_the_shape_back() {
        for (turn, size) in [(Quat::from_xyzw(0.3, -0.5, 0.1, 0.8), Vec3::new(0.2, 0.001, 0.03)), (Quat::IDENTITY, Vec3::splat(0.1))] {
            let s = Splat { position: Vec3::X, scale: size, rotation: turn.normalize(), color: Vec3::ONE, opacity: 0.5 };
            let back = Blob::new(&s).splat();
            let (a, b) = (Blob::new(&s).shape, Blob::new(&back).shape);
            assert!((a - b).to_cols_array().iter().all(|d| d.abs() < 1e-7), "{a} {b}");
            assert!((back.opacity - 0.5).abs() < 1e-3 && back.rotation.is_normalized());
        }
    }

    #[test]
    fn merged_splats_cover_the_same_with_the_same_colours() {
        let full = corner(4000);
        let small = &full[..5];
        let all = levels(&[&full, small], &|_| true).unwrap();
        assert_eq!(all[0].iter().map(Vec::len).collect::<Vec<_>>(), [2000, 1000, 500]);
        assert_eq!(all[1].iter().map(Vec::len).collect::<Vec<_>>(), [2, 1, 1], "never empty");
        // Into the corner, from 1.8 m in front of both walls. White splats show how much of the light is taken.
        let half = std::f32::consts::FRAC_PI_8;
        let pose = Pose { pos: [1.8, 1.0, 1.8], rot: [0.0, half.sin(), 0.0, half.cos()] };
        let view = View { w: 120, h: 120, f: Vec2::splat(150.0), c: Vec2::splat(60.0), pose };
        let look = |l: &[Splat]| {
            let white: Vec<Splat> = l.iter().map(|s| Splat { color: Vec3::ONE, ..*s }).collect();
            let light = picture(&white, &view).iter().map(|p| p.x).sum::<f32>() / 14_400.0;
            (picture(l, &view), light)
        };
        let (before, light) = look(&full);
        assert!(light > 0.7, "the walls fill the picture: {light}");
        let error = |now: &[Vec3]| before.iter().zip(now).map(|(a, b)| a.distance_squared(*b)).sum::<f32>();
        let mut first = full.clone();
        first.sort_by(|a, b| b.importance().total_cmp(&a.importance()));
        for l in &all[0] {
            let (now, taken) = look(l);
            let (merged, left_out) = (error(&now), error(&look(&first[..l.len()]).0));
            assert!((taken / light - 1.0).abs() < 0.1, "as opaque as before: {light} {taken}");
            assert!(merged * 5.0 < left_out, "{} splats: {merged} instead of {left_out}", l.len());
            for s in l {
                assert!((0.0..=1.0).contains(&s.opacity) && s.position.min_element() > -0.01 && s.position.max_element() < 2.01);
                assert!(s.scale.min_element() < 0.012, "still flat: {}", s.scale);
                // Red and blue only mix where the walls meet.
                let red = s.color.x > 0.88;
                let blue = s.color.z > 0.88;
                assert!(red || blue || s.position.x.max(s.position.z) < 0.35, "{} at {}", s.color, s.position);
            }
        }
    }

    #[test]
    fn many_in_one_place_do_not_take_for_ever() {
        let same: Vec<Splat> = corner(30_000).iter().map(|s| Splat { position: Vec3::ONE, ..*s }).collect();
        let start = std::time::Instant::now();
        let all = levels(&[&same], &|_| true).unwrap();
        assert_eq!(all[0].iter().map(Vec::len).collect::<Vec<_>>(), [15_000, 7500, 3750]);
        assert!(start.elapsed().as_secs() < 5, "{:?}", start.elapsed()); // it was half a minute
    }

    #[test]
    fn says_when_it_is_cancelled_or_cannot_merge() {
        let full = corner(300);
        assert!(levels(&[&full], &|_| false).unwrap_err().to_string().contains("cancelled"));
        let far: Vec<Splat> = full.iter().map(|s| Splat { position: s.position * 1e25, ..*s }).collect();
        assert!(levels(&[&far], &|_| true).unwrap_err().to_string().contains("cannot be merged"));
    }
}
