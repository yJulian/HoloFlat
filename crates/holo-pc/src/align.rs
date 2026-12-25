//! Removes the drift of the headset tracking. On long walks the headset misjudges its position by
//! some centimetres, so photos of the same place no longer fit together and the result smears.
//! Depth maps that see the same surfaces are laid on top of each other here, all at once, while
//! the tracking keeps its say over short times and gravity over the horizon.

use crate::recording::{DepthFrame, Pose, Recording};
use anyhow::Result;
use glam::{DQuat, DVec3, Quat, Vec3};
use std::collections::BTreeMap;

const NEAR: f64 = 0.4;
const FAR: f64 = 4.0; // the sensor gets too coarse beyond
const SAMPLES: usize = 500;
const ROUNDS: usize = 24;
/// Points of one pair are not independent of each other; they count like this many.
const PAIR_WEIGHT: f64 = 30.0;
/// Uncertainty of the tracking after one second, growing with the square root of time.
const DRIFT_ROT: f64 = 0.002;
const DRIFT_POS: f64 = 0.008;
/// Tilt is measured against gravity and does not drift.
const TILT: f64 = 0.003;

pub struct Report {
    pub pairs: usize,
    /// Median distance between surfaces seen at different times, in metres.
    pub before: f64,
    pub after: f64,
    pub largest_shift: f64,
}

struct Node {
    t_ns: i64,
    rot: DQuat,
    pos: DVec3,
    start: (DQuat, DVec3),
    w: usize,
    h: usize,
    tan: [f64; 4],
    depth: Vec<u16>,
    /// Points and normals in the frame of the sensor.
    samples: Vec<(DVec3, DVec3)>,
}

impl Node {
    fn new(f: &DepthFrame, depth: Vec<u16>) -> Self {
        let (rot, pos) = (f.pose.rotation().as_dquat().normalize(), f.pose.position().as_dvec3());
        let mut n = Node {
            t_ns: f.t_ns,
            rot,
            pos,
            start: (rot, pos),
            w: f.w as usize,
            h: f.h as usize,
            tan: f.tan.map(f64::from),
            depth,
            samples: vec![],
        };
        // An even grid, so small textured things do not outweigh walls.
        let step = ((n.w * n.h) as f64 / (SAMPLES * 2) as f64).sqrt().max(1.0) as usize;
        for y in (step / 2..n.h).step_by(step) {
            for x in (step / 2..n.w).step_by(step) {
                n.samples.extend(n.surface(x, y));
            }
        }
        n
    }

    fn point(&self, x: usize, y: usize) -> Option<DVec3> {
        let z = *self.depth.get(y * self.w + x)? as f64 / 1000.0;
        if x >= self.w || !(NEAR..=FAR).contains(&z) {
            return None;
        }
        let [l, r, u, d] = self.tan;
        let tx = l + (x as f64 + 0.5) / self.w as f64 * (r - l);
        let ty = u + (y as f64 + 0.5) / self.h as f64 * (d - u);
        Some(DVec3::new(tx * z, ty * z, -z))
    }

    /// Point and normal, or None at the edge of an object.
    fn surface(&self, x: usize, y: usize) -> Option<(DVec3, DVec3)> {
        const R: usize = 4;
        if x < R || y < R {
            return None;
        }
        let p = self.point(x, y)?;
        let (a, b) = (self.point(x - R, y)?, self.point(x + R, y)?);
        let (c, d) = (self.point(x, y - R)?, self.point(x, y + R)?);
        let flat = 0.02 + 0.02 * -p.z;
        if ((a + b) / 2.0 - p).length() > flat || ((c + d) / 2.0 - p).length() > flat {
            return None;
        }
        let n = (d - c).cross(b - a).normalize_or_zero();
        // Surfaces seen at a grazing angle are measured badly.
        (n.dot(-p.normalize()) > 0.3).then_some((p, n))
    }

    fn pixel(&self, p: DVec3) -> Option<(usize, usize)> {
        if p.z > -NEAR {
            return None;
        }
        let [l, r, u, d] = self.tan;
        let x = (p.x / -p.z - l) / (r - l) * self.w as f64;
        let y = (p.y / -p.z - u) / (d - u) * self.h as f64;
        (x >= 0.0 && y >= 0.0 && x < self.w as f64 && y < self.h as f64).then_some((x as usize, y as usize))
    }

    fn to_world(&self, p: DVec3) -> DVec3 {
        self.rot * p + self.pos
    }

    /// Turn and shift against the tracking.
    fn change(&self) -> (DVec3, DVec3) {
        ((self.rot * self.start.0.inverse()).normalize().to_scaled_axis(), self.pos - self.start.1)
    }
}

