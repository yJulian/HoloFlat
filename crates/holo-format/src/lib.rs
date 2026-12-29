//! The `.holo` container and the splat encoding. The format is specified in docs/FORMAT.md.

pub mod chunk;
pub mod container;
pub mod ply;

pub use container::{pack, read_manifest, read_splats, rewrite, write_holo, ChunkInfo, Kind, Level, Manifest, Spawn, WriteOptions};

use glam::{Quat, Vec3};

/// One Gaussian splat in linear (not log or logit) units.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Splat {
    pub position: Vec3,
    /// Standard deviation along each local axis, in metres.
    pub scale: Vec3,
    pub rotation: Quat,
    /// Display colour, 0..1.
    pub color: Vec3,
    pub opacity: f32,
}

impl Splat {
    pub fn is_finite(&self) -> bool {
        self.position.is_finite()
            && self.scale.is_finite()
            && self.rotation.is_finite()
            && self.rotation.length_squared() > 1e-12
            && self.color.is_finite()
            && self.opacity.is_finite()
    }

    /// Rough visual weight: opacity times the area of the largest face.
    pub fn importance(&self) -> f32 {
        let s = self.scale;
        self.opacity * (s.x * s.y).max(s.y * s.z).max(s.x * s.z)
    }
}
