//! HTTP interface for the headset and the phone: upload recordings, start jobs, stream finished scans.

pub mod access;
mod app;
pub mod lan;
pub mod meeting;
mod people;
pub mod phone_page;
pub mod usb;
mod worker;

use crate::recording::{allowed_file, Session};
use anyhow::Result;
pub use app::*;
use people::Me;
pub use people::{House, Options, People};
use axum::body::Body;
use axum::extract::{ConnectInfo, DefaultBodyLimit, Extension, Path as UrlPath, Query, Request, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::serve::ListenerExt;
use axum::{body::Bytes, Json, Router};
use serde::Deserialize;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use tower::ServiceExt;
use tower_http::services::ServeFile;

pub const DEFAULT_PORT: u16 = 47110;
pub(crate) const MAX_UPLOAD: usize = 32 << 20;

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

/// Takes the same time wherever the difference is.
fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0, |d, (a, b)| d | (a ^ b)) == 0
}

/// Hands the request to what belongs to its key, see people.rs.
async fn auth(State(house): State<House>, peer: Peer, mut req: Request, next: Next) -> Response {
    let key = bearer(req.headers()).to_string();
    let app = match &house {
        House::One(one) => {
            let app = one.is_key(&key).then(|| one.clone());
            one.seen(ip(&peer), app.is_some());
            app
        }
        // Looks into files, for the first request of a person into many.
        House::Several(people) => {
            let people = people.clone();
            tokio::task::spawn_blocking(move || people.with_key(&key)).await.ok().flatten()
        }
    };
    match app {
        Some(app) => {
            req.extensions_mut().insert(app);
            next.run(req).await
        }
        None => Fail(StatusCode::UNAUTHORIZED, "not paired".into()).into_response(),
    }
}

#[derive(Deserialize)]
struct PairRequest {
    code: String,
}

/// Hands out an access key. `name` tells whose it is, where there are several people.
async fn pair(
    State(house): State<House>,
    peer: Peer,
    headers: HeaderMap,
    Json(r): Json<PairRequest>,
) -> Result<impl IntoResponse, Fail> {
    Ok(Json(match &house {
        House::One(app) => serde_json::json!({ "key": app.pair(&r.code, ip(&peer))? }),
        House::Several(people) => {
            let (key, name) = people.pair(&r.code, house.visitor(&headers, &peer))?;
            serde_json::json!({ "key": key, "name": name })
        }
    }))
}

/// Who wants to come in. A whole IPv6 network has one owner.
fn visitor(headers: &HeaderMap, peer: Option<IpAddr>, behind_proxy: bool) -> IpAddr {
    // The proxy adds the address it saw at the end; everything before it could be made up.
    let named = headers.get_all("x-forwarded-for").iter().next_back().and_then(|v| v.to_str().ok());
    let named = named.and_then(|v| v.rsplit(',').next()?.trim().parse().ok());
    match named.filter(|_| behind_proxy).or(peer).unwrap_or(IpAddr::from([0, 0, 0, 0])) {
        IpAddr::V6(a) if a.to_ipv4_mapped().is_none() => IpAddr::V6((a.to_bits() >> 64 << 64).into()),
        a => a,
    }
}

