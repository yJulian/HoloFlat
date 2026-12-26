//! Tells how good a scan is: draws it from where photos were taken that the computation never saw,
//! and compares. Draws like viewer/splat.gdshader, only slowly and without a graphics card.

use crate::recording::{ImageFrame, Recording};
use anyhow::Result;
use glam::{Mat3, Vec2, Vec3};
use holo_format::Splat;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;

struct Flat {
    z: f32,
    at: Vec2,
    /// Inverse covariance in pixels: xx, xy, yy.
    inv: Vec3,
    reach: Vec2,
    color: Vec3,
    opacity: f32,
}

fn flatten(s: &Splat, f: &ImageFrame, world_to_cam: Mat3) -> Option<Flat> {
    let p = world_to_cam * (s.position - f.pose.position());
    let z = -p.z;
    if z < 0.05 {
        return None;
    }
    let at = Vec2::new(f.cx + f.fx * p.x / z, f.cy - f.fy * p.y / z);
    let m = world_to_cam * Mat3::from_quat(s.rotation) * Mat3::from_diagonal(s.scale);
    let (jx, jy) = (Vec3::new(f.fx / z, 0.0, f.fx * p.x / (z * z)), Vec3::new(0.0, -f.fy / z, -f.fy * p.y / (z * z)));
    let (a, b) = (m.transpose() * jx, m.transpose() * jy);
    let (xx, xy, yy) = (a.dot(a) + 0.3, a.dot(b), b.dot(b) + 0.3);
    let det = xx * yy - xy * xy;
    let reach = Vec2::new(xx, yy).map_sqrt() * 2.8;
    let size = Vec2::new(f.w as f32, f.h as f32);
    let seen = (at + reach).cmpge(Vec2::ZERO).all() && (at - reach).cmplt(size).all() && reach.max_element() < 2000.0;
    (seen && det > 0.0).then(|| Flat {
        z,
        at,
        inv: Vec3::new(yy, -xy, xx) / det,
        reach,
        color: s.color,
        opacity: s.opacity,
    })
}

trait MapSqrt {
    fn map_sqrt(self) -> Self;
}
impl MapSqrt for Vec2 {
    fn map_sqrt(self) -> Self {
        Vec2::new(self.x.sqrt(), self.y.sqrt())
    }
}

/// Row by row from the top, colours from 0 to 1.
pub fn draw(splats: &[Splat], f: &ImageFrame) -> Vec<Vec3> {
    let world_to_cam = Mat3::from_quat(f.pose.rotation()).transpose();
    let mut flat: Vec<Flat> = splats.iter().filter_map(|s| flatten(s, f, world_to_cam)).collect();
    flat.sort_by(|a, b| a.z.total_cmp(&b.z));
    let (w, h) = (f.w as usize, f.h as usize);
    // Colour so far, and how much light still comes through.
    let mut out = vec![(Vec3::ZERO, 1.0f32); w * h];
    for s in &flat {
        let lo = (s.at - s.reach).max(Vec2::ZERO).as_uvec2();
        let hi = (s.at + s.reach + 1.0).min(Vec2::new(w as f32, h as f32)).as_uvec2();
        for y in lo.y..hi.y {
            for x in lo.x..hi.x {
                let o = &mut out[y as usize * w + x as usize];
                if o.1 < 0.004 {
                    continue;
                }
                let d = Vec2::new(x as f32 + 0.5, y as f32 + 0.5) - s.at;
                let e = s.inv.x * d.x * d.x + 2.0 * s.inv.y * d.x * d.y + s.inv.z * d.y * d.y;
                let a = s.opacity * (-0.5 * e).exp();
                if a >= 0.004 {
                    o.0 += s.color * (a * o.1);
                    o.1 *= 1.0 - a;
                }
            }
        }
    }
    out.into_iter().map(|o| o.0).collect()
}

/// Mean similarity to the photos in decibels (PSNR); more is better, 1 dB is visible. The brightness of
/// each photo is matched first, since the camera changes it on its own.
pub fn score(splats: &[Splat], rec: &Recording, photos: &[ImageFrame]) -> Result<f64> {
    let (next, all) = (AtomicUsize::new(0), Mutex::new(vec![]));
    let work = || -> Result<()> {
        while let Some(f) = photos.get(next.fetch_add(1, Ordering::Relaxed)) {
            let photo = image::open(rec.dir.join(&f.file))?.to_rgb8();
            let drawn = draw(splats, f);
            let mut error = 0.0f64;
            for c in 0..3 {
                let pairs = || drawn.iter().zip(photo.pixels()).map(|(d, p)| (d[c] as f64, p.0[c] as f64 / 255.0));
                let (dp, dd) = pairs().fold((0.0, 1e-9), |s, (d, p)| (s.0 + d * p, s.1 + d * d));
                error += pairs().map(|(d, p)| (d * dp / dd - p).powi(2)).sum::<f64>();
            }
            all.lock().unwrap().push(-10.0 * (error / (drawn.len() * 3) as f64).max(1e-10).log10());
        }
        Ok(())
    };
    std::thread::scope(|s| {
        let threads: Vec<_> =
            (0..std::thread::available_parallelism().map_or(4, |n| n.get())).map(|_| s.spawn(work)).collect();
        threads.into_iter().try_for_each(|t| t.join().unwrap())
    })?;
    let all = all.into_inner().unwrap();
    Ok(all.iter().sum::<f64>() / all.len().max(1) as f64)
}
