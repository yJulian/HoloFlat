//! Levels with fewer splats: after a computation, on import and for finished scans.

use glam::{Quat, Vec3};
use holo_format::{ply, read_splats, write_holo, Manifest, Splat, WriteOptions};
use holo_pc::backend::{Backend, Job};
use holo_pc::recording::Recording;
use holo_pc::{import_ply, optimize, optimize_all, save_holo};
use std::cell::{Cell, RefCell};
use std::fs::File;
use std::io::BufWriter;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Barrier, Mutex};
use std::time::Duration;

struct Temp(PathBuf);
impl Temp {
    fn new(name: &str) -> Self {
        let p = std::env::temp_dir().join(format!("holoflat-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// More than a headset draws at once.
const LARGE: usize = 210_000;

/// A floor of 8 x 8 m.
fn floor(n: usize) -> Vec<Splat> {
    let side = (n as f32).sqrt().ceil() as usize;
    let at = |i: usize| Vec3::new((i % side) as f32 + 0.5, 0.0, (i / side) as f32 + 0.5) * (8.0 / side as f32);
    let one = |i: usize| Splat {
        position: at(i),
        scale: Vec3::new(0.01, 0.01, 0.001),
        rotation: Quat::from_rotation_x(std::f32::consts::FRAC_PI_2),
        color: Vec3::new((i % side) as f32 / side as f32, 0.5, 0.2),
        opacity: 0.7,
    };
    (0..n).map(one).collect()
}

/// Without levels, as before there were any.
fn old(file: &Path, splats: usize) -> Manifest {
    let opt = WriteOptions { title: "Old".into(), walkable: vec![[1.0, 0.0, 1.0]], lite: floor(500), ..Default::default() };
    write_holo(File::create(file).unwrap(), &floor(splats), &opt).unwrap()
}

/// Reads and checks everything, and that each level has the promised number of splats.
fn checked(file: &Path) -> (Manifest, Vec<Splat>) {
    let (m, splats) = read_splats(File::open(file).unwrap()).unwrap();
    for c in m.chunks.iter().filter(|c| !c.levels.is_empty()) {
        let counts: Vec<u32> = c.levels.iter().map(|l| l.count).collect();
        assert_eq!(counts, [1, 2, 3].map(|n| (c.count >> n).max(1)));
    }
    assert!(m.lite.iter().flat_map(|l| &l.chunks).all(|c| c.levels.is_empty()));
    (m, splats)
}

fn has_levels(m: &Manifest) -> bool {
    m.chunks.iter().all(|c| c.levels.len() == 3)
}

/// Names of what lies in a folder.
fn names(dir: &Path) -> Vec<String> {
    let mut all: Vec<String> = std::fs::read_dir(dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    all.sort();
    all
}

#[test]
fn an_old_scan_gets_levels_once() {
    let t = Temp::new("optimize");
    let file = t.0.join("a.holo");
    let before = old(&file, LARGE);
    let splats = checked(&file).1;
    let bytes = std::fs::metadata(&file).unwrap().len();
    let new = optimize(&file, None, false, &|_| true).unwrap().expect("something to do");
    let (m, same) = checked(&file);
    assert!(new == m && has_levels(&m) && same == splats, "the scan itself stays as it is");
    let mut without = m.clone();
    without.chunks.iter_mut().for_each(|c| c.levels.clear());
    assert_eq!(without, before);
    let more = std::fs::metadata(&file).unwrap().len() as f64 / bytes as f64;
    assert!((1.8..2.0).contains(&more), "{more}");

    let content = std::fs::read(&file).unwrap();
    assert!(optimize(&file, None, false, &|_| true).unwrap().is_none(), "nothing left to do");
    assert!(std::fs::read(&file).unwrap() == content);
    // Again on request, in place of the ones before.
    assert_eq!(optimize(&file, None, true, &|_| true).unwrap(), Some(m));
    checked(&file);
    assert_eq!(std::fs::metadata(&file).unwrap().len(), content.len() as u64);
    assert_eq!(names(&t.0), ["a.holo"]);
}

#[test]
fn small_scans_stay_without_levels() {
    let t = Temp::new("optimize-small");
    let file = t.0.join("a.holo");
    old(&file, 3000);
    assert!(optimize(&file, None, false, &|_| true).unwrap().is_none());
    assert!(optimize(&file, None, true, &|_| true).unwrap().is_some_and(|m| has_levels(&m)), "only on request");
    checked(&file);
}

#[test]
fn a_scan_is_never_lost() {
    let t = Temp::new("optimize-lost");
    let file = t.0.join("a.holo");
    old(&file, LARGE);
    let content = std::fs::read(&file).unwrap();
    assert!(optimize(&file, None, false, &|_| false).unwrap_err().to_string().contains("cancelled"));
    assert!(std::fs::read(&file).unwrap() == content);

    // A new computation ends while the old scan is being worked on.
    let newer = |_| {
        old(&file, 3000);
        true
    };
    let e = optimize(&file, None, false, &newer).unwrap_err();
    assert!(e.to_string().contains("in the meantime"), "{e:#}");
    assert_eq!(checked(&file).1.len(), 3000);

    // Some are too far apart to be compared.
    let mut far = floor(LARGE);
    far.iter_mut().take(100).for_each(|s| s.position *= 1e25);
    let ply = t.0.join("far.ply");
    ply::write(BufWriter::new(File::create(&ply).unwrap()), &far).unwrap();
    let notes = RefCell::new(vec![]);
    let m = import_ply(&ply, &file, "Far", &|n| notes.borrow_mut().push(n.to_string())).unwrap();
    assert!(notes.borrow().len() == 1 && notes.borrow()[0].contains("no levels"), "{notes:?}");
    assert_eq!((checked(&file).0, m.splat_count as usize), (m, LARGE));
    assert_eq!(names(&t.0), ["a.holo", "far.ply"]);
}

#[test]
fn all_scans_of_the_folder_in_one_go() {
    let t = Temp::new("optimize-all");
    let scans = t.0.join("scans");
    std::fs::create_dir_all(&scans).unwrap();
    let file = |n: u32| scans.join(format!("{n:016x}.holo"));
    old(&file(1), LARGE);
    old(&file(2), 3000);
    old(&file(3), LARGE);
    let mut damaged = std::fs::read(file(3)).unwrap();
    let middle = damaged.len() / 2;
    damaged[middle] ^= 0xff;
    std::fs::write(file(3), &damaged).unwrap();
    let parts = RefCell::new(vec![]);
    let go = |files: &[PathBuf]| {
        optimize_all(&t.0, files, false, &|p| {
            parts.borrow_mut().push(p);
            true
        })
        .unwrap()
    };
    let r = go(&[]);
    assert_eq!((r.changed, r.fine, r.broken.len()), (1, 1, 1), "{r}");
    assert!(r.to_string().starts_with("1 scan optimized, nothing to do for 1 scan, 1 left as they were (0000000000000003: "), "{r}");
    assert!(std::fs::read(file(3)).unwrap() == damaged && has_levels(&checked(&file(1)).0));
    assert!(parts.borrow().is_sorted() && *parts.borrow().last().unwrap() <= 1.0, "{parts:?}");
    let r = go(&[file(1), t.0.join("missing.holo")]);
    assert_eq!((r.changed, r.fine, r.broken.len()), (0, 1, 1), "{r}");
    assert!(optimize_all(&t.0, &[], false, &|_| false).is_err());
}

/// Returns a floor with as many splats as it may have.
struct Tiles;
impl Backend for Tiles {
    fn id(&self) -> &str {
        "tiles"
    }
    fn label(&self) -> &str {
        "Tiles"
    }
    fn compute(&self) -> &str {
        "cpu"
    }
    fn probe(&self) -> anyhow::Result<()> {
        Ok(())
    }
    fn run(&self, _: &Recording, job: &Job, _: Option<&[Splat]>) -> anyhow::Result<PathBuf> {
        let file = job.work_dir.join("tiles.ply");
        ply::write(BufWriter::new(File::create(&file)?), &floor(job.max_splats as usize))?;
        Ok(file)
    }
}

#[test]
fn a_computation_ends_with_levels() {
    let t = Temp::new("optimize-process");
    let rec = t.0.join("rec");
    holo_pc::demo::write(&rec, 3).unwrap();
    let out = t.0.join("room.holo");
    let notes = Arc::<Mutex<Vec<String>>>::default();
    let go = |max_splats: usize, stop_at_the_end: bool| {
        let (n, cancel) = (notes.clone(), Arc::<std::sync::atomic::AtomicBool>::default());
        let stop = cancel.clone();
        let job = Job {
            recording: rec.clone(),
            work_dir: t.0.join("work"),
            max_splats: max_splats as u32,
            steps: 10,
            correct: false,
            holdout: 0,
            phone: None,
            note: Arc::new(move |t| n.lock().unwrap().push(t.into())),
            progress: Arc::new(move |_, text| {
                stop.fetch_or(stop_at_the_end && text.starts_with("Preparing"), std::sync::atomic::Ordering::Relaxed);
            }),
            cancel,
        };
        let m = holo_pc::process(&Tiles, &job, &out).unwrap();
        assert_eq!(checked(&out).0, m);
        m
    };
    let m = go(LARGE, false);
    assert!(has_levels(&m) && m.lite.is_some_and(|l| l.splat_count == 200_000));
    assert!(go(3000, false).chunks.iter().all(|c| c.levels.is_empty()));
    assert!(notes.lock().unwrap().is_empty());
    // Whoever cancels now would lose a finished scan.
    assert!(go(LARGE, true).chunks.iter().all(|c| c.levels.is_empty()));
    assert!(notes.lock().unwrap()[0].contains("no levels") && notes.lock().unwrap().len() == 1);
}

/// A scan from before the floor was measured knows only whole storeys.
#[test]
fn an_old_scan_gets_its_real_floor() {
    let t = Temp::new("floor");
    let (recording, file) = (t.0.join("rec"), t.0.join("a.holo"));
    holo_pc::demo::write_stairs(&recording).unwrap();
    let walkable = vec![[0.1, 0.0, 0.1], [0.1, 2.7, 0.1]];
    let guess = save_holo(&file, &floor(3000), &WriteOptions { walkable, ..Default::default() }).unwrap();
    assert!(optimize(&file, None, false, &|_| true).unwrap().is_none(), "nothing to go by");
    assert!(optimize(&file, Some(&t.0), false, &|_| true).unwrap().is_none(), "no recording either");
    let m = optimize(&file, Some(&recording), false, &|_| true).unwrap().unwrap();
    assert!(m.walkable.iter().any(|c| c[1] < -0.1) && m.walkable.iter().any(|c| c[1] > 0.1 && c[1] < 2.0));
    assert_eq!((checked(&file).0, &m.chunks), (m.clone(), &guess.chunks));
    assert!(optimize(&file, Some(&recording), false, &|_| true).unwrap().is_none(), "only once");
    // A flat one was right before, and keeps the cells it has. That is only looked at once.
    let flat = t.0.join("flat");
    holo_pc::demo::write(&flat, 12).unwrap();
    let opt = WriteOptions { walkable: vec![[0.1, 0.0, 0.1]], ..Default::default() };
    let right = save_holo(&file, &floor(3000), &opt).unwrap();
    let m = optimize(&file, Some(&flat), false, &|_| true).unwrap().unwrap();
    assert_eq!(m, Manifest { floor_measured: true, ..right });
    assert!(optimize(&file, Some(&flat), false, &|_| true).unwrap().is_none());
    // A new scan has a better floor than its recording alone would give, also if everything is at 0.
    save_holo(&file, &floor(3000), &WriteOptions { floor_measured: true, ..opt }).unwrap();
    assert!(optimize(&file, Some(&recording), false, &|_| true).unwrap().is_none());
}

/// The window and the command at the same time. Both write at the same moment, as they wait for each other first.
#[test]
fn two_at_once_do_not_spoil_the_scan() {
    let t = Temp::new("optimize-two");
    let (recording, file) = (t.0.join("rec"), t.0.join("a.holo"));
    holo_pc::demo::write_stairs(&recording).unwrap();
    for _ in 0..3 {
        old(&file, LARGE);
        let both = Barrier::new(2);
        let go = |with: Option<&Path>| {
            let first = Cell::new(true);
            let watch = |_| {
                if first.replace(false) {
                    both.wait();
                    std::thread::sleep(Duration::from_secs(2)); // longer than the merging takes
                }
                true
            };
            optimize(&file, with, false, &watch).map(|m| m.is_some()).map_err(|e| format!("{e:#}"))
        };
        let (a, b) = std::thread::scope(|s| {
            let a = s.spawn(|| go(None));
            let b = go(Some(&recording));
            (a.join().unwrap(), b)
        });
        assert!(a == Ok(true) || b == Ok(true), "{a:?} {b:?}");
        assert!(has_levels(&checked(&file).0));
        assert_eq!(names(&t.0), ["a.holo", "rec"], "nothing is left over");
    }
}

/// Computations that end all the time while the scan is being optimized.
#[test]
fn a_scan_that_changes_meanwhile_is_left_alone() {
    let t = Temp::new("optimize-changes");
    let file = t.0.join("a.holo");
    old(&file, 3000);
    let end = AtomicBool::new(false);
    std::thread::scope(|s| {
        let writer = s.spawn(|| {
            for n in (0..).map(|i| 3000 - i % 2 * 2000) {
                if end.load(Ordering::Relaxed) {
                    break;
                }
                // Windows may refuse for a moment while somebody else replaces it.
                let _ = save_holo(&file, &floor(n), &WriteOptions::default());
            }
        });
        for _ in 0..150 {
            let _ = optimize(&file, None, true, &|_| true); // may fail, but not panic
        }
        end.store(true, Ordering::Relaxed);
        writer.join().unwrap();
    });
    assert!([1000, 3000].contains(&checked(&file).1.len()));
}
