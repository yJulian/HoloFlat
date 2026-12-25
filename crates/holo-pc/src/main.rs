use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use holo_pc::backend::{load_all, Job};
use holo_pc::server;
use std::fs::File;
use std::io::BufReader;
use std::net::IpAddr;
use std::path::PathBuf;
use std::sync::Arc;

/// HoloFlat PC-Programm: berechnet Scans der Quest 3 und streamt sie zurück.
#[derive(Parser)]
#[command(version)]
struct Cli {
    /// Ordner mit den Backend-Beschreibungen
    #[arg(long, global = true, default_value = "backends")]
    backends: PathBuf,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Server für die Quest starten
    Serve {
        #[arg(long, default_value = "data")]
        data: PathBuf,
        #[arg(long, default_value = "0.0.0.0")]
        bind: IpAddr,
        #[arg(long, default_value_t = server::DEFAULT_PORT)]
        port: u16,
    },
    /// Scans auf diesem PC ansehen
    View {
        /// Ohne Angabe zeigt das Fenster die fertigen Scans zur Auswahl
        file: Option<PathBuf>,
        #[arg(long, default_value = "data")]
        data: PathBuf,
        /// Ordner des Viewers
        #[arg(long, default_value = "viewer")]
        viewer: PathBuf,
        /// Godot-Programm, das den Viewer ausführt
        #[arg(long, env = "HOLOFLAT_GODOT", default_value = "godot")]
        godot: PathBuf,
    },
    /// Eine Aufnahme zu einer .holo-Datei berechnen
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
    /// Fertige Splat-PLY aus einem anderen Programm verpacken
    Import {
        ply: PathBuf,
        output: PathBuf,
        #[arg(long, default_value = "Import")]
        title: String,
    },
    /// Eine .holo-Datei prüfen und beschreiben
    Info { file: PathBuf },
    /// Künstliche Testaufnahme eines Zimmers erzeugen
    Demo {
        output: PathBuf,
        #[arg(long, default_value_t = 90)]
        frames: u32,
    },
    /// Verfügbare Backends anzeigen
    Backends,
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    match cli.cmd {
        Cmd::Serve { data, bind, port } => serve(load_all(&cli.backends)?, data, bind, port),
        Cmd::View { file, data, viewer, godot } => view(file, data, viewer, godot),
        Cmd::Process { recording, output, backend, max_splats, steps } => {
            let list = load_all(&cli.backends)?;
            let b = list.iter().find(|b| b.id() == backend).with_context(|| format!("Backend '{backend}' gibt es nicht"))?;
            let job = Job {
                recording,
                work_dir: output.with_extension("work"),
                max_splats,
                steps,
                progress: Arc::new(|p, t| eprint!("\r{:3.0} % {t}   ", p * 100.0)),
                cancel: Default::default(),
            };
            let m = holo_pc::process(b.as_ref(), &job, &output)?;
            eprintln!();
            println!("{}: {} Splats in {} Blöcken", output.display(), m.splat_count, m.chunks.len());
            Ok(())
        }
        Cmd::Import { ply, output, title } => {
            let m = holo_pc::import_ply(&ply, &output, &title)?;
            println!("{}: {} Splats", output.display(), m.splat_count);
            Ok(())
        }
        Cmd::Info { file } => {
            let (m, _) = holo_format::read_splats(BufReader::new(File::open(&file)?))?;
            println!("Titel: {}\nArt: {:?}\nBerechnet mit: {}\nSplats: {}\nBlöcke: {}\nBegehbare Zellen: {}\nGrenzen (m): {:?} bis {:?}\nPrüfsummen: in Ordnung",
                m.title, m.kind, m.generator, m.splat_count, m.chunks.len(), m.walkable.len(), m.min, m.max);
            Ok(())
        }
        Cmd::Demo { output, frames } => holo_pc::demo::write(&output, frames.max(1)),
        Cmd::Backends => {
            for b in load_all(&cli.backends)? {
                let state = b.probe().map_or_else(|e| format!("nicht bereit: {e:#}"), |_| "bereit".into());
                println!("{:10} {:8} {} ({state})", b.id(), b.compute(), b.label());
            }
            Ok(())
        }
    }
}

fn view(file: Option<PathBuf>, data: PathBuf, viewer: PathBuf, godot: PathBuf) -> Result<()> {
    anyhow::ensure!(viewer.join("project.godot").is_file(), "kein Viewer in {}", viewer.display());
    let scans = std::path::absolute(data.join("scans"))?;
    std::fs::create_dir_all(&scans)?;
    let mut cmd = std::process::Command::new(&godot);
    cmd.arg("--path").arg(&viewer).arg("--").arg("--scans").arg(scans);
    if let Some(f) = file {
        anyhow::ensure!(f.is_file(), "{} gibt es nicht", f.display());
        cmd.arg(std::path::absolute(f)?);
    }
    let status = cmd.status().with_context(|| format!("{} lässt sich nicht starten", godot.display()))?;
    anyhow::ensure!(status.success(), "der Viewer wurde mit einem Fehler beendet ({status})");
    Ok(())
}

#[tokio::main]
async fn serve(backends: Vec<Arc<dyn holo_pc::backend::Backend>>, data: PathBuf, bind: IpAddr, port: u16) -> Result<()> {
    let token = server::load_token(&data)?;
    let app = server::App::start(data, token, backends)?;
    let listener = tokio::net::TcpListener::bind((bind, port)).await.context("Port ist belegt")?;
    println!("HoloFlat läuft auf {}\nKopplungscode: {}", listener.local_addr()?, app.pairing_code());
    tokio::spawn(async move {
        if let Err(e) = server::discovery(bind, port).await {
            eprintln!("Automatische Suche nicht verfügbar: {e:#}");
        }
    });
    axum::serve(listener, server::router(app))
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    Ok(())
}
