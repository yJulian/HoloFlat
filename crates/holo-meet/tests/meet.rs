//! The meeting point over real connections, as the headsets use it. With MEET_TEST_PORT it is the one that already runs
//! there with the password "pass", so that cloudflare/worker.js can be held against the same.

use futures_util::{SinkExt, StreamExt};
use holo_meet::{router, Meet, Options, Relay, MOST_PEOPLE};
use serde_json::{json, Value};
use std::net::SocketAddr;
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{client_async, WebSocketStream};

struct Line(WebSocketStream<TcpStream>);

async fn server(options: Options) -> u16 {
    if let Ok(port) = std::env::var("MEET_TEST_PORT") {
        return port.parse().unwrap();
    }
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let service = router(Meet::new(options)).into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move { axum::serve(listener, service).await });
    port
}

/// Every caller seems to come from another address, unless `from` is given.
async fn call(port: u16, from: &str, hello: Value) -> Line {
    let mut r = format!("ws://127.0.0.1:{port}/meet").into_client_request().unwrap();
    r.headers_mut().insert("x-forwarded-for", format!("6.6.6.6, {from}").parse().unwrap());
    r.headers_mut().insert("cf-connecting-ip", from.parse().unwrap());
    let s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let mut l = Line(client_async(r, s).await.unwrap().0);
    l.0.send(Message::Ping(Default::default())).await.unwrap(); // as Godot does it
    l.say(hello).await;
    l
}

impl Line {
    async fn say(&mut self, v: Value) {
        self.0.send(Message::Text(v.to_string().into())).await.unwrap();
    }

    async fn next(&mut self) -> Value {
        loop {
            let m = tokio::time::timeout(Duration::from_secs(5), self.0.next()).await.expect("nothing came").unwrap().unwrap();
            if let Message::Text(t) = m {
                return serde_json::from_str(&t).unwrap();
            }
        }
    }

    /// The next message that has this field.
    async fn until(&mut self, key: &str) -> Value {
        loop {
            let v = self.next().await;
            if !v[key].is_null() {
                return v;
            }
        }
    }

    async fn people(&mut self, count: usize) -> Value {
        loop {
            let v = self.until("people").await;
            if v["people"].as_array().unwrap().len() == count {
                return v["people"].clone();
            }
        }
    }
}

async fn options() -> Options {
    let relay = Relay::start("127.0.0.1:0".parse().unwrap()).await.unwrap();
    Options { password: "pass".into(), token: None, relay: Some(relay), behind_proxy: true }
}

