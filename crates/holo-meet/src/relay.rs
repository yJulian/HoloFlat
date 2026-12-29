//! Passes packets on between headsets that cannot reach each other directly (TURN). The addresses it gives them exist only
//! in here: a packet comes out at another headset that has one as well, or nowhere. So one port is enough for everybody,
//! and nobody gets through it into the network of the server.

use async_trait::async_trait;
use base64::Engine;
use hmac::{Hmac, Mac};
use serde::Serialize;
use std::any::Any;
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use stun::attributes::ATTR_USERNAME;
use stun::integrity::MessageIntegrity;
use stun::message::Message;
use stun::textattrs::Username;
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use turn::auth::{generate_auth_key, AuthHandler};
use turn::relay::RelayAddressGenerator;
use turn::server::config::{ConnConfig, ServerConfig};
use turn::server::Server;
use util::Conn;

/// Seconds. Whoever is connected stays so, but a password is of no use to anybody the next day.
const PASSWORD_TIME: u64 = 12 * 3600;
const MOST_DOORS: usize = 5000;
/// Packets that wait for a headset. What is more gets lost, as anywhere in the internet.
const WAITING: usize = 512;
const REALM: &str = "holoflat";
/// Requests in a second without the right password: from one house and from everybody together. The library remembers each
/// for an hour, so they have to be few, and one stranger must not use them up for all. Everybody's first one is like that, so
/// somebody with many addresses, or with forged ones, can still keep new ones out.
const STRANGERS: (u32, u32) = (20, 100);
/// The same with the right password, which only those have who were let into a meeting. Strangers cannot get in their way, so
/// a running meeting goes on whatever they send.
const GUESTS: (u32, u32) = (100, 300);
const BINDING: u16 = 0x0001;

#[derive(Serialize)]
pub struct Ice {
    urls: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    username: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    credential: Option<String>,
}

pub struct Relay {
    keys: Arc<Keys>,
    port: u16,
    /// Ends with this.
    _server: Server,
}

impl Relay {
    pub async fn start(at: SocketAddr) -> anyhow::Result<Relay> {
        let socket = UdpSocket::bind(at).await?;
        let port = socket.local_addr()?.port();
        let keys = Arc::new(Keys(crate::random()));
        let server = Server::new(ServerConfig {
            conn_configs: vec![ConnConfig {
                conn: Arc::new(Outside { socket, keys: keys.clone(), asked: Default::default() }),
                relay_addr_generator: Box::new(Hub::default()),
            }],
            realm: REALM.into(),
            auth_handler: keys.clone(),
            channel_bind_timeout: Duration::ZERO, // the usual one
            alloc_close_notify: None,
        })
        .await?;
        Ok(Relay { keys, port, _server: server })
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// What a headset needs to use it. `host` is the name or address under which it reached this server.
    pub fn servers(&self, host: &str, port: u16) -> Vec<Ice> {
        let until = now() + PASSWORD_TIME;
        let username = format!("{until}:{}", &crate::token()[..8]);
        let credential = self.keys.password(&username);
        vec![
            Ice { urls: vec![format!("stun:{host}:{port}")], username: None, credential: None },
            Ice { urls: vec![format!("turn:{host}:{port}")], username: Some(username), credential: Some(credential) },
        ]
    }
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs()
}

/// The password belongs to the name, which says how long it is good. So nothing has to be remembered.
struct Keys([u8; 32]);

impl Keys {
    fn password(&self, username: &str) -> String {
        let mut mac = Hmac::<sha1::Sha1>::new_from_slice(&self.0).expect("any length is fine");
        mac.update(username.as_bytes());
        base64::engine::general_purpose::STANDARD.encode(mac.finalize().into_bytes())
    }

