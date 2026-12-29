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
    write_room(dir, frames, "Demo room", |i, a| {
        (Vec3::new(0.7 * a.cos(), 1.6, 0.6 * a.sin()), [-0.65f32, 0.0, 0.5][i as usize % 3])
    })
}

/// Somebody who sits at the table the whole time and looks down at it, so that the floor is hardly in the pictures.
pub fn write_desk(dir: &Path, frames: u32) -> Result<()> {
    write_room(dir, frames, "Demo desk", |_, a| {
        (Vec3::new(1.85 + 0.05 * a.sin(), 1.25, -0.3 + 0.05 * a.cos()), -0.9 + 0.2 * (a * 3.0).sin())
    })
}

/// The head and the pitch of the camera at photo `i`, where `a` is the share of the way round, in radians.
fn write_room(dir: &Path, frames: u32, title: &str, place: impl Fn(u32, f32) -> (Vec3, f32)) -> Result<()> {
    std::fs::create_dir_all(dir.join("images"))?;
    std::fs::create_dir_all(dir.join("depth"))?;
    let session = Session { version: 1, title: title.into(), kind: Kind::Room };
    std::fs::write(dir.join("session.json"), serde_json::to_vec_pretty(&session)?)?;
    let mut index = std::io::BufWriter::new(std::fs::File::create(dir.join("frames.jsonl"))?);
    let blocks = furniture();
    let (iw, ih, focal) = (480u32, 480u32, 260.0f32);
    let (dw, dh) = (160u32, 160u32);
    let tan = [-1.0f32, 1.0, 1.0, -1.0];

    for i in 0..frames {
        let a = i as f32 / frames as f32 * std::f32::consts::TAU;
        let (head, pitch) = place(i, a);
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

/// How far one step of the stairs rises and how deep it is.
pub const RISE: f32 = 0.18;
pub const RUN: f32 = 0.27;
/// Height of the landing and the gallery, 16 steps up.
pub const UPSTAIRS: f32 = 16.0 * RISE;
/// Height of the sunken part.
pub const SUNKEN: f32 = -0.9;
const STAIRS_LO: Vec3 = Vec3::new(-2.5, -0.9, -2.0);
const STAIRS_HI: Vec3 = Vec3::new(8.5, 5.4, 2.0);

fn stairs_blocks() -> Vec<Block> {
    let b = |lo: [f32; 3], hi: [f32; 3], c: [f32; 3]| Block { lo: lo.into(), hi: hi.into(), color: c.into() };
    let mut all = vec![
        b([0.35, -0.95, -2.0], [8.5, 0.0, 2.0], [0.62, 0.45, 0.30]),
        b([6.32, 2.63, -2.0], [8.5, 2.88, 2.0], [0.55, 0.55, 0.60]), // landing
        b([2.0, 2.63, 0.0], [6.32, 2.88, 2.0], [0.55, 0.60, 0.55]),  // gallery above the way below
        b([3.4, 0.0, 1.2], [4.6, 0.75, 1.9], [0.60, 0.40, 0.22]),    // a table beside the way
    ];
    // Closed steps down into the sunken part, then the flight up to the landing.
    for i in 0..5 {
        let x = -1.0 + i as f32 * RUN;
        all.push(b([x, -0.95, -2.0], [x + RUN, SUNKEN + (i + 1) as f32 * RISE, 2.0], [0.7, 0.6, 0.5]));
    }
    for i in 0..16 {
        let x = 2.0 + i as f32 * RUN;
        all.push(b([x, 0.0, -2.0], [x + RUN, (i + 1) as f32 * RISE, -1.0], [0.75, 0.70, 0.62]));
    }
    all
}

/// The true floor under somebody at a place, for somebody who is upstairs or not. On steps it is the slope.
pub fn stairs_floor(x: f32, z: f32, upstairs: bool) -> f32 {
    if upstairs && (x > 6.32 || (z > 0.0 && x > 2.0)) {
        return UPSTAIRS;
    }
    if x < -1.0 {
        return SUNKEN;
    }
    if x < 0.35 {
        return SUNKEN + (x + 1.0) / RUN * RISE;
    }
    if z < -1.0 && x > 2.0 {
        return ((x - 2.0) / RUN * RISE).min(UPSTAIRS);
    }
    0.0
}

/// Like `trace`, for the stairs: no floor and no ceiling of their own, only the box around everything.
fn trace_stairs(blocks: &[Block], o: Vec3, d: Vec3) -> (f32, Vec3) {
    let d = Vec3::select(d.abs().cmplt(Vec3::splat(1e-7)), Vec3::splat(1e-7), d);
    let inv = d.recip();
    let mut t = slab(o, inv, STAIRS_LO, STAIRS_HI).1;
    let mut color = Vec3::new(0.86, 0.84, 0.78);
    for b in blocks {
        let (near, far) = slab(o, inv, b.lo, b.hi);
        if near > 0.0 && near < far && near < t {
            t = near;
            color = b.color;
        }
    }
    let p = o + d * t;
    let checker = ((p.x / 0.3).floor() + (p.y / 0.3).floor() + (p.z / 0.3).floor()).rem_euclid(2.0);
    (t, color * (0.8 + 0.2 * checker))
}

/// A place on the way of the stairs recording: where the feet were, and whether it was upstairs.
pub struct Step {
    pub foot: Vec3,
    pub upstairs: bool,
}

/// A recording of somebody who walks down into a sunken part, up a flight of stairs with closed steps to a landing, along
/// a gallery that is above the way they walked before, and down again. Every second photo has a depth map. Returns where
/// the feet were at each photo, in the order of the photos. The way keeps close to the edges, so the cells reach into the
/// air beside them.
pub fn write_stairs(dir: &Path) -> Result<Vec<Step>> {
    std::fs::create_dir_all(dir.join("images"))?;
    std::fs::create_dir_all(dir.join("depth"))?;
    let session = Session { version: 1, title: "Stairs".into(), kind: Kind::Room };
    std::fs::write(dir.join("session.json"), serde_json::to_vec_pretty(&session)?)?;
    let mut index = std::io::BufWriter::new(std::fs::File::create(dir.join("frames.jsonl"))?);
    let blocks = stairs_blocks();
    // x, z, upstairs
    let corners: [(f32, f32, bool); 16] = [(1.2, 0.5, false), (7.6, 0.7, false), (7.6, -0.3, false), (1.2, -0.4, false), (-1.8, 0.8, false),
        (-1.8, -0.8, false), (1.2, -1.3, false), (6.5, -1.3, false), (7.6, -1.0, true), (7.4, 1.0, true), (2.6, 1.0, true),
        (2.6, 0.3, true), (7.3, 0.3, true), (7.3, -1.5, true), (6.4, -1.5, true), (4.0, -1.5, false)];
    let mut spots = vec![];
    for w in corners.windows(2) {
        let (a, b) = (w[0], w[1]);
        let len = (b.0 - a.0).hypot(b.1 - a.1);
        for i in 0..(len / 0.2).ceil() as usize {
            let k = i as f32 * 0.2 / len;
            let (x, z) = (a.0 + (b.0 - a.0) * k, a.1 + (b.1 - a.1) * k);
            let upstairs = !(z < -1.0 && x < 6.32) && (a.2 || b.2 && x > 6.32);
            spots.push((Step { foot: Vec3::new(x, stairs_floor(x, z, upstairs), z), upstairs }, (b.0 - a.0, b.1 - a.1)));
        }
    }
    let mut dice = Dice(1);
    let (iw, focal, dw) = (320u32, 175.0f32, 160u32);
    let tan = [-1.2f32, 1.0, 1.0, -1.3];
    for (i, (step, way)) in spots.iter().enumerate() {
        let a = i as f32;
        let head = step.foot + Vec3::new(0.0, 1.55 + 0.03 * (a * 0.9).sin(), 0.0);
        // Looks along the way, but turns and nods.
        let yaw = (-way.0).atan2(-way.1) + 1.1 * (a * 0.35).sin();
        let rot = Quat::from_euler(EulerRot::YXZ, yaw, -0.25 + 0.45 * (a * 0.6).sin(), 0.0);
        let t_ns = i as i64 * 300_000_000;
        let cam = Pose { pos: (head + rot * Vec3::new(-0.03, 0.0, -0.05)).into(), rot: rot.into() };
        let img = image::RgbImage::from_fn(iw, iw, |x, y| {
            let d = Vec3::new((x as f32 + 0.5 - iw as f32 / 2.0) / focal, -(y as f32 + 0.5 - iw as f32 / 2.0) / focal, -1.0);
            image::Rgb((trace_stairs(&blocks, cam.position(), rot * d).1 * 255.0).to_array().map(|v| v.min(255.0) as u8))
        });
        let file = format!("images/{i:06}.jpg");
        img.save(dir.join(&file))?;
        let f = Frame::Image(ImageFrame {
            file, t_ns, cam: "left".into(), w: iw, h: iw, fx: focal, fy: focal, cx: iw as f32 / 2.0, cy: iw as f32 / 2.0,
            pose: cam, gain: [1.0; 3], shade: Default::default(),
        });
        writeln!(index, "{}", serde_json::to_string(&f)?)?;
        if i % 2 == 1 {
            continue;
        }
        let mut depth = Vec::with_capacity((dw * dw * 2) as usize);
        for y in 0..dw {
            for x in 0..dw {
                let d = Vec3::new(
                    tan[0] + (x as f32 + 0.5) / dw as f32 * (tan[1] - tan[0]),
                    tan[2] + (y as f32 + 0.5) / dw as f32 * (tan[3] - tan[2]),
                    -1.0,
                );
                let z = trace_stairs(&blocks, cam.position(), rot * d).0;
                let z = z + dice.normal() * 0.004 * z * z;
                depth.extend(((z.max(0.0) * 1000.0) as u16).to_le_bytes());
            }
        }
        let file = format!("depth/{i:06}.bin");
        std::fs::write(dir.join(&file), depth)?;
        let f = Frame::Depth(DepthFrame { file, t_ns, w: dw, h: dw, tan, pose: cam, wrong: vec![] });
        writeln!(index, "{}", serde_json::to_string(&f)?)?;
    }
    index.flush()?;
    Ok(spots.into_iter().map(|s| s.0).collect())
}
