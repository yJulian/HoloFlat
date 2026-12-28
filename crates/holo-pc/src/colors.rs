//! Evens out exposure, white balance and the dark corners of the lenses. The cameras adapt to what they see, so the
//! same wall is brighter in one photo than in the next, and it is darker in the corner of a photo than in the middle. A
//! trainer explains that with fog in front of the wall. The depth maps tell which spots two photos share, and those
//! must have the same colour.

use crate::recording::{DepthFrame, ImageFrame, Recording, Shade};
use anyhow::{ensure, Context, Result};
use glam::{DMat3, DVec3, Vec3};

/// Photos are averaged over squares of this many pixels, so noise and small errors do not matter.
const SQUARE: u32 = 8;
const SPOTS_PER_MAP: usize = 300;
const MAPS: usize = 200;
/// Outside of this range the camera has cut off part of the light.
const LIGHT: std::ops::Range<f32> = 0.05..0.93;
const ROUNDS: usize = 60;
/// Differences in the logarithm beyond this are reflections or something else in the way.
const TYPICAL: f32 = 0.06;
/// How many spots it takes to outweigh the assumption that a photo is right as it is.
const TRUST: f32 = 4.0;
/// The Quest 3 cameras, nearly the same for both eyes and in three recordings, by day and at night. 11 to 15% of the
/// light is missing in the corners.
const QUEST_3: Shade =
    Shade([Vec3::new(-0.358, -0.276, -0.243), Vec3::new(0.369, 0.229, 0.148), Vec3::new(-0.165, -0.088, -0.020)]);
/// Counts like this many spots for each lens, so it only matters where a recording tells little.
const LENS_TRUST: f32 = 100.0;

pub struct Report {
    /// Typical difference between two photos of the same spot, 0.1 for 10 percent.
    pub before: f32,
    pub after: f32,
}

struct Small {
    w: usize,
    h: usize,
    pixels: Vec<Vec3>,
}

impl Small {
    fn load(rec: &Recording, f: &ImageFrame) -> Result<Self> {
        let img = image::open(rec.dir.join(&f.file)).with_context(|| f.file.clone())?.to_rgb8();
        let (w, h) = (img.width() / SQUARE, img.height() / SQUARE);
        let mut pixels = Vec::with_capacity((w * h) as usize);
        for y in 0..h {
            for x in 0..w {
                let mut sum = [0u32; 3];
                for (dx, dy) in (0..SQUARE * SQUARE).map(|i| (i % SQUARE, i / SQUARE)) {
                    let p = img.get_pixel(x * SQUARE + dx, y * SQUARE + dy).0;
                    (0..3).for_each(|c| sum[c] += p[c] as u32);
                }
                pixels.push(Vec3::from(sum.map(|v| v as f32)) / (SQUARE * SQUARE) as f32 / 255.0);
            }
        }
        Ok(Small { w: w as usize, h: h as usize, pixels })
    }

    /// Logarithm of the colour, if the camera could measure it.
    fn at(&self, u: f32, v: f32) -> Option<Vec3> {
        let (x, y) = (u / SQUARE as f32, v / SQUARE as f32);
        if x < 1.0 || y < 1.0 || x >= self.w as f32 - 1.0 || y >= self.h as f32 - 1.0 {
            return None;
        }
        let c = self.pixels[y as usize * self.w + x as usize];
        c.to_array().iter().all(|v| LIGHT.contains(v)).then(|| Vec3::from(c.to_array().map(f32::ln)))
    }
}

struct Map<'a> {
    f: &'a DepthFrame,
    depth: Vec<u16>,
}

impl Map<'_> {
    fn spots(&self) -> Vec<Vec3> {
        let (w, h) = (self.f.w as usize, self.f.h as usize);
        let step = ((w * h) as f32 / SPOTS_PER_MAP as f32).sqrt().max(1.0) as usize;
        let [l, r, u, d] = self.f.tan;
        let (rot, pos) = (self.f.pose.rotation(), self.f.pose.position());
        let mut out = vec![];
        for y in (step / 2..h).step_by(step) {
            for x in (step / 2..w).step_by(step) {
                let z = self.depth[y * w + x] as f32 / 1000.0;
                if (0.3..4.5).contains(&z) {
                    let tx = l + (x as f32 + 0.5) / w as f32 * (r - l);
                    let ty = u + (y as f32 + 0.5) / h as f32 * (d - u);
                    out.push(pos + rot * Vec3::new(tx * z, ty * z, -z));
                }
            }
        }
        out
    }

    /// Whether nothing stands between the headset and the spot.
    fn sees(&self, p: Vec3) -> bool {
        let p = self.f.pose.rotation().inverse() * (p - self.f.pose.position());
        let [l, r, u, d] = self.f.tan;
        let (x, y) = ((p.x / -p.z - l) / (r - l), (p.y / -p.z - u) / (d - u));
        if p.z > -0.2 || !(0.0..1.0).contains(&x) || !(0.0..1.0).contains(&y) {
            return false;
        }
        let (w, h) = (self.f.w as usize, self.f.h as usize);
        let z = self.depth[(y * h as f32) as usize * w + (x * w as f32) as usize] as f32 / 1000.0;
        (z + p.z).abs() < 0.03 + 0.03 * z
    }
}

