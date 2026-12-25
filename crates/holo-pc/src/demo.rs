//! A computed room recorded by a computed headset. It has the exact layout of a real
//! recording, so the whole chain can be tested without a Quest.

use crate::recording::*;
use anyhow::Result;
use glam::{EulerRot, Quat, Vec3};
use holo_format::Kind;
use std::io::Write;
use std::path::Path;

struct Block {
    lo: Vec3,
    hi: Vec3,
    color: Vec3,
}

fn furniture() -> Vec<Block> {
    let b = |lo: [f32; 3], hi: [f32; 3], c: [f32; 3]| Block { lo: lo.into(), hi: hi.into(), color: c.into() };
    vec![
        b([-2.4, 0.0, -1.9], [-0.4, 0.45, -1.0], [0.25, 0.40, 0.65]), // sofa
        b([-2.4, 0.45, -1.9], [-0.4, 0.9, -1.65], [0.22, 0.35, 0.60]),
        b([1.4, 0.70, -1.2], [2.3, 0.75, 0.6], [0.60, 0.40, 0.22]), // table
        b([1.45, 0.0, -1.15], [1.52, 0.70, -1.08], [0.45, 0.30, 0.18]),
        b([2.18, 0.0, 0.48], [2.25, 0.70, 0.55], [0.45, 0.30, 0.18]),
        b([-2.45, 0.0, 1.2], [-2.0, 1.9, 1.95], [0.85, 0.82, 0.75]), // shelf
        b([0.5, 0.0, -1.95], [0.9, 1.2, -1.6], [0.20, 0.50, 0.28]),  // plant
    ]
}

const ROOM_LO: Vec3 = Vec3::new(-2.5, 0.0, -2.0);
const ROOM_HI: Vec3 = Vec3::new(2.5, 2.6, 2.0);

fn slab(o: Vec3, inv: Vec3, lo: Vec3, hi: Vec3) -> (f32, f32) {
    let (a, b) = ((lo - o) * inv, (hi - o) * inv);
    (a.min(b).max_element(), a.max(b).min_element())
}

/// Distance and colour of the first surface along a ray that starts inside the room.
fn trace(blocks: &[Block], o: Vec3, d: Vec3) -> (f32, Vec3) {
    let d = Vec3::select(d.abs().cmplt(Vec3::splat(1e-7)), Vec3::splat(1e-7), d);
    let inv = d.recip();
    let mut t = slab(o, inv, ROOM_LO, ROOM_HI).1;
    let mut hit = None;
    for b in blocks {
        let (near, far) = slab(o, inv, b.lo, b.hi);
        if near > 0.0 && near < far && near < t {
            t = near;
            hit = Some(b);
        }
    }
    let p = o + d * t;
    let checker = |a: f32, b: f32, s: f32| ((a / s).floor() + (b / s).floor()).rem_euclid(2.0);
    let color = match hit {
        Some(b) => {
            let top = (p.y - b.hi.y).abs() < 1e-3;
            b.color * if top { 1.15 } else { 0.85 }
        }
        None if p.y < 1e-3 => Vec3::new(0.62, 0.45, 0.30) * (0.8 + 0.2 * checker(p.x, p.z, 0.4)),
        None if p.y > ROOM_HI.y - 1e-3 => Vec3::splat(0.93),
        None if (p.x - ROOM_HI.x).abs() < 1e-3 && p.y > 0.9 && p.y < 2.1 && p.z.abs() < 0.8 => {
            Vec3::new(0.60, 0.80, 0.95) // window
        }
        None if (p.z - ROOM_LO.z).abs() < 1e-3 => Vec3::new(0.80, 0.62, 0.50),
        None => Vec3::new(0.86, 0.84, 0.78),
    };
    (t, color.min(Vec3::ONE))
}

pub fn write(dir: &Path, frames: u32) -> Result<()> {
    std::fs::create_dir_all(dir.join("images"))?;
    std::fs::create_dir_all(dir.join("depth"))?;
    let session = Session { version: 1, title: "Demo-Zimmer".into(), kind: Kind::Room };
    std::fs::write(dir.join("session.json"), serde_json::to_vec_pretty(&session)?)?;
    let mut index = std::io::BufWriter::new(std::fs::File::create(dir.join("frames.jsonl"))?);
    let blocks = furniture();
    let (iw, ih, focal) = (480u32, 480u32, 260.0f32);
    let (dw, dh) = (160u32, 160u32);
    let tan = [-1.0f32, 1.0, 1.0, -1.0];

    for i in 0..frames {
        let a = i as f32 / frames as f32 * std::f32::consts::TAU;
        let head = Vec3::new(0.7 * a.cos(), 1.6, 0.6 * a.sin());
        let pitch = [-0.65f32, 0.0, 0.5][i as usize % 3];
        let rot = Quat::from_euler(EulerRot::YXZ, a * 3.0, pitch, 0.0);
        let t_ns = i as i64 * 300_000_000;
        // Camera and depth sensor sit at different places on the headset.
        let cam = Pose { pos: (head + rot * Vec3::new(-0.03, 0.0, -0.05)).into(), rot: rot.into() };
        let sensor = Pose { pos: (head + rot * Vec3::new(0.0, 0.01, -0.05)).into(), rot: rot.into() };

        let img = image::RgbImage::from_fn(iw, ih, |x, y| {
            let d = Vec3::new(
                (x as f32 + 0.5 - iw as f32 / 2.0) / focal,
                -(y as f32 + 0.5 - ih as f32 / 2.0) / focal,
                -1.0,
            );
            let c = trace(&blocks, cam.position(), rot * d).1;
            image::Rgb((c * 255.0).to_array().map(|v| v as u8))
        });
        let file = format!("images/{i:06}.jpg");
        img.save(dir.join(&file))?;
        let f = Frame::Image(ImageFrame {
            file, t_ns, cam: "left".into(), w: iw, h: ih, fx: focal, fy: focal,
            cx: iw as f32 / 2.0, cy: ih as f32 / 2.0, pose: cam,
        });
        writeln!(index, "{}", serde_json::to_string(&f)?)?;

        let mut depth = Vec::with_capacity((dw * dh * 2) as usize);
        for y in 0..dh {
            for x in 0..dw {
                let d = Vec3::new(
                    tan[0] + (x as f32 + 0.5) / dw as f32 * (tan[1] - tan[0]),
                    tan[2] + (y as f32 + 0.5) / dh as f32 * (tan[3] - tan[2]),
                    -1.0,
                );
                let z = trace(&blocks, sensor.position(), rot * d).0; // d.z is 1, so t is the depth
                depth.extend(((z * 1000.0) as u16).to_le_bytes());
            }
        }
        let file = format!("depth/{i:06}.bin");
        std::fs::write(dir.join(&file), depth)?;
        let f = Frame::Depth(DepthFrame { file, t_ns, w: dw, h: dh, tan, pose: sensor });
        writeln!(index, "{}", serde_json::to_string(&f)?)?;
    }
    index.flush()?;
    Ok(())
}
