//! Where headsets find each other. Names, colours and the addresses for a direct connection pass through here. Scans, heads
//! and voices go from headset to headset, or encrypted over the relay if there is no direct way. The messages are described
//! in docs/FORMAT.md.

mod key;
mod relay;

pub use key::{Key, NAME};
pub use relay::Relay;

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{ConnectInfo, Request, State};
use axum::http::header::{AUTHORIZATION, HOST};
use axum::http::{HeaderMap, StatusCode};
use axum::middleware::{from_fn_with_state, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

pub const MOST_PEOPLE: usize = 8;
const MOST_ROOMS: usize = 200;
const MOST_KNOCKING: usize = 5;
/// Descriptions of a connection have a few kilobytes.
const MAX_MESSAGE: usize = 32 << 10;
const MAX_MESSAGES: u32 = 60; // per second
const CODE_LENGTH: usize = 9;
/// Where only the own app gets in, nobody else can guess.
const SHORT_CODE: usize = 4;
const NAME_LENGTH: usize = 24;
/// From one address in a minute: wrong codes, wrong passwords and meetings that were opened.
const TRIES: u32 = 10;
const FIRST_WORD: Duration = Duration::from_secs(15);
const PING: Duration = Duration::from_secs(10);
/// Whoever does not answer for this long is not there any more, for example a headset that sleeps.
const QUIET: Duration = Duration::from_secs(25);
/// The way from the window of the app to the room and short gaps in the Wi-Fi. The others do not notice them.
const GRACE: Duration = Duration::from_secs(30);
const KNOCK: Duration = Duration::from_secs(120);
/// Nobody was there for this long: the meeting is over.
const EMPTY: Duration = Duration::from_secs(30 * 60);

#[derive(Default)]
pub struct Options {
    /// To open a meeting. Without one, everybody can who gets here.
    pub password: String,
    /// Only for apps that show this.
    pub token: Option<String>,
    pub relay: Option<Relay>,
    pub behind_proxy: bool,
}

struct Person {
    id: u32,
    name: String,
    color: String,
    /// Grows with every new start of the person, and tells the others to connect anew.
    session: u32,
    token: String,
    line: Option<mpsc::Sender<Message>>,
    /// Which connection is the current one.
    line_id: u64,
    gone: Option<Instant>,
}

struct Guest {
    id: u32,
    name: String,
    color: String,
    line: mpsc::Sender<Message>,
    line_id: u64,
    ice: Value,
    since: Instant,
}

/// A connection, before it is clear whose it is.
struct Caller {
    from: IpAddr,
    line: mpsc::Sender<Message>,
    line_id: u64,
    /// The servers for the direct connection, with a password. Only who is let in gets them.
    ice: Value,
}

struct Room {
    people: Vec<Person>,
    knocking: Vec<Guest>,
    next: u32,
    used: Instant,
}

impl Person {
    fn is_there(&self) -> bool {
        self.line.is_some() || self.gone.is_some_and(|t| t.elapsed() < GRACE)
    }
}

impl Room {
    fn list(&self) -> Value {
        self.people
            .iter()
            .filter(|p| p.is_there())
            .map(|p| json!({ "id": p.id, "name": p.name, "color": p.color, "session": p.session }))
            .collect()
    }

    fn tell_all(&self, what: &Value) {
        for line in self.people.iter().filter_map(|p| p.line.as_ref()) {
            say(line, what);
        }
    }
}

/// Never waits. Whoever reads so slowly that the line is full will be cut off by the ping.
fn say(line: &mpsc::Sender<Message>, what: &Value) {
    let _ = line.try_send(Message::Text(what.to_string().into()));
}

pub struct Meet {
    options: Options,
    rooms: Mutex<HashMap<String, Room>>,
    tries: Mutex<HashMap<IpAddr, (Instant, u32)>>,
    lines: std::sync::atomic::AtomicU64,
}

#[derive(Deserialize)]
#[serde(tag = "do", rename_all = "lowercase")]
enum Hello {
    Open {
        #[serde(default)]
        password: String,
        #[serde(default)]
        name: String,
        #[serde(default)]
        color: String,
    },
    Join {
        code: String,
        #[serde(default)]
        name: String,
        #[serde(default)]
        color: String,
    },
    /// `fresh`: the app started again, so the others have to connect to it anew.
    Back { code: String, token: String, fresh: bool },
}

#[derive(Deserialize)]
#[serde(tag = "do", rename_all = "lowercase")]
enum Word {
    Signal { to: u32, data: Value },
    Answer { to: u32, welcome: bool },
    /// Every message shows that somebody is there.
    Alive,
    Leave,
}

/// Why somebody is not let in. The second part is for the app.
type Refusal = (&'static str, &'static str);

fn random<const N: usize>() -> [u8; N] {
    let mut b = [0; N];
    getrandom::fill(&mut b).expect("the system has random numbers");
    b
}

fn token() -> String {
    random::<16>().iter().map(|b| format!("{b:02x}")).collect()
}

fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0, |d, (a, b)| d | (a ^ b)) == 0
}

