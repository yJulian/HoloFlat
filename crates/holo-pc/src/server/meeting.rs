//! Meetings: several people are in the same scan and see and hear each other. This program hands out the scan and
//! passes on what each of them sends, without looking into it. The messages are described in docs/FORMAT.md.
//!
//! Somebody who is paired opens a meeting and gets a code. With the code others get a key that is good for this one scan
//! and this one meeting, so nobody has to give away the key to all recordings.

use super::access::CODE_LENGTH;
use super::app::SHORT_CODE;
use super::people::{House, Me, Wrong, WRONG_CODES};
use super::{bearer, check_id, missing, new_code, random_hex, Fail, Peer};
use anyhow::Context;
use axum::body::{Body, Bytes};
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Request, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::broadcast;
use tower::ServiceExt;
use tower_http::services::ServeFile;

pub const MOST_PEOPLE: usize = 8;
/// Of one person, and of all together where there are several.
const MOST_MEETINGS: (usize, usize) = (5, 500);
/// On a PC, where all belong to the same person.
const MOST_AT_HOME: usize = 20;
/// An empty meeting stays open for this long, for whoever comes back or is still loading the scan.
const EMPTY: Duration = Duration::from_secs(30 * 60);
/// Whoever says nothing for this long is gone, for example a headset that went to sleep.
const QUIET: Duration = Duration::from_secs(15);
/// Wrong codes in a minute in the home network, where they are short. Here it does not matter who sent them.
const WRONG_AT_HOME: (u32, u32) = (10, 10);
const MAX_MESSAGE: usize = 4096;
/// Per second and person. The headset sends 20 poses and 25 pieces of speech.
const MAX_MESSAGES: u32 = 100;
const NAME_LENGTH: usize = 24;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Person {
    pub id: u8,
    pub name: String,
    /// Chosen by the person, like "5b8def".
    pub color: String,
}

/// What everybody gets, `from` 0 if it comes from the meeting itself.
#[derive(Clone)]
struct News {
    from: u8,
    message: Message,
}

struct Meeting {
    scan: String,
    /// Tells scans apart as well: two people can have brought the same recording.
    file: PathBuf,
    title: String,
    code: String,
    people: Mutex<Vec<Person>>,
    news: broadcast::Sender<News>,
    used: Mutex<Instant>,
}

/// For the window.
#[derive(Clone, Debug)]
pub struct MeetingView {
    pub title: String,
    pub code: String,
    pub people: Vec<Person>,
}

#[derive(Default)]
pub struct Meetings {
    /// Everybody can reach this server.
    strangers: bool,
    /// By key.
    open: Mutex<HashMap<String, Arc<Meeting>>>,
    wrong: Mutex<Wrong>,
}

/// Without the meetings that nobody came back to.
fn tidy(open: &mut HashMap<String, Arc<Meeting>>) {
    open.retain(|_, m| !m.people.lock().unwrap().is_empty() || m.used.lock().unwrap().elapsed() < EMPTY);
}

impl Meeting {
    fn enter(&self, name: &str, color: &str) -> Option<u8> {
        let mut people = self.people.lock().unwrap();
        let id = (1..=MOST_PEOPLE as u8).find(|id| people.iter().all(|p| p.id != *id))?;
        let name: String = name.chars().filter(|c| !c.is_control()).take(NAME_LENGTH).collect();
        let name = if name.trim().is_empty() { format!("Guest {id}") } else { name.trim().into() };
        let is_color = color.len() == 6 && color.bytes().all(|b| b.is_ascii_hexdigit());
        let color = if is_color { color } else { "cccccc" }.to_lowercase();
        people.push(Person { id, name, color });
        Some(id)
    }

    fn leave(&self, id: u8) -> Option<Person> {
        *self.used.lock().unwrap() = Instant::now();
        let mut people = self.people.lock().unwrap();
        let at = people.iter().position(|p| p.id == id)?;
        Some(people.remove(at))
    }

    /// Who is there. The one who has just come also hears who they are.
    fn list(&self, you: Option<u8>) -> Message {
        let mut list = serde_json::json!({ "people": *self.people.lock().unwrap() });
        if let Some(id) = you {
            list["you"] = id.into();
        }
        Message::Text(list.to_string().into())
    }

    fn tell(&self) {
        let _ = self.news.send(News { from: 0, message: self.list(None) });
    }
}

impl Meetings {
    pub(super) fn for_strangers() -> Self {
        Self { strangers: true, ..Self::default() }
    }

