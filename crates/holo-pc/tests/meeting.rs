//! Meetings over real connections, as the headsets use them.

use futures_util::{SinkExt, StreamExt};
use holo_pc::backend::{Backend, Job, Preview};
use holo_pc::server::{listen, serve, App};
use std::net::{IpAddr, Ipv4Addr};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{client_async, WebSocketStream};

const KEY: &str = "0123456789abcdef0123456789abcdef";
const SCAN: &str = "00000000000000aa";

struct Pc {
    app: Arc<App>,
    port: u16,
    data: PathBuf,
}

impl Drop for Pc {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.data);
    }
}

async fn pc(name: &str) -> Pc {
    let data = std::env::temp_dir().join(format!("holoflat-meeting-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&data);
    let listener = listen(IpAddr::V4(Ipv4Addr::LOCALHOST), 0).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let app = App::start(data.clone(), KEY.into(), vec![Arc::new(Preview) as Arc<dyn Backend>]).unwrap();
    let rec = data.join("demo");
    holo_pc::demo::write(&rec, 4).unwrap();
    let job = Job {
        recording: rec,
        work_dir: data.join("work"),
        max_splats: 500,
        steps: 10,
        correct: false,
        holdout: 0,
        phone: None,
        note: Arc::new(|_| {}),
        progress: Arc::new(|_, _| {}),
        cancel: Default::default(),
    };
    holo_pc::process(&Preview, &job, &data.join("scans").join(format!("{SCAN}.holo"))).unwrap();
    tokio::spawn(serve(app.clone(), listener, std::future::pending()));
    Pc { app, port, data }
}

impl Pc {
    /// Status and body of a plain request.
    async fn call(&self, method: &str, path: &str, key: &str, body: &str) -> (u16, Vec<u8>) {
        let mut s = TcpStream::connect(("127.0.0.1", self.port)).await.unwrap();
        let head = format!(
            "{method} {path} HTTP/1.1\r\nHost: pc\r\nConnection: close\r\nAuthorization: Bearer {key}\r\n\
             Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        s.write_all(head.as_bytes()).await.unwrap();
        let mut all = Vec::new();
        s.read_to_end(&mut all).await.unwrap();
        let end = all.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
        let status = String::from_utf8_lossy(&all[9..12]).parse().unwrap();
        (status, all[end + 4..].to_vec())
    }

    async fn json(&self, path: &str, key: &str, body: &str) -> (u16, serde_json::Value) {
        let (status, body) = self.call("POST", path, key, body).await;
        (status, serde_json::from_slice(&body).unwrap_or_default())
    }

    async fn enter(&self, key: &str, name: &str) -> Guest {
        let mut r = format!("ws://127.0.0.1:{}/api/meetings/live", self.port).into_client_request().unwrap();
        r.headers_mut().insert("authorization", format!("Bearer {key}").parse().unwrap());
        let s = TcpStream::connect(("127.0.0.1", self.port)).await.unwrap();
        let mut ws = client_async(r, s).await.unwrap().0;
        let hello = serde_json::json!({ "name": name, "color": if name.is_empty() { "url(x)" } else { "5B8DEF" } }).to_string();
        ws.send(Message::Text(hello.into())).await.unwrap();
        Guest(ws)
    }
}

struct Guest(WebSocketStream<TcpStream>);

impl Guest {
    async fn next(&mut self) -> Message {
        tokio::time::timeout(Duration::from_secs(5), self.0.next()).await.expect("nothing came").unwrap().unwrap()
    }

    /// Waits for a list with this many people.
    async fn people(&mut self, count: usize) -> serde_json::Value {
        loop {
            if let Message::Text(t) = self.next().await {
                let v: serde_json::Value = serde_json::from_str(&t).unwrap();
                if v["people"].as_array().is_some_and(|p| p.len() == count) {
                    return v;
                }
            }
        }
    }

    async fn data(&mut self) -> Vec<u8> {
        loop {
            if let Message::Binary(b) = self.next().await {
                return b.to_vec();
            }
        }
    }
}

#[tokio::test]
async fn people_meet_in_a_scan() {
    let pc = pc("meet").await;
    let open = format!(r#"{{"scan":"{SCAN}"}}"#);
    assert_eq!(pc.json("/api/meetings", "wrong", &open).await.0, 401, "only who is paired opens a meeting");
    assert_eq!(pc.json("/api/meetings", KEY, r#"{"scan":"00000000000000ff"}"#).await.0, 404);
    let (status, made) = pc.json("/api/meetings", KEY, &open).await;
    assert_eq!((status, made["scan"].as_str()), (201, Some(SCAN)));
    let again = pc.json("/api/meetings", KEY, &open).await.1;
    assert_eq!(made, again, "there is one meeting in a scan");

    let code = made["code"].as_str().unwrap();
    let (status, joined) = pc.json("/api/meetings/join", "", &format!(r#"{{"code":"{code}"}}"#)).await;
    assert_eq!((status, &joined), (200, &made));
    let key = joined["key"].as_str().unwrap();

    // The key opens this scan and nothing else.
    let file = std::fs::read(pc.data.join("scans").join(format!("{SCAN}.holo"))).unwrap();
    let (status, got) = pc.call("GET", "/api/meetings/scan", key, "").await;
    assert_eq!(status, 200);
    assert!(got == file && made["bytes"] == file.len(), "the guest gets the scan");
    for path in ["/api/scans", "/api/backends"] {
        assert_eq!(pc.call("GET", path, key, "").await.0, 401, "{path}");
    }
    assert_eq!(pc.call("GET", "/api/meetings/scan", "wrong", "").await.0, 401);

    let Message::Text(t) = pc.enter("wrong", "Eve").await.next().await else { panic!("no answer") };
    assert!(t.contains("over"), "{t}");

    let mut a = pc.enter(key, "  Ada\n ").await;
    assert_eq!(a.people(1).await["you"], 1);
    let mut b = pc.enter(key, "").await;
    let list = b.people(2).await;
    assert_eq!(list["you"], 2);
    assert_eq!(list["people"][0], serde_json::json!({ "id": 1, "name": "Ada", "color": "5b8def" }));
    assert_eq!(list["people"][1], serde_json::json!({ "id": 2, "name": "Guest 2", "color": "cccccc" }));
    a.people(2).await;

    a.0.send(Message::Binary(vec![1, 42, 43].into())).await.unwrap();
    assert_eq!(b.data().await, [1, 1, 42, 43], "the number of the sender comes first");
    b.0.send(Message::Binary(vec![9].into())).await.unwrap();
    assert_eq!(a.data().await, [2, 9], "nobody hears themselves");
    assert_eq!(pc.app.snapshot().meetings[0].people.len(), 2);

    drop(b);
    a.people(1).await;
    let mut c = pc.enter(key, "Cy").await;
    assert_eq!(c.people(2).await["you"], 2, "a free place is used again");
}

#[tokio::test]
async fn a_meeting_has_limits() {
    let pc = pc("limits").await;
    let made = pc.json("/api/meetings", KEY, &format!(r#"{{"scan":"{SCAN}"}}"#)).await.1;
    let key = made["key"].as_str().unwrap();

    let mut inside = Vec::new();
    for n in 1..=holo_pc::server::meeting::MOST_PEOPLE {
        let mut g = pc.enter(key, "x").await;
        g.people(n).await;
        inside.push(g);
    }
    let Message::Text(t) = pc.enter(key, "one too many").await.next().await else { panic!("no answer") };
    assert!(t.contains("error"), "{t}");

    inside[1].people(holo_pc::server::meeting::MOST_PEOPLE).await; // the lists from before are read

    // Who sends far too much is heard only in part, and too much at once ends the connection.
    for n in 0..300u32 {
        inside[0].0.send(Message::Binary(n.to_le_bytes().to_vec().into())).await.unwrap();
    }
    inside[0].0.send(Message::Binary(vec![0; 100_000].into())).await.unwrap();
    let mut heard = 0;
    loop {
        match inside[1].next().await {
            Message::Binary(b) => {
                assert_eq!(b.len(), 5);
                heard += 1;
            }
            Message::Text(t) if t.matches("\"id\"").count() < holo_pc::server::meeting::MOST_PEOPLE => break,
            _ => {}
        }
    }
    assert!((1..=200).contains(&heard), "{heard}");

    for _ in 0..10 {
        assert_eq!(pc.json("/api/meetings/join", "", r#"{"code":"x"}"#).await.0, 401);
    }
    let right = format!(r#"{{"code":{}}}"#, made["code"]);
    assert_eq!(pc.json("/api/meetings/join", "", &right).await.0, 429, "guessing must not go on");
}