fn clean_name(name: &str, id: u32) -> String {
    let name: String = name.chars().filter(|c| !c.is_control()).take(NAME_LENGTH).collect();
    if name.trim().is_empty() { format!("Guest {id}") } else { name.trim().into() }
}

fn clean_color(color: &str) -> String {
    let good = color.len() == 6 && color.bytes().all(|b| b.is_ascii_hexdigit());
    if good { color } else { "cccccc" }.to_lowercase()
}

impl Meet {
    pub fn new(options: Options) -> Arc<Meet> {
        Arc::new(Meet { options, rooms: Mutex::default(), tries: Mutex::default(), lines: Default::default() })
    }

    /// False if there were too many from this address already.
    fn may_try(&self, from: IpAddr) -> bool {
        let mut tries = self.tries.lock().unwrap();
        tries.retain(|_, (since, _)| since.elapsed() < Duration::from_secs(60));
        tries.get(&from).is_none_or(|(_, n)| *n < TRIES)
    }

    fn count_try(&self, from: IpAddr) {
        self.tries.lock().unwrap().entry(from).or_insert((Instant::now(), 0)).1 += 1;
    }

    /// The relay is where the headset found this server: `host` is what it calls it, like 203.0.113.7:47120. So nobody has
    /// to tell the server its own address.
    fn ice(&self, host: &str) -> Value {
        let Some(relay) = &self.options.relay else { return json!([]) };
        let (name, port) = match host.rsplit_once(':') {
            Some((name, port)) if !port.ends_with(']') => (name, port.parse().ok()),
            _ => (host, None),
        };
        let good = |b: u8| b.is_ascii_alphanumeric() || b".-:[]".contains(&b);
        if name.is_empty() || !name.bytes().all(good) {
            return json!([]);
        }
        // A proxy only passes on the web address, so its port is not the one of the relay.
        let port = port.filter(|_| !self.options.behind_proxy).unwrap_or(relay.port());
        json!(relay.servers(name, port))
    }

    fn welcome(&self, code: &str, room: &Room, p: &Person, ice: &Value) -> Value {
        json!({ "you": p.id, "code": code, "token": p.token, "ice": ice, "people": room.list() })
    }

    /// Lets the first word decide. Returns the room and the own number there.
    fn enter(&self, hello: Hello, caller: &Caller) -> Result<(String, u32), Refusal> {
        let (from, line) = (caller.from, &caller.line);
        if !self.may_try(from) {
            return Err(("Too many attempts. Try again in a minute.", "later"));
        }
        let mut rooms = self.rooms.lock().unwrap();
        rooms.retain(|_, r| r.people.iter().any(Person::is_there) || r.used.elapsed() < EMPTY);
        match hello {
            Hello::Open { password, name, color } => {
                self.count_try(from);
                if !self.options.password.is_empty() && !same(&password, &self.options.password) {
                    return Err(("The password of the meeting server is wrong.", "password"));
                }
                if rooms.len() >= MOST_ROOMS {
                    return Err(("There are too many meetings on this server.", "later"));
                }
                let code = loop {
                    let length = if self.options.token.is_some() { SHORT_CODE } else { CODE_LENGTH };
                    let n = u64::from_le_bytes(random()) % 10u64.pow(length as u32);
                    let code = format!("{n:0length$}");
                    if !rooms.contains_key(&code) {
                        break code;
                    }
                };
                let mut room = Room { people: Vec::new(), knocking: Vec::new(), next: 2, used: Instant::now() };
                self.add(&code, &mut room, (1, clean_name(&name, 1), clean_color(&color)), (line, caller.line_id, &caller.ice));
                rooms.insert(code.clone(), room);
                Ok((code, 1))
            }
            Hello::Join { code, name, color } => {
                let Some(room) = rooms.get_mut(&code) else {
                    self.count_try(from);
                    return Err(("There is no meeting with this code.", "code"));
                };
                if !room.people.iter().any(|p| p.line.is_some()) {
                    return Err(("Nobody is there who could let you in.", "later"));
                }
                if room.people.iter().filter(|p| p.is_there()).count() >= MOST_PEOPLE || room.knocking.len() >= MOST_KNOCKING {
                    return Err(("This meeting is full.", "later"));
                }
                let id = room.next;
                room.next += 1;
                let (name, color) = (clean_name(&name, id), clean_color(&color));
                room.tell_all(&json!({ "knock": { "id": id, "name": name, "color": color } }));
                room.knocking.push(Guest {
                    id,
                    name,
                    color,
                    line: line.clone(),
                    line_id: caller.line_id,
                    ice: caller.ice.clone(),
                    since: Instant::now(),
                });
                say(line, &json!({ "waiting": true }));
                Ok((code, id))
            }
            Hello::Back { code, token, fresh } => {
                let Some(room) = rooms.get_mut(&code) else {
                    self.count_try(from);
                    return Err(("This meeting is over.", "over"));
                };
                let Some(at) = room.people.iter().position(|p| same(&p.token, &token)) else {
                    self.count_try(from);
                    return Err(("This meeting is over.", "over"));
                };
                let others = room.people.iter().enumerate().filter(|(i, p)| *i != at && p.is_there()).count();
                if others >= MOST_PEOPLE {
                    return Err(("This meeting is full.", "later"));
                }
                let p = &mut room.people[at];
                if fresh || !p.is_there() {
                    p.session += 1;
                }
                (p.line, p.line_id, p.gone) = (Some(line.clone()), caller.line_id, None);
                room.used = Instant::now();
                let p = &room.people[at];
                say(line, &self.welcome(&code, room, p, &caller.ice));
                for g in &room.knocking {
                    say(line, &json!({ "knock": { "id": g.id, "name": g.name, "color": g.color } }));
                }
                let id = p.id;
                room.tell_all(&json!({ "people": room.list() }));
                Ok((code, id))
            }
        }
    }

