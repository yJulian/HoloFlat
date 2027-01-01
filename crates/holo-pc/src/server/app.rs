//! What one person has on this PC: recordings, scans, computations and settings. The window shows exactly one of these, a
//! server for several people has one for each, see people.rs.

use super::meeting::{MeetingView, Meetings};
use super::phone_page::Door;
use super::usb::Cable;
use super::worker::{Queued, Worker};
use super::{bad, missing, Fail, Shared};
use crate::backend::{Backend, Job};
use crate::fixer::{Fixer, Repairer};
use crate::recording::Session;
use anyhow::{Context, Result};
use axum::http::StatusCode;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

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

/// Digits of a code that is only good in the home network.
pub(super) const SHORT_CODE: usize = 6;

/// What a server for several people allows each of them.
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct Limits {
    /// The most a computation may use, in place of what is chosen in the window.
    pub effort: Option<Effort>,
    /// Bytes of recordings and scans.
    pub room: Option<u64>,
}

pub struct App {
    data: PathBuf,
    /// Only on a server for several people, to tell their lines in the log apart.
    name: Option<String>,
    limits: Limits,
    /// Bytes of recordings and scans, only counted if there is a limit.
    used: AtomicU64,
    /// Held while a file takes the place of an older one.
    placing: Mutex<()>,
    token: String,
    /// Current pairing code and wrong attempts so far.
    code: Mutex<(String, u32)>,
    worker: Arc<Worker>,
    jobs: Mutex<HashMap<String, Entry>>,
    uploads: Mutex<HashMap<String, Upload>>,
    contact: Mutex<Option<Contact>>,
    cable: Mutex<Cable>,
    settings: Mutex<Settings>,
    log: Mutex<VecDeque<(SystemTime, String)>>,
    print: AtomicBool,
    pub(crate) meetings: Arc<Meetings>,
    /// The recording to which a phone may add photos.
    pub(crate) door: Mutex<Option<Door>>,
}

pub fn random_hex(bytes: usize) -> Result<String> {
    let mut b = vec![0u8; bytes];
    getrandom::fill(&mut b).map_err(|e| anyhow::anyhow!("no random numbers: {e}"))?;
    Ok(b.iter().map(|v| format!("{v:02x}")).collect())
}

/// Six digits are short enough to enter with a controller, twelve are too many to be guessed.
pub(crate) fn new_code(digits: usize) -> Result<String> {
    let n = u64::from_str_radix(&random_hex(8)?, 16)?;
    Ok(format!("{:0digits$}", n % 10u64.pow(digits as u32)))
}