/// Matching surface points: world position, normal there, and signed distance.
fn matches(a: &Node, b: &Node, reach: f64, every: usize) -> Vec<(DVec3, DVec3, f64)> {
    let back = b.rot.inverse();
    a.samples
        .iter()
        .step_by(every)
        .filter_map(|&(p, n)| {
            let world = a.to_world(p);
            let (x, y) = b.pixel(back * (world - b.pos))?;
            let (q, m) = b.surface(x, y)?;
            let (q, m) = (b.to_world(q), b.rot * m);
            let gap = world - q;
            (gap.length() < reach && m.dot(a.rot * n) > 0.8).then(|| (world, m, m.dot(gap)))
        })
        .collect()
}

type Vec6 = [f64; 6];
type Mat6 = [Vec6; 6];

/// Sparse symmetric system with one 6x6 block per pair of nodes.
struct System {
    diag: Vec<Mat6>,
    off: BTreeMap<(usize, usize), Mat6>,
    rhs: Vec<Vec6>,
}

impl System {
    fn new(n: usize) -> Self {
        System { diag: vec![[[0.0; 6]; 6]; n], off: BTreeMap::new(), rhs: vec![[0.0; 6]; n] }
    }

    /// Adds weight * (ja * da + jb * db + e)^2.
    fn add(&mut self, a: usize, ja: Vec6, b: usize, jb: Vec6, e: f64, weight: f64) {
        debug_assert!(a < b);
        let off = self.off.entry((a, b)).or_insert([[0.0; 6]; 6]);
        for r in 0..6 {
            for c in 0..6 {
                self.diag[a][r][c] += weight * ja[r] * ja[c];
                self.diag[b][r][c] += weight * jb[r] * jb[c];
                off[r][c] += weight * ja[r] * jb[c];
            }
            self.rhs[a][r] -= weight * ja[r] * e;
            self.rhs[b][r] -= weight * jb[r] * e;
        }
    }

    fn add_one(&mut self, a: usize, row: usize, e: f64, weight: f64) {
        self.diag[a][row][row] += weight;
        self.rhs[a][row] -= weight * e;
    }

    fn times(&self, x: &[Vec6]) -> Vec<Vec6> {
        let mut y: Vec<Vec6> = self.diag.iter().zip(x).map(|(m, v)| mul(m, v)).collect();
        for (&(a, b), m) in &self.off {
            for r in 0..6 {
                for c in 0..6 {
                    y[a][r] += m[r][c] * x[b][c];
                    y[b][c] += m[r][c] * x[a][r];
                }
            }
        }
        y
    }

    /// Conjugate gradients, preconditioned with the inverted diagonal blocks.
    fn solve(&self) -> Vec<Vec6> {
        let pre: Vec<Mat6> = self.diag.iter().map(invert).collect();
        let apply = |r: &[Vec6]| -> Vec<Vec6> { pre.iter().zip(r).map(|(m, v)| mul(m, v)).collect() };
        let mut x = vec![[0.0; 6]; self.diag.len()];
        let mut r = self.rhs.clone();
        let mut z = apply(&r);
        let mut p = z.clone();
        let mut rz = dot(&r, &z);
        let stop = rz * 1e-12;
        for _ in 0..500 {
            if rz <= stop || rz <= 0.0 {
                break;
            }
            let ap = self.times(&p);
            let alpha = rz / dot(&p, &ap);
            axpy(&mut x, alpha, &p);
            axpy(&mut r, -alpha, &ap);
            z = apply(&r);
            let next = dot(&r, &z);
            let beta = next / rz;
            rz = next;
            p.iter_mut().zip(&z).for_each(|(p, z)| (0..6).for_each(|i| p[i] = z[i] + beta * p[i]));
        }
        x
    }
}

fn mul(m: &Mat6, v: &Vec6) -> Vec6 {
    std::array::from_fn(|r| (0..6).map(|c| m[r][c] * v[c]).sum())
}

fn dot(a: &[Vec6], b: &[Vec6]) -> f64 {
    a.iter().flatten().zip(b.iter().flatten()).map(|(a, b)| a * b).sum()
}

fn axpy(x: &mut [Vec6], k: f64, y: &[Vec6]) {
    x.iter_mut().flatten().zip(y.iter().flatten()).for_each(|(x, y)| *x += k * y);
}

