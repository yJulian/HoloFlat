use clap::Parser;
use holo_meet::{router, Meet, Options};
use std::net::{IpAddr, SocketAddr};

/// Meeting point for HoloFlat over the internet
#[derive(Parser)]
#[command(version)]
struct Args {
    #[arg(long, env = "MEET_BIND", default_value = "0.0.0.0")]
    bind: IpAddr,
    #[arg(long, env = "MEET_PORT", default_value_t = 47120)]
    port: u16,
    /// Whoever opens a meeting has to know this. Guests only need the code
    #[arg(long, env = "MEET_PASSWORD", default_value = "", hide_env_values = true)]
    password: String,
    /// Address of the TURN server as the headsets reach it, like meet.example.org:3478
    #[arg(long, env = "MEET_TURN")]
    turn: Option<String>,
    /// The same as static-auth-secret of coturn
    #[arg(long, env = "MEET_TURN_SECRET", default_value = "", hide_env_values = true)]
    turn_secret: String,
    /// Take the address of a visitor from X-Forwarded-For. Only right behind a proxy that sets it
    #[arg(long, env = "MEET_BEHIND_PROXY")]
    behind_proxy: bool,
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let a = Args::parse();
    if a.password.is_empty() {
        eprintln!("Warning: without MEET_PASSWORD anybody can open meetings here");
    }
    if a.turn.is_some() && a.turn_secret.is_empty() {
        anyhow::bail!("MEET_TURN needs MEET_TURN_SECRET");
    }
    if a.turn.is_none() {
        eprintln!("Warning: without MEET_TURN some networks cannot connect");
    }
    let meet = Meet::new(Options {
        password: a.password,
        turn: a.turn.map(|t| (t, a.turn_secret)),
        behind_proxy: a.behind_proxy,
    });
    let listener = tokio::net::TcpListener::bind((a.bind, a.port)).await?;
    println!("Meeting point on {}", listener.local_addr()?);
    axum::serve(listener, router(meet).into_make_service_with_connect_info::<SocketAddr>())
        .with_graceful_shutdown(stop())
        .await?;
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
