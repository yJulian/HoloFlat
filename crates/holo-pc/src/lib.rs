pub mod backend;
pub mod demo;
pub mod recording;
pub mod server;

use anyhow::{Context, Result};
use backend::{Backend, Job};
use holo_format::{ply, write_holo, Manifest, Spawn, WriteOptions};
use recording::Recording;
use std::fs::File;
use std::io::{BufReader, BufWriter};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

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