    fn add(&self, code: &str, room: &mut Room, who: (u32, String, String), how: (&mpsc::Sender<Message>, u64, &Value)) {
        let ((id, name, color), (line, line_id, ice)) = (who, how);
        room.people.push(Person {
            id,
            name,
            color,
            session: 1,
            token: token(),
            line: Some(line.clone()),
            line_id,
            gone: None,
        });
        room.used = Instant::now();
        say(line, &self.welcome(code, room, &room.people[room.people.len() - 1], ice));
        room.tell_all(&json!({ "people": room.list() }));
    }

    /// False ends the connection.
    fn hear(&self, code: &str, id: u32, word: Word) -> bool {
        let mut rooms = self.rooms.lock().unwrap();
        let Some(room) = rooms.get_mut(code) else { return false };
        let Some(at) = room.people.iter().position(|p| p.id == id) else {
            return !matches!(word, Word::Leave); // a guest who still waits has nothing to say
        };
        match word {
            Word::Signal { to, data } => {
                if let Some(line) = room.people.iter().find(|p| p.id == to).and_then(|p| p.line.as_ref()) {
                    say(line, &json!({ "from": id, "signal": data }));
                }
            }
            Word::Answer { to, welcome } => {
                let Some(g) = room.knocking.iter().position(|g| g.id == to) else { return true };
                let g = room.knocking.remove(g);
                room.tell_all(&json!({ "answered": to }));
                if !welcome {
                    say(&g.line, &refusal(("Nobody let you in.", "no")));
                } else if room.people.iter().filter(|p| p.is_there()).count() >= MOST_PEOPLE {
                    say(&g.line, &refusal(("This meeting is full.", "later")));
                } else {
                    self.add(code, room, (g.id, g.name, g.color), (&g.line, g.line_id, &g.ice));
                }
            }
            Word::Alive => {}
            Word::Leave => {
                room.people.remove(at);
                room.tell_all(&json!({ "people": room.list() }));
                return false;
            }
        }
        true
    }

    /// A connection ended. The person may come back with the token.
    fn hang_up(&self, code: &str, line_id: u64) {
        let mut rooms = self.rooms.lock().unwrap();
        let Some(room) = rooms.get_mut(code) else { return };
        if let Some(g) = room.knocking.iter().position(|g| g.line_id == line_id) {
            let g = room.knocking.remove(g);
            room.tell_all(&json!({ "answered": g.id }));
        }
        if let Some(p) = room.people.iter_mut().find(|p| p.line_id == line_id && p.line.is_some()) {
            (p.line, p.gone) = (None, Some(Instant::now()));
            room.used = Instant::now();
        }
    }

    /// Tells the others once the time to come back is over, and guests when nobody answers.
    fn tidy(&self, code: &str) {
        let mut rooms = self.rooms.lock().unwrap();
        let Some(room) = rooms.get_mut(code) else { return };
        if room.people.iter().any(|p| p.gone.is_some_and(|t| t.elapsed() >= GRACE && t.elapsed() < GRACE + PING * 3)) {
            room.tell_all(&json!({ "people": room.list() }));
        }
        while let Some(g) = room.knocking.iter().position(|g| g.since.elapsed() > KNOCK) {
            let g = room.knocking.remove(g);
            say(&g.line, &refusal(("Nobody answered.", "no")));
            room.tell_all(&json!({ "answered": g.id }));
        }
    }
}