/// For whoever started the server. A closed output must not stop it, as println! would.
pub(super) fn say(text: &str) {
    let _ = writeln!(std::io::stdout(), "{text}");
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
    /// Creates the folders and starts the worker.
    pub fn start(data: PathBuf, token: String, backends: Vec<Arc<dyn Backend>>) -> Result<Shared> {
        Self::open(data, token, None, Limits::default(), Worker::start(backends), Arc::default())
    }

    /// For one of several people. Their keys are in access.rs, so there is none for all.
    pub(super) fn of_person(
        data: PathBuf,
        name: &str,
        limits: Limits,
        worker: Arc<Worker>,
        meetings: Arc<Meetings>,
    ) -> Result<Shared> {
        let app = Self::open(data, String::new(), Some(name.into()), limits, worker, meetings)?;
        app.print_notes();
        app.measure();
        Ok(app)
    }

    fn open(
        data: PathBuf,
        token: String,
        name: Option<String>,
        limits: Limits,
        worker: Arc<Worker>,
        meetings: Arc<Meetings>,
    ) -> Result<Shared> {
        std::fs::create_dir_all(recording_folder(&data))?;
        std::fs::create_dir_all(scan_folder(&data))?;
        let settings = std::fs::read(data.join("settings.json")).ok().and_then(|b| serde_json::from_slice(&b).ok());
        Ok(Arc::new(App {
            data,
            name,
            limits,
            used: AtomicU64::new(0),
            placing: Mutex::default(),
            token,
            code: Mutex::new((new_code(SHORT_CODE)?, 0)),
            worker,
            jobs: Mutex::default(),
            uploads: Mutex::default(),
            contact: Mutex::default(),
            cable: Mutex::default(),
            settings: Mutex::new(settings.unwrap_or_default()),
            log: Mutex::default(),
            print: AtomicBool::new(false),
            meetings,
            door: Mutex::default(),
        }))
    }

    /// Takes the same time wherever the difference is.
    pub(super) fn is_key(&self, given: &str) -> bool {
        !self.token.is_empty() && super::same(given, &self.token)
    }

    pub(super) fn backends(&self) -> &[Arc<dyn Backend>] {
        &self.worker.backends
    }

    /// Exchanges the pairing code for the key. A handful of wrong guesses invalidates the code.
    pub(super) fn pair(&self, given: &str, from: Option<IpAddr>) -> Result<String, Fail> {
        let mut code = self.code.lock().unwrap();
        self.seen(from, given == code.0);
        if given == code.0 {
            code.1 = 0;
            return Ok(self.token.clone());
        }
        code.1 += 1;
        self.note("Wrong pairing code entered");
        if code.1 >= 5 {
            *code = (new_code(SHORT_CODE)?, 0);
            say(&format!("Too many wrong attempts. New pairing code: {}", code.0));
            self.note("Too many wrong attempts, a new code applies");
        }
        Err(Fail(StatusCode::UNAUTHORIZED, "wrong pairing code".into()))
    }

    /// Looks up how much is stored, where that matters.
    pub(super) fn measure(&self) {
        if self.limits.room.is_some() {
            let all = [recording_folder(&self.data), scan_folder(&self.data)];
            self.used.store(all.iter().map(|d| size_of(d)).sum(), Ordering::Relaxed);
        }
    }

    /// Takes some of the space of this person, before anything is written, so that it also counts for what comes at the same time.
    /// Refuses what does not fit any more.
    pub(super) fn take_room(&self, bytes: u64) -> Result<(), Fail> {
        let room = self.limits.room.unwrap_or(u64::MAX);
        let fits = |used: u64| used.checked_add(bytes).filter(|n| *n <= room);
        self.used.try_update(Ordering::Relaxed, Ordering::Relaxed, fits).map(drop).map_err(|_| {
            let text = "GB on this server are full, delete scans or recordings that you do not need";
            Fail(StatusCode::INSUFFICIENT_STORAGE, format!("your {:.0} {text}", room as f64 / 1e9))
        })
    }

    fn give_room(&self, bytes: u64) {
        let _ = self.used.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| Some(n.saturating_sub(bytes)));
    }

    /// Keeps a file of a recording, all of it or nothing. Blocks, so that it also gets to its end if the device hangs up.
    pub(super) fn store(&self, id: &str, file: &str, data: &[u8]) -> Result<(), Fail> {
        let (dir, bytes) = (self.recording(id), data.len() as u64);
        self.take_room(bytes)?;
        let part = dir.join(format!("upload-{}.part", random_hex(8)?));
        let place = || {
            std::fs::write(&part, data)?;
            let _one = self.placing.lock().unwrap();
            let before = std::fs::metadata(dir.join(file)).ok().map(|m| m.len());
            std::fs::rename(&part, dir.join(file)).map(|_| before)
        };
        match place() {
            Ok(before) => {
                self.give_room(before.unwrap_or(0));
                self.count_upload(id, file, bytes, before.is_some());
                Ok(())
            }
            Err(e) => {
                let _ = std::fs::remove_file(&part);
                self.give_room(bytes);
                Err(e.into())
            }
        }
    }

    /// Whether the worker is busy with something of this person right now.
    pub(super) fn is_working(&self) -> bool {
        self.jobs.lock().unwrap().values().any(|e| e.view.status.state == JobState::Running)
    }

    pub(super) fn is_computing(&self, id: &str) -> bool {
        self.jobs.lock().unwrap().get(id).is_some_and(|e| e.view.status.state.is_open())
    }

    pub(super) fn scans(&self) -> Result<Vec<ScanInfo>> {
        scans(&self.data)
    }

    pub(super) fn status(&self, id: &str) -> Option<JobStatus> {
        self.jobs.lock().unwrap().get(id).map(|e| e.view.status.clone())
    }

    /// A recording that was thrown away, with what was worked out from it.
    pub(super) fn drop_recording(&self, id: &str) -> Result<()> {
        std::fs::remove_dir_all(self.recording(id))?;
        let _ = std::fs::remove_dir_all(self.data.join("work").join(id));
        self.uploads.lock().unwrap().remove(id);
        self.measure();
        self.note("Recording discarded on the headset");
        Ok(())
    }

    pub(super) fn drop_scan(&self, id: &str) -> Result<()> {
        std::fs::remove_file(self.scan(id))?;
        self.measure();
        self.note("Scan deleted from a device");
        Ok(())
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
        self.limits.effort.unwrap_or(s.custom.unwrap_or(s.quality.effort()))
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
            let who = self.name.as_ref().map(|n| format!("{n}: ")).unwrap_or_default();
            say(&format!("{who}{text}"));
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

    pub(super) fn seen(&self, from: Option<IpAddr>, paired: bool) {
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

    pub(super) fn cancel_all(&self) {
        let ids: Vec<String> = self.jobs.lock().unwrap().keys().cloned().collect();
        ids.iter().for_each(|id| {
            self.cancel(id);
        });
    }

    /// Cancels everything and waits briefly, so no compute process outlives the program.
    pub fn stop(&self) {
        self.cancel_all();
        let end = Instant::now() + Duration::from_secs(3);
        while Instant::now() < end && self.is_working() {
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    pub(super) fn begin_upload(&self, id: &str, total: Option<u32>, live: bool) {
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

    pub(super) fn recording(&self, id: &str) -> PathBuf {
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

    pub(super) fn enqueue(self: &Arc<Self>, id: String, r: StartRequest) -> Result<JobStatus, Fail> {
        super::check_id(&id)?;
        if !self.recording(&id).join("frames.jsonl").is_file() {
            return Err(missing("the recording is unknown or not fully uploaded"));
        }
        let effort = self.effort();
        let (max_splats, steps) = (r.max_splats.unwrap_or(effort.max_splats), r.steps.unwrap_or(effort.steps));
        if !(1_000..=20_000_000).contains(&max_splats) || !(1..=200_000).contains(&steps) {
            return Err(bad("max_splats or steps out of range"));
        }
        let most = self.limits.effort.unwrap_or(Effort { max_splats, steps });
        let (max_splats, steps) = (max_splats.min(most.max_splats), steps.min(most.steps));
        let backend = self.worker.backends.iter().find(|b| b.id() == r.backend).cloned().ok_or_else(|| bad("unknown backend"))?;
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
        let (app, who, fixer) = (Arc::downgrade(self), self.data.clone(), self.fixer());
        self.worker.add(Queued { app, who, id, backend, max_splats, steps, fixer, cancel })?;
        Ok(status)
    }

    /// Computes a recording without the headset, with the same choice as there: the preview is always possible,
    /// anything else that works on this PC is better. Takes a moment, as the programs are asked first.
    pub fn compute(self: &Arc<Self>, id: &str) -> Result<()> {
        let better = self.worker.backends.iter().find(|b| b.id() != "preview" && b.probe().is_ok());
        let backend = better.map_or("preview", |b| b.id()).to_string();
        let r = StartRequest { backend, max_splats: None, steps: None };
        self.enqueue(id.into(), r).map(drop).map_err(|e| anyhow::anyhow!(e.1))
    }

    pub(super) fn work(self: &Arc<Self>, q: Queued) {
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
        if self.name.is_some() {
            // As large as the recording, and nobody can look into it on a server.
            let _ = std::fs::remove_dir_all(&job.work_dir);
        }
        self.measure();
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
            // Without a window nothing else tells why.
            let why = if self.name.is_some() && s.state == JobState::Failed { format!(", {}", s.message) } else { String::new() };
            self.note(format!("{what}: {}{why}", v.title));
        });
    }
}

#[derive(Deserialize)]
pub(super) struct StartRequest {
    pub backend: String,
    /// Without these the quality chosen in the window applies.
    pub max_splats: Option<u32>,
    pub steps: Option<u32>,
}

/// Of all files in a folder.
pub fn size_of(folder: &Path) -> u64 {
    let entries = std::fs::read_dir(folder).into_iter().flatten().flatten();
    entries
        .filter_map(|e| Some((e.path(), e.metadata().ok()?)))
        .map(|(path, m)| if m.is_dir() { size_of(&path) } else { m.len() })
        .sum()
}

pub(crate) fn is_id(id: &str) -> bool {
    id.len() == 16 && id.bytes().all(|b| b.is_ascii_hexdigit())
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
        if path.extension().is_none_or(|x| x != "holo") || !is_id(&id) {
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