#[tokio::test]
async fn people_find_each_other() {
    let port = server(options().await).await;
    let no = call(port, "1.0.0.1", json!({ "do": "open", "password": "x" })).await.until("error").await;
    assert_eq!(no["why"], "password");

    let mut a = call(port, "1.0.0.1", json!({ "do": "open", "password": "pass", "name": " Ada\n", "color": "FF6B6B" })).await;
    let in_a = a.until("you").await;
    let code = in_a["code"].as_str().unwrap().to_string();
    assert!(code.len() == 9 && code.bytes().all(|b| b.is_ascii_digit()), "{code}");
    assert_eq!(in_a["people"], json!([{ "id": 1, "name": "Ada", "color": "ff6b6b", "session": 1 }]));
    assert!(in_a["ice"][0]["urls"][0].as_str().unwrap().starts_with("stun:"));
    if std::env::var("MEET_TEST_PORT").is_err() {
        let turn = &in_a["ice"][1];
        let url = turn["urls"][0].as_str().unwrap();
        assert!(url.starts_with("turn:127.0.0.1:") && !url.ends_with(&format!(":{port}")), "{url}: not the port of the proxy");
        assert!(turn["username"].as_str().unwrap().contains(':') && turn["credential"].as_str().unwrap().len() == 28);
    }

    // A guest has to knock, and learns nothing before somebody opens.
    let mut b = call(port, "1.0.0.2", json!({ "do": "join", "code": code, "name": "Bo" })).await;
    assert_eq!(b.next().await, json!({ "waiting": true }));
    b.say(json!({ "do": "signal", "to": 1, "data": "early" })).await;
    b.say(json!({ "do": "answer", "to": 2, "welcome": true })).await; // cannot let oneself in
    let knock = a.until("knock").await;
    assert_eq!(knock["knock"], json!({ "id": 2, "name": "Bo", "color": "cccccc" }));
    a.say(json!({ "do": "answer", "to": 2, "welcome": false })).await;
    assert_eq!(b.next().await["why"], "no");
    assert_eq!(a.until("answered").await["answered"], 2);

    let mut b = call(port, "1.0.0.2", json!({ "do": "join", "code": code, "name": "Bo" })).await;
    let id = a.until("knock").await["knock"]["id"].clone();
    a.say(json!({ "do": "answer", "to": id, "welcome": true })).await;
    let in_b = b.until("you").await;
    assert_eq!((&in_b["you"], in_b["people"].as_array().unwrap().len()), (&id, 2));
    a.people(2).await;

    b.say(json!({ "do": "alive" })).await;
    b.say(json!({ "do": "signal", "to": 1, "data": { "sdp": "..." } })).await;
    assert_eq!(a.until("signal").await, json!({ "from": id, "signal": { "sdp": "..." } }));

    // The way from the window of the app to the room: the same person, but to be connected anew.
    drop(b);
    let mut b = call(port, "1.0.0.2", json!({ "do": "back", "code": code, "token": in_b["token"], "fresh": true })).await;
    assert_eq!(b.until("you").await["you"], id);
    assert_eq!(a.people(2).await[1]["session"], 2);
    // A gap in the Wi-Fi: nothing changes for the others, and the old line does not matter any more.
    let mut c = call(port, "1.0.0.2", json!({ "do": "back", "code": code, "token": in_b["token"], "fresh": false })).await;
    assert_eq!(c.until("you").await["people"][1]["session"], 2);
    drop(b);
    a.people(2).await;
    c.say(json!({ "do": "signal", "to": 1, "data": 7 })).await;
    assert_eq!(a.until("signal").await["signal"], 7);
    c.say(json!({ "do": "leave" })).await;
    a.people(1).await;
    let gone = call(port, "1.0.0.2", json!({ "do": "back", "code": code, "token": in_b["token"], "fresh": true })).await.next().await;
    assert_eq!(gone["why"], "over");
}

#[tokio::test]
async fn a_meeting_has_limits() {
    let port = server(options().await).await;
    let mut a = call(port, "1.0.0.1", json!({ "do": "open", "password": "pass" })).await;
    let code = a.until("you").await["code"].clone();
    let mut inside = Vec::new();
    for n in 2..=MOST_PEOPLE {
        let mut g = call(port, &format!("2.0.0.{n}"), json!({ "do": "join", "code": code })).await;
        let id = a.until("knock").await["knock"]["id"].clone();
        a.say(json!({ "do": "answer", "to": id, "welcome": true })).await;
        g.people(n).await;
        inside.push(g);
    }
    let full = call(port, "2.0.0.99", json!({ "do": "join", "code": code })).await.next().await;
    assert_eq!(full["why"], "later", "{full}");
    assert_eq!(call(port, "2.0.0.98", json!({ "hello": 1 })).await.next().await["why"], "version");

    // Guessing ends after some codes, for this address only.
    for _ in 0..10 {
        assert_eq!(call(port, "3.0.0.1", json!({ "do": "join", "code": "x" })).await.next().await["why"], "code");
    }
    assert_eq!(call(port, "3.0.0.1", json!({ "do": "join", "code": code })).await.next().await["why"], "later");
    assert_eq!(call(port, "3.0.0.2", json!({ "do": "join", "code": "x" })).await.next().await["why"], "code");
}
