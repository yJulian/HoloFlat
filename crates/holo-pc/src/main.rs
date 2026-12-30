mod console;

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use holo_pc::backend::{self, Backend, Job};
use holo_pc::fixer::{Fixer, Repairer};
use holo_pc::server::{self, Quality};
use holo_pc::{lan, raw, usb};
use std::fs::File;
use std::io::BufReader;
use std::net::IpAddr;
use std::path::PathBuf;
use std::sync::Arc;

/// HoloFlat PC program: computes Quest 3 scans and streams them back.
#[derive(Parser)]
#[command(version, arg_required_else_help = !cfg!(feature = "ui"))]
struct Cli {
    /// Folder with the backend descriptions, instead of `backends` or the ones that come with the program
    #[arg(long, global = true, env = "HOLOFLAT_BACKENDS")]
    backends: Option<PathBuf>,
    #[cfg_attr(feature = "ui", doc = "Without a command, the window opens")]
    #[command(subcommand)]
    cmd: Option<Cmd>,
}

#[derive(Subcommand)]
enum Cmd {
    #[cfg(feature = "ui")]
    /// Open the window, which runs the server and shows what is happening
    Ui {
        #[arg(long, default_value = "data")]
        data: PathBuf,
        #[arg(long, default_value = "0.0.0.0")]
        bind: IpAddr,
        #[arg(long, default_value_t = server::DEFAULT_PORT)]
        port: u16,
        /// Folder of the viewer
        #[arg(long, default_value = "viewer")]
        viewer: PathBuf,
        /// Godot program that runs the viewer
        #[arg(long, env = "HOLOFLAT_GODOT", default_value = "godot")]
        godot: PathBuf,
        #[arg(long, hide = true, value_delimiter = 'x', default_value = "980x680")]
        size: Vec<f32>,
        #[arg(long, hide = true)]
        shot: Option<PathBuf>,
        /// Set by `leave_console` for the copy it starts
        #[arg(long, hide = true)]
        detached: bool,
    },
    /// Start the server for the Quest without a window
    Serve {
        /// Folder for recordings, scans and the access key
        #[arg(long, env = "HOLOFLAT_DATA", default_value = "data")]
        data: PathBuf,
        #[arg(long, env = "HOLOFLAT_BIND", default_value = "0.0.0.0")]
        bind: IpAddr,
        #[arg(long, env = "HOLOFLAT_PORT", default_value_t = server::DEFAULT_PORT)]
        port: u16,
        /// Time a computation may take. Stays set until it is changed
        #[arg(long, env = "HOLOFLAT_QUALITY", value_enum)]
        quality: Option<Quality>,
    },
    /// View scans on this PC
    View {
        /// If omitted, the window lists the finished scans to choose from
        file: Option<PathBuf>,
        #[arg(long, default_value = "data")]
        data: PathBuf,
        /// Folder of the viewer
        #[arg(long, default_value = "viewer")]
        viewer: PathBuf,
        /// Godot program that runs the viewer
        #[arg(long, env = "HOLOFLAT_GODOT", default_value = "godot")]
        godot: PathBuf,
    },
    /// Compute a .holo file from a recording
    Process {
        recording: PathBuf,
        output: PathBuf,
        #[arg(long, default_value = "preview")]
        backend: String,
        #[arg(long, default_value_t = 300_000)]
        max_splats: u32,
        #[arg(long, default_value_t = 15_000)]
        steps: u32,
        /// Keep every n-th photo out of the computation and measure how well the scan shows it
        #[arg(long, default_value_t = 0)]
        holdout: usize,
        /// Folder with JPEG photos from a phone that show the same room, instead of those that were added to the recording.
        /// An empty one leaves them out
        #[arg(long, conflicts_with = "raw")]
        photos: Option<PathBuf>,
        /// Use positions and colours exactly as recorded and keep the haze, to compare
        #[arg(long)]
        raw: bool,
        /// Let NVIDIA Fixer repair views from beside the photos and compute the last steps with them. Needs an NVIDIA
        /// graphics card, and that Fixer was loaded in the window or in the settings of the viewer
        #[arg(long, conflicts_with = "raw")]
        fixer: bool,
    },
    /// Pack a finished splat PLY from another program
    Import {
        ply: PathBuf,
        output: PathBuf,
        #[arg(long, default_value = "Import")]
        title: String,
    },
    /// Prepare finished scans for the headset: levels with fewer splats for large ones, and the real height of the floor if the
    /// recording is still there. Nothing is computed again
    Optimize {
        /// .holo files. Without any, all finished scans of the data folder
        scans: Vec<PathBuf>,
        /// Make the levels again if there are some already, and also for small scans
        #[arg(long)]
        force: bool,
        #[arg(long, env = "HOLOFLAT_DATA", default_value = "data")]
        data: PathBuf,
    },
    /// Pack recordings of this PC into one .holoraw file, to compute them on another one
    ExportRaw {
        output: PathBuf,
        /// Ids of the recordings, the names of their folders. Without any, all of them
        ids: Vec<String>,
        #[arg(long, env = "HOLOFLAT_DATA", default_value = "data")]
        data: PathBuf,
    },
    /// Add the recordings of a .holoraw file to those of this PC
    ImportRaw {
        file: PathBuf,
        #[arg(long, env = "HOLOFLAT_DATA", default_value = "data")]
        data: PathBuf,
    },
    /// Check and describe a .holo file
    Info { file: PathBuf },
    /// Create an artificial test recording of a room
    Demo {
        output: PathBuf,
        #[arg(long, default_value_t = 90)]
        frames: u32,
        /// With textures and the faults of a real recording: drift, noise, changing brightness
        #[arg(long)]
        rough: bool,
        /// Stairs, a sunken part and a gallery above the way, to try the height of the floor; --frames is ignored
        #[arg(long, conflicts_with = "rough")]
        stairs: bool,
    },
    /// List the available backends
    Backends,
}

