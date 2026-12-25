//! The de facto 3D Gaussian Splatting PLY layout, as written by Brush, gsplat and others.

use crate::Splat;
use anyhow::{bail, ensure, Context, Result};
use glam::{Quat, Vec3};
use std::io::{BufRead, Read, Write};

const SH_C0: f32 = 0.282_094_8;

/// Reads a binary little-endian splat PLY. Broken splats (NaN, zero rotation) are dropped.
pub fn read(mut input: impl BufRead) -> Result<Vec<Splat>> {
    let mut line = String::new();
    let mut next = |input: &mut dyn BufRead| -> Result<String> {
        line.clear();
        ensure!(input.take(4096).read_line(&mut line)? > 0, "PLY header ends early");
        Ok(line.trim().to_string())
    };
    ensure!(next(&mut input)? == "ply", "not a PLY file");
    let (mut count, mut in_vertex, mut stride) = (0usize, false, 0usize);
    let mut props: Vec<(String, usize)> = Vec::new();
    loop {
        let l = next(&mut input)?;
        let w: Vec<&str> = l.split_whitespace().collect();
        match w.as_slice() {
            ["end_header"] => break,
            ["format", f, _] => ensure!(*f == "binary_little_endian", "unsupported PLY format {f}"),
            ["element", "vertex", n] => {
                count = n.parse()?;
                in_vertex = true;
            }
            ["element", ..] => {
                ensure!(in_vertex, "elements before 'vertex' are not supported");
                in_vertex = false;
            }
            ["property", "list", ..] if in_vertex => bail!("list property in vertex element"),
            ["property", ty, name] if in_vertex => {
                let size = match *ty {
                    "float" | "float32" | "int" | "uint" | "int32" | "uint32" => 4,
                    "uchar" | "char" | "uint8" | "int8" => 1,
                    "short" | "ushort" | "int16" | "uint16" => 2,
                    "double" | "float64" => 8,
                    _ => bail!("unknown PLY type {ty}"),
                };
                if matches!(*ty, "float" | "float32") {
                    props.push((name.to_string(), stride));
                }
                stride += size;
            }
            _ => {}
        }
    }
    let find = |name: &str| {
        props
            .iter()
            .find(|p| p.0 == name)
            .map(|p| p.1)
            .with_context(|| format!("PLY has no float property '{name}', so it is not a splat file"))
    };
    let names = [
        "x", "y", "z", "f_dc_0", "f_dc_1", "f_dc_2", "opacity", "scale_0", "scale_1", "scale_2",
        "rot_0", "rot_1", "rot_2", "rot_3",
    ];
    let mut offs = [0usize; 14];
    for (o, n) in offs.iter_mut().zip(names) {
        *o = find(n)?;
    }

    let mut out = Vec::new();
    let mut row = vec![0u8; stride];
    for i in 0..count {
        input.read_exact(&mut row).with_context(|| format!("PLY ends at splat {i} of {count}"))?;
        let v = offs.map(|o| f32::from_le_bytes(row[o..o + 4].try_into().unwrap()));
        let mut s = Splat {
            position: Vec3::new(v[0], v[1], v[2]),
            color: (Vec3::new(v[3], v[4], v[5]) * SH_C0 + 0.5).clamp(Vec3::ZERO, Vec3::ONE),
            opacity: 1.0 / (1.0 + (-v[6]).exp()),
            scale: Vec3::new(v[7].exp(), v[8].exp(), v[9].exp()),
            rotation: Quat::from_xyzw(v[11], v[12], v[13], v[10]),
        };
        if s.is_finite() {
            s.rotation = s.rotation.normalize();
            out.push(s);
        }
    }
    Ok(out)
}

pub fn write(mut out: impl Write, splats: &[Splat]) -> Result<()> {
    write!(out, "ply\nformat binary_little_endian 1.0\nelement vertex {}\n", splats.len())?;
    for p in [
        "x", "y", "z", "f_dc_0", "f_dc_1", "f_dc_2", "opacity", "scale_0", "scale_1", "scale_2",
        "rot_0", "rot_1", "rot_2", "rot_3",
    ] {
        writeln!(out, "property float {p}")?;
    }
    writeln!(out, "end_header")?;
    for s in splats {
        let c = (s.color - 0.5) / SH_C0;
        let o = s.opacity.clamp(1e-4, 1.0 - 1e-4);
        let l = s.scale.max(Vec3::splat(1e-6));
        let q = s.rotation;
        for v in [
            s.position.x, s.position.y, s.position.z, c.x, c.y, c.z, (o / (1.0 - o)).ln(),
            l.x.ln(), l.y.ln(), l.z.ln(), q.w, q.x, q.y, q.z,
        ] {
            out.write_all(&v.to_le_bytes())?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_and_bad_input() {
        let s = Splat {
            position: Vec3::new(1.0, 2.0, -3.0),
            scale: Vec3::new(0.01, 0.02, 0.003),
            rotation: Quat::from_rotation_y(0.7),
            color: Vec3::new(0.1, 0.6, 0.9),
            opacity: 0.7,
        };
        let mut nan = s;
        nan.position.x = f32::NAN;
        let mut buf = Vec::new();
        write(&mut buf, &[s, nan]).unwrap();
        let back = read(&buf[..]).unwrap();
        assert_eq!(back.len(), 1);
        assert!(back[0].position.distance(s.position) < 1e-5);
        assert!(back[0].color.distance(s.color) < 1e-4);
        assert!((back[0].opacity - 0.7).abs() < 1e-4);
        assert!(back[0].rotation.dot(s.rotation).abs() > 0.9999);
        assert!(read(&buf[..buf.len() - 3]).is_err());
        assert!(read(&b"hello\n"[..]).is_err());
    }
}
