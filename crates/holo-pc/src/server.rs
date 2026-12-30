//! HTTP interface for the headset: upload recordings, start jobs, stream finished scans.

use crate::backend::{Backend, Job};
use crate::fixer::{Fixer, Repairer};
use crate::meeting::{self, MeetingView, Meetings};
use crate::phone_page::{self, Door};
use crate::recording::{allowed_file, Session};
use crate::usb::Cable;
use anyhow::{Context, Result};
use axum::body::Body;
use axum::extract::{ConnectInfo, DefaultBodyLimit, Extension, Path as UrlPath, Query, Request, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::serve::ListenerExt;
use axum::{body::Bytes, Json, Router};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};
use tower::ServiceExt;
use tower_http::services::ServeFile;

pub const DEFAULT_PORT: u16 = 47110;
pub(crate) const MAX_UPLOAD: usize = 32 << 20;

/// How much time a computation may take, chosen in the window or with `serve --quality`. A request can still ask for exact numbers.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum Quality {
    Fast,
    #[default]
    Good,
    Best,
}

impl Quality {
    pub const ALL: [Quality; 3] = [Quality::Fast, Quality::Good, Quality::Best];

    pub fn label(self) -> &'static str {
        match self {
            Quality::Fast => "Fast",
            Quality::Good => "Good",
            Quality::Best => "Best",
        }
    }

    pub fn effort(self) -> Effort {
        let (max_splats, steps) = match self {
            Quality::Fast => (200_000, 7_000),
            Quality::Good => (400_000, 15_000),
            Quality::Best => (1_000_000, 30_000),
        };
        Effort { max_splats, steps }
    }
}

/// The numbers behind a quality.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Effort {
    pub max_splats: u32,
    pub steps: u32,
}

