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
    let session = Session { version: 1, title: "Demo room".into(), kind: Kind::Room };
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
            cx: iw as f32 / 2.0, cy: ih as f32 / 2.0, pose: cam, gain: [1.0; 3], shade: Default::default(),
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
        let f = Frame::Depth(DepthFrame { file, t_ns, w: dw, h: dh, tan, pose: sensor, wrong: vec![] });
        writeln!(index, "{}", serde_json::to_string(&f)?)?;
    }
    index.flush()?;
    Ok(())
}

/// Repeatable random numbers.
struct Dice(u64);

impl Dice {
    fn next(&mut self) -> f32 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        hash(self.0)
    }
    /// Roughly normally distributed around 0 with a spread of 1.
    fn normal(&mut self) -> f32 {
        ((0..6).map(|_| self.next()).sum::<f32>() - 3.0) * std::f32::consts::SQRT_2
    }
    fn normal3(&mut self) -> Vec3 {
        Vec3::new(self.normal(), self.normal(), self.normal())
    }
}

/// 0 to 1.
fn hash(v: u64) -> f32 {
    let v = (v ^ (v >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    let v = (v ^ (v >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    ((v ^ (v >> 31)) >> 40) as f32 / (1u64 << 24) as f32
}

fn cell(p: glam::IVec3, salt: u64) -> f32 {
    let k = |v: i32, m: u64| (v as i64 as u64).wrapping_mul(m);
    hash(k(p.x, 0x9e37_79b1) ^ k(p.y, 0x85eb_ca77_c2b2) ^ k(p.z, 0xc2b2_ae3d_27d4_eb4f) ^ salt)
}

/// Smooth noise from 0 to 1 with features of the given size.
fn noise(p: Vec3, size: f32) -> f32 {
    let q = p / size;
    let (i, f) = (q.floor().as_ivec3(), q - q.floor());
    let f = f * f * (3.0 - 2.0 * f);
    let at = |x, y, z| cell(i + glam::IVec3::new(x, y, z), 7);
    let mix = |a: f32, b: f32, t: f32| a + (b - a) * t;
    let row = |y, z| mix(at(0, y, z), at(1, y, z), f.x);
    mix(mix(row(0, 0), row(1, 0), f.y), mix(row(0, 1), row(1, 1), f.y), f.z)
}

/// What a real room has and the plain one lacks: wood, fabric, pictures on otherwise bare walls.
fn detail(p: Vec3, color: Vec3) -> Vec3 {
    let grain = |amount: f32, size: f32| 1.0 + amount * (noise(p, size) + noise(p, size / 3.0) - 1.0);
    let on_wall = (p.x - ROOM_LO.x).min(ROOM_HI.x - p.x).min(p.z - ROOM_LO.z).min(ROOM_HI.z - p.z) < 1e-3;
    let picture = |lo: Vec3, hi: Vec3, salt: u64| {
        (p.cmpge(lo).all() && p.cmple(hi).all()).then(|| {
            let c = (p / 0.045).floor().as_ivec3();
            Vec3::new(cell(c, salt), cell(c, salt + 1), cell(c / 3, salt + 2)) * 0.8 + 0.1
        })
    };
    let pictures = [
        picture(Vec3::new(-1.9, 1.2, -2.1), Vec3::new(-0.9, 1.9, -1.9), 11),
        picture(Vec3::new(-0.2, 1.1, 1.9), Vec3::new(0.7, 1.8, 2.1), 21),
        picture(Vec3::new(-2.6, 1.0, -0.6), Vec3::new(-2.4, 1.7, 0.4), 31),
    ];
    if p.y < 1e-3 {
        let plank = cell(glam::IVec3::new((p.x / 0.13).floor() as i32, 0, ((p.z + p.x.floor()) / 1.1).floor() as i32), 3);
        color * (0.8 + 0.35 * plank) * (1.0 + 0.25 * (noise(p * Vec3::new(1.0, 1.0, 0.1), 0.02) - 0.5))
    } else if on_wall {
        pictures.into_iter().flatten().next().unwrap_or(color * grain(0.03, 0.2))
    } else if p.x < -1.9 && p.z > 1.1 && p.y < 1.9 {
        let book = glam::IVec3::new((p.x / 0.05).floor() as i32, (p.y / 0.32).floor() as i32, (p.z / 0.035).floor() as i32);
        Vec3::new(cell(book, 41), cell(book, 42), cell(book, 43)) * 0.7 + 0.15
    } else {
        color * grain(0.3, 0.05)
    }
}

/// A recording with the faults of a real one: the tracking drifts and trembles, the camera adapts
/// its brightness and white balance, pictures and depth maps are noisy. Two photos per frame.
/// `truth.jsonl` holds the poses without the faults.
pub fn write_rough(dir: &Path, frames: u32) -> Result<()> {
    std::fs::create_dir_all(dir.join("images"))?;
    std::fs::create_dir_all(dir.join("depth"))?;
    let session = Session { version: 1, title: "Rough demo room".into(), kind: Kind::Room };
    std::fs::write(dir.join("session.json"), serde_json::to_vec_pretty(&session)?)?;
    let blocks = furniture();
    let (size, ds) = (800u32, 320u32);
    let tan = [-1.0f32, 1.0, 1.0, -1.0];
    const STEP: f32 = 0.7;

    // Everything random comes first, so the pictures can be computed in any order.
    let mut dice = Dice(42);
    let (mut turn, mut shift, mut tint) = (0.0f32, Vec3::ZERO, Vec3::ZERO);
    let shots: Vec<_> = (0..frames)
        .map(|i| {
            let k = i as f32 / frames as f32;
            let a = k * 2.0 * std::f32::consts::TAU;
            let r = 0.55 + 0.35 * (a * 0.7).sin();
            let head = Vec3::new(1.7 * r * a.cos(), 1.55 + 0.12 * (a * 1.3).sin(), 1.3 * r * a.sin());
            let rot = Quat::from_euler(EulerRot::YXZ, a * 2.6, -0.2 + 0.6 * (a * 4.1).sin(), 0.05 * (a * 3.0).sin());
            if i > 0 {
                turn += dice.normal() * 0.0025 * STEP.sqrt();
                shift += dice.normal3() * Vec3::new(1.0, 0.3, 1.0) * 0.008 * STEP.sqrt();
            }
            tint = (tint + dice.normal3() * 0.008) * 0.95;
            let drift = Quat::from_rotation_y(turn);
            let tremble = Quat::from_scaled_axis(dice.normal3() * 0.0012);
            let measured = (drift * head + shift + dice.normal3() * 0.0012, drift * tremble * rot);
            (head, rot, measured, tint, dice.next().to_bits() as u64)
        })
        .collect();

    let next = std::sync::atomic::AtomicUsize::new(0);
    let lines = std::sync::Mutex::new(vec![]);
    let work = || -> Result<()> {
        loop {
            let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let Some(&(head, rot, (seen_head, seen_rot), tint, seed)) = shots.get(i) else { return Ok(()) };
            let mut dice = Dice(seed << 20 | i as u64);
            let t_ns = (i as f32 * STEP * 1000.0) as i64 * 1_000_000;
            let at = |offset: Vec3| {
                let pose = |p: Vec3, r: Quat| Pose { pos: (p + r * offset).into(), rot: r.into() };
                (pose(head, rot), pose(seen_head, seen_rot))
            };
            let mut out = vec![];
            // No two lenses are alike.
            for (cam, x, focal, cx, cy) in [("left", -0.032, 540.0f32, 396.0f32, 403.0f32), ("right", 0.032, 543.0, 405.0, 398.5)] {
                let (truth, seen) = at(Vec3::new(x, 0.0, -0.05));
                let light: Vec<Vec3> = (0..size * size)
                    .map(|n| {
                        let sum: Vec3 = [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)]
                            .iter()
                            .map(|(dx, dy)| {
                                let x = ((n % size) as f32 + dx - cx) / focal;
                                let y = ((n / size) as f32 + dy - cy) / focal;
                                let d = rot * Vec3::new(x, -y, -1.0);
                                let (t, c) = trace(&blocks, truth.position(), d);
                                detail(truth.position() + d * t, c)
                            })
                            .sum();
                        sum / 4.0
                    })
                    .collect();
                let mean = light.iter().map(|c| c.element_sum() / 3.0).sum::<f32>() / light.len() as f32;
                let gain = (0.6 / mean).clamp(0.6, 1.6).powf(0.8) * (Vec3::ONE + tint);
                let mut img = image::RgbImage::new(size, size);
                for (p, c) in img.pixels_mut().zip(&light) {
                    let c = *c * gain + dice.normal3() * 0.008;
                    p.0 = (c.clamp(Vec3::ZERO, Vec3::ONE) * 255.0 + 0.5).to_array().map(|v| v as u8);
                }
                let file = format!("images/{i:06}_{cam}.jpg");
                let f = std::fs::File::create(dir.join(&file))?;
                image::codecs::jpeg::JpegEncoder::new_with_quality(std::io::BufWriter::new(f), 93).encode_image(&img)?;
                let f = |pose| {
                    Frame::Image(ImageFrame {
                        file: file.clone(), t_ns, cam: cam.into(), w: size, h: size, fx: focal, fy: focal, cx, cy, pose,
                        gain: [1.0; 3], shade: Default::default(),
                    })
                };
                out.push((f(seen), f(truth)));
            }
            let (truth, seen) = at(Vec3::new(-0.01, 0.01, -0.05));
            let mut depth = Vec::with_capacity((ds * ds * 2) as usize);
            for n in 0..ds * ds {
                let x = tan[0] + ((n % ds) as f32 + 0.5) / ds as f32 * (tan[1] - tan[0]);
                let y = tan[2] + ((n / ds) as f32 + 0.5) / ds as f32 * (tan[3] - tan[2]);
                let z = trace(&blocks, truth.position(), rot * Vec3::new(x, y, -1.0)).0;
                let z = z + dice.normal() * 0.004 * z * z;
                depth.extend(((z * 1000.0) as u16).to_le_bytes());
            }
            let file = format!("depth/{i:06}.bin");
            std::fs::write(dir.join(&file), depth)?;
            let f = |pose| Frame::Depth(DepthFrame { file: file.clone(), t_ns, w: ds, h: ds, tan, pose, wrong: vec![] });
            out.push((f(seen), f(truth)));
            lines.lock().unwrap().push((i, out));
        }
    };
    std::thread::scope(|s| {
        let threads: Vec<_> = (0..std::thread::available_parallelism().map_or(4, |n| n.get())).map(|_| s.spawn(work)).collect();
        threads.into_iter().try_for_each(|t| t.join().unwrap())
    })?;
    let mut lines = lines.into_inner().unwrap();
    lines.sort_by_key(|l| l.0);
    let (mut seen, mut truth) = (String::new(), String::new());
    for (a, b) in lines.into_iter().flat_map(|l| l.1) {
        seen += &(serde_json::to_string(&a)? + "\n");
        truth += &(serde_json::to_string(&b)? + "\n");
    }
    std::fs::write(dir.join("truth.jsonl"), truth)?;
    std::fs::write(dir.join("frames.jsonl"), seen)?;
    Ok(())
}
