//! Finds out what is wrong in the depth maps. Beyond about 1.5 m the sensor likes to invent bare walls: smooth, large
//! and up to more than a metre in front of the real one. From other places it looks right through them. So the depth
//! maps vote on each other, and what most of them contradict counts as not measured.

use crate::draw::{on_all_cores, View};
use crate::recording::{DepthFrame, Recording};
use anyhow::{ensure, Result};
use glam::{Vec2, Vec3};
use std::sync::Mutex;

/// Metres. Closer and farther away the sensor is unreliable.
const RANGE: std::ops::Range<f32> = 0.3..6.5;
/// Metres that two measurements of the same surface are apart at most, at the sensor and more for each metre of
/// distance.
const SAME: f32 = 0.08;
const SAME_PER_METRE: f32 = 0.05;
/// Depth maps taken shortly after each other show the same invented wall.
const APART_NS: u64 = 1_500_000_000;
/// Votes it takes against a square, and squares on each side whose votes count as well. Invented walls are large.
const LEAST: u32 = 10;
const AROUND: usize = 2;
/// Without the worst ones, the votes on the others are clearer.
const ROUNDS: usize = 2;
/// Others that each depth map is compared with at most.
const OTHERS: usize = 500;

/// Metres measured at a pixel, if the surface there is smooth. Edges are measured badly.
fn smooth(d: &DepthFrame, depth: &[u16], at: usize) -> Option<f32> {
    const R: usize = 3;
    let (w, h) = (d.w as usize, d.h as usize);
    let (x, y) = (at % w, at / w);
    if x < R || y < R || x + R >= w || y + R >= h {
        return None;
    }
    let z = |at: usize| depth.get(at).map(|mm| *mm as f32 / 1000.0).filter(|z| RANGE.contains(z));
    let here = z(at)?;
    let bend = |a: usize, b: usize| Some((z(a)? + z(b)? - 2.0 * here).abs());
    (bend(at - R, at + R)?.max(bend(at - R * w, at + R * w)?) < 0.03 + 0.01 * here).then_some(here)
}

/// Which squares of a depth map are contradicted by more of the others than confirm them.
fn contradicted(rec: &Recording, maps: &[Vec<u16>], of: usize) -> Vec<bool> {
    let (d, side) = (&rec.depths[of], DepthFrame::SQUARE);
    let (w, h) = (d.w.div_ceil(side) as usize, d.h.div_ceil(side) as usize);
    let view = View::depth(d, d.w, d.h);
    let middle = |square: usize| {
        let (x, y) = ((square % w) as u32 * side + side / 2, (square / w) as u32 * side + side / 2);
        let z = *maps[of].get((y * d.w + x) as usize)? as f32 / 1000.0;
        (x < d.w && RANGE.contains(&z)).then(|| (square, view.point(Vec2::new(x as f32, y as f32) + 0.5, z)))
    };
    let middles: Vec<(usize, Vec3)> = (0..w * h).filter_map(middle).collect();
    let mut votes = vec![(0u32, 0u32); w * h];
    let every = maps.len().div_ceil(OTHERS);
    for (other, depth) in rec.depths.iter().zip(maps).skip(of % every).step_by(every) {
        if other.t_ns.abs_diff(d.t_ns) < APART_NS {
            continue;
        }
        let there = View::depth(other, other.w, other.h);
        for ((square, _), seen) in middles.iter().zip(there.points(middles.iter().map(|m| m.1))) {
            let Some((z, measured)) = seen.and_then(|(at, z)| Some((z, smooth(other, depth, at)?))) else { continue };
            let limit = SAME + SAME_PER_METRE * z;
            if (measured - z).abs() < limit {
                votes[*square].0 += 1;
            } else if measured > z + 1.5 * limit {
                votes[*square].1 += 1;
            }
        }
    }
    let sum = |square: usize| {
        let (x, y) = (square % w, square / w);
        let rows = votes.chunks(w).take(y + AROUND + 1).skip(y.saturating_sub(AROUND));
        let all = rows.flat_map(|row| &row[x.saturating_sub(AROUND)..(x + AROUND + 1).min(w)]);
        all.fold((0, 0), |sum, v| (sum.0 + v.0, sum.1 + v.1))
    };
    (0..w * h).map(sum).map(|(confirmed, denied)| denied >= LEAST && denied > confirmed).collect()
}

