pub mod backend;
pub mod beside;
pub mod clean;
pub mod colors;
pub mod demo;
pub mod depth;
pub mod draw;
pub mod fixer;
pub mod floor;
pub mod lan;
pub mod lod;
pub mod meeting;
pub mod phone;
pub mod phone_page;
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
use fixer::Repairer;
use holo_format::{ply, read_manifest, read_splats, rewrite, write_holo, Manifest, Spawn, Splat, WriteOptions};
use recording::Recording;
use std::collections::BTreeSet;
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

/// What every Quest 3 draws smoothly. Larger scans get levels with fewer splats.
const HEADSET_SPLATS: u32 = 200_000;
/// Steps for growing from there to the whole scan, as a share of the steps before.
const GROW_STEPS: f32 = 0.5;

/// Steps after the haze was removed, as a share of all steps before growing.
const REPAIR_STEPS: f32 = 0.3;
/// One in so many of these steps is taken with views that NVIDIA Fixer repaired, if it is there.
const VIEW_STEPS: u32 = 3;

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

/// Views from beside the photos for the steps that follow. Without them the scan is what it would be without Fixer, so
/// cancelling is the only error that gets through.
fn add_views(rec: &mut Recording, splats: &[Splat], job: &Job, fixer: &dyn Repairer) -> Result<()> {
    let views = beside::run(rec, splats, job, fixer, &job.work_dir.join("beside"));
    job.check()?;
    match views {
        Ok(list) => {
            (job.note)(&format!("NVIDIA Fixer: {} views from beside the photos repaired", list.len()));
            rec.beside = list;
        }
        Err(e) => (job.note)(&format!("NVIDIA Fixer left out: {}", backend::brief(&e))),
    }
    Ok(())
}

/// Recording folder in, finished `.holo` out. The output appears only when it is complete.
pub fn process(backend: &dyn Backend, job: &Job, output: &Path) -> Result<Manifest> {
    process_with(backend, job, None, output)
}