    pub fn views(&self) -> Vec<MeetingView> {
        let mut list: Vec<MeetingView> = self.open.lock().unwrap().values()
            .map(|m| MeetingView { title: m.title.clone(), code: m.code.clone(), people: m.people.lock().unwrap().clone() })
            .collect();
        list.sort_by(|a, b| a.title.cmp(&b.title).then(a.code.cmp(&b.code)));
        list
    }

    /// The meeting in this scan with its key, a new one if there is none.
    fn open(&self, scan: &str, file: &Path, title: String) -> Result<(String, Arc<Meeting>), Fail> {
        let mut open = self.open.lock().unwrap();
        tidy(&mut open);
        if let Some((key, m)) = open.iter().find(|(_, m)| m.file == file) {
            *m.used.lock().unwrap() = Instant::now();
            return Ok((key.clone(), m.clone()));
        }
        let own = open.values().filter(|m| m.file.parent() == file.parent()).count();
        let (most_own, most) = if self.strangers { MOST_MEETINGS } else { (MOST_AT_HOME, MOST_AT_HOME) };
        if own >= most_own || open.len() >= most {
            return Err(Fail(StatusCode::TOO_MANY_REQUESTS, "too many meetings are open".into()));
        }
        let code = loop {
            let c = new_code(if self.strangers { CODE_LENGTH } else { SHORT_CODE })?;
            if open.values().all(|m| m.code != c) {
                break c;
            }
        };
        let m = Arc::new(Meeting {
            scan: scan.into(),
            file: file.into(),
            title,
            code,
            people: Mutex::default(),
            news: broadcast::channel(256).0,
            used: Mutex::new(Instant::now()),
        });
        let key = random_hex(16)?;
        open.insert(key.clone(), m.clone());
        Ok((key, m))
    }

    /// Ends those of people who may not be here any more. `stays` gets the folder of their scans.
    pub(super) fn end_unless(&self, stays: impl Fn(&Path) -> bool) {
        self.open.lock().unwrap().retain(|_, m| {
            let stays = m.file.parent().is_some_and(&stays);
            if !stays {
                let _ = m.news.send(News { from: 0, message: Message::Close(None) });
            }
            stays
        });
    }

    fn with_code(&self, code: &str, from: IpAddr) -> Result<(String, Arc<Meeting>), Fail> {
        let mut wrong = self.wrong.lock().unwrap();
        if wrong.is_too_much(from, if self.strangers { WRONG_CODES } else { WRONG_AT_HOME }) {
            return Err(Fail(StatusCode::TOO_MANY_REQUESTS, "too many wrong codes, try again in a minute".into()));
        }
        let mut open = self.open.lock().unwrap();
        tidy(&mut open);
        if let Some((key, m)) = open.iter().find(|(_, m)| m.code == code) {
            *m.used.lock().unwrap() = Instant::now();
            return Ok((key.clone(), m.clone()));
        }
        wrong.count(from);
        Err(Fail(StatusCode::UNAUTHORIZED, "there is no meeting with this code".into()))
    }

    fn with_key(&self, headers: &HeaderMap) -> Result<Arc<Meeting>, Fail> {
        let mut open = self.open.lock().unwrap();
        tidy(&mut open);
        let m = open.get(bearer(headers)).ok_or_else(|| Fail(StatusCode::UNAUTHORIZED, "this meeting is over".into()))?;
        *m.used.lock().unwrap() = Instant::now(); // loading a scan can take long
        Ok(m.clone())
    }
}

/// `bytes` tells a headset whether it has this scan already.
fn invitation(key: &str, m: &Meeting) -> Result<Json<serde_json::Value>, Fail> {
    let bytes = std::fs::metadata(&m.file).map_err(|_| missing("the scan was deleted on the PC"))?.len();
    Ok(Json(serde_json::json!({ "code": m.code, "key": key, "scan": m.scan, "title": m.title, "bytes": bytes })))
}

#[derive(Deserialize)]
pub struct OpenRequest {
    scan: String,
}

pub(super) async fn open(Me(app): Me, Json(r): Json<OpenRequest>) -> Result<impl IntoResponse, Fail> {
    check_id(&r.scan)?;
    let path = app.scan(&r.scan);
    let file = std::fs::File::open(&path).map_err(|_| missing("this scan is not on the PC"))?;
    let title = holo_format::read_manifest(std::io::BufReader::new(file))?.title;
    let (key, m) = app.meetings.open(&r.scan, &path, title)?;
    app.note(format!("Meeting in {}, code {}", m.title, m.code));
    Ok((StatusCode::CREATED, invitation(&key, &m)?))
}

#[derive(Deserialize)]
pub struct JoinRequest {
    code: String,
}