/// Gauss-Jordan; the blocks are positive definite, so no pivoting is needed.
fn invert(m: &Mat6) -> Mat6 {
    let mut a = *m;
    let mut out: Mat6 = std::array::from_fn(|r| std::array::from_fn(|c| (r == c) as u8 as f64));
    for i in 0..6 {
        let d = 1.0 / (a[i][i] + 1e-12);
        for c in 0..6 {
            a[i][c] *= d;
            out[i][c] *= d;
        }
        for r in (0..6).filter(|r| *r != i) {
            let f = a[r][i];
            for c in 0..6 {
                a[r][c] -= f * a[i][c];
                out[r][c] -= f * out[i][c];
            }
        }
    }
    out
}

/// Pairs that see the same surfaces. Few neighbours in time, more from later returns, since
/// only those show the drift.
fn find_pairs(nodes: &[Node]) -> Vec<(usize, usize)> {
    let mut pairs = vec![];
    for b in 1..nodes.len() {
        let (mut close, mut far) = (vec![], vec![]);
        for a in 0..b {
            if nodes[a].pos.distance(nodes[b].pos) > FAR {
                continue;
            }
            let every = 5;
            let n = matches(&nodes[a], &nodes[b], 0.35, every).len();
            if n * every * 5 > nodes[a].samples.len().max(SAMPLES / 2) {
                let late = nodes[b].t_ns - nodes[a].t_ns > 8_000_000_000;
                if late { &mut far } else { &mut close }.push((n, a));
            }
        }
        for (list, most) in [(&mut close, 6), (&mut far, 16)] {
            list.sort_by_key(|p| std::cmp::Reverse(p.0));
            pairs.extend(list.iter().take(most).map(|p| (p.1, b)));
        }
    }
    pairs
}

fn row(m: DVec3, arm: DVec3, sign: f64) -> Vec6 {
    let r = arm.cross(m) * sign;
    let m = m * sign;
    [r.x, r.y, r.z, m.x, m.y, m.z]
}

fn disagreement(nodes: &[Node], pairs: &[(usize, usize)]) -> f64 {
    let mut all: Vec<f64> = pairs
        .iter()
        .filter(|(a, b)| nodes[*b].t_ns - nodes[*a].t_ns > 8_000_000_000)
        .flat_map(|&(a, b)| matches(&nodes[a], &nodes[b], 0.35, 3).into_iter().map(|m| m.2.abs()))
        .collect();
    if all.is_empty() {
        return 0.0;
    }
    let mid = all.len() / 2;
    *all.select_nth_unstable_by(mid, f64::total_cmp).1
}

/// Corrects all poses of the recording in place.
pub fn align(rec: &mut Recording, mut go_on: impl FnMut(f32) -> Result<()>) -> Result<Report> {
    let mut nodes = vec![];
    for f in &rec.depths {
        nodes.push(Node::new(f, rec.read_depth(f)?));
    }
    if nodes.len() < 2 {
        return Ok(Report { pairs: 0, before: 0.0, after: 0.0, largest_shift: 0.0 });
    }
    let mut pairs = find_pairs(&nodes);
    let first = pairs.clone();
    let before = disagreement(&nodes, &first);
    for round in 0..ROUNDS {
        go_on(round as f32 / ROUNDS as f32)?;
        if round == 8 || round == 16 {
            pairs = find_pairs(&nodes); // better poses reveal better pairs
        }
        // Wide at first to catch the drift, then narrow to be exact.
        let reach = (0.35 * 0.86f64.powi(round as i32)).max(0.06);
        let mut s = System::new(nodes.len());
        for &(a, b) in &pairs {
            let (na, nb) = (&nodes[a], &nodes[b]);
            let found = matches(na, nb, reach, 1);
            if found.len() < 40 {
                continue;
            }
            let share = PAIR_WEIGHT / found.len() as f64;
            for (p, m, e) in found {
                let z = p.distance(nb.pos);
                let sigma = 0.008 + 0.004 * z * z;
                let robust = 1.0 / (1.0 + (e / (sigma * 2.0)).powi(2)).powi(2);
                s.add(a, row(m, p - na.pos, 1.0), b, row(m, p - nb.pos, -1.0), e, share * robust / (sigma * sigma));
            }
        }
        for a in 0..nodes.len() - 1 {
            let (na, nb) = (&nodes[a], &nodes[a + 1]);
            let dt = ((nb.t_ns - na.t_ns) as f64 / 1e9).max(0.05);
            let ((ra, pa), (rb, pb)) = (na.change(), nb.change());
            // Turning one node also carries the next one along.
            let arm = nb.pos - na.pos;
            let shift = pb - pa - ra.cross(arm);
            for i in 0..3 {
                let mut unit = DVec3::ZERO;
                unit[i] = 1.0;
                let (mut ja, mut jb) = ([0.0; 6], [0.0; 6]);
                (ja[i], jb[i]) = (-1.0, 1.0);
                s.add(a, ja, a + 1, jb, rb[i] - ra[i], 1.0 / (DRIFT_ROT * DRIFT_ROT * dt));
                let turn = -arm.cross(unit);
                let ja = [turn.x, turn.y, turn.z, -unit.x, -unit.y, -unit.z];
                let jb = [0.0, 0.0, 0.0, unit.x, unit.y, unit.z];
                s.add(a, ja, a + 1, jb, shift[i], 1.0 / (DRIFT_POS * DRIFT_POS * dt));
            }
        }
        for (i, n) in nodes.iter().enumerate() {
            let turn = n.change().0;
            s.add_one(i, 0, turn.x, 1.0 / (TILT * TILT));
            s.add_one(i, 2, turn.z, 1.0 / (TILT * TILT));
        }
        for r in 0..6 {
            s.add_one(0, r, 0.0, 1e10); // the first pose defines the coordinate system
        }
        for (n, d) in nodes.iter_mut().zip(s.solve()) {
            n.rot = (DQuat::from_scaled_axis(DVec3::new(d[0], d[1], d[2])) * n.rot).normalize();
            n.pos += DVec3::new(d[3], d[4], d[5]);
        }
    }
    let after = disagreement(&nodes, &first);
    let largest_shift = nodes.iter().map(|n| n.change().1.length()).fold(0.0, f64::max);
    for f in &mut rec.images {
        f.pose = corrected(&nodes, f.t_ns, &f.pose);
    }
    for f in &mut rec.depths {
        f.pose = corrected(&nodes, f.t_ns, &f.pose);
    }
    Ok(Report { pairs: first.len(), before, after, largest_shift })
}

