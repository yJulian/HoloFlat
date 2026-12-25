pub mod align;
pub mod backend;
pub mod demo;
pub mod recording;
pub mod server;
pub mod ui;
pub mod usb;

use anyhow::{Context, Result};
use backend::{Backend, Job};
use holo_format::{ply, write_holo, Manifest, Spawn, WriteOptions};
use recording::Recording;
use std::fs::File;
use std::io::{BufReader, BufWriter};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

/// Keeps a helper program from opening a console window of its own.
pub(crate) fn hide_console(cmd: &mut std::process::Command) {
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(cmd, 0x0800_0000); // CREATE_NO_WINDOW
    #[cfg(not(windows))]
    let _ = cmd;
}

pub fn now_unix() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// Recording folder in, finished `.holo` out. The output appears only when it is complete.
pub fn process(backend: &dyn Backend, job: &Job, output: &Path) -> Result<Manifest> {
    let rec = Recording::load(&job.recording)?;
    std::fs::create_dir_all(&job.work_dir)?;
    let ply_path = backend.run(job)?;
    let splats = ply::read(BufReader::new(File::open(&ply_path)?))
        .with_context(|| format!("result of backend '{}'", backend.id()))?;
    let (walkable, spawn) = rec.walkable(0.25);
    let opt = WriteOptions {
        title: rec.session.title.clone(),
        kind: rec.session.kind,
        generator: backend.id().to_string(),
        created_unix: now_unix(),
        spawn,
        walkable,
        walk_cell: 0.25,
        ..Default::default()
    };
    save_holo(output, &splats, &opt)
}

pub fn save_holo(output: &Path, splats: &[holo_format::Splat], opt: &WriteOptions) -> Result<Manifest> {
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
    anyhow::ensure!(viewer.join("project.godot").is_file(), "no viewer in {}", viewer.display());
    let scans = std::path::absolute(server::scan_folder(data))?;
    std::fs::create_dir_all(&scans)?;
    let mut cmd = std::process::Command::new(godot);
    cmd.arg("--path").arg(viewer).arg("--").arg("--scans").arg(scans);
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