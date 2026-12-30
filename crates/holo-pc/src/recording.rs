//! Raw recordings as the headset sends them. The layout is specified in docs/FORMAT.md.
//! Coordinates: metres, right-handed, +Y up, cameras look along their local -Z (OpenXR).

use crate::beside::Beside;
use crate::draw::on_all_cores;
use anyhow::{ensure, Context, Result};
use glam::{Mat4, Quat, Vec3};
use holo_format::Kind;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Session {
    pub version: u32,
    pub title: String,
    #[serde(default)]
    pub kind: Kind,
}

/// Camera-to-world pose; `rot` is x, y, z, w.
#[derive(Clone, Copy, Debug, Serialize, Deserialize)]
pub struct Pose {
    pub pos: [f32; 3],
    pub rot: [f32; 4],
}

impl Pose {
    pub fn position(&self) -> Vec3 {
        self.pos.into()
    }
    pub fn rotation(&self) -> Quat {
        Quat::from_array(self.rot).normalize()
    }
    fn valid(&self) -> bool {
        self.position().is_finite() && Quat::from_array(self.rot).length_squared() > 0.5
            && Quat::from_array(self.rot).is_finite()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ImageFrame {
    pub file: String,
    pub t_ns: i64,
    /// "left" or "right".
    pub cam: String,
    pub w: u32,
    pub h: u32,
    pub fx: f32,
    pub fy: f32,
    pub cx: f32,
    pub cy: f32,
    #[serde(flatten)]
    pub pose: Pose,
    /// Factor for the colours that evens out exposure and white balance between the photos.
    #[serde(skip, default = "no_gain")]
    pub gain: [f32; 3],
    #[serde(skip)]
    pub shade: Shade,
}

fn no_gain() -> [f32; 3] {
    [1.0; 3]
}

/// How a lens darkens the picture towards the corners: factors for r, its square and its cube, with r from
/// `ImageFrame::off_centre`.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Shade(pub [Vec3; 3]);

impl Shade {
    /// Logarithm of the light that gets through, 0 in the middle.
    pub fn at(&self, r: f32) -> Vec3 {
        let [a, b, c] = self.0;
        ((c * r + b) * r + a) * r
    }
}

impl ImageFrame {
    /// Squared tangent of the angle between a pixel and the middle, 1.09 in the corners of a Quest 3.
    pub fn off_centre(&self, u: f32, v: f32) -> f32 {
        ((u - self.cx) / self.fx).powi(2) + ((v - self.cy) / self.fy).powi(2)
    }

    /// Share of the light that the lens lets through at a pixel, compared with the middle of the picture.
    pub fn light(&self, u: f32, v: f32) -> Vec3 {
        self.shade.at(self.off_centre(u, v)).exp()
    }

    /// What the colour at a pixel has to be multiplied with to be the same in all photos.
    pub fn evened(&self, u: f32, v: f32) -> Vec3 {
        Vec3::from(self.gain) / self.light(u, v)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DepthFrame {
    pub file: String,
    pub t_ns: i64,
    pub w: u32,
    pub h: u32,
    /// Tangents of the view edges: left, right, up, down. Left and down are negative.
    pub tan: [f32; 4],
    #[serde(flatten)]
    pub pose: Pose,
    /// Squares of `SQUARE` pixels, row by row, whose measurements are wrong according to the other depth maps. Empty
    /// if all are right.
    #[serde(skip)]
    pub wrong: Vec<bool>,
}

impl DepthFrame {
    /// Pixels on each side of the squares in `wrong`.
    pub const SQUARE: u32 = 4;
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Frame {
    Image(ImageFrame),
    Depth(DepthFrame),
}

#[derive(Clone, Debug)]
pub struct Recording {
    pub dir: PathBuf,
    pub session: Session,
    pub images: Vec<ImageFrame>,
    pub depths: Vec<DepthFrame>,
    /// Repaired views, which the computation takes like photos.
    pub beside: Vec<Beside>,
    /// Photos from a phone whose places were found, with the full path of the file. Apart from `images`, as the floor, the
    /// start and the size of the room follow from the way of the headset.
    pub phone: Vec<ImageFrame>,
}

/// Brush 0.3 refuses images of a few kilobytes ("early eof"), as photos of a bare wall can be.
/// Zeros after the end of a JPEG or PNG are ignored by every decoder.
const MIN_IMAGE: usize = 20_000;

/// Only these names may be uploaded or referenced; this also rules out path traversal.
pub fn allowed_file(name: &str) -> bool {
    let stem_ok = |s: &str| {
        !s.is_empty() && s.len() <= 64 && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    };
    match name.split_once('/') {
        None => matches!(name, "session.json" | "frames.jsonl"),
        Some(("images" | "phone", f)) => f.strip_suffix(".jpg").is_some_and(stem_ok),
        Some(("depth", f)) => f.strip_suffix(".bin").is_some_and(stem_ok),
        _ => false,
    }
}

fn every(photos: &mut Vec<ImageFrame>, n: usize) -> Vec<ImageFrame> {
    if n < 2 || photos.len() < 2 * n {
        return vec![];
    }
    let (mut kept, mut out) = (vec![], vec![]);
    for (i, f) in std::mem::take(photos).into_iter().enumerate() {
        if i % n == n / 2 { &mut out } else { &mut kept }.push(f);
    }
    *photos = kept;
    out
}

impl Recording {
    pub fn load(dir: &Path) -> Result<Self> {
        let session: Session = serde_json::from_slice(
            &std::fs::read(dir.join("session.json")).context("session.json is missing")?,
        )?;
        ensure!(session.version == 1, "unknown recording version {}", session.version);
        let text = std::fs::read_to_string(dir.join("frames.jsonl")).context("frames.jsonl is missing")?;
        let (mut images, mut depths) = (Vec::new(), Vec::new());
        for (i, line) in text.lines().enumerate().filter(|(_, l)| !l.trim().is_empty()) {
            let frame: Frame =
                serde_json::from_str(line).with_context(|| format!("frames.jsonl line {}", i + 1))?;
            let (file, pose, size) = match &frame {
                Frame::Image(f) => (&f.file, &f.pose, (f.w, f.h)),
                Frame::Depth(f) => (&f.file, &f.pose, (f.w, f.h)),
            };
            ensure!(allowed_file(file), "invalid file name in line {}", i + 1);
            ensure!(size.0 > 0 && size.1 > 0 && size.0 <= 8192 && size.1 <= 8192, "invalid size in line {}", i + 1);
            // Tracking loss and interrupted uploads cost single frames, not the whole scan.
            if !pose.valid() || !dir.join(file).is_file() {
                continue;
            }
            match frame {
                Frame::Image(f) => images.push(f),
                Frame::Depth(f) => depths.push(f),
            }
        }
        ensure!(!images.is_empty(), "the recording contains no usable images");
        images.sort_by_key(|f| f.t_ns);
        depths.sort_by_key(|f| f.t_ns);
        Ok(Self { dir: dir.into(), session, images, depths, beside: vec![], phone: vec![] })
    }

    /// Depth in millimetres, row 0 at the top, 0 = no measurement or a wrong one.
    pub fn read_depth(&self, f: &DepthFrame) -> Result<Vec<u16>> {
        let raw = std::fs::read(self.dir.join(&f.file))?;
        ensure!(raw.len() == (f.w * f.h * 2) as usize, "{} has the wrong size", f.file);
        let mut depth: Vec<u16> = raw.as_chunks().0.iter().map(|b| u16::from_le_bytes(*b)).collect();
        let (w, side) = (f.w as usize, DepthFrame::SQUARE as usize);
        for (square, _) in f.wrong.iter().enumerate().filter(|(_, wrong)| **wrong) {
            let (x, y) = (square % w.div_ceil(side) * side, square / w.div_ceil(side) * side);
            for row in depth.chunks_mut(w).skip(y).take(side) {
                row[x..(x + side).min(w)].fill(0);
            }
        }
        Ok(depth)
    }

    /// Takes every n-th photo out and returns them.
    pub fn hold_out(&mut self, n: usize) -> Vec<ImageFrame> {
        every(&mut self.images, n)
    }

    /// The same for those from the phone.
    pub fn hold_out_phone(&mut self, n: usize) -> Vec<ImageFrame> {
        every(&mut self.phone, n)
    }

    /// Image taken closest in time.
    pub fn nearest_image(&self, t_ns: i64) -> &ImageFrame {
        self.images.iter().min_by_key(|f| f.t_ns.abs_diff(t_ns)).unwrap()
    }

    /// Puts a photo into the folder of a dataset, evened out if that was worked out.
    fn write_photo(&self, f: &ImageFrame, dest: PathBuf) -> Result<()> {
        let src = self.dir.join(&f.file);
        // A link to the photo may be left from an earlier run; writing into it would change the photo.
        let _ = std::fs::remove_file(&dest);
        if f.gain != no_gain() || f.shade != Shade::default() {
            let mut img = image::open(&src).with_context(|| f.file.clone())?.to_rgb8();
            for (x, y, p) in img.enumerate_pixels_mut() {
                let light = f.evened(x as f32 + 0.5, y as f32 + 0.5).to_array();
                for (v, l) in p.0.iter_mut().zip(light) {
                    *v = (*v as f32 * l + 0.5) as u8; // stops at 255 on its own
                }
            }
            let mut data = std::io::Cursor::new(Vec::new());
            image::codecs::jpeg::JpegEncoder::new_with_quality(&mut data, 97).encode_image(&img)?;
            let mut data = data.into_inner();
            data.resize(data.len().max(MIN_IMAGE), 0);
            std::fs::write(&dest, data)?;
        } else if std::fs::metadata(&src)?.len() < MIN_IMAGE as u64 {
            let mut data = std::fs::read(&src)?;
            data.resize(MIN_IMAGE, 0);
            std::fs::write(&dest, data)?;
        } else if std::fs::hard_link(&src, &dest).is_err() {
            std::fs::copy(&src, &dest)?;
        }
        Ok(())
    }

    /// Writes `transforms.json` (nerfstudio layout), understood by Brush and gsplat-based
    /// trainers. Images are referenced in place, `init` is the starting point cloud.
    pub fn write_dataset(&self, dir: &Path) -> Result<()> {
        std::fs::create_dir_all(dir.join("images"))?;
        let failed = Mutex::new(None);
        on_all_cores(self.images.len(), |i| {
            if let Err(e) = self.write_photo(&self.images[i], dir.join(&self.images[i].file)) {
                failed.lock().unwrap().get_or_insert(e);
            }
        });
        if let Some(e) = failed.into_inner().unwrap() {
            return Err(e);
        }
        let mut list: Vec<(String, &ImageFrame)> = self.images.iter().map(|f| (f.file.clone(), f)).collect();
        for (i, f) in self.phone.iter().enumerate() {
            for time in 0..crate::phone::times(self.phone.len(), self.images.len()) {
                let name = format!("images/phone_{i:03}_{time}.jpg");
                self.write_photo(f, dir.join(&name))?;
                list.push((name, f));
            }
        }
        let mut frames = Vec::new();
        for (name, f) in list {
            let m = Mat4::from_rotation_translation(f.pose.rotation(), f.pose.position()).transpose();
            frames.push(serde_json::json!({
                "file_path": name, "w": f.w, "h": f.h,
                "fl_x": f.fx, "fl_y": f.fy, "cx": f.cx, "cy": f.cy,
                "transform_matrix": m.to_cols_array_2d(),
            }));
        }
        // Brush multiplies the error of each pixel with the picture of the same name in "masks".
        let _ = std::fs::remove_dir_all(dir.join("masks"));
        if !self.beside.is_empty() {
            std::fs::create_dir_all(dir.join("masks"))?;
        }
        for (i, b) in self.beside.iter().enumerate() {
            let (name, v) = (format!("beside_{i:03}.png"), &b.view);
            let mut data = std::fs::read(&b.picture)?;
            data.resize(data.len().max(MIN_IMAGE), 0);
            std::fs::write(dir.join("images").join(&name), data)?;
            std::fs::copy(&b.weight, dir.join("masks").join(&name))?;
            let m = Mat4::from_rotation_translation(v.pose.rotation(), v.pose.position()).transpose();
            frames.push(serde_json::json!({
                "file_path": format!("images/{name}"), "w": v.w, "h": v.h,
                "fl_x": v.f.x, "fl_y": v.f.y, "cx": v.c.x, "cy": v.c.y,
                "transform_matrix": m.to_cols_array_2d(),
            }));
        }
        // A tiny black view that is only evaluated, never trained on; backends/brush.toml says why.
        let mut view = frames[0].clone();
        view["file_path"] = "eval.png".into();
        let mut png = std::io::Cursor::new(Vec::new());
        image::RgbImage::new(64, 64).write_to(&mut png, image::ImageFormat::Png)?;
        let mut png = png.into_inner();
        png.resize(MIN_IMAGE, 0);
        std::fs::write(dir.join("eval.png"), png)?;
        let doc = serde_json::json!({ "camera_model": "OPENCV", "frames": [view] });
        std::fs::write(dir.join("transforms_val.json"), serde_json::to_vec_pretty(&doc)?)?;

        let doc = serde_json::json!({
            "camera_model": "OPENCV", "ply_file_path": "init.ply", "frames": frames,
        });
        std::fs::write(dir.join("transforms.json"), serde_json::to_vec_pretty(&doc)?)?;
        Ok(())
    }
}
