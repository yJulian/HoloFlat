use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use holo_pc::backend::{load_all, Job};
use holo_pc::{server, ui, usb};
use std::fs::File;
use std::io::BufReader;
use std::net::IpAddr;
use std::path::PathBuf;
use std::sync::Arc;

/// HoloFlat PC program: computes Quest 3 scans and streams them back.
#[derive(Parser)]
#[command(version)]
struct Cli {
    /// Folder with the backend descriptions
    #[arg(long, global = true, default_value = "backends")]
    backends: PathBuf,
    /// Without a command, the window opens
    #[command(subcommand)]
    cmd: Option<Cmd>,
}

#[derive(Subcommand)]
enum Cmd {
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
        #[arg(long, default_value = "data")]
        data: PathBuf,
        #[arg(long, default_value = "0.0.0.0")]
        bind: IpAddr,
        #[arg(long, default_value_t = server::DEFAULT_PORT)]
        port: u16,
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
    },
    /// Pack a finished splat PLY from another program
    Import {
        ply: PathBuf,
        output: PathBuf,
        #[arg(long, default_value = "Import")]
        title: String,
    },
    /// Check and describe a .holo file
    Info { file: PathBuf },
    /// Create an artificial test recording of a room
    Demo {
        output: PathBuf,
        #[arg(long, default_value_t = 90)]
        frames: u32,
    },
    /// List the available backends
    Backends,
}

fn main() -> Result<()> {
    let mut cli = Cli::parse();
    if cli.cmd.is_none() {
        enter_project()?;
        cli.cmd = Cli::parse_from(["holoflat", "ui"]).cmd;
    }
    match cli.cmd.context("no command")? {
        Cmd::Ui { data, bind, port, viewer, godot, size, shot, detached } => {
            if !detached && ui::leave_console()? {
                return Ok(());
            }
            let &[w, h] = size.as_slice() else { anyhow::bail!("--size needs width x height") };
            ui::run(ui::Options { backends: cli.backends, data, bind, port, viewer, godot, size: [w, h], shot })
        }
        Cmd::Serve { data, bind, port } => serve(load_all(&cli.backends)?, data, bind, port),
        Cmd::View { file, data, viewer, godot } => holo_pc::view(file.as_deref(), &data, &viewer, &godot),
        Cmd::Process { recording, output, backend, max_splats, steps } => {
            let list = load_all(&cli.backends)?;
            let b = list.iter().find(|b| b.id() == backend).with_context(|| format!("there is no backend '{backend}'"))?;
            let job = Job {
                recording,
                work_dir: output.with_extension("work"),
                max_splats,
                steps,
                progress: Arc::new(|p, t| eprint!("\r{:3.0}% {t}   ", p * 100.0)),
                cancel: Default::default(),
            };
            let m = holo_pc::process(b.as_ref(), &job, &output)?;
            eprintln!();
            println!("{}: {} splats in {} chunks", output.display(), m.splat_count, m.chunks.len());
            Ok(())
        }
        Cmd::Import { ply, output, title } => {
            let m = holo_pc::import_ply(&ply, &output, &title)?;
            println!("{}: {} splats", output.display(), m.splat_count);
            Ok(())
        }
        Cmd::Info { file } => {
            let (m, _) = holo_format::read_splats(BufReader::new(File::open(&file)?))?;
            println!("Title: {}\nKind: {:?}\nComputed with: {}\nSplats: {}\nChunks: {}\nWalkable cells: {}\nBounds (m): {:?} to {:?}\nChecksums: OK",
                m.title, m.kind, m.generator, m.splat_count, m.chunks.len(), m.walkable.len(), m.min, m.max);
            Ok(())
        }
        Cmd::Demo { output, frames } => holo_pc::demo::write(&output, frames.max(1)),
        Cmd::Backends => {
            for b in load_all(&cli.backends)? {
                let state = b.probe().map_or_else(|e| format!("not ready: {e:#}"), |_| "ready".into());
                println!("{:10} {:8} {} ({state})", b.id(), b.compute(), b.label());
            }
            Ok(())
        }
    }
}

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
async fn serve(backends: Vec<Arc<dyn holo_pc::backend::Backend>>, data: PathBuf, bind: IpAddr, port: u16) -> Result<()> {
    let listener = server::listen(bind, port).await?;
    let token = server::load_token(&data)?;
    let app = server::App::start(data, token, backends)?;
    if port == server::DEFAULT_PORT {
        usb::watch(&app, port);
    }
    println!("HoloFlat is running on {}\nPairing code: {}", listener.local_addr()?, app.pairing_code());
    server::serve(app, listener, async {
        let _ = tokio::signal::ctrl_c().await;
    })
    .await
}