fn refusal((text, code): Refusal) -> Value {
    json!({ "error": text, "why": code })
}

pub fn router(meet: Arc<Meet>) -> Router {
    Router::new()
        .route("/", get(|| async { "HoloFlat meeting point\n" }))
        .route("/meet", get(connect))
        .layer(from_fn_with_state(meet.clone(), only_the_app))
        .with_state(meet)
}

async fn only_the_app(State(meet): State<Arc<Meet>>, request: Request, next: Next) -> Response {
    if let Some(token) = &meet.options.token {
        let shown = request.headers().get(AUTHORIZATION).and_then(|v| v.to_str().ok()?.strip_prefix("Bearer "));
        if !shown.is_some_and(|s| same(s, token)) {
            return StatusCode::FORBIDDEN.into_response();
        }
    }
    next.run(request).await
}

async fn connect(
    State(meet): State<Arc<Meet>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    // The proxy adds the address it saw at the end; everything before it could be made up.
    let named = headers.get_all("x-forwarded-for").iter().next_back().and_then(|v| v.to_str().ok());
    let named = named.and_then(|v| v.rsplit(',').next()?.trim().parse().ok());
    let from = match named.filter(|_| meet.options.behind_proxy).unwrap_or(peer.ip()) {
        IpAddr::V6(a) => IpAddr::V6((a.to_bits() >> 64 << 64).into()), // a whole network has one owner
        a => a,
    };
    let host = headers.get(HOST).and_then(|v| v.to_str().ok()).unwrap_or_default().to_owned();
    ws.max_message_size(MAX_MESSAGE).max_frame_size(MAX_MESSAGE).on_upgrade(move |s| attend(meet, s, from, host))
}

async fn attend(meet: Arc<Meet>, mut socket: WebSocket, from: IpAddr, host: String) {
    let first = tokio::time::timeout(FIRST_WORD, async {
        loop {
            match socket.recv().await? {
                Ok(Message::Text(text)) => return Some(text),
                Ok(Message::Ping(_)) => {} // may come before the first word
                _ => return None,
            }
        }
    });
    let Ok(Some(text)) = first.await else { return };
    let (line, mut news) = mpsc::channel(128);
    let line_id = meet.lines.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let caller = Caller { from, line, line_id, ice: meet.ice(&host) };
    let entered = match serde_json::from_str(&text) {
        Ok(hello) => meet.enter(hello, &caller),
        Err(_) => Err(("This server speaks another version of HoloFlat.", "version")),
    };
    drop(caller); // so that `news` ends when nobody has a line to this person any more
    let (code, id) = match entered {
        Ok(place) => place,
        Err(why) => {
            let _ = socket.send(Message::Text(refusal(why).to_string().into())).await;
            // The other side hangs up. If this one did, Godot would throw away what it has not read yet.
            let _ = tokio::time::timeout(FIRST_WORD, async { while let Some(Ok(_)) = socket.recv().await {} }).await;
            return;
        }
    };
    let mut heard = Instant::now();
    let mut second = (Instant::now(), 0);
    let mut ping = tokio::time::interval(PING);
    loop {
        tokio::select! {
            message = socket.recv() => {
                heard = Instant::now();
                match message {
                    Some(Ok(Message::Text(text))) => {
                        if second.0.elapsed() > Duration::from_secs(1) {
                            second = (Instant::now(), 0);
                        }
                        second.1 += 1;
                        if second.1 > MAX_MESSAGES {
                            continue;
                        }
                        if let Ok(word) = serde_json::from_str(&text) {
                            if !meet.hear(&code, id, word) {
                                break;
                            }
                        }
                    }
                    Some(Ok(Message::Close(_)) | Err(_)) | None => break,
                    Some(Ok(_)) => {}
                }
            }
            message = news.recv() => {
                let Some(message) = message else {
                    // Turned away, or replaced by a newer connection. What was said last still has to be read.
                    let _ = tokio::time::timeout(FIRST_WORD, async { while let Some(Ok(_)) = socket.recv().await {} }).await;
                    break;
                };
                if !matches!(tokio::time::timeout(QUIET, socket.send(message)).await, Ok(Ok(()))) {
                    break;
                }
            }
            _ = ping.tick() => {
                meet.tidy(&code);
                let alive = heard.elapsed() < QUIET;
                if !alive || !matches!(tokio::time::timeout(QUIET, socket.send(Message::Ping(Default::default()))).await, Ok(Ok(()))) {
                    break;
                }
            }
        }
    }
    meet.hang_up(&code, line_id);
}
