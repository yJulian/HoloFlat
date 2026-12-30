//! Removes haze: splats in the air that happen to fit the photos. They are nearly invisible from where the photos
//! were taken, and a veil from everywhere else. The depth sensor looked right through such places, so nothing is there.
//!
//! Haze replaces what it hides. On a bare wall, where one spot looks like the next, there is often nothing behind it.
//! So the holes are filled from the depth maps, and the computation has to go on afterwards.
//!
//! The depth maps themselves have points in the air as well, above all at the edges of leaves and furniture. A
//! computation that starts with those begins with haze.

use crate::draw::{on_all_cores, trace, View};
use crate::recording::{DepthFrame, Recording};
use anyhow::Result;
use glam::Vec3;
use holo_format::Splat;
use std::sync::Mutex;

/// Metres a surface has to be behind the splat, at the sensor and more for each metre of distance.
const MARGIN: f32 = 0.10;
const MARGIN_PER_METRE: f32 = 0.05;
/// Pixels of the depth map on each side that all have to be behind the splat. Leaves and cables are missing in the
/// depth maps as well, but something around them mostly is not.
const AROUND: i32 = 3;
/// Edge length of the pictures that are drawn for this. The haze is coarse.
const PIXELS: u32 = 160;
/// Splats go that take more than this share of the light they take at surfaces in the air, and this much at all, in
/// pixels.
const PER_SURFACE: f32 = 0.5;
const LEAST: f32 = 3.0;
/// Metres around the cameras where the head was, so nothing else can be there.
const HEAD: f32 = 0.25;
/// What is behind the haze becomes visible only when it is gone, and may be haze as well.
const ROUNDS: usize = 8;
/// Below this many metres the sensor is unreliable.
const NEAR: f32 = 0.25;
/// Share of the light that has to get through where a surface was measured, to call it a hole.
const HOLE: f32 = 0.35;

/// Light that splats take, in pixels.
#[derive(Clone, Copy, Default)]
struct Light {
    in_the_air: f32,
    at_surfaces: f32,
}

/// Nearest measurement around a pixel of the depth map in metres. 0 if the sensor does not know.
fn nearest(d: &DepthFrame, depth: &[u16], x: i32, y: i32) -> f32 {
    let (w, h) = (d.w as i32, d.h as i32);
    if x < AROUND || y < AROUND || x + AROUND >= w || y + AROUND >= h {
        return 0.0;
    }
    let around = (y - AROUND..=y + AROUND).flat_map(|y| {
        let row = (y * w) as usize;
        &depth[row + (x - AROUND) as usize..=row + (x + AROUND) as usize]
    });
    around.min().map_or(0.0, |mm| *mm as f32 / 1000.0)
}

/// The same for each pixel of the drawn picture.
fn measured(d: &DepthFrame, depth: &[u16]) -> Vec<f32> {
    let at = |i: u32, size: u32| ((i as f32 + 0.5) / PIXELS as f32 * size as f32) as i32;
    (0..PIXELS * PIXELS).map(|i| nearest(d, depth, at(i % PIXELS, d.w), at(i / PIXELS, d.h))).collect()
}

/// For each point whether more depth maps find a surface there than look through it.
pub fn on_surfaces(rec: &Recording, points: &[Vec3]) -> Vec<bool> {
    let votes = Mutex::new(vec![0i32; points.len()]);
    on_all_cores(rec.depths.len(), |i| {
        let d = &rec.depths[i];
        let Ok(depth) = rec.read_depth(d) else { return };
        let vote = |(at, z): (usize, f32)| {
            let around = nearest(d, &depth, (at % d.w as usize) as i32, (at / d.w as usize) as i32);
            let margin = 0.5 * (MARGIN + MARGIN_PER_METRE * z);
            match depth[at] as f32 / 1000.0 {
                _ if z < NEAR => 0,
                here if here > 0.0 && (here - z).abs() < margin => 1,
                _ if around > z + margin => -1,
                _ => 0, // hidden behind something, or the sensor does not know
            }
        };
        let mine: Vec<i32> = View::depth(d, d.w, d.h).points(points.iter().copied()).map(|p| p.map_or(0, vote)).collect();
        votes.lock().unwrap().iter_mut().zip(mine).for_each(|(v, m)| *v += m);
    });
    votes.into_inner().unwrap().into_iter().map(|v| v > 0).collect()
}

