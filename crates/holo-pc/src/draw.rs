//! Draws splats like viewer/scan/splat.gdshader, only slowly and without a graphics card, and tells which splat takes
//! how much of the light on the way.

use crate::recording::{DepthFrame, ImageFrame, Pose};
use glam::{Mat3, Vec2, Vec3};
use holo_format::Splat;

/// Nothing gets wider than this share of the picture (one standard deviation), 512 pixels in the viewer.
const WIDEST: f32 = 0.25;
/// How far beside the picture the centre of a splat may be, 1 is the edge.
const BESIDE: f32 = 1.3;
/// Less than this is not visible.
const FAINT: f32 = 0.004;

/// A camera with its picture; the sizes are in pixels.
#[derive(Clone, Copy, Debug)]
pub struct View {
    pub w: u32,
    pub h: u32,
    pub f: Vec2,
    pub c: Vec2,
    pub pose: Pose,
}

impl View {
    pub fn photo(f: &ImageFrame) -> Self {
        Self { w: f.w, h: f.h, f: Vec2::new(f.fx, f.fy), c: Vec2::new(f.cx, f.cy), pose: f.pose }
    }

    /// The view of a depth map in another resolution.
    pub fn depth(d: &DepthFrame, w: u32, h: u32) -> Self {
        let [l, r, u, b] = d.tan;
        let f = Vec2::new(w as f32 / (r - l), h as f32 / (u - b));
        Self { w, h, f, c: Vec2::new(-l, u) * f, pose: d.pose }
    }

    fn turn(&self) -> Mat3 {
        Mat3::from_quat(self.pose.rotation()).transpose()
    }

    /// Pixel and distance along the viewing axis, if the point is in front of the camera.
    fn project(&self, turn: Mat3, p: Vec3) -> Option<(Vec2, f32)> {
        let p = turn * (p - self.pose.position());
        (-p.z >= 0.05).then(|| (self.c + self.f * Vec2::new(p.x, -p.y) / -p.z, -p.z))
    }

    /// What is seen at a place in the picture, at this distance along the viewing axis.
    pub fn point(&self, at: Vec2, z: f32) -> Vec3 {
        let d = (at - self.c) / self.f;
        self.pose.position() + self.pose.rotation() * Vec3::new(d.x, -d.y, -1.0) * z
    }

    /// Index of the pixel and distance of each point that is in the picture.
    pub fn points<'a>(&'a self, points: impl Iterator<Item = Vec3> + 'a) -> impl Iterator<Item = Option<(usize, f32)>> + 'a {
        let (turn, size) = (self.turn(), Vec2::new(self.w as f32, self.h as f32));
        points.map(move |p| {
            let (at, z) = self.project(turn, p)?;
            let inside = at.cmpge(Vec2::ZERO).all() && at.cmplt(size).all();
            inside.then(|| (at.y as usize * self.w as usize + at.x as usize, z))
        })
    }
}

struct Flat {
    splat: usize,
    z: f32,
    at: Vec2,
    /// Inverse covariance in pixels: xx, xy, yy.
    inv: Vec3,
    reach: Vec2,
}

fn flatten(splat: usize, s: &Splat, v: &View, turn: Mat3) -> Option<Flat> {
    let (at, z) = v.project(turn, s.position)?;
    let size = Vec2::new(v.w as f32, v.h as f32);
    if (at / size * 2.0 - 1.0).abs().max_element() > BESIDE {
        return None;
    }
    let p = turn * (s.position - v.pose.position());
    let m = turn * Mat3::from_quat(s.rotation) * Mat3::from_diagonal(s.scale);
    let (jx, jy) = (Vec3::new(v.f.x / z, 0.0, v.f.x * p.x / (z * z)), Vec3::new(0.0, -v.f.y / z, -v.f.y * p.y / (z * z)));
    let (a, b) = (m.transpose() * jx, m.transpose() * jy);
    let (xx, xy, yy) = (a.dot(a) + 0.3, a.dot(b), b.dot(b) + 0.3);
    // Along its two axes, so that both can be limited.
    let (mid, r) = (0.5 * (xx + yy), Vec2::new(0.5 * (xx - yy), xy).length());
    let major = match xy.abs() < 1e-5 {
        true if xx >= yy => Vec2::X,
        true => Vec2::Y,
        false => Vec2::new(xy, mid + r - xx).normalize(),
    };
    let widest = (WIDEST * size.x).powi(2);
    let (long, short) = ((mid + r).min(widest), (mid - r).clamp(0.1, widest));
    let along = |long: f32, short: f32| {
        let (m, n) = (major * major, major.x * major.y);
        Vec3::new(m.x * long + m.y * short, n * (long - short), m.y * long + m.x * short)
    };
    let (cov, inv) = (along(long, short), along(1.0 / long, 1.0 / short));
    let reach = Vec2::new(cov.x.sqrt(), cov.z.sqrt()) * 2.8;
    let seen = (at + reach).cmpge(Vec2::ZERO).all() && (at - reach).cmplt(size).all();
    seen.then_some(Flat { splat, z, at, inv, reach })
}

