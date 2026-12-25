//! HTTP interface for the headset: upload recordings, start jobs, stream finished scans.

use crate::backend::{Backend, Job};
use crate::recording::{allowed_file, Session};
use anyhow::{Context, Result};
use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Path as UrlPath, Request, State};
use axum::http::{header, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post, put};
use axum::{body::Bytes, Json, Router};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use tower::ServiceExt;
use tower_http::services::ServeFile;

pub const DEFAULT_PORT: u16 = 47110;
const MAX_UPLOAD: usize = 32 << 20;

#[derive(Clone, Debug, Serialize)]
pub struct JobStatus {
    /// "queued", "running", "done", "failed" or "cancelled".
    pub state: &'static str,
    pub progress: f32,
    pub message: String,
    pub backend: String,
}

struct Entry {
    status: JobStatus,
    cancel: Arc<AtomicBool>,
}

struct Queued {
    id: String,
    backend: Arc<dyn Backend>,
    max_splats: u32,
    steps: u32,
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
}

type Shared = Arc<App>;

struct Fail(StatusCode, String);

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

fn missing(msg: &str) -> Fail {
    Fail(StatusCode::NOT_FOUND, msg.into())
}

pub fn random_hex(bytes: usize) -> Result<String> {
    let mut b = vec![0u8; bytes];
    getrandom::fill(&mut b).map_err(|e| anyhow::anyhow!("no random numbers: {e}"))?;
    Ok(b.iter().map(|v| format!("{v:02x}")).collect())
}

/// Six digits, short enough to enter with a controller.
fn new_code() -> Result<String> {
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
        std::fs::create_dir_all(data.join("recordings"))?;
        std::fs::create_dir_all(data.join("scans"))?;
        let (queue, rx) = mpsc::channel::<Queued>();
        let app = Arc::new(App { data, token, code: Mutex::new((new_code()?, 0)), backends, jobs: Mutex::default(), queue });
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

    fn recording(&self, id: &str) -> PathBuf {
        self.data.join("recordings").join(id)
    }

    fn scan(&self, id: &str) -> PathBuf {
        self.data.join("scans").join(format!("{id}.holo"))
    }

    fn set(&self, id: &str, f: impl FnOnce(&mut JobStatus)) {
        if let Some(e) = self.jobs.lock().unwrap().get_mut(id) {
            f(&mut e.status);
        }
    }

    fn work(self: &Arc<Self>, q: Queued) {
        self.set(&q.id, |s| s.state = "running");
        let (app, id) = (self.clone(), q.id.clone());
        let job = Job {
            recording: self.recording(&q.id),
            work_dir: self.data.join("work").join(&q.id),
            max_splats: q.max_splats,
            steps: q.steps,
            progress: Arc::new(move |p, text| {
                app.set(&id, |s| {
                    s.progress = p.clamp(0.0, 1.0);
                    s.message = text.into();
                })
            }),
            cancel: q.cancel.clone(),
        };
        // A panic in one job must not take the worker down with it.
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            crate::process(q.backend.as_ref(), &job, &self.scan(&q.id))
        }));
        self.set(&q.id, |s| match result {
            Ok(Ok(m)) => {
                (s.state, s.progress) = ("done", 1.0);
                s.message = format!("{} Splats", m.splat_count);
            }
            _ if q.cancel.load(Ordering::Relaxed) => {
                (s.state, s.message) = ("cancelled", String::new());
            }
            Ok(Err(e)) => (s.state, s.message) = ("failed", format!("{e:#}")),
            Err(_) => (s.state, s.message) = ("failed", "internal error".into()),
        });
    }
}

fn check_id(id: &str) -> Result<(), Fail> {
    let ok = id.len() == 16 && id.bytes().all(|b| b.is_ascii_hexdigit());
    ok.then_some(()).ok_or_else(|| missing("unknown id"))
}

