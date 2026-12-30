//! The page on which a phone adds photos to a recording. It works while the window shows its QR code. The key in the code
//! is good for nothing else, and only that long.

use crate::phone;
use crate::server::{bearer, check_id, random_hex, App, Fail, Shared, MAX_UPLOAD};
use anyhow::Result;
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Extension, Request, State};
use axum::http::{header, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use std::time::Instant;

/// One recording that takes photos right now.
#[derive(Clone, Debug)]
pub struct Door {
    pub id: String,
    pub title: String,
    pub key: String,
    /// Photos since the code is shown.
    pub received: usize,
    /// When the page was used last.
    pub used: Option<Instant>,
}

impl App {
    /// Lets a phone add photos to this recording, until `close_door` or the next recording.
    pub fn open_door(&self, id: &str) -> Result<Door> {
        check_id(id).map_err(|e| anyhow::anyhow!(e.1))?;
        let door = Door { id: id.into(), title: self.title(id), key: random_hex(16)?, received: 0, used: None };
        *self.door.lock().unwrap() = Some(door.clone());
        Ok(door)
    }

    pub fn close_door(&self) {
        *self.door.lock().unwrap() = None;
    }

    /// Takes the photos of a phone out of a recording again.
    pub fn remove_phone_photos(&self, id: &str) -> Result<()> {
        check_id(id).map_err(|e| anyhow::anyhow!(e.1))?;
        let _none_arrives = self.door.lock().unwrap();
        let folder = self.phone_folder(id);
        if folder.exists() {
            std::fs::remove_dir_all(folder)?;
        }
        Ok(())
    }

    pub fn door(&self) -> Option<Door> {
        self.door.lock().unwrap().clone()
    }
}

/// Lets only the key of the QR code through, before anything is read from the request.
async fn auth(State(app): State<Shared>, mut req: Request, next: Next) -> Response {
    let given = bearer(req.headers()).to_string();
    let open = app.door.lock().unwrap().as_mut().filter(|d| same(&given, &d.key)).map(|d| {
        d.used = Some(Instant::now());
        d.clone()
    });
    match open {
        Some(door) => {
            req.extensions_mut().insert(door);
            next.run(req).await
        }
        None => Fail(StatusCode::UNAUTHORIZED, "the code on the PC is no longer shown".into()).into_response(),
    }
}

/// Takes the same time wherever the difference is.
fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0, |d, (a, b)| d | (a ^ b)) == 0
}

async fn page() -> impl IntoResponse {
    let policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; \
                  img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
    let headers = [
        (header::CONTENT_TYPE, "text/html; charset=utf-8"),
        (header::CACHE_CONTROL, "no-store"),
        (header::CONTENT_SECURITY_POLICY, policy),
        (header::REFERRER_POLICY, "no-referrer"),
    ];
    (headers, include_str!("phone.html"))
}

/// What the page shows at the top.
async fn about(State(app): State<Shared>, Extension(door): Extension<Door>) -> Json<serde_json::Value> {
    let photos = phone::files(&app.phone_folder(&door.id)).len();
    Json(serde_json::json!({ "title": door.title, "photos": photos, "most": phone::MOST }))
}

async fn add(State(app): State<Shared>, Extension(door): Extension<Door>, body: Bytes) -> Result<Response, Fail> {
    let folder = app.phone_folder(&door.id);
    let (added, photos) = tokio::task::spawn_blocking(move || -> Result<_, Fail> {
        phone::check(&body).map_err(|e| Fail(StatusCode::UNPROCESSABLE_ENTITY, format!("{e:#}")))?;
        // One after the other, so that no two get the same name. Also not after the code is gone.
        let mut open = app.door.lock().unwrap();
        let Some(open) = open.as_mut().filter(|d| d.key == door.key) else {
            return Err(Fail(StatusCode::UNAUTHORIZED, "the code on the PC is no longer shown".into()));
        };
        if phone::files(&folder).len() >= phone::MOST {
            let text = format!("The PC takes at most {} photos for a room", phone::MOST);
            return Err(Fail(StatusCode::CONFLICT, text));
        }
        let added = phone::add(&folder, &body)?;
        open.received += added as usize;
        Ok((added, phone::files(&folder).len()))
    })
    .await??;
    let status = if added { StatusCode::CREATED } else { StatusCode::OK };
    Ok((status, Json(serde_json::json!({ "added": added, "photos": photos }))).into_response())
}

pub fn router(app: Shared) -> Router<Shared> {
    Router::new()
        .route("/api/phone", get(about).post(add))
        .layer(DefaultBodyLimit::max(MAX_UPLOAD))
        .layer(middleware::from_fn_with_state(app, auth))
        .route("/phone", get(page))
}