/// What each splat takes, and the share of all light that is lost in the air.
fn light(rec: &Recording, splats: &[Splat], check: &(impl Fn() -> Result<()> + Sync)) -> Result<(Vec<Light>, f32)> {
    let all = Mutex::new((vec![Light::default(); splats.len()], 0.0f64, 0usize));
    on_all_cores(rec.depths.len(), |i| {
        let d = &rec.depths[i];
        // A broken depth map costs its votes, not the scan.
        let (Ok(()), Ok(depth)) = (check(), rec.read_depth(d)) else { return };
        let surface = measured(d, &depth);
        let mut mine = vec![];
        trace(splats, &View::depth(d, PIXELS, PIXELS), |pixel, splat, z, light| {
            if surface[pixel] > 0.0 {
                mine.push((splat, z + MARGIN + MARGIN_PER_METRE * z < surface[pixel], light));
            }
        });
        let mut all = all.lock().unwrap();
        for (splat, in_the_air, light) in mine {
            if in_the_air {
                all.0[splat].in_the_air += light;
                all.1 += light as f64;
            } else {
                all.0[splat].at_surfaces += light;
            }
        }
        all.2 += surface.iter().filter(|z| **z > 0.0).count();
    });
    check()?;
    let (list, lost, pixels) = all.into_inner().unwrap();
    Ok((list, (lost / pixels.max(1) as f64) as f32))
}

/// The splats that are no haze, in the same order, and the share of the light the haze took.
pub fn run(rec: &Recording, splats: &[Splat], check: impl Fn() -> Result<()> + Sync) -> Result<(Vec<Splat>, f32)> {
    let mut left = splats.to_vec();
    let mut lost = None;
    for _ in 0..ROUNDS {
        let (light, share) = light(rec, &left, &check)?;
        lost.get_or_insert(share);
        let before = left.len();
        let mut light = light.iter();
        left.retain(|s| {
            let l = light.next().unwrap();
            let air = l.in_the_air > LEAST && l.in_the_air > PER_SURFACE * l.at_surfaces;
            let head = || rec.images.iter().any(|f| f.pose.position().distance_squared(s.position) < HEAD * HEAD);
            !air && (l.at_surfaces > l.in_the_air || !head())
        });
        if before - left.len() <= splats.len() / 1000 {
            break;
        }
    }
    Ok((left, lost.unwrap_or(0.0)))
}