    /// Whether somebody with a password from here made this request.
    fn signed(&self, packet: &[u8], from: SocketAddr) -> bool {
        let mut m = Message::new();
        if m.unmarshal_binary(packet).is_err() {
            return false;
        }
        let Ok(name) = Username::get_from_as(&m, ATTR_USERNAME) else { return false };
        self.auth_handle(&name.text, REALM, from).is_ok_and(|key| MessageIntegrity(key).check(&mut m).is_ok())
    }
}

impl AuthHandler for Keys {
    fn auth_handle(&self, username: &str, realm: &str, _: SocketAddr) -> Result<Vec<u8>, turn::Error> {
        let until = username.split(':').next().and_then(|t| t.parse::<u64>().ok());
        if until.is_none_or(|t| t < now()) {
            return Err(turn::Error::Other("too old".into()));
        }
        Ok(generate_auth_key(username, realm, &self.password(username)))
    }
}

/// The socket that all headsets talk to.
struct Outside {
    socket: UdpSocket,
    keys: Arc<Keys>,
    asked: Mutex<Asked>,
}

/// The requests of this second.
#[derive(Default)]
struct Asked {
    since: Option<Instant>,
    strangers: Count,
    guests: Count,
}

#[derive(Default)]
struct Count {
    all: u32,
    each: HashMap<IpAddr, u32>,
}

impl Count {
    /// Only what gets through counts, so whoever sends too much takes nothing from the others.
    fn one_more(&mut self, from: IpAddr, (each, all): (u32, u32)) -> bool {
        if self.all >= all {
            return false;
        }
        let n = self.each.entry(from).or_default();
        let fine = *n < each;
        if fine {
            *n += 1;
            self.all += 1;
        }
        fine
    }
}

/// With IPv6 a house usually has 2^72 addresses.
fn house(address: IpAddr) -> IpAddr {
    match address.to_canonical() {
        IpAddr::V6(a) => IpAddr::V6((u128::from(a) >> 72 << 72).into()),
        a => a,
    }
}

/// Everything but data and the question for the own address.
fn is_request(packet: &[u8]) -> bool {
    let Some(kind) = packet.first_chunk().map(|b| u16::from_be_bytes(*b)) else { return false };
    kind & 0xc110 == 0 && kind != BINDING
}

impl Outside {
    fn may_ask(&self, packet: &[u8], from: SocketAddr) -> bool {
        let guest = self.keys.signed(packet, from);
        let mut asked = self.asked.lock().unwrap();
        if asked.since.is_none_or(|t| t.elapsed() >= Duration::from_secs(1)) {
            *asked = Asked { since: Some(Instant::now()), ..Default::default() };
        }
        let (count, most) = if guest { (&mut asked.guests, GUESTS) } else { (&mut asked.strangers, STRANGERS) };
        count.one_more(house(from.ip()), most)
    }
}

#[async_trait]
impl Conn for Outside {
    /// An error would end the relay for all. Windows has one whenever a headset is gone that was just sent something.
    async fn recv_from(&self, buf: &mut [u8]) -> util::Result<(usize, SocketAddr)> {
        loop {
            match self.socket.recv_from(buf).await {
                Ok((n, from)) if is_request(&buf[..n]) && !self.may_ask(&buf[..n], from) => {}
                Ok(packet) => return Ok(packet),
                Err(_) => tokio::time::sleep(Duration::from_millis(5)).await,
            }
        }
    }

    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> util::Result<usize> {
        Ok(self.socket.send_to(buf, target).await?)
    }

    fn local_addr(&self) -> util::Result<SocketAddr> {
        Ok(self.socket.local_addr()?)
    }

    /// Comes whenever one headset is done, and all others still need the socket.
    async fn close(&self) -> util::Result<()> {
        Ok(())
    }

    async fn connect(&self, _: SocketAddr) -> util::Result<()> {
        unused()
    }

    async fn recv(&self, _: &mut [u8]) -> util::Result<usize> {
        unused()
    }

    async fn send(&self, _: &[u8]) -> util::Result<usize> {
        unused()
    }

    fn remote_addr(&self) -> Option<SocketAddr> {
        None
    }

