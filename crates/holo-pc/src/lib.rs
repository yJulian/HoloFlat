pub mod align;
pub mod backend;
pub mod clean;
pub mod colors;
pub mod demo;
pub mod draw;
pub mod lan;
pub mod photos;
pub mod prepare;
pub mod raw;
pub mod recording;
pub mod score;
pub mod server;
#[cfg(feature = "ui")]
pub mod ui;
pub mod usb;

use anyhow::{Context, Result};
use backend::{Backend, Job};
use holo_format::{ply, write_holo, Manifest, Spawn, Splat, WriteOptions};
use recording::Recording;
use std::fs::File;
use std::io::{BufReader, BufWriter};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// Keeps a helper program from opening a console window of its own.
pub(crate) fn hide_console(cmd: &mut std::process::Command) {
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(cmd, 0x0800_0000); // CREATE_NO_WINDOW
    #[cfg(not(windows))]
    let _ = cmd;
}

/// Looks for a helper program: as given, then next to this program, then by its name in the path.
/// `.exe` may be left out.
pub(crate) fn find_program(given: &str) -> Option<PathBuf> {
    let file = |p: PathBuf| {
        let full = if p.extension().is_none() { p.with_extension(std::env::consts::EXE_EXTENSION) } else { p };
        full.is_file().then(|| std::path::absolute(full).ok()).flatten()
    };
    let given = Path::new(given);
    let exe = std::env::current_exe().ok();
    let beside = exe.as_deref().and_then(Path::parent).map(|d| d.join(given));
    file(given.into()).or_else(|| file(beside?)).or_else(|| {
        let name = given.file_name().filter(|_| given.is_relative())?;
        std::env::split_paths(&std::env::var_os("PATH")?).find_map(|d| file(d.join(name)))
    })
}

pub fn now_unix() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// What a Quest 3 draws smoothly, BUDGET_HEADSET in viewer/main.gd.
const HEADSET_SPLATS: u32 = 200_000;
/// Steps for growing from there to the whole scan, as a share of the steps before.
const GROW_STEPS: f32 = 0.5;

/// Steps after the haze was removed, as a share of all steps before growing.
const REPAIR_STEPS: f32 = 0.3;

/// Without haze, and with the measured surfaces where the haze was all there was.
fn clear(rec: &Recording, splats: &[Splat], job: &Job) -> Result<Vec<Splat>> {
    let (mut kept, lost) = clean::run(rec, splats, || job.check())?;
    let removed = splats.len() - kept.len();
    // Without them the holes have to close on their own.
    let surfaces = backend::surfaces(rec, job).unwrap_or_default();
    job.check()?;
    let new = clean::holes(rec, &kept, &surfaces, (job.max_splats as usize).saturating_sub(kept.len()));
    let (all, share) = (splats.len(), lost * 100.0);
    (job.note)(&format!("Haze: took {share:.0}% of the light, {removed} of {all} splats removed, {} added in the holes", new.len()));
    kept.extend(new);
    Ok(kept)
}

/// Recording folder in, finished `.holo` out. The output appears only when it is complete.
pub fn process(backend: &dyn Backend, job: &Job, output: &Path) -> Result<Manifest> {
    let mut rec = Recording::load(&job.recording)?;
    std::fs::create_dir_all(&job.work_dir)?;
    if job.correct {
        prepare::run(&mut rec, job)?;
    }
    let (walkable, spawn) = rec.walkable(0.25);
    let unseen = rec.hold_out(job.holdout);
    let measure = |what: &str, splats: &[Splat]| -> Result<()> {
        if !unseen.is_empty() {
            (job.progress)(1.0, "Comparing with unseen photos");
            let db = score::score(splats, &rec, &unseen)?;
            (job.note)(&format!("{what}, {} splats: {db:.2} dB on {} unseen photos", splats.len(), unseen.len()));
        }
        Ok(())
    };
    let run = |job: &Job, start: Option<&[Splat]>| -> Result<Vec<Splat>> {
        let file = backend.run(&rec, job, start)?;
        ply::read(BufReader::new(File::open(&file)?))
            .with_context(|| format!("result of backend '{}'", backend.id()))
    };

    // A scan for the PC that is thinned out looks far worse in the headset than one computed for it.
    // So that one comes first, and the scan for the PC grows from it.
    let more = job.max_splats > HEADSET_SPLATS;
    let share = if more { 1.0 / (1.0 + GROW_STEPS) } else { 1.0 };
    // Both runs share one progress bar.
    let part = |from: f32, to: f32| -> backend::Progress {
        let progress = job.progress.clone();
        std::sync::Arc::new(move |p, text| progress(from + p * (to - from), text))
    };
    let all = Job { max_splats: job.max_splats.min(HEADSET_SPLATS), ..job.clone() };
    let repair = if job.correct && backend.continues() && !rec.depths.is_empty() {
        (job.steps as f32 * REPAIR_STEPS) as u32
    } else {
        0
    };
    let middle = share * (1.0 - repair as f32 / job.steps.max(1) as f32);
    let first = Job { steps: job.steps - repair, progress: part(0.0, middle), ..all.clone() };
    let mut splats = run(&first, None)?;
    if repair > 0 {
        part(middle, share)(0.0, "Removing haze");
        let last = Job { steps: repair, progress: part(middle, share), ..all.clone() };
        match clear(&rec, &splats, &all).and_then(|s| run(&last, Some(&s))) {
            Ok(s) => splats = s,
            Err(e) => {
                job.check()?;
                (job.note)(&format!("The scan keeps its haze: {e:#}"));
            }
        }
    }
    measure(if more { "Headset version" } else { "Scan" }, &splats)?;
    let mut lite = vec![];
    if more {
        let second =
            Job { steps: (job.steps as f32 * GROW_STEPS).ceil() as u32, progress: part(share, 1.0), ..job.clone() };
        // A little haze came back in the last steps. The steps for growing close these holes as well.
        let start = if repair > 0 { clear(&rec, &splats, &all) } else { Ok(splats.clone()) };
        match start.and_then(|s| run(&second, Some(&s))) {
            Ok(s) => {
                measure("Scan", &s)?;
                lite = std::mem::replace(&mut splats, s);
            }
            Err(e) => {
                job.check()?;
                (job.note)(&format!("The scan keeps the quality of the headset: {e:#}"));
            }
        }
    }
    let opt = WriteOptions {
        title: rec.session.title.clone(),
        kind: rec.session.kind,
        generator: backend.id().to_string(),
        created_unix: now_unix(),
        spawn,
        walkable,
        walk_cell: 0.25,
        lite,
        ..Default::default()
    };
    let manifest = save_holo(output, &splats, &opt)?;
    // Copies of the photos with evened out brightness, as large as the recording itself.
    let _ = std::fs::remove_dir_all(job.work_dir.join("dataset/images"));
    Ok(manifest)
}

