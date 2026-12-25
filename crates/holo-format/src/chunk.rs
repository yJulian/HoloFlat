//! HSP1: a block of splats quantised to 20 bytes each.

use crate::Splat;
use anyhow::{ensure, Result};
use glam::{Quat, Vec3};

pub const MAGIC: &[u8; 4] = b"HSP1";
pub const HEADER_LEN: usize = 40;
pub const RECORD_LEN: usize = 20;
const MIN_SCALE: f32 = 1e-4;

fn quant(v: f32, lo: f32, hi: f32, max: f32) -> f32 {
    if hi <= lo {
        return 0.0;
    }
    ((v - lo) / (hi - lo)).clamp(0.0, 1.0) * max + 0.5
}

fn dequant(v: f32, lo: f32, hi: f32, max: f32) -> f32 {
    lo + v / max * (hi - lo)
}

/// Smallest-three: the largest component is dropped, its index goes in the top 2 of 48 bits.
fn pack_quat(q: Quat) -> [u8; 6] {
    let mut c = q.normalize().to_array();
    let largest = (0..4).max_by(|&a, &b| c[a].abs().total_cmp(&c[b].abs())).unwrap();
    if c[largest] < 0.0 {
        c = c.map(|v| -v);
    }
    let limit = std::f32::consts::FRAC_1_SQRT_2;
    let mut bits = largest as u64;
    for (i, v) in c.iter().enumerate() {
        if i != largest {
            bits = (bits << 15) | quant(*v, -limit, limit, 32767.0) as u64;
        }
    }
    let b = bits.to_le_bytes();
    [b[0], b[1], b[2], b[3], b[4], b[5]]
}

fn unpack_quat(b: &[u8]) -> Quat {
    let bits = u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], 0, 0]);
    let largest = ((bits >> 45) & 3) as usize;
    let limit = std::f32::consts::FRAC_1_SQRT_2;
    let mut c = [0.0f32; 4];
    let mut shift = 30i32;
    let mut sum = 0.0;
    for (i, slot) in c.iter_mut().enumerate() {
        if i != largest {
            *slot = dequant(((bits >> shift) & 0x7fff) as f32, -limit, limit, 32767.0);
            sum += *slot * *slot;
            shift -= 15;
        }
    }
    c[largest] = (1.0f32 - sum).max(0.0).sqrt();
    Quat::from_array(c).normalize()
}

pub fn bounds(splats: &[Splat]) -> (Vec3, Vec3) {
    splats.iter().fold((Vec3::INFINITY, Vec3::NEG_INFINITY), |(lo, hi), s| {
        (lo.min(s.position), hi.max(s.position))
    })
}

/// Encodes splats in the order given. Callers put the most important first.
pub fn encode(splats: &[Splat]) -> Vec<u8> {
    let (lo, hi) = if splats.is_empty() { (Vec3::ZERO, Vec3::ZERO) } else { bounds(splats) };
    let logs = |s: &Splat| s.scale.max(Vec3::splat(MIN_SCALE)).to_array().map(f32::ln);
    let (mut slo, mut shi) = (f32::INFINITY, f32::NEG_INFINITY);
    for v in splats.iter().flat_map(logs) {
        slo = slo.min(v);
        shi = shi.max(v);
    }
    if splats.is_empty() {
        (slo, shi) = (0.0, 0.0);
    }

    let mut out = Vec::with_capacity(HEADER_LEN + splats.len() * RECORD_LEN);
    out.extend(MAGIC);
    out.extend((splats.len() as u32).to_le_bytes());
    for v in lo.to_array().into_iter().chain(hi.to_array()).chain([slo, shi]) {
        out.extend(v.to_le_bytes());
    }
    for s in splats {
        for i in 0..3 {
            out.extend((quant(s.position[i], lo[i], hi[i], 65535.0) as u16).to_le_bytes());
        }
        out.extend(pack_quat(s.rotation));
        out.extend(s.color.to_array().map(|v| quant(v, 0.0, 1.0, 255.0) as u8));
        out.push(quant(s.opacity, 0.0, 1.0, 255.0) as u8);
        out.extend(logs(s).map(|v| quant(v, slo, shi, 255.0) as u8));
        out.push(0);
    }
    out
}

/// Decodes a chunk. A chunk cut off after any whole record still decodes, so that
/// a reader can fetch only the most important splats.
pub fn decode(data: &[u8]) -> Result<Vec<Splat>> {
    ensure!(data.len() >= HEADER_LEN && &data[..4] == MAGIC, "not an HSP1 chunk");
    let f = |o: usize| f32::from_le_bytes(data[o..o + 4].try_into().unwrap());
    let count = u32::from_le_bytes(data[4..8].try_into().unwrap()) as usize;
    let lo = Vec3::new(f(8), f(12), f(16));
    let hi = Vec3::new(f(20), f(24), f(28));
    let (slo, shi) = (f(32), f(36));
    Ok(data[HEADER_LEN..]
        .as_chunks::<RECORD_LEN>()
        .0
        .iter()
        .take(count)
        .map(|r| {
            let p = |i: usize| {
                let raw = u16::from_le_bytes([r[i * 2], r[i * 2 + 1]]) as f32;
                dequant(raw, lo[i], hi[i], 65535.0)
            };
            let s = |i: usize| dequant(r[16 + i] as f32, slo, shi, 255.0).exp();
            Splat {
                position: Vec3::new(p(0), p(1), p(2)),
                rotation: unpack_quat(&r[6..12]),
                color: Vec3::new(r[12] as f32, r[13] as f32, r[14] as f32) / 255.0,
                opacity: r[15] as f32 / 255.0,
                scale: Vec3::new(s(0), s(1), s(2)),
            }
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_is_close_for_every_largest_quaternion_component() {
        let quats = [
            Quat::from_xyzw(0.9, 0.1, -0.2, 0.3),
            Quat::from_xyzw(0.1, -0.9, 0.2, 0.3),
            Quat::from_xyzw(-0.1, 0.2, 0.9, -0.3),
            Quat::from_xyzw(0.1, 0.2, 0.3, -0.9),
        ];
        let splats: Vec<Splat> = quats
            .iter()
            .enumerate()
            .map(|(i, q)| Splat {
                position: Vec3::new(i as f32 * 0.7, -1.0, 2.0 - i as f32 * 0.3),
                scale: Vec3::new(0.001, 0.02, 0.05 + i as f32 * 0.01),
                rotation: q.normalize(),
                color: Vec3::new(0.2, 0.5, 1.0),
                opacity: 0.8,
            })
            .collect();
        for (a, b) in splats.iter().zip(decode(&encode(&splats)).unwrap()) {
            assert!(a.position.distance(b.position) < 1e-4);
            assert!(a.rotation.dot(b.rotation).abs() > 0.99999);
            assert!((a.scale / b.scale - Vec3::ONE).abs().max_element() < 0.02);
            assert!((a.color - b.color).abs().max_element() < 0.003);
            assert!((a.opacity - b.opacity).abs() < 0.003);
        }
    }

    #[test]
    fn truncated_chunk_yields_prefix_and_garbage_is_rejected() {
        let s = Splat {
            position: Vec3::ONE,
            scale: Vec3::splat(0.01),
            rotation: Quat::IDENTITY,
            color: Vec3::ONE,
            opacity: 1.0,
        };
        let data = encode(&[s; 5]);
        assert_eq!(decode(&data[..HEADER_LEN + 2 * RECORD_LEN + 7]).unwrap().len(), 2);
        assert!(decode(b"nope").is_err());
        assert!(decode(&encode(&[])).unwrap().is_empty());
    }
}
