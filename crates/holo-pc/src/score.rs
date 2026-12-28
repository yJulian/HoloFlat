//! Tells how good a scan is: draws it from where photos were taken that the computation never saw,
//! and compares.

use crate::draw::{on_all_cores, picture, View};
use crate::recording::{ImageFrame, Recording};
use anyhow::Result;
use glam::Vec3;
use holo_format::Splat;
use std::sync::Mutex;

/// As the camera would show it, with its dark corners. Row by row from the top, colours from 0 to 1.
pub fn draw(splats: &[Splat], f: &ImageFrame) -> Vec<Vec3> {
    let mut drawn = picture(splats, &View::photo(f));
    for (i, color) in drawn.iter_mut().enumerate() {
        *color *= f.light((i as u32 % f.w) as f32 + 0.5, (i as u32 / f.w) as f32 + 0.5);
    }
    drawn
}

/// Mean similarity to the photos in decibels (PSNR); more is better, 1 dB is visible. The brightness of
/// each photo is matched first, since the camera changes it on its own.
pub fn score(splats: &[Splat], rec: &Recording, photos: &[ImageFrame]) -> Result<f64> {
    let all = Mutex::new(vec![]);
    on_all_cores(photos.len(), |i| {
        let one = || -> Result<f64> {
            let f = &photos[i];
            let photo = image::open(rec.dir.join(&f.file))?.to_rgb8();
            let drawn = draw(splats, f);
            let mut error = 0.0f64;
            for c in 0..3 {
                let pairs = || drawn.iter().zip(photo.pixels()).map(|(d, p)| (d[c] as f64, p.0[c] as f64 / 255.0));
                let (dp, dd) = pairs().fold((0.0, 1e-9), |s, (d, p)| (s.0 + d * p, s.1 + d * d));
                error += pairs().map(|(d, p)| (d * dp / dd - p).powi(2)).sum::<f64>();
            }
            Ok(-10.0 * (error / (drawn.len() * 3) as f64).max(1e-10).log10())
        };
        all.lock().unwrap().push(one());
    });
    let all = all.into_inner().unwrap().into_iter().collect::<Result<Vec<f64>>>()?;
    Ok(all.iter().sum::<f64>() / all.len().max(1) as f64)
}