pub(super) async fn join(
    State(house): State<House>,
    peer: Peer,
    headers: HeaderMap,
    Json(r): Json<JoinRequest>,
) -> Result<impl IntoResponse, Fail> {
    let (key, m) = house.meetings().with_code(&r.code, house.visitor(&headers, &peer))?;
    invitation(&key, &m)
}

/// The scan, for guests who have nothing but the key of the meeting.
pub(super) async fn scan(State(house): State<House>, req: Request) -> Result<Response, Fail> {
    let m = house.meetings().with_key(req.headers())?;
    let res = ServeFile::new(&m.file).oneshot(req).await?;
    Ok(res.map(Body::new))
}

/// The headset does not learn why a connection was refused. So it is told over the connection.
pub(super) async fn live(State(house): State<House>, headers: HeaderMap, ws: WebSocketUpgrade) -> Response {
    let m = house.meetings().with_key(&headers);
    ws.max_message_size(MAX_MESSAGE).max_frame_size(MAX_MESSAGE).on_upgrade(move |mut socket| async move {
        match m {
            Ok(m) => {
                if let Err(e) = take_part(&house, &m, socket).await {
                    house.note(&format!("Somebody could not join the meeting: {e:#}"));
                }
            }
            Err(_) => refuse(&mut socket, "This meeting is over.").await,
        }
    })
}

async fn refuse(socket: &mut WebSocket, why: &str) {
    let _ = socket.send(Message::Text(serde_json::json!({ "error": why }).to_string().into())).await;
    // The other side hangs up. If this one did, Godot would throw away what it has not read yet.
    let _ = tokio::time::timeout(QUIET, async { while let Some(Ok(_)) = socket.recv().await {} }).await;
}

#[derive(Deserialize)]
struct Hello {
    #[serde(default)]
    name: String,
    #[serde(default)]
    color: String,
}

async fn take_part(house: &House, m: &Meeting, mut socket: WebSocket) -> anyhow::Result<()> {
    let first = tokio::time::timeout(QUIET, socket.recv()).await.context("no answer")?;
    let Some(Ok(Message::Text(text))) = first else { anyhow::bail!("it did not say who it is") };
    let hello: Hello = serde_json::from_str(&text).context("it did not say who it is")?;
    let mut news = m.news.subscribe();
    let Some(id) = m.enter(&hello.name, &hello.color) else {
        refuse(&mut socket, &format!("There are {MOST_PEOPLE} people in this meeting already.")).await;
        return Ok(());
    };
    // Whatever ends this, the person must not stay in the list.
    let _gone = OnDrop(|| {
        if let Some(p) = m.leave(id) {
            house.note(&format!("{} left the meeting", p.name));
        }
        m.tell();
    });
    let name = m.people.lock().unwrap().iter().find(|p| p.id == id).map(|p| p.name.clone()).unwrap_or_default();
    house.note(&format!("{name} joined the meeting in {}", m.title));
    socket.send(m.list(Some(id))).await?;
    m.tell();

    let mut heard = tokio::time::Instant::now();
    let mut second = (Instant::now(), 0);
    loop {
        tokio::select! {
            message = socket.recv() => match message {
                Some(Ok(Message::Binary(data))) => {
                    heard = tokio::time::Instant::now();
                    if second.0.elapsed() > Duration::from_secs(1) {
                        second = (Instant::now(), 0);
                    }
                    second.1 += 1;
                    if second.1 <= MAX_MESSAGES && !data.is_empty() {
                        let message = Message::Binary(Bytes::from([&[id], &data[..]].concat()));
                        let _ = m.news.send(News { from: id, message });
                    }
                }
                Some(Ok(Message::Close(_)) | Err(_)) | None => return Ok(()),
                Some(Ok(_)) => heard = tokio::time::Instant::now(),
            },
            message = news.recv() => {
                let message = match message {
                    Ok(n) if n.from == id => continue,
                    Ok(n) => n.message,
                    // Too slow to follow. What was missed is over, only the list has to be right.
                    Err(broadcast::error::RecvError::Lagged(_)) => m.list(None),
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                };
                let over = matches!(message, Message::Close(_));
                match tokio::time::timeout(QUIET, socket.send(message)).await {
                    Ok(Ok(())) if !over => {}
                    _ => return Ok(()),
                }
            },
            _ = tokio::time::sleep_until(heard + QUIET) => return Ok(()),
        }
    }
}

struct OnDrop<F: FnMut()>(F);

impl<F: FnMut()> Drop for OnDrop<F> {
    fn drop(&mut self) {
        (self.0)();
    }
}
