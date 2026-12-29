//! The height of the floor where somebody walked, measured with the depth maps. The head tells it only roughly: it is
//! lower when somebody crouches, and a table below it is no floor. So surfaces that look up are collected below the head,
//! and the cheapest way through them is the floor.

use crate::recording::Recording;
use anyhow::{ensure, Context, Result};
use glam::Vec3;
use holo_format::{Manifest, Spawn};
use std::collections::{BTreeMap, HashMap};
use std::ops::Range;
use std::path::Path;

/// Edge of a column in which surfaces that look up are collected.
const COLUMN: f32 = 0.125;
/// Surfaces whose heights differ by less than this are one surface.
const BIN: f32 = 0.02;
/// Head above the floor: from kneeling to a very tall person.
const HEAD: Range<f32> = 0.4..2.1;
/// Floors this far apart are separate, so a gallery above a corridor works.
const APART: f32 = 0.9;
/// Climbing without a penalty, in metres of height for each metre walked.
const SLOPE: f32 = 1.0;
/// Cost of each metre by which the first measured floor is away from 0.
const START: f32 = 2.0;
/// How close to 0 a measured floor has to be to count as the floor the headset tracks from.
const ZERO: f32 = 0.35;

fn column(v: f32) -> i32 {
    (v / COLUMN).floor() as i32
}

fn median(v: &mut [f32]) -> f32 {
    v.sort_by(f32::total_cmp);
    v[v.len() / 2]
}

fn sideways(a: Vec3, b: Vec3) -> f32 {
    (a.x - b.x).hypot(a.z - b.z)
}

/// Surfaces that look up, by column: height and weight.
#[derive(Default)]
struct Columns(HashMap<(i32, i32), Vec<(f32, f32)>>);

impl Columns {
    fn add(&mut self, p: Vec3) {
        self.0.entry((column(p.x), column(p.z))).or_default().push((p.y, 1.0));
    }

    /// Flat places of the depth maps that face up. Unreadable maps are left out, the floor is guessed then.
    fn from_depth(rec: &Recording) -> Self {
        // Neighbours at this distance in pixels decide whether a place is flat; every second pixel is looked at.
        const SPAN: usize = 4;
        let mut all = Self::default();
        // There is one for about every other photo. If the sensor stopped early, the way without them would be worked out
        // from the few there are, which is worse than from the head alone.
        if rec.depths.len() * 4 < rec.images.len() {
            return all;
        }
        for d in &rec.depths {
            let Ok(depth) = rec.read_depth(d) else { continue };
            let (w, h) = (d.w as usize, d.h as usize);
            let [left, right, up, down] = d.tan;
            let (rot, pos) = (d.pose.rotation(), d.pose.position());
            let point = |x: usize, y: usize| {
                let z = depth[y * w + x] as f32 / 1000.0;
                (0.3..5.0).contains(&z).then(|| {
                    let (u, v) = ((x as f32 + 0.5) / w as f32, (y as f32 + 0.5) / h as f32);
                    Vec3::new((left + u * (right - left)) * z, (up + v * (down - up)) * z, -z)
                })
            };
            for y in (SPAN..h.saturating_sub(SPAN)).step_by(SPAN / 2) {
                for x in (SPAN..w.saturating_sub(SPAN)).step_by(SPAN / 2) {
                    let (Some(p), Some(l), Some(r), Some(u), Some(d)) =
                        (point(x, y), point(x - SPAN, y), point(x + SPAN, y), point(x, y - SPAN), point(x, y + SPAN))
                    else {
                        continue;
                    };
                    // The sensor is less exact the further away it measures.
                    let bend = 0.02 - 0.02 * p.z;
                    if (l.z + r.z - 2.0 * p.z).abs() > bend || (u.z + d.z - 2.0 * p.z).abs() > bend {
                        continue;
                    }
                    let normal = rot * (d - u).cross(r - l).normalize_or_zero();
                    if normal.y > 0.9 {
                        all.add(pos + rot * p);
                    }
                }
            }
        }
        all
    }

    fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    /// Distinct heights within `reach` of a place and inside `range`, each with its weight, from below.
    fn peaks(&self, x: f32, z: f32, reach: f32, range: Range<f32>) -> Vec<(f32, f32)> {
        let n = ((range.end - range.start) / BIN).ceil().max(1.0) as usize;
        let mut bins = vec![0.0f32; n];
        let mut points = vec![];
        let k = (reach / COLUMN).ceil() as i32;
        for cx in column(x) - k..=column(x) + k {
            for cz in column(z) - k..=column(z) + k {
                let (dx, dz) = ((cx as f32 + 0.5) * COLUMN - x, (cz as f32 + 0.5) * COLUMN - z);
                if dx.hypot(dz) > reach + 0.03 {
                    continue;
                }
                for &(y, w) in self.0.get(&(cx, cz)).into_iter().flatten().filter(|p| range.contains(&p.0)) {
                    bins[(((y - range.start) / BIN) as usize).min(n - 1)] += w;
                    points.push((y, w));
                }
            }
        }
        // A peak is a bin that is not smaller than the one below and larger than the one above, with two bins each side.
        let smooth: Vec<f32> = (0..n).map(|i| bins[i.saturating_sub(2)..(i + 3).min(n)].iter().sum()).collect();
        let mut out = vec![];
        for i in 0..n {
            if smooth[i] <= 0.0 || (i > 0 && smooth[i - 1] > smooth[i]) || (i + 1 < n && smooth[i + 1] >= smooth[i]) {
                continue;
            }
            let mid = range.start + (i as f32 + 0.5) * BIN;
            let (sum, weight) = points.iter().filter(|p| (p.0 - mid).abs() < 0.06).fold((0.0, 0.0), |a, p| {
                (a.0 + p.0 * p.1, a.1 + p.1)
            });
            out.push((sum / weight, smooth[i]));
        }
        out
    }
}

/// The floor when there are no depth maps: 0, as the headset tracks from there, until the head is at another height than
/// usual for long, or by most of a storey. A crouch or sitting down must not move it.
fn without_depth(heads: &[Vec3], tall: f32) -> Vec<f32> {
    // How far off the usual height counts, and for how many photos in a row: a storey for a short time, much less for long.
    const CHANGES: [(f32, usize); 2] = [(1.5, 10), (0.8, 300)];
    let mut out = vec![0.0f32; heads.len()];
    let mut floor = 0.0;
    let mut since: [Option<usize>; 2] = [None; 2];
    for i in 0..heads.len() {
        let off = (heads[i].y - floor - tall).abs();
        let mut change = None;
        for (k, (most, long)) in CHANGES.iter().enumerate() {
            since[k] = if off > *most { since[k].or(Some(i)) } else { None };
            if let Some(from) = since[k].filter(|from| i + 1 - from >= *long) {
                change = Some(from);
                break;
            }
        }
        if let Some(from) = change {
            let mut all: Vec<f32> = heads[from..=i].iter().map(|p| p.y - tall).collect();
            floor = median(&mut all);
            out[from..i].fill(floor);
            since = [None; 2];
        }
        out[i] = floor;
    }
    out
}