/// The same with repaired views from beside the photos, for backends that can continue from a result.
pub fn process_with(backend: &dyn Backend, job: &Job, fixer: Option<&dyn Repairer>, output: &Path) -> Result<Manifest> {
    let mut rec = Recording::load(&job.recording)?;
    std::fs::create_dir_all(&job.work_dir)?;
    if job.correct {
        prepare::run(&mut rec, job)?;
    }
    let (walkable, spawn) = floor::walkable(&rec, 0.25);
    let (unseen, unseen_phone) = (rec.hold_out(job.holdout), rec.hold_out_phone(job.holdout));
    let measure = |rec: &Recording, what: &str, splats: &[Splat]| -> Result<()> {
        if !unseen.is_empty() {
            (job.progress)(1.0, "Comparing with unseen photos");
            let db = score::score(splats, rec, &unseen)?;
            (job.note)(&format!("{what}, {} splats: {db:.2} dB on {} unseen photos", splats.len(), unseen.len()));
        }
        if !unseen_phone.is_empty() {
            let db = score::score(splats, rec, &unseen_phone)?;
            (job.note)(&format!("{what}: {db:.2} dB on {} unseen photos from the phone", unseen_phone.len()));
        }
        Ok(())
    };
    let run = |rec: &Recording, job: &Job, start: Option<&[Splat]>| -> Result<Vec<Splat>> {
        let file = backend.run(rec, job, start)?;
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
    if fixer.is_some() && repair < VIEW_STEPS {
        (job.note)("NVIDIA Fixer left out: this computation cannot go on from a finished part");
    }
    let middle = share * (1.0 - repair as f32 / job.steps.max(1) as f32);
    let first = Job { steps: job.steps - repair, progress: part(0.0, middle), ..all.clone() };
    let mut splats = run(&rec, &first, None)?;
    if repair > 0 {
        part(middle, share)(0.0, "Removing haze");
        let steps = |steps, from, to| Job { steps, progress: part(from, to), ..all.clone() };
        let start = clear(&rec, &splats, &all);
        let result = match fixer {
            // Right after the haze is gone the scan has holes and smears that the photos close better than Fixer could.
            // What it leaves in most of the steps is worth a repair.
            Some(fixer) if repair >= VIEW_STEPS => {
                let views = repair / VIEW_STEPS;
                let from = share - (share - middle) / VIEW_STEPS as f32;
                let result = start.and_then(|s| run(&rec, &steps(repair - views, middle, from), Some(&s)));
                if let Ok(s) = &result {
                    add_views(&mut rec, s, &steps(0, from, share), fixer)?;
                }
                result.and_then(|s| {
                    let last = steps(views, from, share);
                    run(&rec, &last, Some(&s)).or_else(|e| {
                        job.check()?;
                        if rec.beside.is_empty() {
                            return Err(e);
                        }
                        (job.note)(&format!("NVIDIA Fixer left out: {}", backend::brief(&e)));
                        rec.beside.clear();
                        run(&rec, &last, Some(&s))
                    })
                })
            }
            _ => start.and_then(|s| run(&rec, &steps(repair, middle, share), Some(&s))),
        };
        match result {
            Ok(s) => splats = s,
            Err(e) => {
                job.check()?;
                (job.note)(&format!("The scan keeps its haze: {e:#}"));
            }
        }
    }
    measure(&rec, if more { "Headset version" } else { "Scan" }, &splats)?;
    let mut lite = vec![];
    if more {
        rec.beside.clear(); // drawn from fewer splats, they would hold back the details that grow now
        let second =
            Job { steps: (job.steps as f32 * GROW_STEPS).ceil() as u32, progress: part(share, 1.0), ..job.clone() };
        // A little haze came back in the last steps. The steps for growing close these holes as well.
        let start = if repair > 0 { clear(&rec, &splats, &all) } else { Ok(splats.clone()) };
        match start.and_then(|s| run(&rec, &second, Some(&s))) {
            Ok(s) => {
                measure(&rec, "Scan", &s)?;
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
        floor_measured: true,
        walk_cell: 0.25,
        lite,
        ..Default::default()
    };
    let manifest = save_holo(output, &splats, &opt)?;
    (job.progress)(1.0, "Preparing the scan for the headset");
    let manifest = add_levels(output, manifest, &*job.note, &|_| job.check().is_ok());
    // Copies of the photos with evened out brightness, as large as the recording itself, and the repaired views.
    for dir in ["dataset/images", "dataset/masks", "beside"] {
        let _ = std::fs::remove_dir_all(job.work_dir.join(dir));
    }
    Ok(manifest)
}

pub fn save_holo(output: &Path, splats: &[Splat], opt: &WriteOptions) -> Result<Manifest> {
    let tmp = output.with_extension("holo.part");
    let manifest = write_holo(BufWriter::new(File::create(&tmp)?), splats, opt)?;
    flush(&tmp)?;
    std::fs::rename(&tmp, output)?;
    Ok(manifest)
}

/// Waits until a file is really on the disk. If it replaces another one afterwards, a power cut leaves one of the two.
fn flush(file: &Path) -> Result<()> {
    Ok(File::options().write(true).open(file)?.sync_all()?)
}

/// The scan is safe already, so nothing that goes wrong here costs more than the levels.
fn add_levels(scan: &Path, manifest: Manifest, note: &dyn Fn(&str), watch: raw::Watch) -> Manifest {
    match optimize(scan, None, false, watch) {
        Ok(new) => new.unwrap_or(manifest),
        Err(e) => {
            note(&format!("The scan has no levels with fewer splats for the headset: {e:#}"));
            manifest
        }
    }
}

/// Measures the floor of a scan from before that was possible. Until then it was guessed in whole storeys from the height of
/// the head. If the heights were right, they stay, as they come from better positions than those of the recording. That is
/// written down, so nobody looks again.
fn correct_floor(recording: &Path, manifest: &mut Manifest) {
    let heights = |m: &Manifest| m.walkable.iter().map(|c| (c[1] * 100.0).round() as i32).collect::<BTreeSet<_>>();
    let before = heights(manifest);
    let mut new = manifest.clone();
    // Without a usable recording there is nothing better than the guess.
    if !manifest.floor_measured && before.iter().all(|h| h % 270 == 0) && floor::again(recording, &mut new).is_ok() {
        if heights(&new) != before {
            *manifest = new;
        }
        manifest.floor_measured = true;
    }
}

const CHANGED: &str = "it was changed in the meantime";

/// Improves a finished scan without computing it again: one with more splats than a headset draws gets levels with fewer,
/// and the floor gets its real height. That needs `recording`, the folder it was made from, if that is still there. None if
/// there was nothing to do. `force` makes the levels again, and also for small scans.
pub fn optimize(scan: &Path, recording: Option<&Path>, force: bool, watch: raw::Watch) -> Result<Option<Manifest>> {
    let open = || File::open(scan).map(BufReader::new).with_context(|| format!("cannot open {}", scan.display()));
    let state = || std::fs::metadata(scan).and_then(|m| Ok((m.modified()?, m.len())));
    let before = state().with_context(|| format!("cannot open {}", scan.display()))?;
    let old = read_manifest(open()?)?;
    let mut new = old.clone();
    if let Some(recording) = recording {
        correct_floor(recording, &mut new);
    }

    let mut files = vec![];
    let missing = old.splat_count > HEADSET_SPLATS as u64 && old.chunks.iter().all(|c| c.levels.is_empty());
    if force || missing {
        let (now, splats) = read_splats(open()?)?;
        anyhow::ensure!(now == old, CHANGED);
        files = lod::add(&mut new.chunks, &splats, watch)?;
    }
    if new == old && files.is_empty() {
        return Ok(None);
    }
    // The window and the command may do the same at the same time, and must not write into one file.
    let part = scan.with_extension(format!("{}.part", server::random_hex(8)?));
    let write = || -> Result<()> {
        let out = BufWriter::new(File::create(&part)?);
        rewrite(open()?, out, &new, |name| files.is_empty() || !name.starts_with("levels/"), &files)?;
        flush(&part)?; // takes a while, so before the last look
        anyhow::ensure!(state()? == before, CHANGED);
        std::fs::rename(&part, scan).with_context(|| format!("cannot replace {}", scan.display()))
    };
    write().inspect_err(|_| drop(std::fs::remove_file(&part)))?;
    Ok(Some(new))
}

/// How it went with several scans.
#[derive(Debug, Default)]
pub struct Optimized {
    pub changed: usize,
    /// Nothing to do for these.
    pub fine: usize,
    /// What is wrong with the others.
    pub broken: Vec<String>,
}

impl std::fmt::Display for Optimized {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let scans = |n: usize| format!("{n} scan{}", if n == 1 { "" } else { "s" });
        write!(f, "{} optimized", scans(self.changed))?;
        if self.fine > 0 {
            write!(f, ", nothing to do for {}", scans(self.fine))?;
        }
        if !self.broken.is_empty() {
            write!(f, ", {} left as they were ({})", self.broken.len(), self.broken.join("; "))?;
        }
        Ok(())
    }
}

/// `optimize` for these files, or for all finished scans of the data folder if there are none.
pub fn optimize_all(data: &Path, files: &[PathBuf], force: bool, watch: raw::Watch) -> Result<Optimized> {
    let files = match files {
        [] => server::scans(data)?.iter().map(|s| server::scan_folder(data).join(format!("{}.holo", s.id))).collect(),
        _ => files.to_vec(),
    };
    let bytes = |f: &PathBuf| std::fs::metadata(f).map_or(0, |m| m.len()) as f32;
    let all = files.iter().map(bytes).sum::<f32>().max(1.0);
    let (mut done, mut result) = (0.0, Optimized::default());
    for f in &files {
        anyhow::ensure!(watch(done / all), "cancelled");
        let id = f.file_stem().unwrap_or_default().to_string_lossy();
        let recording = server::recording_folder(data).join(&*id);
        let recording = (server::is_id(&id) && recording.is_dir()).then_some(recording);
        let size = bytes(f);
        match optimize(f, recording.as_deref(), force, &|p| watch((done + p * size) / all)) {
            Ok(Some(_)) => result.changed += 1,
            Ok(None) => result.fine += 1,
            Err(e) => {
                anyhow::ensure!(watch((done + size) / all), "cancelled");
                result.broken.push(format!("{id}: {e:#}"));
            }
        }
        done += size;
    }
    Ok(result)
}

/// Packs a splat PLY from any other program.
pub fn import_ply(input: &Path, output: &Path, title: &str, note: &dyn Fn(&str)) -> Result<Manifest> {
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
    let manifest = save_holo(output, &splats, &opt)?;
    Ok(add_levels(output, manifest, note, &|_| true))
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