/// Applies the correction of the depth maps taken right before and after.
fn corrected(nodes: &[Node], t_ns: i64, pose: &Pose) -> Pose {
    let i = nodes.partition_point(|n| n.t_ns <= t_ns);
    let (a, b) = (&nodes[i.saturating_sub(1)], &nodes[i.min(nodes.len() - 1)]);
    let k = if a.t_ns == b.t_ns { 0.0 } else { (t_ns - a.t_ns) as f64 / (b.t_ns - a.t_ns) as f64 };
    let (rot, pos) = (pose.rotation().as_dquat(), pose.position().as_dvec3());
    let moved = |n: &Node| {
        let turn = n.rot * n.start.0.inverse();
        (turn * rot, turn * (pos - n.start.1) + n.pos)
    };
    let ((ra, pa), (rb, pb)) = (moved(a), moved(b));
    let (rot, pos): (Quat, Vec3) = (ra.slerp(rb, k).normalize().as_quat(), pa.lerp(pb, k).as_vec3());
    Pose { pos: pos.to_array(), rot: rot.to_array() }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Walks once around in the artificial room while the tracking drifts away steadily.
    #[test]
    fn takes_the_drift_out_of_a_walk() {
        let dir = std::env::temp_dir().join(format!("holoflat-align-{}", std::process::id()));
        crate::demo::write(&dir, 90).unwrap();
        let mut rec = Recording::load(&dir).unwrap();
        let truth: Vec<Pose> = rec.images.iter().map(|f| f.pose).collect();
        let (t0, t1) = (rec.images[0].t_ns, rec.images.last().unwrap().t_ns);
        let drift = |t: i64, p: &Pose| {
            let k = (t - t0) as f32 / (t1 - t0) as f32;
            let turn = Quat::from_rotation_y(0.05 * k);
            let pos = turn * p.position() + Vec3::new(0.10, 0.02, -0.08) * k;
            Pose { pos: pos.to_array(), rot: (turn * p.rotation()).to_array() }
        };
        for f in &mut rec.images {
            f.pose = drift(f.t_ns, &f.pose);
        }
        for f in &mut rec.depths {
            f.pose = drift(f.t_ns, &f.pose);
        }
        let error = |rec: &Recording| {
            let mut e: Vec<f32> =
                rec.images.iter().zip(&truth).map(|(f, t)| f.pose.position().distance(t.position())).collect();
            e.sort_by(f32::total_cmp);
            e[e.len() * 9 / 10]
        };
        let before = error(&rec);
        let r = align(&mut rec, |_| Ok(())).unwrap();
        let after = error(&rec);
        std::fs::remove_dir_all(&dir).unwrap();
        println!("{before} -> {after} m, surfaces {} -> {} m, {} pairs", r.before, r.after, r.pairs);
        assert!(before > 0.08 && after < before / 4.0, "{before} -> {after}");
    }
}
