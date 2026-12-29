use clap::{Parser, Subcommand};
use holo_meet::{router, Key, Meet, Options, Relay};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::PathBuf;
use std::time::Duration;

/// Meeting server for HoloFlat over the internet: brings the headsets together and passes on what cannot go directly
#[derive(Parser)]
#[command(version, args_conflicts_with_subcommands = true)]
struct Args {
    #[command(subcommand)]
    task: Option<Task>,
    /// Address for TCP. The relay on UDP is always there for everybody
    #[arg(long, env = "MEET_BIND", default_value = "0.0.0.0")]
    bind: IpAddr,
    /// The same number for TCP and UDP
    #[arg(long, env = "MEET_PORT", default_value_t = 47120)]
    port: u16,
    /// Whoever opens a meeting has to know this. Guests only need the code
    #[arg(long, env = "MEET_PASSWORD", default_value = "", hide_env_values = true)]
    password: String,
    /// From `new-key`. Encrypts everything, and only the app that was built with app.json gets in, without a password
    #[arg(long, env = "MEET_KEY", hide_env_values = true)]
    key: Option<String>,
    /// Take the address of a visitor from X-Forwarded-For. Only right behind a proxy that sets it
    #[arg(long, env = "MEET_BEHIND_PROXY")]
    behind_proxy: bool,
}

#[derive(Subcommand)]
enum Task {
    /// Makes a server for one app only: server.env for the server and app.json for packaging/quest.ps1. Keep both secret
    NewKey {
        /// How the headsets reach the server, like 203.0.113.7:47120
        address: String,
        #[arg(long, default_value = "packaging/meet/key")]
        out: PathBuf,
    },
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let a = Args::parse();
    if let Some(Task::NewKey { address, out }) = a.task {
        Key::new()?.save(&out, &address)?;
        println!("Made server.env and app.json in {}", out.display());
        return Ok(());
    }
    let key = a.key.filter(|k| !k.is_empty()).map(|k| Key::from_line(&k)).transpose()?;
    if a.password.is_empty() && key.is_none() {
        eprintln!("Warning: without MEET_PASSWORD anybody can open meetings here");
    }
    let listener = tokio::net::TcpListener::bind((a.bind, a.port)).await?;
    let port = listener.local_addr()?.port();
    let relay = Relay::start((Ipv4Addr::UNSPECIFIED, port).into()).await?;
    println!("Meeting server on port {port}. It has to be open for TCP and UDP");
    let token = key.as_ref().map(|k| k.token.clone());
    let meet = Meet::new(Options { password: a.password, token, relay: Some(relay), behind_proxy: a.behind_proxy });
    let service = router(meet).into_make_service_with_connect_info::<SocketAddr>();
    let Some(key) = key else {
        axum::serve(listener, service).with_graceful_shutdown(stop()).await?;
        return Ok(());
    };
    println!("Encrypted, and only for the app with the key");
    let handle = axum_server::Handle::new();
    let ending = handle.clone();
    tokio::spawn(async move {
        stop().await;
        ending.graceful_shutdown(Some(Duration::from_secs(1)));
    });
    let tls = axum_server::tls_rustls::RustlsConfig::from_config(key.tls()?);
    axum_server::from_tcp_rustls(listener.into_std()?, tls)?.handle(handle).serve(service).await?;
    Ok(())
}

async fn stop() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut term = signal(SignalKind::terminate()).expect("signals work");
        tokio::select! { _ = term.recv() => {}, _ = tokio::signal::ctrl_c() => {} }
    }
    #[cfg(not(unix))]
    let _ = tokio::signal::ctrl_c().await;
}