/// Calls `take(pixel, splat, distance, light)` from front to back. `light` is the share of the light of this pixel
/// that the splat takes; what is left of 1 at the end gets through.
pub fn trace(splats: &[Splat], v: &View, mut take: impl FnMut(usize, usize, f32, f32)) {
    let turn = v.turn();
    let mut flat: Vec<Flat> = splats.iter().enumerate().filter_map(|(i, s)| flatten(i, s, v, turn)).collect();
    flat.sort_by(|a, b| a.z.total_cmp(&b.z));
    let w = v.w as usize;
    let mut left = vec![1.0f32; w * v.h as usize];
    for s in &flat {
        let lo = (s.at - s.reach).max(Vec2::ZERO).as_uvec2();
        let hi = (s.at + s.reach + 1.0).min(Vec2::new(v.w as f32, v.h as f32)).as_uvec2();
        for y in lo.y..hi.y {
            for x in lo.x..hi.x {
                let i = y as usize * w + x as usize;
                if left[i] < FAINT {
                    continue;
                }
                let d = Vec2::new(x as f32 + 0.5, y as f32 + 0.5) - s.at;
                let e = s.inv.x * d.x * d.x + 2.0 * s.inv.y * d.x * d.y + s.inv.z * d.y * d.y;
                let a = splats[s.splat].opacity * (-0.5 * e).exp();
                if a >= FAINT {
                    take(i, s.splat, s.z, a * left[i]);
                    left[i] *= 1.0 - a;
                }
            }
        }
    }
}

/// Row by row from the top, colours from 0 to 1.
pub fn picture(splats: &[Splat], v: &View) -> Vec<Vec3> {
    let mut out = vec![Vec3::ZERO; v.w as usize * v.h as usize];
    trace(splats, v, |pixel, splat, _, light| out[pixel] += splats[splat].color * light);
    out
}

/// Runs `work` for all numbers below `n` on all cores.
pub(crate) fn on_all_cores(n: usize, work: impl Fn(usize) + Sync) {
    let next = std::sync::atomic::AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..std::thread::available_parallelism().map_or(4, |n| n.get()).min(n) {
            scope.spawn(|| loop {
                let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                if i >= n {
                    break;
                }
                work(i);
            });
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use glam::Quat;

    fn view() -> View {
        let pose = Pose { pos: [0.0; 3], rot: [0.0, 0.0, 0.0, 1.0] };
        View { w: 100, h: 80, f: Vec2::splat(50.0), c: Vec2::new(50.0, 40.0), pose }
    }

    fn ball(position: Vec3, size: f32, color: Vec3, opacity: f32) -> Splat {
        Splat { position, scale: Vec3::splat(size), rotation: Quat::IDENTITY, color, opacity }
    }

    #[test]
    fn splats_are_where_they_belong_and_hide_each_other() {
        let red = ball(Vec3::new(1.0, 0.5, -2.0), 0.05, Vec3::X, 1.0);
        let pixels = picture(&[red], &view());
        let brightest = (0..pixels.len()).max_by(|a, b| pixels[*a].x.total_cmp(&pixels[*b].x)).unwrap();
        let (x, y) = (brightest % 100, brightest / 100);
        assert!((74..=75).contains(&x) && (27..=28).contains(&y), "right and up: {x}, {y}");
        let hidden = ball(Vec3::new(2.0, 1.0, -4.0), 0.1, Vec3::Y, 1.0);
        let both = picture(&[hidden, red], &view());
        assert!(both[brightest].x > 0.9 && both[brightest].y < 0.1, "{}", both[brightest]);
        assert!(picture(&[ball(Vec3::Z, 0.1, Vec3::X, 1.0)], &view()).iter().all(|p| *p == Vec3::ZERO), "behind the camera");
    }

    #[test]
    fn a_splat_beside_the_camera_does_not_cover_the_picture() {
        // Close to the plane of the camera the projection of a splat gets as large as one likes.
        let beside = ball(Vec3::new(0.5, 0.0, -0.06), 0.1, Vec3::X, 1.0);
        assert!(picture(&[beside], &view()).iter().all(|p| *p == Vec3::ZERO));
    }

    #[test]
    fn light_is_shared_out() {
        let veil: Vec<Splat> = (1..=3).map(|i| ball(Vec3::new(0.0, 0.0, -i as f32), 0.5 * i as f32, Vec3::ONE, 0.5)).collect();
        let mut light = vec![];
        trace(&veil, &view(), |pixel, splat, z, a| {
            if pixel == 40 * 100 + 50 {
                light.push((splat, z, (a * 8.0).round()));
            }
        });
        assert_eq!(light, [(0, 1.0, 4.0), (1, 2.0, 2.0), (2, 3.0, 1.0)], "a half, a quarter, an eighth");
    }
}