pub fn save_holo(output: &Path, splats: &[Splat], opt: &WriteOptions) -> Result<Manifest> {
    let tmp = output.with_extension("holo.part");
    let manifest = write_holo(BufWriter::new(File::create(&tmp)?), splats, opt)?;
    std::fs::rename(&tmp, output)?;
    Ok(manifest)
}

/// Packs a splat PLY from any other program.
pub fn import_ply(input: &Path, output: &Path, title: &str) -> Result<Manifest> {
    let splats = ply::read(BufReader::new(File::open(input)?))?;
    anyhow::ensure!(!splats.is_empty(), "{} contains no usable splats", input.display());
    let spawn: Spawn = holo_format::container::default_spawn(&splats);
    let opt = WriteOptions {
        title: title.into(),
        generator: "import".into(),
        created_unix: now_unix(),
        spawn,
        ..Default::default()
    };
    save_holo(output, &splats, &opt)
}

/// Command that shows a scan, or all finished ones to choose from, in the Godot viewer.
pub fn viewer(file: Option<&Path>, data: &Path, viewer: &Path, godot: &Path) -> Result<std::process::Command> {
    // The portable version brings the viewer as a program of its own.
    let program = viewer.join("HoloFlat-Viewer.exe");
    let project = viewer.join("project.godot").is_file();
    anyhow::ensure!(project || program.is_file(), "no viewer in {}", viewer.display());
    let scans = std::path::absolute(server::scan_folder(data))?;
    std::fs::create_dir_all(&scans)?;
    let mut cmd = std::process::Command::new(if project { godot.into() } else { std::path::absolute(program)? });
    if project {
        cmd.arg("--path").arg(viewer);
    }
    cmd.arg("--").arg("--scans").arg(scans);
    if let Some(f) = file {
        anyhow::ensure!(f.is_file(), "{} does not exist", f.display());
        cmd.arg(std::path::absolute(f)?);
    }
    Ok(cmd)
}

/// Starts the viewer and waits until its window is closed.
pub fn view(file: Option<&Path>, data: &Path, viewer: &Path, godot: &Path) -> Result<()> {
    let status = self::viewer(file, data, viewer, godot)?
        .status()
        .with_context(|| format!("cannot start {}", godot.display()))?;
    anyhow::ensure!(status.success(), "the viewer ended with an error ({status})");
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_helper_programs() {
        let exe = std::env::current_exe().unwrap();
        let name = exe.file_stem().unwrap().to_str().unwrap();
        assert_eq!(find_program(name).as_deref(), Some(exe.as_path()), "beside this program, without .exe");
        assert_eq!(find_program(exe.to_str().unwrap()), Some(exe));
        let known = if cfg!(windows) { "some/folder/cmd" } else { "some/folder/sh" };
        assert!(find_program(known).is_some(), "by its name in the path");
        assert!(find_program("no-such-program").is_none());
    }

    #[test]
    fn shows_scans_with_the_project_or_the_finished_viewer() {
        let t = std::env::temp_dir().join(format!("holoflat-viewer-{}", std::process::id()));
        std::fs::create_dir_all(&t).unwrap();
        let start = || viewer(None, &t.join("data"), &t, Path::new("my-godot"));
        assert!(start().unwrap_err().to_string().contains("no viewer"));
        let args = |c: std::process::Command| c.get_args().map(|a| a.to_string_lossy().to_string()).collect::<Vec<_>>();
        std::fs::write(t.join("HoloFlat-Viewer.exe"), "").unwrap();
        let finished = start().unwrap();
        assert!(Path::new(finished.get_program()).is_absolute() && finished.get_program() != "my-godot");
        let finished = args(finished);
        std::fs::write(t.join("project.godot"), "").unwrap();
        let project = start().unwrap();
        assert_eq!(project.get_program(), "my-godot");
        let project = args(project);
        std::fs::remove_dir_all(&t).unwrap();
        assert_eq!((project[0].as_str(), finished[0].as_str()), ("--path", "--"));
        assert_eq!(finished[..], project[2..]);
    }
}