/// A spot in a photo.
struct Sight {
    photo: usize,
    /// Logarithm of the colour.
    color: Vec3,
    /// See `ImageFrame::off_centre`.
    off: f32,
}

/// What changes the colours, as logarithms: the camera for a photo as a whole, and its lens towards the corners.
struct Light {
    photos: Vec<Vec3>,
    lenses: [Shade; 2],
    /// Lens of each photo.
    lens: Vec<usize>,
}

impl Light {
    fn corner(&self, s: &Sight) -> Vec3 {
        self.lenses[self.lens[s.photo]].at(s.off)
    }

    fn at(&self, s: &Sight) -> Vec3 {
        self.photos[s.photo] + self.corner(s)
    }
}

/// Finds the three factors of a lens for one colour with the least squares.
#[derive(Clone, Copy)]
struct Corners(DMat3, DVec3);

impl Corners {
    /// As if spots had been seen through the known lens everywhere between the middle and the corner.
    fn new(color: usize) -> Self {
        let mut fit = Self(DMat3::IDENTITY * 1e-6, DVec3::ZERO);
        (1..=10).map(|i| i as f32 * 0.11).for_each(|r| fit.add(r, QUEST_3.at(r)[color], LENS_TRUST / 10.0));
        fit
    }

    fn add(&mut self, off: f32, light: f32, weight: f32) {
        let r = off as f64;
        let powers = DVec3::new(r, r * r, r * r * r);
        let v = powers * weight as f64;
        self.0 += DMat3::from_cols(v * powers.x, v * powers.y, v * powers.z);
        self.1 += v * light as f64;
    }

    fn solve(&self) -> Vec3 {
        (self.0.inverse() * self.1).as_vec3()
    }
}