/// Those of the `surfaces` from the depth maps that are missing among the splats, at most `most`.
pub fn holes(rec: &Recording, splats: &[Splat], surfaces: &[Splat], most: usize) -> Vec<Splat> {
    let sums = Mutex::new(vec![(0.0f32, 0u32); surfaces.len()]);
    on_all_cores(rec.depths.len(), |i| {
        let d = &rec.depths[i];
        let Ok(depth) = rec.read_depth(d) else { return };
        let (view, exact) = (View::depth(d, PIXELS, PIXELS), View::depth(d, d.w, d.h));
        let mut through = vec![1.0f32; (PIXELS * PIXELS) as usize];
        trace(splats, &view, |pixel, _, _, light| through[pixel] -= light);
        let positions = || surfaces.iter().map(|s| s.position);
        let mut sums = sums.lock().unwrap();
        for ((sum, coarse), fine) in sums.iter_mut().zip(view.points(positions())).zip(exact.points(positions())) {
            let (Some((pixel, z)), Some((at, _))) = (coarse, fine) else { continue };
            // Only from where this surface is the first one.
            let measured = depth[at] as f32 / 1000.0;
            if z >= NEAR && (measured - z).abs() < 0.5 * MARGIN + 0.5 * MARGIN_PER_METRE * z {
                *sum = (sum.0 + through[pixel], sum.1 + 1);
            }
        }
    });
    let sums = sums.into_inner().unwrap();
    let open = |v: &(f32, u32)| v.1 > 0 && v.0 / v.1 as f32 > HOLE;
    surfaces.iter().zip(&sums).filter(|(_, v)| open(v)).map(|(s, _)| *s).take(most).collect()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::recording::{ImageFrame, Pose, Session};
    use glam::Quat;

    pub struct Wall(pub Recording);
    impl Drop for Wall {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0.dir);
        }
    }

    /// Depth maps from places 10 cm and a second apart that all look at a wall 3 m in front of the first one.
    /// `measure` changes what the sensor says: map, column, row, millimetres.
    pub fn wall(name: &str, maps: usize, measure: impl Fn(usize, u32, u32) -> u16) -> Wall {
        let dir = std::env::temp_dir().join(format!("holoflat-clean-{name}-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("depth")).unwrap();
        let pose = |i: usize| Pose { pos: [i as f32 * 0.1, 1.5, 0.0], rot: [0.0, 0.0, 0.0, 1.0] };
        let depths = (0..maps)
            .map(|i| {
                let file = format!("depth/{i}.bin");
                let mm = (0..80 * 80).flat_map(|k| measure(i, k % 80, k / 80).to_le_bytes()).collect::<Vec<u8>>();
                std::fs::write(dir.join(&file), mm).unwrap();
                let t_ns = i as i64 * 1_000_000_000;
                DepthFrame { file, t_ns, w: 80, h: 80, tan: [-1.0, 1.0, 1.0, -1.0], pose: pose(i), wrong: vec![] }
            })
            .collect();
        let photo = |i| ImageFrame {
            file: String::new(), t_ns: 0, cam: "left".into(), w: 80, h: 80, fx: 40.0, fy: 40.0, cx: 40.0, cy: 40.0,
            pose: pose(i), gain: [1.0; 3], shade: Default::default(),
        };
        let session = Session { version: 1, title: String::new(), kind: Default::default() };
        Wall(Recording { dir: dir.clone(), session, images: (0..maps).map(photo).collect(), depths, beside: vec![], phone: vec![] })
    }

    fn at(x: f32, y: f32, z: f32) -> Splat {
        let (scale, color) = (Vec3::splat(0.05), Vec3::splat(0.5));
        Splat { position: Vec3::new(x, y, z), scale, rotation: Quat::IDENTITY, color, opacity: 0.9 }
    }

    fn cleaned(rec: &Wall, splats: &[Splat]) -> Vec<Splat> {
        run(&rec.0, splats, || Ok(())).unwrap().0
    }

    fn left(rec: &Wall, s: Splat) -> bool {
        cleaned(rec, &[s]).len() == 1
    }

    #[test]
    fn only_what_floats_in_front_of_the_wall_goes() {
        let rec = wall("wall", 5, |_, _, _| 3000);
        assert!(!left(&rec, at(0.2, 1.5, -1.5)), "in the middle of the room");
        assert!(!left(&rec, Splat { opacity: 0.1, scale: Vec3::splat(0.3), ..at(0.2, 1.5, -1.0) }), "a veil");
        assert!(!left(&rec, at(0.2, 1.5, -0.1)), "where the head was");
        assert!(!left(&rec, at(0.2, 1.5, 0.1)), "the back of the head as well");
        assert!(left(&rec, at(0.2, 1.5, -3.0)), "on the wall");
        assert!(left(&rec, at(0.2, 1.5, -2.85)), "flat things on the wall");
        assert!(left(&rec, at(0.2, 1.5, -3.5)), "behind the wall nobody knows");
        assert!(left(&rec, at(0.2, 1.5, 1.5)), "behind the back as well");
        assert!(left(&rec, at(9.0, 1.5, -1.5)), "and beside the view");
        let many: Vec<Splat> = (0..300)
            .map(|i| at(i as f32 * 0.004 - 0.4, 1.5, if i % 3 == 0 { -1.5 } else { -3.0 }))
            .collect();
        let real: Vec<Vec3> = many.iter().map(|s| s.position).filter(|p| p.z < -2.0).collect();
        assert_eq!(cleaned(&rec, &many).iter().map(|s| s.position).collect::<Vec<_>>(), real, "the order stays");
        assert!(cleaned(&rec, &[]).is_empty());
    }

    #[test]
    fn haze_behind_haze_goes_as_well() {
        let rec = wall("layers", 5, |_, _, _| 3000);
        let layer = |z: f32| Splat { scale: Vec3::splat(3.0), opacity: 1.0, ..at(0.2, 1.5, z) };
        let (kept, lost) = run(&rec.0, &[layer(-1.0), layer(-1.5), layer(-2.0), at(0.2, 1.5, -3.0)], || Ok(())).unwrap();
        assert_eq!(kept.len(), 1, "only the wall is left");
        assert!(lost > 0.5, "{lost}");
        let stopped = run(&rec.0, &kept, || anyhow::bail!("cancelled"));
        assert!(stopped.is_err_and(|e| e.to_string() == "cancelled"));
    }

    #[test]
    fn doubts_keep_a_splat() {
        let floating = at(0.2, 1.5, -1.5);
        let seen = wall("seen", 6, |i, _, _| if i < 5 { 1500 } else { 3000 });
        assert!(left(&seen, floating), "five of six find a surface there");
        let blind = wall("blind", 6, |_, _, _| 0);
        assert!(left(&blind, floating), "no measurement is not a look through");
        // A thin pole next to the splat, two pixels wide: column 40 is x = 0 for the first map.
        let pole = wall("pole", 6, |i, x, _| {
            let column = 40.0 + (0.2 - i as f32 * 0.1) / 1.5 * 40.0;
            if (x as f32 - column - 1.0).abs() <= 1.0 { 1500 } else { 3000 }
        });
        assert!(left(&pole, Splat { scale: Vec3::splat(0.02), ..floating }), "close to something thin");
        let mut broken = wall("broken", 4, |i, _, _| if i == 0 { 3000 } else { 1500 });
        assert!(left(&broken, floating), "three of four find a surface there");
        broken.0.depths[0].file = "depth/missing.bin".into();
        assert!(left(&broken, floating), "a missing depth map does not vote, and is no error");
    }

    #[test]
    fn points_need_more_maps_that_see_them_than_look_through() {
        // Two of six maps measure something in the air at one place, as they do at the edges of leaves.
        let rec = wall("points", 6, |i, x, y| if i < 2 && x < 40 && y < 40 { 1500 } else { 3000 });
        let p = |x: f32, y: f32, z: f32| Vec3::new(x, y, z);
        let points = [p(0.0, 1.5, -3.0), p(-0.3, 1.9, -1.5), p(0.0, 1.5, -2.95), p(0.0, 1.5, -5.0), p(0.0, 1.5, 2.0)];
        assert_eq!(on_surfaces(&rec.0, &points), [true, false, true, false, false]);
    }

    #[test]
    fn holes_in_a_wall_are_filled() {
        let rec = wall("holes", 5, |_, _, _| 3000);
        let tile = |i: i32| Splat { scale: Vec3::new(0.08, 0.08, 0.01), opacity: 0.95, ..at((i % 20) as f32 * 0.1 - 0.8, (i / 20) as f32 * 0.1 + 0.6, -3.0) };
        let all: Vec<Splat> = (0..400).map(tile).collect();
        let hole = |s: &Splat| s.position.distance(Vec3::new(0.2, 1.5, -3.0)) < 0.35;
        let with_hole: Vec<Splat> = all.iter().filter(|s| !hole(s)).copied().collect();
        let new = holes(&rec.0, &with_hole, &all, 1000);
        assert!(new.len() > 10 && new.iter().all(hole), "{} new", new.len());
        assert!(holes(&rec.0, &all, &all, 1000).is_empty(), "nothing is missing");
        assert_eq!(holes(&rec.0, &with_hole, &all, 3).len(), 3);
        let hidden: Vec<Splat> = all.iter().map(|s| Splat { position: s.position - Vec3::Z, ..*s }).collect();
        assert!(holes(&rec.0, &with_hole, &hidden, 1000).is_empty(), "nobody saw what is behind the wall");
    }
}
