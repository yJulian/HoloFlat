//! A server for several people: nobody gets at what belongs to somebody else.

use axum::body::{to_bytes, Body};
use axum::http::{Request, StatusCode};
use axum::Router;
use holo_pc::backend::{Backend, Preview};
use holo_pc::server::{access, router, scan_folder, Effort, House, Options, People};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tower::ServiceExt;

struct Server {
    web: Router,
    data: PathBuf,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.data);
    }
}

fn server(name: &str, room: Option<u64>) -> Server {
    let data = std::env::temp_dir().join(format!("holoflat-people-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&data);
    let effort = Effort { max_splats: 2000, steps: 10 };
    let options = Options { data: data.clone(), effort, room, behind_proxy: true };
    let people = People::start(options, vec![Arc::new(Preview) as Arc<dyn Backend>]).unwrap();
    Server { web: router(House::Several(people)), data }
}

impl Server {
    async fn raw(&self, from: &str, key: &str, method: &str, path: &str, body: Vec<u8>) -> (StatusCode, Vec<u8>) {
        let r = Request::builder().method(method).uri(path);
        let r = r.header("authorization", format!("Bearer {key}")).header("x-forwarded-for", from);
        let r = r.header("content-type", "application/json").body(Body::from(body)).unwrap();
        let r = self.web.clone().oneshot(r).await.unwrap();
        (r.status(), to_bytes(r.into_body(), 64 << 20).await.unwrap().to_vec())
    }

    async fn call(&self, key: &str, method: &str, path: &str, body: &str) -> (StatusCode, serde_json::Value) {
        let (status, body) = self.raw("10.0.0.1", key, method, path, body.into()).await;
        (status, serde_json::from_slice(&body).unwrap_or_default())
    }

    /// A new person with one device. Returns its key.
    async fn person(&self, name: &str) -> String {
        let user = access::add(&self.data, name).unwrap();
        self.device(&user).await
    }

    async fn device(&self, user: &access::User) -> String {
        let code = access::new_code(&self.data, user).unwrap();
        let (status, r) = self.call("", "POST", "/api/pair", &format!(r#"{{"code":"{code}"}}"#)).await;
        assert_eq!((status, r["name"].as_str()), (StatusCode::OK, Some(user.name.as_str())));
        r["key"].as_str().unwrap().into()
    }

    /// Sends a small room and returns its id.
    async fn send(&self, key: &str) -> String {
        let demo = self.data.join("demo");
        if !demo.exists() {
            holo_pc::demo::write(&demo, 4).unwrap();
        }
        let session = std::fs::read_to_string(demo.join("session.json")).unwrap();
        let (status, made) = self.call(key, "POST", "/api/recordings", &session).await;
        assert_eq!(status, StatusCode::CREATED);
        let id = made["id"].as_str().unwrap().to_string();
        for f in files(&demo) {
            let data = std::fs::read(demo.join(&f)).unwrap();
            let path = format!("/api/recordings/{id}/files/{f}");
            assert_eq!(self.raw("10.0.0.1", key, "PUT", &path, data).await.0, StatusCode::NO_CONTENT);
        }
        id
    }

    async fn compute(&self, key: &str, id: &str) {
        let job = format!("/api/recordings/{id}/job");
        // More than the server allows.
        let wish = r#"{"backend":"preview","max_splats":1000000,"steps":100000}"#;
        assert_eq!(self.call(key, "POST", &job, wish).await.0, StatusCode::ACCEPTED);
        for _ in 0..600 {
            let (_, s) = self.call(key, "GET", &job, "").await;
            match s["state"].as_str().unwrap() {
                "done" => return,
                "failed" | "cancelled" => panic!("{s}"),
                _ => tokio::time::sleep(Duration::from_millis(50)).await,
            }
        }
        panic!("not finished");
    }
}

/// The index last.
fn files(demo: &Path) -> Vec<String> {
    let mut all = vec![];
    for sub in ["images", "depth"] {
        for e in std::fs::read_dir(demo.join(sub)).unwrap() {
            all.push(format!("{sub}/{}", e.unwrap().file_name().to_string_lossy()));
        }
    }
    all.push("frames.jsonl".into());
    all
}

#[tokio::test(flavor = "multi_thread")]
async fn nobody_sees_what_others_have() {
    let s = server("apart", None);
    let (ada, bo) = (s.person("Ada").await, s.person("Bo").await);
    let id = s.send(&ada).await;
    s.compute(&ada, &id).await;

    let (_, mine) = s.call(&ada, "GET", "/api/scans", "").await;
    assert_eq!(mine[0]["id"], id.as_str());
    assert!(mine[0]["splat_count"].as_u64().unwrap() <= 2000, "the limit of the server counts: {mine}");
    assert_eq!(s.call(&bo, "GET", "/api/scans", "").await.1, serde_json::json!([]));

    // Even somebody who knows the id gets nowhere.
    let (r, job) = (format!("/api/recordings/{id}"), format!("/api/recordings/{id}/job"));
    let (list, file, scan) = (format!("{r}/files"), format!("{r}/files/images/evil.jpg"), format!("/api/scans/{id}"));
    for (method, path, body) in [
        ("GET", &list, ""), ("PUT", &file, "x"), ("DELETE", &r, ""), ("POST", &job, r#"{"backend":"preview"}"#),
        ("GET", &job, ""), ("DELETE", &job, ""), ("GET", &scan, ""), ("DELETE", &scan, ""),
        ("POST", &"/api/meetings".to_string(), &format!(r#"{{"scan":"{id}"}}"#)),
    ] {
        assert_eq!(s.call(&bo, method, path, body).await.0, StatusCode::NOT_FOUND, "{method} {path}");
        for nobody in ["", "0123456789abcdef0123456789abcdef", &id] {
            assert_eq!(s.call(nobody, method, path, body).await.0, StatusCode::UNAUTHORIZED, "{method} {path}");
        }
    }
    assert_eq!(s.raw("10.0.0.1", &ada, "GET", &scan, vec![]).await.0, StatusCode::OK);
    assert_ne!(s.raw("10.0.0.1", "", "GET", "/phone", vec![]).await.0, StatusCode::OK, "only for the window");

    // An invitation opens this one scan for a guest, and nothing else.
    let (_, m) = s.call(&ada, "POST", "/api/meetings", &format!(r#"{{"scan":"{id}"}}"#)).await;
    assert_eq!(m["code"].as_str().unwrap().len(), 12, "strangers can reach this server, so nobody may guess it");
    let (status, guest) = s.call("", "POST", "/api/meetings/join", &format!(r#"{{"code":{}}}"#, m["code"])).await;
    assert_eq!((status, &guest["scan"]), (StatusCode::OK, &m["scan"]));
    let key = guest["key"].as_str().unwrap();
    assert_eq!(s.raw("10.0.0.1", key, "GET", "/api/meetings/scan", vec![]).await.0, StatusCode::OK);
    assert_eq!(s.call(key, "GET", "/api/scans", "").await.0, StatusCode::UNAUTHORIZED);

    // A second device of the same person has the same scans.
    let user = access::find(&s.data, "ada").unwrap();
    let second = s.device(&user).await;
    assert_eq!(s.call(&second, "GET", "/api/scans", "").await.1, mine);
    assert_eq!(s.call(&second, "DELETE", &scan, "").await.0, StatusCode::NO_CONTENT);
    assert_eq!(s.call(&ada, "GET", "/api/scans", "").await.1, serde_json::json!([]));
    assert_eq!(s.call(&ada, "GET", &list, "").await.0, StatusCode::OK, "the recording is still there");

    access::sign_out(&s.data, &user).unwrap();
    assert_eq!(s.call(&second, "GET", "/api/scans", "").await.0, StatusCode::UNAUTHORIZED, "from the next request on");
    assert_eq!(s.call(&bo, "GET", "/api/scans", "").await.0, StatusCode::OK);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_same_recording_of_two_people_stays_two() {
    let s = server("same", None);
    let (ada, bo) = (s.person("Ada").await, s.person("Bo").await);
    let id = s.send(&ada).await;
    s.compute(&ada, &id).await;
    // As after importing the same .holoraw file, but Bo computed another scan from it.
    let folder = |name: &str| scan_folder(&access::folder(&s.data, &access::find(&s.data, name).unwrap().id));
    s.call(&bo, "GET", "/api/scans", "").await;
    let (_, splats) =
        holo_format::read_splats(std::fs::File::open(folder("ada").join(format!("{id}.holo"))).unwrap()).unwrap();
    holo_pc::save_holo(&folder("bo").join(format!("{id}.holo")), &splats[..10], &Default::default()).unwrap();
    let open = format!(r#"{{"scan":"{id}"}}"#);
    let (_, a) = s.call(&ada, "POST", "/api/meetings", &open).await;
    let (_, b) = s.call(&bo, "POST", "/api/meetings", &open).await;
    assert!(a["code"] != b["code"] && a["bytes"] != b["bytes"], "{a} {b}");
}

#[tokio::test(flavor = "multi_thread")]
async fn guessing_and_filling_the_disk_end_soon() {
    let s = server("limits", Some(200_000));
    let key = s.person("Ada").await;
    let guess = |from: &'static str, spoofed: usize| {
        let s = &s;
        async move { s.raw(&format!("9.9.9.{spoofed}, {from}"), "", "POST", "/api/pair", r#"{"code":"1"}"#.into()).await.0 }
    };
    for i in 0..10 {
        assert_eq!(guess("10.0.0.2", i).await, StatusCode::UNAUTHORIZED);
    }
    assert_eq!(guess("10.0.0.2", 99).await, StatusCode::TOO_MANY_REQUESTS, "an address that was made up does not help");
    assert_eq!(guess("10.0.0.3", 0).await, StatusCode::UNAUTHORIZED, "others can still come in");

    let session = r#"{"version":1,"title":"Room"}"#;
    let (_, made) = s.call(&key, "POST", "/api/recordings", session).await;
    let r = format!("/api/recordings/{}", made["id"].as_str().unwrap());
    let put = async |name: &str| {
        s.raw("10.0.0.1", &key, "PUT", &format!("{r}/files/images/{name}.jpg"), vec![0; 90_000]).await
    };
    assert_eq!(put("a").await.0, StatusCode::NO_CONTENT);
    assert_eq!(put("b").await.0, StatusCode::NO_CONTENT);
    let (status, why) = put("c").await;
    assert_eq!(status, StatusCode::INSUFFICIENT_STORAGE, "{}", String::from_utf8_lossy(&why));
    assert_eq!(s.raw("10.0.0.1", &key, "PUT", &format!("{r}/files/phone/a.jpg"), vec![0; 9]).await.0, StatusCode::BAD_REQUEST);
    assert_eq!(s.call(&key, "DELETE", &r, "").await.0, StatusCode::NO_CONTENT);

    // The same file again takes no more room, and nobody gets more by sending all at once.
    let (_, made) = s.call(&key, "POST", "/api/recordings", session).await;
    let r = format!("/api/recordings/{}/files/images", made["id"].as_str().unwrap());
    for _ in 0..5 {
        assert_eq!(s.raw("10.0.0.1", &key, "PUT", &format!("{r}/a.jpg"), vec![0; 90_000]).await.0, StatusCode::NO_CONTENT);
    }
    let paths: Vec<String> = (0..20).map(|i| format!("{r}/{i}.jpg")).collect();
    let all = paths.iter().map(|p| s.raw("10.0.0.1", &key, "PUT", p, vec![0; 90_000]));
    let fine = futures_util::future::join_all(all).await.iter().filter(|r| r.0 == StatusCode::NO_CONTENT).count();
    assert_eq!(fine, 1);
    let stored = holo_pc::server::size_of(&s.data.join("users"));
    assert!(stored < 200_000, "{stored} bytes");
    assert_eq!(s.call(&key, "DELETE", r.strip_suffix("/files/images").unwrap(), "").await.0, StatusCode::NO_CONTENT);
    assert_eq!(s.call(&key, "POST", "/api/recordings", session).await.0, StatusCode::CREATED, "there is room again");
}

#[tokio::test(flavor = "multi_thread")]
async fn meetings_end_with_those_who_opened_them() {
    let s = server("meetings", None);
    let (ada, bo) = (s.person("Ada").await, s.person("Bo").await);
    let id = s.send(&ada).await;
    s.compute(&ada, &id).await;
    let user = access::find(&s.data, "ada").unwrap();
    let scans = scan_folder(&access::folder(&s.data, &user.id));
    assert!(!access::folder(&s.data, &user.id).join("work").join(&id).exists(), "what is only needed once is gone");
    let mut open = vec![];
    for i in 0..7 {
        let other = format!("{i:016x}");
        std::fs::copy(scans.join(format!("{id}.holo")), scans.join(format!("{other}.holo"))).unwrap();
        open.push(s.call(&ada, "POST", "/api/meetings", &format!(r#"{{"scan":"{other}"}}"#)).await);
    }
    assert_eq!(open.iter().filter(|m| m.0 == StatusCode::CREATED).count(), 5, "one person cannot use up all of them");

    let join = |from: &'static str, code: String| {
        let s = &s;
        async move { s.raw(from, "", "POST", "/api/meetings/join", format!(r#"{{"code":"{code}"}}"#).into()).await.0 }
    };
    let code = open[0].1["code"].as_str().unwrap().to_string();
    for _ in 0..10 {
        assert_eq!(join("10.0.0.6", "1".into()).await, StatusCode::UNAUTHORIZED);
    }
    assert_eq!(join("10.0.0.6", code.clone()).await, StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(join("10.0.0.7", code.clone()).await, StatusCode::OK, "somebody else can still join");

    let key = open[0].1["key"].as_str().unwrap();
    assert_eq!(s.raw("10.0.0.1", key, "GET", "/api/meetings/scan", vec![]).await.0, StatusCode::OK);
    access::sign_out(&s.data, &user).unwrap();
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert_eq!(s.raw("10.0.0.1", key, "GET", "/api/meetings/scan", vec![]).await.0, StatusCode::UNAUTHORIZED);

    // Removing somebody while the server has them open leaves nothing either.
    access::remove(&s.data, &user).unwrap();
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert!(!access::folder(&s.data, &user.id).exists());
    assert_eq!(s.call(&bo, "GET", "/api/scans", "").await.0, StatusCode::OK);
}