/// Sets `wrong` of every depth map. Returns the share of the measurements that this throws out.
pub fn check(rec: &mut Recording, mut go_on: impl FnMut(f32) -> Result<()>) -> Result<f32> {
    ensure!(rec.depths.len() > 2, "there are too few depth maps to compare");
    // A broken depth map costs its votes, not the scan.
    let read = |rec: &Recording| rec.depths.iter().map(|d| rec.read_depth(d).unwrap_or_default()).collect::<Vec<_>>();
    let measured = |maps: &[Vec<u16>]| maps.iter().flatten().filter(|z| **z > 0).count() as f32;
    let mut maps = read(rec);
    let all = measured(&maps);
    // In parts, so that it can be stopped in between.
    let part = 64;
    let parts = rec.depths.len().div_ceil(part) * ROUNDS;
    for round in 0..ROUNDS {
        let wrong = Mutex::new(vec![vec![]; rec.depths.len()]);
        for first in (0..rec.depths.len()).step_by(part) {
            go_on((first / part + round * parts / ROUNDS) as f32 / parts as f32)?;
            on_all_cores(part.min(rec.depths.len() - first), |i| {
                let new = contradicted(rec, &maps, first + i);
                wrong.lock().unwrap()[first + i] = new;
            });
        }
        for (d, new) in rec.depths.iter_mut().zip(wrong.into_inner().unwrap()) {
            d.wrong.resize(new.len(), false);
            d.wrong.iter_mut().zip(new).for_each(|(wrong, new)| *wrong |= new);
        }
        maps = read(rec);
    }
    Ok(1.0 - measured(&maps) / all.max(1.0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clean::tests::wall;

    /// The middle row of each depth map.
    fn rows(rec: &Recording) -> Vec<Vec<u16>> {
        rec.depths.iter().map(|d| rec.read_depth(d).unwrap()[40 * 80..41 * 80].to_vec()).collect()
    }

    #[test]
    fn invented_walls_are_found() {
        // The wall is 3 m away. In five of eight depth maps the left side of the sensor says 1.8 m, but those five were
        // taken at the same moment, so they do not confirm each other.
        let mut rec = wall("invented", 8, |i, x, _| if i < 5 && x < 40 { 1800 } else { 3000 });
        rec.0.depths.iter_mut().take(5).for_each(|d| d.t_ns = 0);
        let gone = check(&mut rec.0, |_| Ok(())).unwrap();
        assert!((0.15..0.32).contains(&gone), "{gone}");
        for (i, row) in rows(&rec.0).iter().enumerate() {
            // None of the others looks at the outermost part.
            assert!(row[16..28].iter().all(|z| *z == if i < 5 { 0 } else { 3000 }), "map {i}: {row:?}");
            assert!(row[52..].iter().all(|z| *z == 3000), "map {i}: {row:?}");
        }
    }

    #[test]
    fn doubts_keep_a_measurement() {
        let mut agreed = wall("agreed", 6, |_, _, _| 3000);
        assert_eq!(check(&mut agreed.0, |_| Ok(())).unwrap(), 0.0);
        let mut most = wall("most", 9, |i, _, _| if i < 7 { 1800 } else { 3000 });
        check(&mut most.0, |_| Ok(())).unwrap();
        assert!(rows(&most.0)[..7].iter().all(|row| row[25..55].iter().all(|z| *z == 1800)), "seven of nine agree");
        most.0.depths[0].file = "depth/missing.bin".into();
        assert!(check(&mut most.0, |_| Ok(())).is_ok(), "a missing depth map is no error");
        let stopped = check(&mut most.0, |_| anyhow::bail!("cancelled"));
        assert!(stopped.is_err_and(|e| e.to_string() == "cancelled"));
    }
}