/// Choices that outlive the program, kept in the data folder.
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize)]
struct Settings {
    #[serde(default)]
    quality: Quality,
    /// Numbers chosen by hand, instead of those of the quality.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    custom: Option<Effort>,
    /// Whether NVIDIA Fixer takes part.
    #[serde(default)]
    fixer: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum JobState {
    Queued,
    Running,
    Done,
    Failed,
    Cancelled,
}

impl JobState {
    /// Still waiting or being computed.
    pub fn is_open(self) -> bool {
        matches!(self, JobState::Queued | JobState::Running)
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct JobStatus {
    pub state: JobState,
    pub progress: f32,
    pub message: String,
    pub backend: String,
}

/// Measured speed of something that runs from 0 to 1.
#[derive(Clone, Copy, Debug, Default)]
pub struct Pace {
    first: Option<(Instant, f32)>,
    last: Option<(Instant, f32)>,
}

impl Pace {
    fn update(&mut self, p: f32) {
        let now = Instant::now();
        // A backend may start over for a second phase, which has a speed of its own.
        if self.last.is_some_and(|l| p < l.1) {
            self.first = None;
        }
        if p > 0.0 && self.first.is_none() {
            self.first = Some((now, p));
        }
        if self.last.is_none_or(|l| p != l.1) {
            self.last = Some((now, p));
        }
    }

    /// Remaining time, only once there is enough movement to measure.
    pub fn rest(&self) -> Option<Duration> {
        let ((t0, p0), (t1, p1)) = (self.first?, self.last?);
        let spent = (t1 - t0).as_secs_f32();
        if p1 - p0 < 0.02 || spent < 2.0 {
            return None;
        }
        let rest = spent * (1.0 - p1) / (p1 - p0) - t1.elapsed().as_secs_f32();
        Duration::try_from_secs_f32(rest).ok()
    }
}

#[derive(Clone, Debug)]
pub struct Upload {
    pub title: String,
    pub received: u32,
    /// Only known if the headset announced it.
    pub total: Option<u32>,
    /// The headset is still recording, so pauses are normal.
    pub live: bool,
    pub bytes: u64,
    pub started: Instant,
    pub last: Instant,
    pub pace: Pace,
}

/// A job as the window shows it.
#[derive(Clone, Debug)]
pub struct JobView {
    pub id: String,
    pub title: String,
    pub status: JobStatus,
    pub queued: Instant,
    pub started: Option<Instant>,
    pub ended: Option<Instant>,
    pub pace: Pace,
    pub cancelling: bool,
}

#[derive(Clone, Copy, Debug)]
pub struct Contact {
    pub at: Instant,
    pub from: Option<IpAddr>,
    /// Has shown the access key at least once since the start.
    pub paired: bool,
}

/// Everything the window shows, copied in one go.
pub struct Snapshot {
    pub code: String,
    pub contact: Option<Contact>,
    pub cable: Cable,
    /// The upload that received data last.
    pub upload: Option<Upload>,
    /// In the order they were queued.
    pub jobs: Vec<JobView>,
    pub log: Vec<(SystemTime, String)>,
    pub meetings: Vec<MeetingView>,
}

struct Entry {
    view: JobView,
    cancel: Arc<AtomicBool>,
}

struct Queued {
    id: String,
    backend: Arc<dyn Backend>,
    max_splats: u32,
    steps: u32,
    fixer: bool,
    cancel: Arc<AtomicBool>,
}

pub struct App {
    data: PathBuf,
    token: String,
    /// Current pairing code and wrong attempts so far.
    code: Mutex<(String, u32)>,
    backends: Vec<Arc<dyn Backend>>,
    jobs: Mutex<HashMap<String, Entry>>,
    queue: mpsc::Sender<Queued>,
    uploads: Mutex<HashMap<String, Upload>>,
    contact: Mutex<Option<Contact>>,
    cable: Mutex<Cable>,
    settings: Mutex<Settings>,
    log: Mutex<VecDeque<(SystemTime, String)>>,
    print: AtomicBool,
    pub(crate) meetings: Meetings,
    /// The recording to which a phone may add photos.
    pub(crate) door: Mutex<Option<Door>>,
}

pub(crate) type Shared = Arc<App>;

pub(crate) struct Fail(pub StatusCode, pub String);

impl IntoResponse for Fail {
    fn into_response(self) -> Response {
        (self.0, Json(serde_json::json!({ "error": self.1 }))).into_response()
    }
}

impl<E: Into<anyhow::Error>> From<E> for Fail {
    fn from(e: E) -> Self {
        Fail(StatusCode::INTERNAL_SERVER_ERROR, format!("{:#}", e.into()))
    }
}

fn bad(msg: &str) -> Fail {
    Fail(StatusCode::BAD_REQUEST, msg.into())
}

pub(crate) fn missing(msg: &str) -> Fail {
    Fail(StatusCode::NOT_FOUND, msg.into())
}

pub fn random_hex(bytes: usize) -> Result<String> {
    let mut b = vec![0u8; bytes];
    getrandom::fill(&mut b).map_err(|e| anyhow::anyhow!("no random numbers: {e}"))?;
    Ok(b.iter().map(|v| format!("{v:02x}")).collect())
}

/// Six digits, short enough to enter with a controller.
pub(crate) fn new_code() -> Result<String> {
    let n = u32::from_str_radix(&random_hex(4)?, 16)?;
    Ok(format!("{:06}", n % 1_000_000))
}

/// Access key, created once and kept in the data folder.
pub fn load_token(data: &std::path::Path) -> Result<String> {
    let path = data.join("access-key.txt");
    if let Ok(t) = std::fs::read_to_string(&path) {
        if t.trim().len() >= 32 {
            return Ok(t.trim().into());
        }
    }
    std::fs::create_dir_all(data)?;
    let token = random_hex(16)?;
    std::fs::write(&path, &token).context("cannot save the access key")?;
    Ok(token)
}

impl App {
    /// Creates the folders and starts the worker. One job at a time, since each fills the GPU.
    pub fn start(data: PathBuf, token: String, backends: Vec<Arc<dyn Backend>>) -> Result<Shared> {
        std::fs::create_dir_all(recording_folder(&data))?;
        std::fs::create_dir_all(scan_folder(&data))?;
        let (queue, rx) = mpsc::channel::<Queued>();
        let settings = std::fs::read(data.join("settings.json")).ok().and_then(|b| serde_json::from_slice(&b).ok());
        let app = Arc::new(App {
            data,
            token,
            code: Mutex::new((new_code()?, 0)),
            backends,
            jobs: Mutex::default(),
            queue,
            uploads: Mutex::default(),
            contact: Mutex::default(),
            cable: Mutex::default(),
            settings: Mutex::new(settings.unwrap_or_default()),
            log: Mutex::default(),
            print: AtomicBool::new(false),
            meetings: Meetings::default(),
            door: Mutex::default(),
        });
        let weak = Arc::downgrade(&app);
        std::thread::spawn(move || {
            while let Ok(q) = rx.recv() {
                let Some(app) = weak.upgrade() else { break };
                app.work(q);
            }
        });
        Ok(app)
    }

    pub fn pairing_code(&self) -> String {
        self.code.lock().unwrap().0.clone()
    }

    pub fn snapshot(&self) -> Snapshot {
        let mut jobs: Vec<JobView> = self.jobs.lock().unwrap().values().map(|e| e.view.clone()).collect();
        jobs.sort_by_key(|j| j.queued);
        Snapshot {
            code: self.pairing_code(),
            contact: *self.contact.lock().unwrap(),
            cable: *self.cable.lock().unwrap(),
            upload: self.uploads.lock().unwrap().values().max_by_key(|u| u.last).cloned(),
            jobs,
            log: self.log.lock().unwrap().iter().cloned().collect(),
            meetings: self.meetings.views(),
        }
    }

    pub fn quality(&self) -> Quality {
        self.settings.lock().unwrap().quality
    }

    /// What the next computation may use.
    pub fn effort(&self) -> Effort {
        let s = self.settings.lock().unwrap();
        s.custom.unwrap_or(s.quality.effort())
    }

    /// Applies to every computation that is started from now on. Numbers chosen by hand are forgotten.
    pub fn set_quality(&self, quality: Quality) {
        self.keep(|s| (s.quality, s.custom) = (quality, None));
    }

    /// Other numbers than those of the quality, for every computation that is started from now on.
    pub fn set_effort(&self, effort: Effort) {
        self.keep(|s| s.custom = (effort != s.quality.effort()).then_some(effort));
    }

    /// Whether NVIDIA Fixer repairs views from beside the photos for the next computation.
    pub fn fixer(&self) -> bool {
        self.settings.lock().unwrap().fixer
    }

    pub fn set_fixer(&self, on: bool) {
        self.keep(|s| s.fixer = on);
    }

    fn keep(&self, change: impl FnOnce(&mut Settings)) {
        let mut s = self.settings.lock().unwrap();
        change(&mut s);
        let saved = serde_json::to_vec_pretty(&*s).map(|b| std::fs::write(self.data.join("settings.json"), b));
        if !matches!(saved, Ok(Ok(()))) {
            self.note("The settings could not be saved and apply until the program is closed");
        }
    }

    /// Also prints the activity log from now on, for the server without a window.
    pub fn print_notes(&self) {
        self.print.store(true, Ordering::Relaxed);
    }

    /// Adds a line to the activity log.
    pub fn note(&self, text: impl Into<String>) {
        let text = text.into();
        if self.print.load(Ordering::Relaxed) {
            let _ = writeln!(std::io::stdout(), "{text}"); // a closed output must not stop the server
        }
        let mut log = self.log.lock().unwrap();
        log.push_back((SystemTime::now(), text));
        if log.len() > 100 {
            log.pop_front();
        }
    }

    pub fn set_cable(&self, now: Cable) {
        let before = std::mem::replace(&mut *self.cable.lock().unwrap(), now);
        if before != now {
            self.note(match now {
                Cable::Ready => "Headset reachable over the USB cable",
                Cable::Refused => "Device on the USB cable, but USB debugging is not allowed there",
                Cable::None => "USB cable disconnected",
            });
        }
    }

    fn seen(&self, from: Option<IpAddr>, paired: bool) {
        let mut contact = self.contact.lock().unwrap();
        let known = contact.is_some_and(|c| c.from == from);
        let was_paired = known && contact.is_some_and(|c| c.paired);
        *contact = Some(Contact { at: Instant::now(), from, paired: paired || was_paired });
        drop(contact);
        let ip = from.map_or(String::new(), |ip| if ip.is_loopback() { " (USB)".into() } else { format!(" ({ip})") });
        if paired && !was_paired {
            self.note(format!("Headset connected{ip}"));
        } else if !known {
            self.note(format!("A device is looking for the PC{ip}"));
        }
    }

    /// Title from the recording itself, so it is known even after a restart.
    pub(crate) fn title(&self, id: &str) -> String {
        std::fs::read(self.recording(id).join("session.json"))
            .ok()
            .and_then(|b| serde_json::from_slice::<Session>(&b).ok())
            .map(|s| s.title)
            .filter(|t| !t.trim().is_empty())
            .unwrap_or_else(|| "Untitled".into())
    }

    /// False if there is no such job.
    pub fn cancel(&self, id: &str) -> bool {
        let mut jobs = self.jobs.lock().unwrap();
        let Some(e) = jobs.get_mut(id) else { return false };
        e.cancel.store(true, Ordering::Relaxed);
        match e.view.status.state {
            JobState::Running => e.view.cancelling = true,
            // The worker skips it when its turn comes.
            JobState::Queued => {
                e.view.status.state = JobState::Cancelled;
                e.view.ended = Some(Instant::now());
                self.note(format!("Cancelled: {}", e.view.title));
            }
            _ => {}
        }
        true
    }

    /// Cancels everything and waits briefly, so no compute process outlives the program.
    pub fn stop(&self) {
        let ids: Vec<String> = self.jobs.lock().unwrap().keys().cloned().collect();
        ids.iter().for_each(|id| {
            self.cancel(id);
        });
        let end = Instant::now() + Duration::from_secs(3);
        while Instant::now() < end && self.jobs.lock().unwrap().values().any(|e| e.view.status.state == JobState::Running) {
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn begin_upload(&self, id: &str, total: Option<u32>, live: bool) {
        let (title, now) = (self.title(id), Instant::now());
        self.note(format!("Receiving recording: {title}"));
        let mut uploads = self.uploads.lock().unwrap();
        uploads.retain(|_, u| u.last.elapsed() < Duration::from_secs(600));
        let upload =
            Upload { title, received: 0, total, live, bytes: 0, started: now, last: now, pace: Pace::default() };
        uploads.insert(id.into(), upload);
    }

    fn count_upload(&self, id: &str, file: &str, bytes: u64, again: bool) {
        if !self.uploads.lock().unwrap().contains_key(id) {
            self.begin_upload(id, None, false); // the program was restarted in between
        }
        if let Some(u) = self.uploads.lock().unwrap().get_mut(id) {
            u.received += !again as u32;
            u.bytes += bytes;
            u.last = Instant::now();
            // More files than announced: the total is worthless.
            u.total = u.total.filter(|t| u.received <= *t);
            if file == "frames.jsonl" {
                (u.live, u.total) = (false, Some(u.received)); // always the last one
            }
            if let Some(t) = u.total {
                u.pace.update(u.received as f32 / t as f32);
            }
        }
    }

    fn recording(&self, id: &str) -> PathBuf {
        recording_folder(&self.data).join(id)
    }

    pub(crate) fn phone_folder(&self, id: &str) -> PathBuf {
        crate::phone::folder(&self.recording(id))
    }

    pub(crate) fn scan(&self, id: &str) -> PathBuf {
        scan_folder(&self.data).join(format!("{id}.holo"))
    }

    fn set(&self, id: &str, f: impl FnOnce(&mut JobView)) {
        if let Some(e) = self.jobs.lock().unwrap().get_mut(id) {
            f(&mut e.view);
        }
    }

    fn enqueue(&self, id: String, r: StartRequest) -> Result<JobStatus, Fail> {
        check_id(&id)?;
        if !self.recording(&id).join("frames.jsonl").is_file() {
            return Err(missing("the recording is unknown or not fully uploaded"));
        }
        let effort = self.effort();
        let (max_splats, steps) = (r.max_splats.unwrap_or(effort.max_splats), r.steps.unwrap_or(effort.steps));
        if !(1_000..=20_000_000).contains(&max_splats) || !(1..=200_000).contains(&steps) {
            return Err(bad("max_splats or steps out of range"));
        }
        let backend = self.backends.iter().find(|b| b.id() == r.backend).cloned().ok_or_else(|| bad("unknown backend"))?;
        let status = JobStatus { state: JobState::Queued, progress: 0.0, message: String::new(), backend: r.backend };
        let cancel = Arc::new(AtomicBool::new(false));
        let view = JobView {
            id: id.clone(),
            title: self.title(&id),
            status: status.clone(),
            queued: Instant::now(),
            started: None,
            ended: None,
            pace: Pace::default(),
            cancelling: false,
        };
        {
            let mut jobs = self.jobs.lock().unwrap();
            if jobs.get(&id).is_some_and(|e| e.view.status.state.is_open()) {
                return Err(Fail(StatusCode::CONFLICT, "this recording is already being computed".into()));
            }
            jobs.insert(id.clone(), Entry { view, cancel: cancel.clone() });
        }
        self.uploads.lock().unwrap().remove(&id);
        self.queue.send(Queued { id, backend, max_splats, steps, fixer: self.fixer(), cancel })?;
        Ok(status)
    }

    /// Computes a recording without the headset, with the same choice as there: the preview is always possible,
    /// anything else that works on this PC is better. Takes a moment, as the programs are asked first.
    pub fn compute(&self, id: &str) -> Result<()> {
        let better = self.backends.iter().find(|b| b.id() != "preview" && b.probe().is_ok());
        let backend = better.map_or("preview", |b| b.id()).to_string();
        let r = StartRequest { backend, max_splats: None, steps: None };
        self.enqueue(id.into(), r).map(drop).map_err(|e| anyhow::anyhow!(e.1))
    }

    fn work(self: &Arc<Self>, q: Queued) {
        {
            let mut jobs = self.jobs.lock().unwrap();
            // Checked under the lock: a cancelled entry may already belong to a newer request.
            if q.cancel.load(Ordering::Relaxed) {
                return;
            }
            let Some(e) = jobs.get_mut(&q.id) else { return };
            e.view.status.state = JobState::Running;
            e.view.started = Some(Instant::now());
            self.note(format!("Computation started: {}", e.view.title));
        }
        let (app, id) = (self.clone(), q.id.clone());
        let job = Job {
            recording: self.recording(&q.id),
            work_dir: self.data.join("work").join(&q.id),
            max_splats: q.max_splats,
            steps: q.steps,
            correct: true,
            holdout: 0,
            phone: None,
            note: Arc::new({
                let app = self.clone();
                move |t| app.note(t)
            }),
            progress: Arc::new(move |p, text| {
                app.set(&id, |v| {
                    v.status.progress = p.clamp(0.0, 1.0);
                    v.status.message = text.into();
                    v.pace.update(v.status.progress);
                })
            }),
            cancel: q.cancel.clone(),
        };
        // A panic in one job must not take the worker down with it.
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let fixer = q.fixer.then(Fixer::default);
            let fixer = fixer.as_ref().map(|f| f as &dyn Repairer);
            crate::process_with(q.backend.as_ref(), &job, fixer, &self.scan(&q.id))
        }));
        self.set(&q.id, |v| {
            let s = &mut v.status;
            match result {
                Ok(Ok(m)) => {
                    (s.state, s.progress) = (JobState::Done, 1.0);
                    s.message = format!("{} splats", m.splat_count);
                }
                _ if q.cancel.load(Ordering::Relaxed) => {
                    (s.state, s.message) = (JobState::Cancelled, String::new());
                }
                Ok(Err(e)) => (s.state, s.message) = (JobState::Failed, format!("{e:#}")),
                Err(_) => (s.state, s.message) = (JobState::Failed, "internal error".into()),
            }
            v.ended = Some(Instant::now());
            let what = match s.state {
                JobState::Done => "Finished",
                JobState::Cancelled => "Cancelled",
                _ => "Failed",
            };
            self.note(format!("{what}: {}", v.title));
        });
    }
}

pub(crate) fn is_id(id: &str) -> bool {
    id.len() == 16 && id.bytes().all(|b| b.is_ascii_hexdigit())
}

pub(crate) fn check_id(id: &str) -> Result<(), Fail> {
    is_id(id).then_some(()).ok_or_else(|| missing("unknown id"))
}

type Peer = Option<Extension<ConnectInfo<SocketAddr>>>;

fn ip(peer: &Peer) -> Option<IpAddr> {
    peer.as_ref().map(|p| p.0 .0.ip())
}

/// The key that came with a request, "" without one.
pub(crate) fn bearer(headers: &HeaderMap) -> &str {
    let given = headers.get(header::AUTHORIZATION).and_then(|v| v.to_str().ok());
    given.and_then(|v| v.strip_prefix("Bearer ")).unwrap_or("")
}

async fn auth(State(app): State<Shared>, peer: Peer, req: Request, next: Next) -> Response {
    let given = bearer(req.headers());
    let same =
        given.len() == app.token.len() && given.bytes().zip(app.token.bytes()).fold(0, |d, (a, b)| d | (a ^ b)) == 0;
    app.seen(ip(&peer), same);
    if same {
        next.run(req).await
    } else {
        Fail(StatusCode::UNAUTHORIZED, "not paired".into()).into_response()
    }
}

#[derive(Deserialize)]
struct PairRequest {
    code: String,
}

/// Hands out the access key. A handful of wrong guesses invalidates the code.
async fn pair(State(app): State<Shared>, peer: Peer, Json(r): Json<PairRequest>) -> Result<impl IntoResponse, Fail> {
    let mut code = app.code.lock().unwrap();
    app.seen(ip(&peer), r.code == code.0);
    if r.code == code.0 {
        code.1 = 0;
        return Ok(Json(serde_json::json!({ "key": app.token })));
    }
    code.1 += 1;
    app.note("Wrong pairing code entered");
    if code.1 >= 5 {
        *code = (new_code()?, 0);
        println!("Too many wrong attempts. New pairing code: {}", code.0);
        app.note("Too many wrong attempts, a new code applies");
    }
    Err(Fail(StatusCode::UNAUTHORIZED, "wrong pairing code".into()))
}

async fn list_backends(State(app): State<Shared>) -> Result<impl IntoResponse, Fail> {
    let list = tokio::task::spawn_blocking(move || {
        app.backends
            .iter()
            .map(|b| {
                let problem = b.probe().err().map(|e| format!("{e:#}"));
                serde_json::json!({
                    "id": b.id(), "label": b.label(), "compute": b.compute(),
                    "available": problem.is_none(), "problem": problem,
                })
            })
            .collect::<Vec<_>>()
    })
    .await?;
    Ok(Json(list))
}

#[derive(Deserialize)]
struct CreateQuery {
    /// Number of files that will follow, only for display.
    files: Option<u32>,
    /// Files arrive while the headset is still recording.
    #[serde(default)]
    live: bool,
}

async fn create(
    State(app): State<Shared>,
    Query(q): Query<CreateQuery>,
    Json(s): Json<Session>,
) -> Result<impl IntoResponse, Fail> {
    if s.version != 1 || s.title.chars().count() > 200 {
        return Err(bad("unsupported session"));
    }
    let id = random_hex(8)?;
    let dir = app.recording(&id);
    tokio::fs::create_dir_all(dir.join("images")).await?;
    tokio::fs::create_dir_all(dir.join("depth")).await?;
    tokio::fs::write(dir.join("session.json"), serde_json::to_vec_pretty(&s)?).await?;
    app.begin_upload(&id, q.files.filter(|n| *n > 0), q.live);
    Ok((StatusCode::CREATED, Json(serde_json::json!({ "id": id }))))
}

async fn upload(
    State(app): State<Shared>,
    UrlPath((id, file)): UrlPath<(String, String)>,
    body: Bytes,
) -> Result<StatusCode, Fail> {
    check_id(&id)?;
    if !allowed_file(&file) {
        return Err(bad("file name not allowed"));
    }
    let dir = app.recording(&id);
    if !dir.is_dir() {
        return Err(missing("unknown recording"));
    }
    // Write next to the target first, so an aborted upload never leaves half a file.
    let tmp = dir.join(format!("upload-{}.part", random_hex(8)?));
    tokio::fs::write(&tmp, &body).await?;
    let again = dir.join(&file).exists();
    tokio::fs::rename(&tmp, dir.join(&file)).await?;
    app.count_upload(&id, &file, body.len() as u64, again);
    Ok(StatusCode::NO_CONTENT)
}

/// Names of the files that have arrived, so an interrupted upload continues where it stopped.
async fn list_files(State(app): State<Shared>, UrlPath(id): UrlPath<String>) -> Result<Json<Vec<String>>, Fail> {
    check_id(&id)?;
    let dir = app.recording(&id);
    if !dir.is_dir() {
        return Err(missing("unknown recording"));
    }
    let mut names = Vec::new();
    for sub in ["", "images/", "depth/"] {
        for e in std::fs::read_dir(dir.join(sub))? {
            let name = format!("{sub}{}", e?.file_name().to_string_lossy());
            if allowed_file(&name) {
                names.push(name);
            }
        }
    }
    names.sort();
    Ok(Json(names))
}

/// For recordings the headset has thrown away.
async fn drop_recording(State(app): State<Shared>, UrlPath(id): UrlPath<String>) -> Result<StatusCode, Fail> {
    check_id(&id)?;
    if app.jobs.lock().unwrap().get(&id).is_some_and(|e| e.view.status.state.is_open()) {
        return Err(Fail(StatusCode::CONFLICT, "this recording is being computed".into()));
    }
    let dir = app.recording(&id);
    if !dir.is_dir() {
        return Err(missing("unknown recording"));
    }
    tokio::fs::remove_dir_all(dir).await?;
    app.uploads.lock().unwrap().remove(&id);
    app.note("Recording discarded on the headset");
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct StartRequest {
    backend: String,
    /// Without these the quality chosen in the window applies.
    max_splats: Option<u32>,
    steps: Option<u32>,
}

async fn start_job(
    State(app): State<Shared>,
    UrlPath(id): UrlPath<String>,
    Json(r): Json<StartRequest>,
) -> Result<impl IntoResponse, Fail> {
    Ok((StatusCode::ACCEPTED, Json(app.enqueue(id, r)?)))
}

async fn job_status(State(app): State<Shared>, UrlPath(id): UrlPath<String>) -> Result<Json<JobStatus>, Fail> {
    app.jobs.lock().unwrap().get(&id).map(|e| Json(e.view.status.clone())).ok_or_else(|| missing("no job"))
}

async fn cancel_job(State(app): State<Shared>, UrlPath(id): UrlPath<String>) -> Result<StatusCode, Fail> {
    app.cancel(&id).then_some(StatusCode::ACCEPTED).ok_or_else(|| missing("no job"))
}

#[derive(Clone, Debug, Serialize)]
pub struct ScanInfo {
    pub id: String,
    pub title: String,
    pub kind: holo_format::Kind,
    pub created_unix: u64,
    pub splat_count: u64,
    pub generator: String,
    pub bytes: u64,
}

pub fn recording_folder(data: &Path) -> PathBuf {
    data.join("recordings")
}

pub fn scan_folder(data: &Path) -> PathBuf {
    data.join("scans")
}

/// Finished scans, newest first.
pub fn scans(data: &Path) -> Result<Vec<ScanInfo>> {
    let mut list = Vec::new();
    for e in std::fs::read_dir(scan_folder(data))? {
        let path = e?.path();
        let id = path.file_stem().unwrap_or_default().to_string_lossy().to_string();
        if path.extension().is_none_or(|x| x != "holo") || check_id(&id).is_err() {
            continue;
        }
        // One damaged file must not hide the others.
        let Ok(m) = holo_format::read_manifest(std::io::BufReader::new(std::fs::File::open(&path)?)) else {
            continue;
        };
        list.push(ScanInfo {
            id,
            title: m.title,
            kind: m.kind,
            created_unix: m.created_unix,
            splat_count: m.splat_count,
            generator: m.generator,
            bytes: std::fs::metadata(&path)?.len(),
        });
    }
    list.sort_by_key(|s| std::cmp::Reverse(s.created_unix));
    Ok(list)
}

async fn list_scans(State(app): State<Shared>) -> Result<impl IntoResponse, Fail> {
    Ok(Json(tokio::task::spawn_blocking(move || scans(&app.data)).await??))
}

/// Supports byte ranges, so the headset can fetch single chunks.
async fn get_scan(State(app): State<Shared>, UrlPath(id): UrlPath<String>, req: Request) -> Result<Response, Fail> {
    check_id(&id)?;
    let res = ServeFile::new(app.scan(&id)).oneshot(req).await?;
    Ok(res.map(Body::new))
}

pub fn router(app: Shared) -> Router {
    Router::new()
        .route("/api/backends", get(list_backends))
        .route("/api/recordings", post(create))
        .route("/api/recordings/{id}", delete(drop_recording))
        .route("/api/recordings/{id}/files", get(list_files))
        .route("/api/recordings/{id}/files/{*file}", put(upload))
        .route("/api/recordings/{id}/job", post(start_job).get(job_status).delete(cancel_job))
        .route("/api/scans", get(list_scans))
        .route("/api/scans/{id}", get(get_scan))
        .route("/api/meetings", post(meeting::open))
        .layer(DefaultBodyLimit::max(MAX_UPLOAD))
        .layer(middleware::from_fn_with_state(app.clone(), auth))
        // After the auth layer, so reachable without the access key.
        .route("/api/pair", post(pair))
        .route("/api/meetings/join", post(meeting::join))
        .route("/api/meetings/scan", get(meeting::scan))
        .route("/api/meetings/live", get(meeting::live))
        .merge(phone_page::router(app.clone()))
        .with_state(app)
}

/// Opens the port. Call this before `App::start`: a second instance must not touch the data of the
/// running one.
pub async fn listen(bind: IpAddr, port: u16) -> Result<tokio::net::TcpListener> {
    tokio::net::TcpListener::bind((bind, port)).await.map_err(|e| match e.kind() {
        // Windows reports a port held exclusively by another program as forbidden.
        std::io::ErrorKind::AddrInUse | std::io::ErrorKind::PermissionDenied => anyhow::anyhow!(
            "Port {port} is already in use. HoloFlat is probably running already. Close it, then try again."
        ),
        _ => anyhow::anyhow!("Cannot open port {port}: {e}"),
    })
}

/// Serves until `shutdown` resolves.
pub async fn serve(
    app: Shared,
    listener: tokio::net::TcpListener,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> Result<()> {
    let addr = listener.local_addr()?;
    let finder = app.clone();
    tokio::spawn(async move {
        if let Err(e) = discovery(&finder, addr).await {
            finder.note(format!("Automatic discovery is not available: {e:#}"));
        }
    });
    let service = router(app).into_make_service_with_connect_info::<SocketAddr>();
    // Small messages, such as those of a meeting, must not wait for more to come.
    let listener = listener.tap_io(|s| drop(s.set_nodelay(true)));
    axum::serve(listener, service).with_graceful_shutdown(shutdown).await?;
    Ok(())
}

/// Answers the headset's search broadcast, so nobody has to type an IP address.
async fn discovery(app: &App, addr: SocketAddr) -> Result<()> {
    let socket = tokio::net::UdpSocket::bind(addr).await?;
    let reply = serde_json::to_vec(&serde_json::json!({ "service": "holoflat", "version": 1, "port": addr.port() }))?;
    let mut buf = [0u8; 64];
    loop {
        // Windows reports unreachable earlier recipients as receive errors; keep listening.
        if let Ok((n, from)) = socket.recv_from(&mut buf).await {
            if &buf[..n] == b"HOLOFLAT_DISCOVER" {
                app.seen(Some(from.ip()), false);
                let _ = socket.send_to(&reply, from).await;
            }
        }
    }
}