async fn auth(State(app): State<Shared>, req: Request, next: Next) -> Response {
    let given = req
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    let same = given.len() == app.token.len()
        && given.bytes().zip(app.token.bytes()).fold(0, |d, (a, b)| d | (a ^ b)) == 0;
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
async fn pair(State(app): State<Shared>, Json(r): Json<PairRequest>) -> Result<impl IntoResponse, Fail> {
    let mut code = app.code.lock().unwrap();
    if r.code == code.0 {
        code.1 = 0;
        return Ok(Json(serde_json::json!({ "key": app.token })));
    }
    code.1 += 1;
    if code.1 >= 5 {
        *code = (new_code()?, 0);
        println!("Zu viele falsche Versuche. Neuer Kopplungscode: {}", code.0);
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

async fn create(State(app): State<Shared>, Json(s): Json<Session>) -> Result<impl IntoResponse, Fail> {
    if s.version != 1 || s.title.chars().count() > 200 {
        return Err(bad("unsupported session"));
    }
    let id = random_hex(8)?;
    let dir = app.recording(&id);
    tokio::fs::create_dir_all(dir.join("images")).await?;
    tokio::fs::create_dir_all(dir.join("depth")).await?;
    tokio::fs::write(dir.join("session.json"), serde_json::to_vec_pretty(&s)?).await?;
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
    tokio::fs::rename(&tmp, dir.join(&file)).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct StartRequest {
    backend: String,
    #[serde(default = "default_splats")]
    max_splats: u32,
    #[serde(default = "default_steps")]
    steps: u32,
}

fn default_splats() -> u32 {
    300_000
}

fn default_steps() -> u32 {
    15_000
}

async fn start_job(
    State(app): State<Shared>,
    UrlPath(id): UrlPath<String>,
    Json(r): Json<StartRequest>,
) -> Result<impl IntoResponse, Fail> {
    check_id(&id)?;
    if !app.recording(&id).join("frames.jsonl").is_file() {
        return Err(missing("the recording is unknown or not fully uploaded"));
    }
    if !(1_000..=20_000_000).contains(&r.max_splats) || !(1..=200_000).contains(&r.steps) {
        return Err(bad("max_splats or steps out of range"));
    }
    let backend =
        app.backends.iter().find(|b| b.id() == r.backend).cloned().ok_or_else(|| bad("unknown backend"))?;
    let status =
        JobStatus { state: "queued", progress: 0.0, message: String::new(), backend: r.backend.clone() };
    let cancel = Arc::new(AtomicBool::new(false));
    {
        let mut jobs = app.jobs.lock().unwrap();
        if jobs.get(&id).is_some_and(|e| matches!(e.status.state, "queued" | "running")) {
            return Err(Fail(StatusCode::CONFLICT, "this recording is already being computed".into()));
        }
        jobs.insert(id.clone(), Entry { status: status.clone(), cancel: cancel.clone() });
    }
    app.queue.send(Queued { id, backend, max_splats: r.max_splats, steps: r.steps, cancel })?;
    Ok((StatusCode::ACCEPTED, Json(status)))
}

async fn job_status(State(app): State<Shared>, UrlPath(id): UrlPath<String>) -> Result<Json<JobStatus>, Fail> {
    app.jobs.lock().unwrap().get(&id).map(|e| Json(e.status.clone())).ok_or_else(|| missing("no job"))
}

async fn cancel_job(State(app): State<Shared>, UrlPath(id): UrlPath<String>) -> Result<StatusCode, Fail> {
    let jobs = app.jobs.lock().unwrap();
    jobs.get(&id).ok_or_else(|| missing("no job"))?.cancel.store(true, Ordering::Relaxed);
    Ok(StatusCode::ACCEPTED)
}

async fn list_scans(State(app): State<Shared>) -> Result<impl IntoResponse, Fail> {
    let list = tokio::task::spawn_blocking(move || -> Result<Vec<serde_json::Value>> {
        let mut list = Vec::new();
        for e in std::fs::read_dir(app.data.join("scans"))? {
            let path = e?.path();
            let id = path.file_stem().unwrap_or_default().to_string_lossy().to_string();
            if path.extension().is_none_or(|x| x != "holo") || check_id(&id).is_err() {
                continue;
            }
            // One damaged file must not hide the others.
            let Ok(m) = holo_format::read_manifest(std::io::BufReader::new(std::fs::File::open(&path)?)) else {
                continue;
            };
            list.push(serde_json::json!({
                "id": id, "title": m.title, "kind": m.kind, "created_unix": m.created_unix,
                "splat_count": m.splat_count, "generator": m.generator,
                "bytes": std::fs::metadata(&path)?.len(),
            }));
        }
        list.sort_by_key(|v| std::cmp::Reverse(v["created_unix"].as_u64()));
        Ok(list)
    })
    .await??;
    Ok(Json(list))
}

/// Supports byte ranges, so the headset can fetch single chunks.
async fn get_scan(
    State(app): State<Shared>,
    UrlPath(id): UrlPath<String>,
    req: Request,
) -> Result<Response, Fail> {
    check_id(&id)?;
    let res = ServeFile::new(app.scan(&id)).oneshot(req).await?;
    Ok(res.map(Body::new))
}

pub fn router(app: Shared) -> Router {
    Router::new()
        .route("/api/backends", get(list_backends))
        .route("/api/recordings", post(create))
        .route("/api/recordings/{id}/files/{*file}", put(upload))
        .route("/api/recordings/{id}/job", post(start_job).get(job_status).delete(cancel_job))
        .route("/api/scans", get(list_scans))
        .route("/api/scans/{id}", get(get_scan))
        .layer(DefaultBodyLimit::max(MAX_UPLOAD))
        .layer(middleware::from_fn_with_state(app.clone(), auth))
        .route("/api/pair", post(pair)) // after the auth layer, so reachable without a key
        .with_state(app)
}

/// Answers the headset's search broadcast, so nobody has to type an IP address.
pub async fn discovery(bind: std::net::IpAddr, port: u16) -> Result<()> {
    let socket = tokio::net::UdpSocket::bind((bind, port)).await?;
    let reply = serde_json::to_vec(&serde_json::json!({ "service": "holoflat", "version": 1, "port": port }))?;
    let mut buf = [0u8; 64];
    loop {
        // Windows reports unreachable earlier recipients as receive errors; keep listening.
        if let Ok((n, from)) = socket.recv_from(&mut buf).await {
            if &buf[..n] == b"HOLOFLAT_DISCOVER" {
                let _ = socket.send_to(&reply, from).await;
            }
        }
    }
}