async fn list_backends(Me(app): Me) -> Result<impl IntoResponse, Fail> {
    let list = tokio::task::spawn_blocking(move || {
        app.backends()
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
    Me(app): Me,
    Query(q): Query<CreateQuery>,
    Json(s): Json<Session>,
) -> Result<impl IntoResponse, Fail> {
    if s.version != 1 || s.title.chars().count() > 200 {
        return Err(bad("unsupported session"));
    }
    let id = random_hex(8)?;
    let dir = app.recording(&id);
    let about = serde_json::to_vec_pretty(&s)?;
    app.take_room(about.len().max(4096) as u64)?; // folders need space as well
    tokio::fs::create_dir_all(dir.join("images")).await?;
    tokio::fs::create_dir_all(dir.join("depth")).await?;
    tokio::fs::write(dir.join("session.json"), about).await?;
    app.begin_upload(&id, q.files.filter(|n| *n > 0), q.live);
    Ok((StatusCode::CREATED, Json(serde_json::json!({ "id": id }))))
}

async fn upload(
    Me(app): Me,
    UrlPath((id, file)): UrlPath<(String, String)>,
    body: Bytes,
) -> Result<StatusCode, Fail> {
    check_id(&id)?;
    // Photos of a phone come over its own page, see phone_page.rs.
    if !allowed_file(&file) || file.starts_with("phone/") {
        return Err(bad("file name not allowed"));
    }
    if !app.recording(&id).is_dir() {
        return Err(missing("unknown recording"));
    }
    tokio::task::spawn_blocking(move || app.store(&id, &file, &body)).await??;
    Ok(StatusCode::NO_CONTENT)
}

/// Names of the files that have arrived, so an interrupted upload continues where it stopped.
async fn list_files(Me(app): Me, UrlPath(id): UrlPath<String>) -> Result<Json<Vec<String>>, Fail> {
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
async fn drop_recording(Me(app): Me, UrlPath(id): UrlPath<String>) -> Result<StatusCode, Fail> {
    check_id(&id)?;
    if app.is_computing(&id) {
        return Err(Fail(StatusCode::CONFLICT, "this recording is being computed".into()));
    }
    if !app.recording(&id).is_dir() {
        return Err(missing("unknown recording"));
    }
    tokio::task::spawn_blocking(move || app.drop_recording(&id)).await??;
    Ok(StatusCode::NO_CONTENT)
}

async fn start_job(
    Me(app): Me,
    UrlPath(id): UrlPath<String>,
    Json(r): Json<StartRequest>,
) -> Result<impl IntoResponse, Fail> {
    Ok((StatusCode::ACCEPTED, Json(app.enqueue(id, r)?)))
}

async fn job_status(Me(app): Me, UrlPath(id): UrlPath<String>) -> Result<Json<JobStatus>, Fail> {
    app.status(&id).map(Json).ok_or_else(|| missing("no job"))
}

async fn cancel_job(Me(app): Me, UrlPath(id): UrlPath<String>) -> Result<StatusCode, Fail> {
    app.cancel(&id).then_some(StatusCode::ACCEPTED).ok_or_else(|| missing("no job"))
}


async fn list_scans(Me(app): Me) -> Result<impl IntoResponse, Fail> {
    Ok(Json(tokio::task::spawn_blocking(move || app.scans()).await??))
}

/// The recording stays, so that it can be computed again.
async fn drop_scan(Me(app): Me, UrlPath(id): UrlPath<String>) -> Result<StatusCode, Fail> {
    check_id(&id)?;
    if !app.scan(&id).is_file() {
        return Err(missing("unknown scan"));
    }
    tokio::task::spawn_blocking(move || app.drop_scan(&id)).await??;
    Ok(StatusCode::NO_CONTENT)
}

/// Supports byte ranges, so the headset can fetch single chunks.
async fn get_scan(Me(app): Me, UrlPath(id): UrlPath<String>, req: Request) -> Result<Response, Fail> {
    check_id(&id)?;
    let res = ServeFile::new(app.scan(&id)).oneshot(req).await?;
    Ok(res.map(Body::new))
}

pub fn router(house: impl Into<House>) -> Router {
    let house = house.into();
    let all = Router::new()
        .route("/api/backends", get(list_backends))
        .route("/api/recordings", post(create))
        .route("/api/recordings/{id}", delete(drop_recording))
        .route("/api/recordings/{id}/files", get(list_files))
        .route("/api/recordings/{id}/files/{*file}", put(upload))
        .route("/api/recordings/{id}/job", post(start_job).get(job_status).delete(cancel_job))
        .route("/api/scans", get(list_scans))
        .route("/api/scans/{id}", get(get_scan).delete(drop_scan))
        .route("/api/meetings", post(meeting::open))
        .layer(DefaultBodyLimit::max(MAX_UPLOAD))
        .layer(middleware::from_fn_with_state(house.clone(), auth))
        // After the auth layer, so reachable without the access key.
        .route("/api/pair", post(pair))
        .route("/api/meetings/join", post(meeting::join))
        .route("/api/meetings/scan", get(meeting::scan))
        .route("/api/meetings/live", get(meeting::live))
        .with_state(house.clone());
    match house {
        // The QR code for it is in the window, which a server for several people does not have.
        House::One(app) => all.merge(phone_page::router(app)),
        House::Several(_) => all,
    }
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

/// Serves until `shutdown` resolves. An `App` alone is for the one person whose PC this is.
pub async fn serve(
    house: impl Into<House>,
    listener: tokio::net::TcpListener,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> Result<()> {
    let (house, addr) = (house.into(), listener.local_addr()?);
    let finder = house.clone();
    tokio::spawn(async move {
        if let Err(e) = discovery(&finder, addr).await {
            finder.note(&format!("Automatic discovery is not available: {e:#}"));
        }
    });
    let service = router(house).into_make_service_with_connect_info::<SocketAddr>();
    // Small messages, such as those of a meeting, must not wait for more to come.
    let listener = listener.tap_io(|s| drop(s.set_nodelay(true)));
    axum::serve(listener, service).with_graceful_shutdown(shutdown).await?;
    Ok(())
}

/// Answers the headset's search broadcast, so nobody has to type an IP address.
async fn discovery(house: &House, addr: SocketAddr) -> Result<()> {
    let socket = tokio::net::UdpSocket::bind(addr).await?;
    let reply = serde_json::to_vec(&serde_json::json!({ "service": "holoflat", "version": 1, "port": addr.port() }))?;
    let mut buf = [0u8; 64];
    loop {
        // Windows reports unreachable earlier recipients as receive errors; keep listening.
        if let Ok((n, from)) = socket.recv_from(&mut buf).await {
            if &buf[..n] == b"HOLOFLAT_DISCOVER" {
                if let House::One(app) = house {
                    app.seen(Some(from.ip()), false);
                }
                let _ = socket.send_to(&reply, from).await;
            }
        }
    }
}