/// Sets `gain` and `shade` of every photo.
pub fn even_out(rec: &mut Recording, mut go_on: impl FnMut(f32) -> Result<()>) -> Result<Report> {
    ensure!(!rec.depths.is_empty() && rec.images.len() > 1, "there is nothing to compare");
    let maps: Vec<Map> =
        rec.depths.iter().map(|f| Ok(Map { f, depth: rec.read_depth(f)? })).collect::<Result<_>>()?;
    let every = maps.len().div_ceil(MAPS);
    let spots: Vec<Vec3> = maps.iter().step_by(every).flat_map(Map::spots).collect();

    let mut seen: Vec<Vec<Sight>> = spots.iter().map(|_| vec![]).collect();
    for (photo, f) in rec.images.iter().enumerate() {
        go_on(photo as f32 / rec.images.len() as f32)?;
        let small = Small::load(rec, f)?;
        let map = maps.iter().min_by_key(|m| m.f.t_ns.abs_diff(f.t_ns)).unwrap();
        if map.f.t_ns.abs_diff(f.t_ns) > 500_000_000 {
            continue;
        }
        let (inv, pos) = (f.pose.rotation().inverse(), f.pose.position());
        for (spot, seen) in spots.iter().zip(&mut seen) {
            let p = inv * (*spot - pos);
            if p.z < -0.2 && map.sees(*spot) {
                let (u, v) = (f.cx - f.fx * p.x / p.z, f.cy + f.fy * p.y / p.z);
                if let Some(color) = small.at(u, v) {
                    seen.push(Sight { photo, color, off: f.off_centre(u, v) });
                }
            }
        }
    }
    seen.retain(|s| s.len() > 1);
    ensure!(seen.len() > 100, "the photos have too little in common");

    // Taking turns: the colour of each spot from its photos, then the lenses and the brightness of each photo from its
    // spots.
    let weight = |r: Vec3| (Vec3::ONE + (r / TYPICAL) * (r / TYPICAL)).powf(-2.0);
    let color_of = |s: &[Sight], light: &Light, old: Option<Vec3>| {
        let mut sum = (Vec3::ZERO, Vec3::splat(1e-6));
        for s in s {
            let v = s.color - light.at(s);
            let w = old.map_or(Vec3::ONE, |o| weight(v - o));
            sum = (sum.0 + v * w, sum.1 + w);
        }
        sum.0 / sum.1
    };
    let spread = |light: &Light| {
        let mut all: Vec<f32> = seen
            .iter()
            .flat_map(|s| {
                let mean = color_of(s, light, None);
                s.iter().map(move |s| (s.color - light.at(s) - mean).abs().element_sum() / 3.0)
            })
            .collect();
        let mid = all.len() / 2;
        *all.select_nth_unstable_by(mid, f32::total_cmp).1 * 2.0
    };
    let mut light = Light {
        photos: vec![Vec3::ZERO; rec.images.len()],
        lenses: Default::default(),
        lens: rec.images.iter().map(|f| (f.cam == "right") as usize).collect(),
    };
    let before = spread(&light);
    light.lenses = [QUEST_3; 2];
    let mut colors: Vec<Vec3> = seen.iter().map(|s| color_of(s, &light, None)).collect();
    for round in 0..ROUNDS {
        // Everything counts at first, since the differences may be large.
        let trust = |r: Vec3| if round < 10 { Vec3::ONE } else { weight(r) };
        let mut fits = [[0, 1, 2].map(Corners::new); 2];
        for (s, color) in seen.iter().zip(&colors) {
            for s in s {
                let (rest, w) = (s.color - *color - light.photos[s.photo], trust(s.color - *color - light.at(s)));
                let fit = &mut fits[light.lens[s.photo]];
                (0..3).for_each(|c| fit[c].add(s.off, rest[c], w[c]));
            }
        }
        for (lens, fit) in light.lenses.iter_mut().zip(&fits) {
            let [r, g, b] = fit.map(|f| f.solve());
            *lens = Shade(std::array::from_fn(|power| Vec3::new(r[power], g[power], b[power])));
        }
        let mut sums = vec![(Vec3::ZERO, Vec3::splat(TRUST)); light.photos.len()];
        for (s, color) in seen.iter().zip(&colors) {
            for s in s {
                let w = trust(s.color - *color - light.at(s));
                let sum = &mut sums[s.photo];
                *sum = (sum.0 + (s.color - *color - light.corner(s)) * w, sum.1 + w);
            }
        }
        light.photos.iter_mut().zip(&sums).for_each(|(l, s)| *l = s.0 / s.1);
        for (s, color) in seen.iter().zip(&mut colors) {
            *color = color_of(s, &light, (round >= 10).then_some(*color));
        }
    }
    let after = spread(&light);
    // The room as a whole keeps its brightness.
    let mean = light.photos.iter().sum::<Vec3>() / light.photos.len() as f32;
    for (i, f) in rec.images.iter_mut().enumerate() {
        f.gain = (mean - light.photos[i]).exp().clamp(Vec3::splat(0.5), Vec3::splat(2.0)).to_array();
        f.shade = light.lenses[light.lens[i]];
    }
    Ok(Report { before, after })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Darkens every photo of the artificial room differently and all of them towards the corners, and expects exactly
    /// that back.
    #[test]
    fn finds_out_how_bright_each_photo_is() {
        let dir = std::env::temp_dir().join(format!("holoflat-colors-{}", std::process::id()));
        crate::demo::write(&dir, 45).unwrap();
        let mut rec = Recording::load(&dir).unwrap();
        let lens = Shade([Vec3::new(-0.16, -0.12, -0.08), Vec3::ZERO, Vec3::ZERO]); // not the one of the Quest 3
        let given = |i: usize, f: &ImageFrame, u: f32, v: f32| {
            let photo = Vec3::new(0.95, 0.85, 0.8) - 0.25 * Vec3::splat((i * 7 % 10) as f32 / 10.0);
            photo * lens.at(f.off_centre(u, v)).exp()
        };
        for (i, f) in rec.images.iter().enumerate() {
            let mut img = image::open(dir.join(&f.file)).unwrap().to_rgb8();
            for (x, y, p) in img.enumerate_pixels_mut() {
                let light = given(i, f, x as f32 + 0.5, y as f32 + 0.5);
                (0..3).for_each(|c| p.0[c] = (p.0[c] as f32 * light[c] + 0.5) as u8);
            }
            img.save(dir.join(&f.file)).unwrap();
        }
        let r = even_out(&mut rec, |_| Ok(())).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
        let places = (0..25).map(|k| (48.0 + (k % 5) as f32 * 96.0, 48.0 + (k / 5) as f32 * 96.0));
        let all: Vec<Vec3> = places
            .flat_map(|(u, v)| rec.images.iter().enumerate().map(move |(i, f)| (i, f, u, v)))
            .map(|(i, f, u, v)| f.evened(u, v) * given(i, f, u, v))
            .collect();
        let mean = all.iter().sum::<Vec3>() / all.len() as f32;
        let off = all.iter().map(|v| (*v / mean - 1.0).abs().max_element()).fold(0.0, f32::max);
        println!("{} -> {}, off by up to {off}", r.before, r.after);
        assert!(r.after < r.before / 4.0 && off < 0.03, "{} -> {}, {off}", r.before, r.after);
    }
}