    fn as_any(&self) -> &(dyn Any + Send + Sync) {
        self
    }
}

fn unused<T>() -> util::Result<T> {
    Err(util::Error::Other("not for this".into()))
}

type Packet = (Vec<u8>, SocketAddr);
type Allocated = (Arc<dyn Conn + Send + Sync>, SocketAddr);
type Doors = Arc<Mutex<HashMap<SocketAddr, mpsc::Sender<Packet>>>>;

#[derive(Default)]
struct Hub(Doors);

/// Where the others reach one headset.
struct Door {
    address: SocketAddr,
    inbox: tokio::sync::Mutex<mpsc::Receiver<Packet>>,
    all: Doors,
}

#[async_trait]
impl RelayAddressGenerator for Hub {
    fn validate(&self) -> Result<(), turn::Error> {
        Ok(())
    }

    fn supports_family(&self, use_ipv4: bool) -> bool {
        use_ipv4
    }

    async fn allocate_conn(&self, use_ipv4: bool, port: u16) -> Result<Allocated, turn::Error> {
        let mut doors = self.0.lock().unwrap();
        if !use_ipv4 || port != 0 || doors.len() >= MOST_DOORS {
            return Err(turn::Error::Other("no address left".into()));
        }
        // 198.18.0.0/15 is never used in the internet. Each has an IP address of its own, because permissions are for those.
        let address = loop {
            let [a, b, c] = crate::random();
            let address = SocketAddr::from((Ipv4Addr::new(198, 18 + (a & 1), b, c), 3478));
            if !doors.contains_key(&address) {
                break address;
            }
        };
        let (door, inbox) = mpsc::channel(WAITING);
        doors.insert(address, door);
        Ok((Arc::new(Door { address, inbox: inbox.into(), all: self.0.clone() }), address))
    }
}

impl Door {
    fn shut(&self) {
        self.all.lock().unwrap().remove(&self.address);
    }
}

impl Drop for Door {
    fn drop(&mut self) {
        self.shut();
    }
}

#[async_trait]
impl Conn for Door {
    async fn recv_from(&self, buf: &mut [u8]) -> util::Result<(usize, SocketAddr)> {
        let (data, from) = self.inbox.lock().await.recv().await.ok_or(util::Error::ErrBufferClosed)?;
        let n = data.len().min(buf.len());
        buf[..n].copy_from_slice(&data[..n]);
        Ok((n, from))
    }

    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> util::Result<usize> {
        if let Some(door) = self.all.lock().unwrap().get(&target) {
            let _ = door.try_send((buf.to_vec(), self.address));
        }
        Ok(buf.len())
    }

    fn local_addr(&self) -> util::Result<SocketAddr> {
        Ok(self.address)
    }

    async fn close(&self) -> util::Result<()> {
        self.shut();
        Ok(())
    }

    async fn connect(&self, _: SocketAddr) -> util::Result<()> {
        unused()
    }

    async fn recv(&self, _: &mut [u8]) -> util::Result<usize> {
        unused()
    }

    async fn send(&self, _: &[u8]) -> util::Result<usize> {
        unused()
    }

    fn remote_addr(&self) -> Option<SocketAddr> {
        None
    }

    fn as_any(&self) -> &(dyn Any + Send + Sync) {
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_house_cannot_use_up_what_all_have() {
        let mut count = Count::default();
        let at = |i: u32| house(IpAddr::from(Ipv4Addr::from(i)));
        assert_eq!((0..1000).filter(|_| count.one_more(at(1), (20, 100))).count(), 20);
        assert!(count.one_more(at(2), (20, 100)));
        assert_eq!((3..1000).filter(|i| count.one_more(at(*i), (20, 100))).count(), 79);
        assert!(count.each.len() <= 100, "and nobody fills the memory");
        let of = |s: &str| house(s.parse().unwrap());
        assert!(of("2001:db8::1") == of("2001:db8:0:ff::1") && of("2001:db8::1") != of("2001:db8:0:100::1"));
        assert_eq!(of("::ffff:203.0.113.7"), of("203.0.113.7"));
    }
}