/// The floor below each photo. Of all surfaces below the head it takes those that somebody can have walked on one after
/// the other, so a table that the head was above does not count.
fn under_photos(rec: &Recording, columns: &Columns) -> Vec<f32> {
    // How much of a photo's strongest surface another one needs, and how many measurements at least.
    const SHARE: f32 = 0.15;
    const LEAST: f32 = 20.0;
    let heads: Vec<Vec3> = rec.images.iter().map(|f| f.pose.position()).collect();
    let mut measured: Vec<Vec<(f32, f32)>> = heads
        .iter()
        .map(|p| {
            let mut list = columns.peaks(p.x, p.z, 0.2, p.y - HEAD.end..p.y - HEAD.start);
            let most = list.iter().map(|l| l.1).fold(0.0, f32::max);
            list.retain(|l| l.1 >= LEAST && l.1 >= SHARE * most);
            list.iter_mut().for_each(|l| l.1 /= most);
            list
        })
        .collect();
    // The headset tracks from the floor, so the head at the start is the usual height above it, standing or sitting. Most
    // recordings start sitting, though, so the height of the head above the lowest surface that was measured counts as
    // well, and the larger one is the usual height. It is not taken from 0, since the head is high upstairs.
    let mut start: Vec<f32> = heads.iter().take(10).map(|p| p.y).collect();
    let mut above: Vec<f32> = measured.iter().zip(&heads).filter_map(|(l, p)| Some(p.y - l.first()?.0)).collect();
    if above.is_empty() {
        above = heads.iter().map(|p| p.y).collect();
    }
    above.sort_by(f32::total_cmp);
    let tall = median(&mut start).max(above[above.len() * 3 / 4]).clamp(0.8, 2.0);
    if columns.is_empty() {
        return without_depth(&heads, tall);
    }
    // The recording begins at the floor the headset tracks from, so 0 is a candidate close to the first photo that has a
    // measurement; somebody who sits at a desk sees no floor. If a floor was measured within `ZERO` of 0, the tracking is
    // off by that much and the measured height is the candidate instead, so that there is no step between them.
    if let Some(first) = (0..heads.len()).find(|i| !measured[*i].is_empty()) {
        let close: Vec<usize> = (0..heads.len()).filter(|i| sideways(heads[*i], heads[first]) < 0.8).collect();
        let mut near: Vec<f32> = close.iter().flat_map(|i| &measured[*i]).map(|m| m.0).filter(|y| y.abs() < ZERO).collect();
        let zero = if near.is_empty() { 0.0 } else { median(&mut near) };
        for i in close.into_iter().filter(|i| HEAD.contains(&(heads[*i].y - zero))) {
            if measured[i].iter().all(|m| (m.0 - zero).abs() > 0.06) {
                measured[i].push((zero, 1.0));
            }
        }
    }
    // Where only a table was measured below the head, the floor from close by on the way counts as well, at no weight.
    let spread = measured.clone();
    for i in 0..measured.len() {
        for j in i.saturating_sub(40)..(i + 41).min(spread.len()) {
            if sideways(heads[i], heads[j]) > 0.8 {
                continue;
            }
            for l in &spread[j] {
                if HEAD.contains(&(heads[i].y - l.0)) && measured[i].iter().all(|m| (m.0 - l.0).abs() > 0.06) {
                    measured[i].push((l.0, 0.0));
                }
            }
        }
    }

    // The cheapest way through all photos that have a measurement: a surface with much weight and at the usual height
    // below the head costs little, a jump higher than somebody can climb costs a lot.
    let known: Vec<usize> = (0..heads.len()).filter(|i| !measured[*i].is_empty()).collect();
    let mut cost: Vec<Vec<(f32, usize)>> = vec![];
    for (n, &i) in known.iter().enumerate() {
        let own = |l: &(f32, f32)| 0.3 * (1.0 - l.1) + 0.3 * (heads[i].y - l.0 - tall).abs();
        let row = measured[i]
            .iter()
            .map(|l| {
                let Some(&j) = n.checked_sub(1).map(|n| &known[n]) else { return (own(l) + START * l.0.abs(), 0) };
                let walked = sideways(heads[i], heads[j]);
                let from = measured[j].iter().zip(&cost[n - 1]).enumerate().map(|(k, (m, c))| {
                    let rise = (l.0 - m.0).abs();
                    (c.0 + 10.0 * (rise - SLOPE * walked - 0.2).max(0.0) + rise, k)
                });
                let from = from.min_by(|a, b| a.0.total_cmp(&b.0)).unwrap();
                (from.0 + own(l), from.1)
            })
            .collect();
        cost.push(row);
    }
    let mut out = vec![f32::NAN; heads.len()];
    if let Some(last) = cost.last() {
        let mut k = (0..last.len()).min_by(|a, b| last[*a].0.total_cmp(&last[*b].0)).unwrap();
        for n in (0..known.len()).rev() {
            out[known[n]] = measured[known[n]][k].0;
            k = cost[n][k].1;
        }
    }
    // Between measurements the floor is on a line from one to the next, if they are close; otherwise the head decides.
    for i in 0..out.len() {
        if !out[i].is_nan() {
            continue;
        }
        let a = (0..i).rev().find(|j| !out[*j].is_nan());
        let b = known.iter().copied().find(|j| *j > i);
        out[i] = match (a, b) {
            (Some(j), Some(k)) if k - i < 20 => out[j] + (out[k] - out[j]) / (k - j) as f32 * (i - j) as f32,
            // Sitting down or crouching does not move the floor.
            _ => {
                let kept = a.map_or(0.0, |j| out[j]);
                if HEAD.contains(&(heads[i].y - kept)) { kept } else { heads[i].y - tall }
            }
        };
    }
    // One wrong photo among its neighbours makes no step.
    let all = out.clone();
    for i in 0..out.len() {
        out[i] = median(&mut all[i.saturating_sub(2)..(i + 3).min(all.len())].to_vec());
    }
    out
}