fn main() -> Result<()> {
    #[cfg_attr(not(feature = "ui"), allow(unused_mut))]
    let mut cli = Cli::parse();
    #[cfg(feature = "ui")]
    if cli.cmd.is_none() {
        enter_project()?;
        cli.cmd = Cli::parse_from(["holoflat", "ui"]).cmd;
    }
    match cli.cmd.context("no command")? {
        #[cfg(feature = "ui")]
        Cmd::Ui { data, bind, port, viewer, godot, size, shot, detached } => {
            use holo_pc::ui;
            if !detached && ui::leave_console()? {
                return Ok(());
            }
            let &[w, h] = size.as_slice() else { anyhow::bail!("--size needs width x height") };
            ui::run(ui::Options { backends: cli.backends, data, bind, port, viewer, godot, size: [w, h], shot })
        }
        Cmd::Serve { data, bind, port, quality } => {
            serve(backend::load(cli.backends.as_deref())?, data, bind, port, quality)
        }
        Cmd::View { file, data, viewer, godot } => holo_pc::view(file.as_deref(), &data, &viewer, &godot),
        Cmd::Process { recording, output, backend, max_splats, steps, holdout, photos, raw, fixer } => {
            let fixer = fixer.then(Fixer::default);
            if let Some(f) = &fixer {
                f.check().context("NVIDIA Fixer cannot be used")?;
            }
            let list = backend::load(cli.backends.as_deref())?;
            let b = list.iter().find(|b| b.id() == backend).with_context(|| format!("there is no backend '{backend}'"))?;
            let job = Job {
                recording,
                work_dir: output.with_extension("work"),
                max_splats,
                steps,
                correct: !raw,
                holdout,
                phone: photos,
                progress: console::progress(),
                note: console::notes(),
                cancel: console::cancel_when_stopped()?,
            };
            let m = holo_pc::process_with(b.as_ref(), &job, fixer.as_ref().map(|f| f as &dyn Repairer), &output)?;
            eprintln!();
            println!("{}: {} splats in {} chunks", output.display(), m.splat_count, m.chunks.len());
            Ok(())
        }
        Cmd::Import { ply, output, title } => {
            let m = holo_pc::import_ply(&ply, &output, &title, &*console::notes())?;
            println!("{}: {} splats", output.display(), m.splat_count);
            Ok(())
        }
        Cmd::Optimize { scans, force, data } => {
            let (show, cancel) = (console::progress(), console::cancel_when_stopped()?);
            let watch = raw::until(&cancel, |p| show(p, "Optimizing"));
            let result = holo_pc::optimize_all(&data, &scans, force, &watch)?;
            eprintln!();
            println!("{result}");
            anyhow::ensure!(result.broken.is_empty(), "not everything could be optimized");
            Ok(())
        }
        Cmd::ExportRaw { output, ids, data } => {
            let ids = if ids.is_empty() { raw::list(&data).into_iter().map(|r| r.id).collect() } else { ids };
            let (show, cancel) = (console::progress(), console::cancel_when_stopped()?);
            let bytes = raw::export(&data, &ids, &output, &raw::until(&cancel, |p| show(p, "Exporting")))?;
            eprintln!();
            println!("{}: {}, {} MB", output.display(), raw::count(ids.len()), bytes / 1_000_000);
            Ok(())
        }
        Cmd::ImportRaw { file, data } => {
            let (show, cancel) = (console::progress(), console::cancel_when_stopped()?);
            let result = raw::import(&data, &file, &raw::until(&cancel, |p| show(p, "Importing")))?;
            eprintln!();
            println!("{result}");
            for id in &result.added {
                println!("{}", server::recording_folder(&data).join(id).display());
            }
            anyhow::ensure!(result.broken.is_empty(), "not everything could be imported");
            Ok(())
        }
        Cmd::Info { file } => {
            let (m, _) = holo_format::read_splats(BufReader::new(File::open(&file)?))?;
            let lite = m.lite.as_ref().map(|l| format!("\nVersion for headsets: {}", l.splat_count)).unwrap_or_default();
            let levels: Vec<String> = (0..m.chunks.first().map_or(0, |c| c.levels.len()))
                .map(|n| m.chunks.iter().map(|c| c.levels[n].count as u64).sum::<u64>().to_string())
                .collect();
            let levels = if levels.is_empty() { String::new() } else { format!("\nLevels: {}", levels.join(", ")) };
            println!("Title: {}\nKind: {:?}\nComputed with: {}\nSplats: {}{lite}{levels}\nChunks: {}\nWalkable cells: {}\nBounds (m): {:?} to {:?}\nChecksums: OK",
                m.title, m.kind, m.generator, m.splat_count, m.chunks.len(), m.walkable.len(), m.min, m.max);
            Ok(())
        }
        Cmd::Demo { output, stairs: true, .. } => holo_pc::demo::write_stairs(&output).map(|_| ()),
        Cmd::Demo { output, frames, rough: false, .. } => holo_pc::demo::write(&output, frames.max(1)),
        Cmd::Demo { output, frames, rough: true, .. } => holo_pc::demo::write_rough(&output, frames.max(1)),
        Cmd::Backends => {
            for b in backend::load(cli.backends.as_deref())? {
                let state = b.probe().map_or_else(|e| format!("not ready: {e:#}"), |_| "ready".into());
                println!("{:10} {:8} {} ({state})", b.id(), b.compute(), b.label());
            }
            Ok(())
        }
    }
}

