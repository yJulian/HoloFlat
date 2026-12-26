//! Removes splats that float in the air. Where few photos look, a computation puts something in front of the
//! camera that happens to fit them. The depth sensor often looked right through such a place, so nothing is there.
//!
//! The result alone is worse than before, because the photos were explained with these splats. The computation has
//! to go on afterwards, which fills the gaps and hardly brings any back.

use crate::recording::{DepthFrame, Recording};
use anyhow::Result;
use holo_format::Splat;

/// Metres a surface has to be behind the splat, at the sensor and more for each metre of distance.
const MARGIN: f32 = 0.10;
const MARGIN_PER_METRE: f32 = 0.05;
/// Pixels of the depth map on each side of the splat that all have to be behind it. Leaves and cables are
/// missing in the depth maps as well, but something around them mostly is not.
const AROUND: i32 = 2;
/// Depth maps that have to look through a splat, and this many for each one that finds a surface there.
const LEAST: u32 = 3;
const PER_SURFACE: u32 = 4;
/// Below this many metres the sensor is unreliable.
const NEAR: f32 = 0.25;

#[derive(Clone, Copy, Default, Debug)]
struct Votes {
    through: u32,
    surface: u32,
}

impl Votes {
    fn floats(self) -> bool {
        self.through >= LEAST && self.through >= PER_SURFACE * self.surface
    }
}

fn vote(s: &Splat, d: &DepthFrame, depth: &[u16], votes: &mut Votes) {
    let p = d.pose.rotation().inverse() * (s.position - d.pose.position());
    let z = -p.z;
    if z < NEAR {
        return;
    }
    let [l, r, u, b] = d.tan;
    let x = (p.x / z - l) / (r - l) * d.w as f32;
    let y = (p.y / z - u) / (b - u) * d.h as f32;
    let edge = AROUND as f32;
    if !(x >= edge && y >= edge && x < d.w as f32 - edge && y < d.h as f32 - edge) {
        return;
    }
    let (mut nearest, mut farthest) = (f32::MAX, 0.0f32);
    for row in y as i32 - AROUND..=y as i32 + AROUND {
        for column in x as i32 - AROUND..=x as i32 + AROUND {
            let m = depth[row as usize * d.w as usize + column as usize] as f32 / 1000.0;
            if m == 0.0 {
                return; // the sensor does not know
            }
            (nearest, farthest) = (nearest.min(m), farthest.max(m));
        }
    }
    let margin = MARGIN + MARGIN_PER_METRE * z;
    if z + margin < nearest {
        votes.through += 1;
    } else if z - margin <= farthest {
        votes.surface += 1;
    } // otherwise it is hidden behind something
}