/// Cells within half a metre of the way. Where the way crossed a place at heights more than `APART` apart, each height
/// has its own cell, and each takes the height of the photo that was closest.
fn cells(rec: &Recording, floors: &[f32], columns: &Columns, cell: f32) -> Vec<[f32; 3]> {
    // Beside a railing the depth maps see the floor far below and nothing at this height.
    const FAR_BELOW: f32 = 20.0;
    const AT_HEIGHT: f32 = 3.0;
    let r = (0.5 / cell).round() as i32;
    let mut all: BTreeMap<(i32, i32), Vec<(f32, f32)>> = BTreeMap::new();
    for (f, &y) in rec.images.iter().zip(floors) {
        let p = f.pose.position();
        let (cx, cz) = ((p.x / cell).floor() as i32, (p.z / cell).floor() as i32);
        for dx in -r..=r {
            for dz in -r..=r {
                if dx * dx + dz * dz > r * r {
                    continue;
                }
                let k = (cx + dx, cz + dz);
                let far = ((k.0 as f32 + 0.5) * cell - p.x).hypot((k.1 as f32 + 0.5) * cell - p.z);
                let list = all.entry(k).or_default();
                match list.iter_mut().find(|l| (l.1 - y).abs() < APART) {
                    Some(l) => {
                        if far < l.0 {
                            *l = (far, y)
                        }
                    }
                    None => list.push((far, y)),
                }
            }
        }
    }
    let mut out = vec![];
    for ((x, z), list) in all {
        let (x, z) = ((x as f32 + 0.5) * cell, (z as f32 + 0.5) * cell);
        for (_, y) in list {
            if !columns.is_empty() {
                let weight = |a: f32, b: f32| columns.peaks(x, z, 0.12, a..b).iter().map(|p| p.1).sum::<f32>();
                if weight(y - 4.0, y - 0.5) > FAR_BELOW && weight(y - 0.3, y + 0.3) < AT_HEIGHT
                    && weight(y + 0.3, y + 1.2) < AT_HEIGHT
                {
                    continue;
                }
            }
            out.push([x, y, z]);
        }
    }
    out
}

/// Gives each large flat floor one height, so that noise makes no steps; older apps find hardly any place to go
/// otherwise. Floors within a few centimetres of 0 are exactly 0, where the headset tracks from. All heights are
/// rounded to 1 cm.
fn level(cells: &mut [[f32; 3]]) {
    const LARGE: usize = 32;
    let mut open: Vec<usize> = (0..cells.len()).collect();
    loop {
        // The height around which most open cells lie within 5 cm, counted in bins of 1 cm.
        let mut bins: BTreeMap<i32, usize> = BTreeMap::new();
        for &i in &open {
            *bins.entry((cells[i][1] * 100.0).round() as i32).or_default() += 1;
        }
        let near = |b: i32| bins.range(b - 4..=b + 4).map(|(_, n)| n).sum::<usize>();
        let Some((count, mid)) = bins.keys().map(|b| (near(*b), *b as f32 / 100.0)).max_by_key(|c| c.0) else { break };
        if count < LARGE {
            break;
        }
        let mut same: Vec<f32> = open.iter().map(|i| cells[*i][1]).filter(|y| (y - mid).abs() < 0.05).collect();
        let height = median(&mut same);
        let height = if height.abs() < 0.05 { 0.0 } else { height };
        open.retain(|i| {
            let same = (cells[*i][1] - mid).abs() < 0.05;
            if same {
                cells[*i][1] = height;
            }
            !same
        });
    }
    cells.iter_mut().for_each(|c| c[1] = (c[1] * 100.0).round() / 100.0);
}

/// The cells where the person walked and where the scan starts, with the height of the floor.
pub fn walkable(rec: &Recording, cell: f32) -> (Vec<[f32; 3]>, Spawn) {
    let columns = Columns::from_depth(rec);
    let floors = under_photos(rec, &columns);
    let mut list = cells(rec, &floors, &columns, cell);
    level(&mut list);
    let first = &rec.images[0].pose;
    let (p, look) = (first.position(), first.rotation() * Vec3::NEG_Z);
    // The start is on the cell closest to the first photo at its floor, so it has the same height after levelling.
    let at = Vec3::new(p.x, floors[0], p.z);
    let y = list.iter().map(|c| Vec3::from(*c)).min_by(|a, b| a.distance(at).total_cmp(&b.distance(at))).map_or(floors[0], |c| c.y);
    (list, Spawn { position: [p.x, y, p.z], yaw: (-look.x).atan2(-look.z) })
}

/// Works out the floor again for a finished scan whose recording is still there, and replaces only the cells and the start
/// in its manifest. Without a usable recording the manifest stays as it was.
pub fn again(recording: &Path, manifest: &mut Manifest) -> Result<()> {
    let rec = Recording::load(recording).with_context(|| format!("cannot use the recording {}", recording.display()))?;
    ensure!(manifest.walk_cell.is_finite() && manifest.walk_cell >= 0.05, "the scan has no usable cell size");
    let (walkable, spawn) = walkable(&rec, manifest.walk_cell);
    ensure!(!walkable.is_empty(), "no floor could be worked out from the recording");
    manifest.walkable = walkable;
    manifest.spawn = spawn;
    Ok(())
}
