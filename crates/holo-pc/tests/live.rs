//! Upload while the headset is still recording.

use axum::body::{to_bytes, Body};
use axum::http::{Request, StatusCode};
use axum::Router;
use holo_pc::backend::{Backend, Preview};
use holo_pc::server::{router, App};
use std::sync::Arc;
use tower::ServiceExt;

const KEY: &str = "0123456789abcdef0123456789abcdef";

async fn call(app: &Router, method: &str, path: &str, body: impl Into<Body>) -> (StatusCode, serde_json::Value) {
    let r = Request::builder()
        .method(method)
        .uri(path)
        .header("authorization", format!("Bearer {KEY}"))
        .header("content-type", "application/json")
        .body(body.into())
        .unwrap();
    let r = app.clone().oneshot(r).await.unwrap();
    let status = r.status();
    let bytes = to_bytes(r.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or_default())
}

#[tokio::test]
async fn live_upload_can_be_continued_and_dropped() {
    let dir = std::env::temp_dir().join(format!("holoflat-live-{}", std::process::id()));
    let state = App::start(dir.clone(), KEY.into(), vec![Arc::new(Preview) as Arc<dyn Backend>]).unwrap();
    let app = router(state.clone());
    let session = r#"{"version":1,"title":"Raum","kind":"room"}"#;
    let (s, made) = call(&app, "POST", "/api/recordings?live=true", session).await;
    assert_eq!(s, StatusCode::CREATED);
    let base = format!("/api/recordings/{}", made["id"].as_str().unwrap());

    for f in ["images/a.jpg", "depth/000001.bin"] {
        assert_eq!(call(&app, "PUT", &format!("{base}/files/{f}"), "x").await.0, StatusCode::NO_CONTENT);
    }
    assert!(state.snapshot().upload.unwrap().live);
    let (_, list) = call(&app, "GET", &format!("{base}/files"), "").await;
    assert_eq!(list, serde_json::json!(["depth/000001.bin", "images/a.jpg", "session.json"]));

    // The index closes the recording.
    call(&app, "PUT", &format!("{base}/files/frames.jsonl"), "x").await;
    let up = state.snapshot().upload.unwrap();
    assert!(!up.live && up.total == Some(up.received) && up.received == 3);
    let (_, list) = call(&app, "GET", &format!("{base}/files"), "").await;
    assert_eq!(list.as_array().unwrap().len(), 4);

    assert_eq!(call(&app, "DELETE", &base, "").await.0, StatusCode::NO_CONTENT);
    assert_eq!(call(&app, "GET", &format!("{base}/files"), "").await.0, StatusCode::NOT_FOUND);
    assert!(state.snapshot().upload.is_none());
    assert_eq!(call(&app, "DELETE", "/api/recordings/..", "").await.0, StatusCode::NOT_FOUND);
    let _ = std::fs::remove_dir_all(dir);
}