/// The splats that do not float, in the same order.
pub fn run(rec: &Recording, splats: &[Splat]) -> Result<Vec<Splat>> {
    let mut votes = vec![Votes::default(); splats.len()];
    let threads = std::thread::available_parallelism().map_or(4, |n| n.get());
    let part = splats.len().div_ceil(threads).max(1);
    for d in &rec.depths {
        // A broken depth map costs its votes, not the scan.
        let Ok(depth) = rec.read_depth(d) else { continue };
        std::thread::scope(|scope| {
            for (votes, splats) in votes.chunks_mut(part).zip(splats.chunks(part)) {
                let depth = &depth;
                scope.spawn(move || votes.iter_mut().zip(splats).for_each(|(v, s)| vote(s, d, depth, v)));
            }
        });
    }
    Ok(splats.iter().zip(votes).filter(|(_, v)| !v.floats()).map(|(s, _)| *s).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::recording::{Pose, Session};
    use glam::{Quat, Vec3};

    /// Depth maps from places 10 cm apart that all look at a wall 3 m in front of the first one.
    /// `measure` changes what the sensor says: map, column, row, millimetres.
    fn wall(name: &str, maps: usize, measure: impl Fn(usize, u32, u32) -> u16) -> (Recording, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("holoflat-clean-{name}-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("depth")).unwrap();
        let depths = (0..maps)
            .map(|i| {
                let file = format!("depth/{i}.bin");
                let mm = (0..80 * 80).flat_map(|k| measure(i, k % 80, k / 80).to_le_bytes()).collect::<Vec<u8>>();
                std::fs::write(dir.join(&file), mm).unwrap();
                let pose = Pose { pos: [i as f32 * 0.1, 1.5, 0.0], rot: [0.0, 0.0, 0.0, 1.0] };
                DepthFrame { file, t_ns: 0, w: 80, h: 80, tan: [-1.0, 1.0, 1.0, -1.0], pose }
            })
            .collect();
        let session = Session { version: 1, title: String::new(), kind: Default::default() };
        (Recording { dir: dir.clone(), session, images: vec![], depths }, dir)
    }

    fn at(x: f32, y: f32, z: f32) -> Splat {
        let (scale, color) = (Vec3::splat(0.02), Vec3::splat(0.5));
        Splat { position: Vec3::new(x, y, z), scale, rotation: Quat::IDENTITY, color, opacity: 1.0 }
    }

    fn left(rec: &Recording, s: Splat) -> bool {
        run(rec, &[s]).unwrap().len() == 1
    }

    #[test]
    fn only_what_floats_in_front_of_the_wall_goes() {
        let (rec, dir) = wall("wall", 5, |_, _, _| 3000);
        assert!(!left(&rec, at(0.2, 1.5, -1.5)), "in the middle of the room");
        assert!(left(&rec, at(0.2, 1.5, -3.0)), "on the wall");
        assert!(left(&rec, at(0.2, 1.5, -2.85)), "flat things on the wall");
        assert!(left(&rec, at(0.2, 1.5, -3.5)), "behind the wall nobody knows");
        assert!(left(&rec, at(0.2, 1.5, 1.5)), "behind the back as well");
        assert!(left(&rec, at(9.0, 1.5, -1.5)), "and beside the view");
        assert!(left(&rec, at(0.2, 1.5, -0.1)), "too near for the sensor");
        let many: Vec<Splat> = (0..1000).map(|i| at(0.2, 1.5, if i % 3 == 0 { -1.5 } else { -3.0 + i as f32 * 1e-5 })).collect();
        let kept = run(&rec, &many).unwrap();
        let real: Vec<Vec3> = many.iter().map(|s| s.position).filter(|p| p.z < -2.0).collect();
        assert_eq!(kept.iter().map(|s| s.position).collect::<Vec<_>>(), real, "the order stays");
        assert!(run(&rec, &[]).unwrap().is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn doubts_keep_a_splat() {
        let floating = at(0.2, 1.5, -1.5);
        let (few, a) = wall("few", 2, |_, _, _| 3000);
        assert!(left(&few, floating), "two depth maps are not enough");
        let (seen, b) = wall("seen", 6, |i, _, _| if i < 2 { 1500 } else { 3000 });
        assert!(left(&seen, floating), "two of six find a surface there");
        let (blind, c) = wall("blind", 6, |_, _, _| 0);
        assert!(left(&blind, floating), "no measurement is not a look through");
        // A thin pole next to the splat, two pixels wide: column 40 is x = 0 for the first map.
        let (pole, d) = wall("pole", 6, |i, x, _| {
            let column = 40.0 + (0.2 - i as f32 * 0.1) / 1.5 * 40.0;
            if (x as f32 - column - 1.0).abs() <= 1.0 { 1500 } else { 3000 }
        });
        assert!(left(&pole, floating), "close to something thin");
        let (mut broken, e) = wall("broken", 3, |_, _, _| 3000);
        broken.depths[0].file = "depth/missing.bin".into();
        assert!(left(&broken, floating), "a missing depth map does not vote, and is no error");
        for dir in [a, b, c, d, e] {
            std::fs::remove_dir_all(dir).unwrap();
        }
    }
}