#[cfg(feature = "ui")]
/// A double click starts in the folder of the program, but the data lies in that of the project.
fn enter_project() -> Result<()> {
    let is_project = |d: &std::path::Path| d.join("backends").is_dir() && d.join("viewer").is_dir();
    let exe = std::env::current_exe()?;
    if !is_project(&std::env::current_dir()?) {
        if let Some(dir) = exe.ancestors().find(|d| is_project(d)) {
            std::env::set_current_dir(dir)?;
        }
    }
    Ok(())
}

#[tokio::main]
async fn serve(
    backends: Vec<Arc<dyn Backend>>,
    data: PathBuf,
    bind: IpAddr,
    port: u16,
    quality: Option<Quality>,
) -> Result<()> {
    let listener = server::listen(bind, port).await?;
    let token = server::load_token(&data)?;
    let app = server::App::start(data, token, backends)?;
    if let Some(q) = quality {
        app.set_quality(q);
    }
    if port == server::DEFAULT_PORT {
        usb::watch(&app, port);
    }
    println!("HoloFlat is running on {}", listener.local_addr()?);
    for ip in lan::reachable(bind).main {
        println!("Address for the headset: {ip}");
    }
    let (quality, effort) = (app.quality(), app.effort());
    let changed = if effort == quality.effort() {
        String::new()
    } else {
        format!(", changed to at most {} splats and {} steps", effort.max_splats, effort.steps)
    };
    println!("Quality: {}{changed}\nPairing code: {}", quality.label(), app.pairing_code());
    console::follow(&app);
    let result = tokio::select! {
        r = server::serve(app.clone(), listener, std::future::pending()) => r,
        _ = console::stopped() => Ok(()),
    };
    app.stop();
    result
}
