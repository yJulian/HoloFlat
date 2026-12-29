//! The relay, used as a headset would.

use holo_meet::Relay;
use serde_json::Value;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::UdpSocket;
use tokio::time::timeout;
use turn::client::{Client, ClientConfig};
use util::Conn;

const SOON: Duration = Duration::from_secs(5);
const LONG_ENOUGH: Duration = Duration::from_millis(400);

async fn client(server: &str, name: &str, password: &str) -> Client {
    let client = Client::new(ClientConfig {
        stun_serv_addr: server.into(),
        turn_serv_addr: server.into(),
        username: name.into(),
        password: password.into(),
        realm: String::new(),
        software: String::new(),
        rto_in_ms: 0,
        conn: Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap()),
        vnet: None,
    })
    .await
    .unwrap();
    client.listen().await.unwrap();
    client
}

/// Address, name and password as in the message to a headset.
fn access(relay: &Relay) -> (String, String, String) {
    let ice = serde_json::to_value(relay.servers("127.0.0.1", relay.port())).unwrap();
    let text = |v: &Value| v.as_str().unwrap().to_owned();
    assert_eq!(text(&ice[0]["urls"][0]).strip_prefix("stun:"), text(&ice[1]["urls"][0]).strip_prefix("turn:"));
    (text(&ice[1]["urls"][0])[5..].into(), text(&ice[1]["username"]), text(&ice[1]["credential"]))
}

#[tokio::test]
async fn packets_go_from_headset_to_headset_and_nowhere_else() {
    let relay = Relay::start("127.0.0.1:0".parse().unwrap()).await.unwrap();
    let (server, name, password) = access(&relay);
    let (a, b) = (client(&server, &name, &password).await, client(&server, &name, &password).await);
    assert!(a.send_binding_request().await.unwrap().ip().is_loopback(), "tells the own address");
    let (at_a, at_b) = (a.allocate().await.unwrap(), b.allocate().await.unwrap());
    let (to_a, to_b) = (at_a.local_addr().unwrap(), at_b.local_addr().unwrap());
    assert!(to_a.ip() != to_b.ip());

    // As long as only one of them wants it, nothing comes through.
    let mut buf = [0; 2000];
    at_a.send_to(b"too early", to_b).await.unwrap();
    assert!(timeout(LONG_ENOUGH, at_b.recv_from(&mut buf)).await.is_err());
    at_b.send_to(b"hello", to_a).await.unwrap();
    let (n, from) = timeout(SOON, at_a.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!((&buf[..n], from), (&b"hello"[..], to_b));
    for i in 0..200u8 {
        at_a.send_to(&[i; 1200], to_b).await.unwrap();
        let (n, from) = timeout(SOON, at_b.recv_from(&mut buf)).await.unwrap().unwrap();
        assert_eq!((&buf[..n], from), (&[i; 1200][..], to_a));
    }

    // Something else in the network of the server.
    let inside = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    at_a.send_to(b"let me in", inside.local_addr().unwrap()).await.unwrap();
    assert!(timeout(LONG_ENOUGH, inside.recv_from(&mut buf)).await.is_err());

    // Those who stay do not notice when somebody goes.
    a.close().await.unwrap();
    let c = client(&server, &name, &password).await;
    let at_c = c.allocate().await.unwrap();
    at_b.send_to(b"still here", at_c.local_addr().unwrap()).await.unwrap();
    at_c.send_to(b"welcome", to_b).await.unwrap();
    let (n, _) = timeout(SOON, at_b.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf[..n], b"welcome");
}

#[tokio::test]
async fn only_with_a_password_from_here() {
    let relay = Relay::start("127.0.0.1:0".parse().unwrap()).await.unwrap();
    let (server, name, password) = access(&relay);
    assert!(client(&server, &name, "x").await.allocate().await.is_err());
    assert!(client(&server, "1000000000:abc", &password).await.allocate().await.is_err(), "from 2001");
    assert!(client(&server, "abc", &password).await.allocate().await.is_err());
    // Another server has other passwords.
    let other = Relay::start("127.0.0.1:0".parse().unwrap()).await.unwrap();
    assert!(client(&access(&other).0, &name, &password).await.allocate().await.is_err());

    // Whoever only tries cannot fill the memory, and it goes on afterwards.
    let flood = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    for i in 0..1000 {
        flood.send_to(&ask(i), &server).await.unwrap();
    }
    let (mut answers, mut buf) = (0, [0; 2000]);
    while timeout(LONG_ENOUGH, flood.recv_from(&mut buf)).await.is_ok() {
        answers += 1;
    }
    assert!((1..=40).contains(&answers), "{answers} answers");
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(client(&server, &name, &password).await.allocate().await.is_ok());
}

/// The first request of a headset that wants an address, without a password.
fn ask(i: u16) -> [u8; 20] {
    let mut ask = [0; 20];
    ask[1] = 3;
    ask[4..8].copy_from_slice(b"\x21\x12\xa4\x42");
    ask[18..].copy_from_slice(&i.to_be_bytes());
    ask
}

/// Asks all the time, until it is dropped.
struct Flood(tokio::task::JoinHandle<()>);

impl Flood {
    async fn from(address: &str, server: &str) -> Flood {
        let (socket, server) = (UdpSocket::bind(address).await.unwrap(), server.to_owned());
        let flood = Flood(tokio::spawn(async move {
            let mut every = tokio::time::interval(Duration::from_millis(20));
            loop {
                every.tick().await;
                for i in 0..200 {
                    let _ = socket.send_to(&ask(i), &server).await;
                }
            }
        }));
        tokio::time::sleep(LONG_ENOUGH).await;
        flood
    }
}

impl Drop for Flood {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stranger_cannot_stop_the_others() {
    let relay = Relay::start("127.0.0.1:0".parse().unwrap()).await.unwrap();
    let (server, name, password) = access(&relay);
    let (a, b) = (client(&server, &name, &password).await, client(&server, &name, &password).await);
    let (at_a, at_b) = {
        let _flood = Flood::from("127.0.0.2:0", &server).await;
        let both = async { (a.allocate().await.unwrap(), b.allocate().await.unwrap()) };
        timeout(SOON, both).await.expect("new ones get in while somebody else asks all the time")
    };
    // Even from the same house: who is in stays in. Sending to somebody for the first time takes requests as well.
    let _flood = Flood::from("127.0.0.1:0", &server).await;
    let (to_a, to_b) = (at_a.local_addr().unwrap(), at_b.local_addr().unwrap());
    let mut buf = [0; 2000];
    timeout(SOON, at_a.send_to(b"open", to_b)).await.unwrap().unwrap();
    timeout(SOON, at_b.send_to(b"hello", to_a)).await.unwrap().unwrap();
    let (n, _) = timeout(SOON, at_a.recv_from(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf[..n], b"hello");
}
