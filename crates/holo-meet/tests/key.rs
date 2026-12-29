//! The program itself, with a key: only the app that has the other part of it gets in.

use futures_util::{SinkExt, StreamExt};
use holo_meet::{Key, NAME};
use serde_json::{json, Value};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpStream;
use tokio_rustls::rustls::pki_types::pem::PemObject;
use tokio_rustls::rustls::pki_types::CertificateDer;
use tokio_rustls::rustls::{ClientConfig, RootCertStore};
use tokio_rustls::TlsConnector;
use tokio_tungstenite::client_async;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

struct Server(Child, u16);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn program() -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_holo-meet"));
    for name in ["MEET_KEY", "MEET_PASSWORD", "MEET_PORT", "MEET_BIND"] {
        c.env_remove(name);
    }
    c
}

fn new_key(dir: &Path) -> Value {
    assert!(program().args(["new-key", "127.0.0.1:1", "--out"]).arg(dir).status().unwrap().success());
    serde_json::from_slice(&std::fs::read(dir.join("app.json")).unwrap()).unwrap()
}

async fn start(dir: &Path) -> Server {
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let env = std::fs::read_to_string(dir.join("server.env")).unwrap();
    let (name, value) = env.trim().split_once('=').unwrap();
    let child = program().env(name, value).env("MEET_PORT", port.to_string()).stdout(Stdio::null()).spawn().unwrap();
    let server = Server(child, port);
    for _ in 0..100 {
        if TcpStream::connect(("127.0.0.1", port)).await.is_ok() {
            return server;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("it does not start");
}

/// Opens a meeting as the app with this app.json does it. The error is the HTTP status, or 0 if there is no safe line.
async fn open(port: u16, app: &Value, token: Option<&str>) -> Result<Value, u16> {
    let mut known = RootCertStore::empty();
    known.add(CertificateDer::from_pem_slice(app["certificate"].as_str().unwrap().as_bytes()).unwrap()).unwrap();
    #[allow(deprecated)]
    let provider = tokio_rustls::rustls::crypto::ring::default_provider();
    let tls = ClientConfig::builder_with_provider(provider.into()).with_safe_default_protocol_versions().unwrap();
    let tls = TlsConnector::from(Arc::new(tls.with_root_certificates(known).with_no_client_auth()));
    let line = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let line = tls.connect(NAME.try_into().unwrap(), line).await.map_err(|_| 0u16)?;
    let mut r = format!("ws://127.0.0.1:{port}/meet").into_client_request().unwrap();
    if let Some(token) = token {
        r.headers_mut().insert("authorization", format!("Bearer {token}").parse().unwrap());
    }
    let mut ws = match client_async(r, line).await {
        Ok((ws, _)) => ws,
        Err(tokio_tungstenite::tungstenite::Error::Http(r)) => return Err(r.status().as_u16()),
        Err(e) => panic!("{e}"),
    };
    ws.send(Message::Text(json!({ "do": "open", "password": "whatever", "name": "Ada" }).to_string().into())).await.unwrap();
    loop {
        if let Message::Text(t) = ws.next().await.unwrap().unwrap() {
            return Ok(serde_json::from_str(&t).unwrap());
        }
    }
}

#[tokio::test]
async fn only_the_app_with_the_key_gets_in() {
    let top = std::env::temp_dir().join(format!("holo-meet-key-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&top);
    let (app, other) = (new_key(&top.join("a")), new_key(&top.join("b")));
    assert_eq!(app["server"], "127.0.0.1:1");
    let server = start(&top.join("a")).await;
    let token = app["token"].as_str();

    let hello = open(server.1, &app, token).await.unwrap();
    assert_eq!(hello["code"].as_str().unwrap().len(), 4, "{hello}");
    assert_eq!(hello["ice"][1]["urls"][0], format!("turn:127.0.0.1:{}", server.1));

    assert_eq!(open(server.1, &app, None).await, Err(403));
    assert_eq!(open(server.1, &app, Some("")).await, Err(403));
    assert_eq!(open(server.1, &app, other["token"].as_str()).await, Err(403));
    assert_eq!(open(server.1, &other, token).await, Err(0), "another certificate means another server");
    let plain = TcpStream::connect(("127.0.0.1", server.1)).await.unwrap();
    assert!(client_async(format!("ws://127.0.0.1:{}/meet", server.1), plain).await.is_err(), "nothing goes without encryption");

    // A new key would lock out all apps that are there.
    let before = std::fs::read(top.join("a/server.env")).unwrap();
    assert!(!program().args(["new-key", "x:1", "--out"]).arg(top.join("a")).stderr(Stdio::null()).status().unwrap().success());
    assert_eq!(std::fs::read(top.join("a/server.env")).unwrap(), before);
    std::fs::remove_dir_all(&top).unwrap();
}

#[test]
fn a_damaged_key_is_told() {
    let line = Key::new().unwrap().line();
    assert_eq!(Key::from_line(&(line.clone() + "\n")).unwrap().line(), line);
    assert!(Key::from_line(&line[..line.len() - 10]).is_err());
    assert!(Key::from_line("a password").is_err());
}
