//! Window that runs the server and shows what it is doing right now.

use crate::backend;
use crate::fixer::{self, Fixer};
use crate::server::lan::{self, Lan};
use crate::server::phone_page::Door;
use crate::server::usb::{self, Cable};
use crate::raw::{self, RecordingInfo};
use crate::server::{self, App, JobState, JobView, Quality, ScanInfo, Snapshot, Upload};
use anyhow::Result;
use eframe::egui::{
    self, pos2, vec2, Align, Color32, FontData, FontDefinitions, FontFamily, FontId, Frame, Id, Label, Layout,
    Rect, RichText, ScrollArea, Sense, Stroke, TextStyle, Ui, Vec2, ViewportCommand,
};
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

const BACK: Color32 = Color32::from_rgb(14, 17, 22);
const CARD: Color32 = Color32::from_rgb(24, 28, 35);
const LINE: Color32 = Color32::from_rgb(42, 48, 58);
const TEXT: Color32 = Color32::from_rgb(233, 237, 242);
const WEAK: Color32 = Color32::from_rgb(154, 164, 178);
const ACCENT: Color32 = Color32::from_rgb(84, 208, 180);
const ALERT: Color32 = Color32::from_rgb(244, 128, 128);

const GAP: f32 = 14.0;
/// Without new data for this long, an upload counts as stuck.
const STUCK: Duration = Duration::from_secs(10);
/// A stuck upload or a finished job no longer describes the present after this time.
const OLD: Duration = Duration::from_secs(300);
const LOADING_FIXER: &str = "Loading NVIDIA Fixer";

pub struct Options {
    pub backends: Option<PathBuf>,
    pub data: PathBuf,
    pub bind: IpAddr,
    pub port: u16,
    pub viewer: PathBuf,
    pub godot: PathBuf,
    pub size: [f32; 2],
    /// Writes a picture of the window here whenever the file does not exist.
    pub shot: Option<PathBuf>,
}

/// Opened by double click, the program gets a console window of its own. A copy without one takes
/// over; unlike after `FreeConsole`, programs it starts do not open console windows either.
#[cfg(windows)]
pub fn leave_console() -> Result<bool> {
    let mut ids = [0u32; 2];
    // SAFETY: the buffer is as long as stated.
    if unsafe { windows_sys::Win32::System::Console::GetConsoleProcessList(ids.as_mut_ptr(), 2) } != 1 {
        return Ok(false); // the console belongs to a shell
    }
    let mut args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.is_empty() {
        args.push("ui".into());
    }
    let mut cmd = Command::new(std::env::current_exe()?);
    cmd.args(args).arg("--detached");
    crate::hide_console(&mut cmd);
    cmd.spawn()?;
    Ok(true)
}

#[cfg(not(windows))]
pub fn leave_console() -> Result<bool> {
    Ok(false)
}

/// Opens the window and returns when it is closed.
pub fn run(opt: Options) -> Result<()> {
    let runtime = tokio::runtime::Runtime::new()?;
    let viewport = egui::ViewportBuilder::default()
        .with_title("HoloFlat")
        .with_icon(icon())
        .with_inner_size(opt.size)
        .with_min_inner_size([720.0, 480.0])
        .with_active(opt.shot.is_none());
    let native = eframe::NativeOptions { viewport, renderer: eframe::Renderer::Glow, ..Default::default() };
    eframe::run_native(
        "HoloFlat",
        native,
        Box::new(|cc| {
            style(&cc.egui_ctx);
            let polled = Arc::<Mutex<Polled>>::default();
            let (target, data, bind) = (polled.clone(), opt.data.clone(), opt.bind);
            std::thread::spawn(move || poll(&target, &data, bind));
            let server = start(&runtime, &opt);
            Ok(Box::new(Window { opt, runtime, server, polled, hidden_error: None, ask_close: false, ask_fixer: false, address: 0, removing: false, tab: Tab::Scans, message: Default::default(), transfer: Default::default() }))
        }),
    )
    .map_err(|e| anyhow::anyhow!("Cannot open the window: {e}"))
}

fn start(runtime: &tokio::runtime::Runtime, opt: &Options) -> Result<Arc<App>> {
    let listener = runtime.block_on(server::listen(opt.bind, opt.port))?;
    let app = App::start(opt.data.clone(), server::load_token(&opt.data)?, backend::load(opt.backends.as_deref())?)?;
    let shared = app.clone();
    runtime.spawn(async move {
        if let Err(e) = server::serve(shared.clone(), listener, std::future::pending()).await {
            shared.note(format!("Server stopped: {e:#}"));
        }
    });
    if opt.port == server::DEFAULT_PORT {
        usb::watch(&app, opt.port);
    }
    app.note("Server started");
    Ok(app)
}

// ---- values from outside the server ----

#[derive(Clone, Default)]
struct Polled {
    gpu: Option<Gpu>,
    fixer: Option<fixer::State>,
    lan: Lan,
    scans: Vec<ScanInfo>,
    recordings: Vec<RecordingInfo>,
}

/// When something in the folder with the photos from a phone changed.
fn phone_changed(recording: &Path) -> Option<SystemTime> {
    std::fs::metadata(crate::phone::folder(recording)).and_then(|m| m.modified()).ok()
}

#[derive(Clone)]
struct Gpu {
    name: String,
    load: f32,
    used_mib: f32,
    total_mib: f32,
}

fn poll(target: &Mutex<Polled>, data: &Path, bind: IpAddr) {
    let mut changed = None;
    let mut arrived = vec![];
    let mut n = 0u64;
    loop {
        let gpu = gpu();
        target.lock().unwrap().gpu = gpu;
        if n.is_multiple_of(10) {
            let lan = lan::reachable(bind);
            target.lock().unwrap().lan = lan;
            let fixer = Fixer::default().state();
            target.lock().unwrap().fixer = Some(fixer);
        }
        // Reading every scan is only worth it when the folder has changed. A copy into the folder
        // changes it before the file is complete, hence the second look.
        let now = std::fs::metadata(server::scan_folder(data)).and_then(|m| m.modified()).ok();
        if now != changed || n.is_multiple_of(30) {
            changed = now;
            let scans = server::scans(data).unwrap_or_default();
            target.lock().unwrap().scans = scans;
        }
        let now: Vec<_> = raw::complete(data).into_iter().map(|(dir, at)| (phone_changed(&dir), dir, at)).collect();
        if now != arrived {
            arrived = now;
            let recordings = raw::list(data);
            target.lock().unwrap().recordings = recordings;
        }
        n += 1;
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn gpu() -> Option<Gpu> {
    let mut cmd = Command::new("nvidia-smi");
    cmd.args(["--query-gpu=name,utilization.gpu,memory.used,memory.total", "--format=csv,noheader,nounits"]);
    crate::hide_console(&mut cmd);
    let out = String::from_utf8(cmd.output().ok()?.stdout).ok()?;
    let mut f = out.lines().next()?.split(", ");
    let name = f.next()?.trim_start_matches("NVIDIA ").to_string();
    let mut number = || f.next()?.trim().parse::<f32>().ok();
    Some(Gpu { name, load: number()?, used_mib: number()?, total_mib: number()? })
}

// ---- window ----

#[derive(Clone, Copy, PartialEq)]
enum Tab {
    Scans,
    Recordings,
}

/// Export, import or other work on files that is running. Without a text the person is still choosing the file.
#[derive(Clone, Default)]
struct Transfer {
    text: String,
    part: f32,
    cancel: Arc<AtomicBool>,
}

struct Window {
    opt: Options,
    runtime: tokio::runtime::Runtime,
    server: Result<Arc<App>>,
    polled: Arc<Mutex<Polled>>,
    /// End of the failed job whose message was dismissed.
    hidden_error: Option<Instant>,
    ask_close: bool,
    ask_fixer: bool,
    /// Which address of this PC the code for the phone contains.
    address: usize,
    /// Asked whether the photos from the phone shall go.
    removing: bool,
    tab: Tab,
    /// How the last thing went that was started below the tabs.
    message: Arc<Mutex<Option<(Color32, String)>>>,
    transfer: Arc<Mutex<Option<Transfer>>>,
}

impl eframe::App for Window {
    fn ui(&mut self, ui: &mut Ui, _: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        let snap = self.server.as_ref().ok().map(|app| app.snapshot());
        let polled = self.polled.lock().unwrap().clone();
        let computing = snap.as_ref().is_some_and(|s| s.jobs.iter().any(|j| j.status.state.is_open()));
        let receiving = snap.as_ref().and_then(upload).is_some_and(|u| u.last.elapsed() < STUCK);

        Frame::new().fill(BACK).inner_margin(20.0).show(ui, |ui| {
            ui.take_available_space();
            self.headline(ui, snap.as_ref());
            ui.add_space(16.0);
            let height = ui.available_height() - 1.0;
            ScrollArea::vertical().auto_shrink(false).show(ui, |ui| {
                let bottom = ui.cursor().top() + height;
                // In a low window the right column has no room left for the log.
                let low = height < 500.0 && snap.is_some();
                let (all, right) = (ui.available_width(), 300.0);
                ui.horizontal_top(|ui| {
                    ui.spacing_mut().item_spacing.x = GAP;
                    column(ui, all - right - GAP, |ui| {
                        if let Some(s) = &snap {
                            self.activity(ui, s);
                        }
                        self.library(ui, &polled, snap.as_ref(), if low { bottom - 130.0 } else { bottom });
                        if let Some(s) = snap.as_ref().filter(|_| low) {
                            log(ui, s, bottom);
                        }
                    });
                    column(ui, right, |ui| {
                        if let Some(s) = &snap {
                            connection(ui, s, &polled.lan, self.opt.port);
                            if !s.meetings.is_empty() {
                                meetings(ui, s);
                            }
                        }
                        if let Ok(app) = &self.server {
                            let loading = self.transfer.lock().unwrap().as_ref().is_some_and(|t| t.text == LOADING_FIXER);
                            quality(ui, app, |ui| self.ask_fixer |= fixer_switch(ui, app, polled.fixer.as_ref(), loading));
                        }
                        if let Some(g) = &polled.gpu {
                            gpu_card(ui, g);
                        }
                        if let Some(s) = snap.as_ref().filter(|_| !low) {
                            log(ui, s, bottom);
                        }
                    });
                });
            });
        });

        if ctx.input(|i| i.viewport().close_requested()) && computing && !self.ask_close {
            ctx.send_viewport_cmd(ViewportCommand::CancelClose);
            self.ask_close = true;
        }
        if self.ask_close {
            self.close_dialog(&ctx, computing);
        }
        if self.ask_fixer {
            self.fixer_dialog(&ctx);
        }
        let door = self.server.as_ref().ok().and_then(|app| app.door());
        if let Some(door) = &door {
            self.phone_dialog(&ctx, door, &polled, snap.as_ref());
        }
        // The GPU is busy computing, so draw no more often than the numbers change.
        ctx.request_repaint_after(Duration::from_millis(if computing || receiving || door.is_some() { 400 } else { 1000 }));
        self.shoot(&ctx);
    }

    fn on_exit(&mut self, _: Option<&eframe::glow::Context>) {
        if let Some(t) = &*self.transfer.lock().unwrap() {
            t.cancel.store(true, Ordering::Relaxed);
        }
        // It still removes what is only half there.
        let end = Instant::now() + Duration::from_secs(3);
        while Instant::now() < end && self.transfer.lock().unwrap().as_ref().is_some_and(|t| !t.text.is_empty()) {
            std::thread::sleep(Duration::from_millis(20));
        }
        if let Ok(app) = &self.server {
            app.stop();
        }
    }
}

impl Window {
    fn headline(&mut self, ui: &mut Ui, snap: Option<&Snapshot>) {
        let (color, title, detail) = match (snap, &self.server) {
            (Some(s), _) => state(s, self.hidden_error),
            (None, Err(e)) => (ALERT, "The server is not running".into(), format!("{e:#}")),
            (None, Ok(_)) => return,
        };
        ui.horizontal(|ui| {
            let (rect, _) = ui.allocate_exact_size(vec2(14.0, 32.0), Sense::hover());
            ui.painter().circle_filled(rect.center(), 6.0, color);
            ui.add(Label::new(strong(title, 25.0)).truncate());
        });
        ui.add_space(2.0);
        ui.add(Label::new(RichText::new(detail).color(WEAK)).wrap());
        if snap.is_none() {
            ui.add_space(8.0);
            if accent_button(ui, "Try again").clicked() {
                self.server = start(&self.runtime, &self.opt);
            }
        }
    }

    fn activity(&mut self, ui: &mut Ui, s: &Snapshot) {
        let Ok(app) = &self.server else { return };
        card(ui, "Now", |_| {}, |ui| {
            let (up, running) = (upload(s), s.jobs.iter().find(|j| j.status.state == JobState::Running));
            if let Some(u) = up {
                upload_row(ui, u);
            }
            if let Some(j) = running {
                if up.is_some() {
                    ui.add_space(14.0);
                }
                if job_row(ui, j) {
                    app.cancel(&j.id);
                }
            }
            let failed = s.jobs.iter().filter(|j| j.status.state == JobState::Failed).max_by_key(|j| j.ended);
            let failed = failed.filter(|j| j.ended != self.hidden_error);
            let ended = last_ended(s).filter(|j| j.status.state == JobState::Done);
            if up.is_none() && running.is_none() {
                match ended {
                    Some(j) => {
                        ui.add(Label::new(strong(&j.title, 15.0)).truncate());
                        let time = j.started.zip(j.ended).map_or(String::new(), |(a, b)| format!(" in {}", span(b - a)));
                        ui.label(RichText::new(format!("Computed{time}")).color(WEAK));
                    }
                    None if failed.is_none() => {
                        ui.label(RichText::new("Nothing is running. Record a room with the headset and send it to this PC.").color(WEAK));
                    }
                    None => {}
                }
            }
            for j in s.jobs.iter().filter(|j| j.status.state == JobState::Queued) {
                ui.add_space(10.0);
                row(ui, |ui| button(ui, "Remove").clicked().then(|| app.cancel(&j.id)), |ui| {
                    ui.add(Label::new(format!("Waiting: {}", j.title)).truncate());
                });
            }
            if let Some(j) = failed {
                ui.add_space(12.0);
                Frame::new().fill(ALERT.gamma_multiply(0.10)).corner_radius(10).inner_margin(12.0).show(ui, |ui| {
                    row(ui, |ui| button(ui, "Dismiss").clicked().then(|| self.hidden_error = j.ended), |ui| {
                        ui.add(Label::new(strong(format!("Failed: {}", j.title), 14.0).color(ALERT)).truncate());
                    });
                    ScrollArea::vertical().id_salt("error").max_height(110.0).auto_shrink([false, true]).show(ui, |ui| {
                        ui.add(Label::new(RichText::new(&j.status.message).size(13.0)).wrap());
                    });
                });
            }
        });
    }

    /// Finished scans, or the recordings they are made from.
    fn library(&mut self, ui: &mut Ui, polled: &Polled, snap: Option<&Snapshot>, bottom: f32) {
        let now = self.tab;
        let transfer = self.transfer.lock().unwrap().clone();
        let mut chosen = now;
        let tabs = |ui: &mut Ui| {
            for (tab, name) in [(Tab::Scans, "Finished scans"), (Tab::Recordings, "Recordings")] {
                if tab_button(ui, name, tab == now).clicked() {
                    chosen = tab;
                }
                ui.add_space(8.0);
            }
        };
        let corner = |ui: &mut Ui| match now {
            Tab::Scans => {
                if button(ui, "Open folder").clicked() {
                    self.open_folder();
                }
                ui.add_enabled_ui(transfer.is_none(), |ui| {
                    let what = "Adds versions with fewer splats to large scans, so that a headset can show them well, and corrects the \
                                height of the floor on stairs. Nothing is computed again.";
                    if !polled.scans.is_empty() && button(ui, "Optimize all").on_hover_text(what).clicked() {
                        self.optimize(&polled.scans);
                    }
                });
            }
            Tab::Recordings => {
                ui.add_enabled_ui(transfer.is_none(), |ui| {
                    if !polled.recordings.is_empty() && button(ui, "Export all").clicked() {
                        self.export(&polled.recordings);
                    }
                    if self.server.is_ok() && button(ui, "Import").clicked() {
                        self.import();
                    }
                });
            }
        };
        card_with(ui, tabs, corner, |ui| {
            if let Some(t) = transfer.as_ref().filter(|t| !t.text.is_empty()) {
                let stop = |ui: &mut Ui| button(ui, "Cancel").clicked().then(|| t.cancel.store(true, Ordering::Relaxed));
                row(ui, stop, |ui| ui.add(Label::new(format!("{}{}", t.text, share(", ", t.part))).truncate()));
                bar(ui, t.part);
                ui.add_space(4.0);
            } else if let Some((color, text)) = &*self.message.lock().unwrap() {
                ui.add(Label::new(RichText::new(text).color(*color)).wrap());
            }
            ui.add_space(4.0);
            match now {
                Tab::Scans => {
                    if polled.scans.is_empty() {
                        ui.label(RichText::new("None yet. Finished rooms appear here and in the headset.").color(WEAK));
                    }
                    lines(ui, bottom, "scans", &polled.scans, |ui, s| {
                        let detail = format!("{}  ·  {}  ·  {} splats", date(s.created_unix), size(s.bytes), thousands(s.splat_count));
                        row(ui, |ui| if accent_button(ui, "View").clicked() { self.view(&s.id) }, |ui| entry(ui, &s.title, &detail));
                    });
                }
                Tab::Recordings => {
                    if polled.recordings.is_empty() {
                        ui.label(RichText::new("None yet. Record a room with the headset, or import a .holoraw file from another PC.").color(WEAK));
                    }
                    lines(ui, bottom, "recordings", &polled.recordings, |ui, r| {
                        let done = polled.scans.iter().any(|s| s.id == r.id);
                        let state = snap.and_then(|s| s.jobs.iter().find(|j| j.id == r.id)).map(|j| j.status.state);
                        let note = match state {
                            Some(JobState::Running) => "computing",
                            Some(JobState::Queued) => "waiting for its turn",
                            _ if done => "computed",
                            _ => "not computed yet",
                        };
                        let phone = if r.phone > 0 { format!(" + {} from a phone", r.phone) } else { String::new() };
                        let detail = format!("{} photos{phone}  ·  {}  ·  {note}", thousands(r.photos as u64), size(r.bytes));
                        let buttons = |ui: &mut Ui| {
                            ui.add_enabled_ui(snap.is_some() && !state.is_some_and(JobState::is_open), |ui| {
                                let compute = if done { button(ui, "Compute again") } else { accent_button(ui, "Compute") };
                                if compute.clicked() {
                                    self.compute(&r.id);
                                }
                            });
                            ui.add_enabled_ui(transfer.is_none(), |ui| {
                                if button(ui, "Export").clicked() {
                                    self.export(std::slice::from_ref(r));
                                }
                            });
                            let what = "Add photos from a phone for places that are blurred in the scan";
                            if self.server.is_ok() && button(ui, "Add photos").on_hover_text(what).clicked() {
                                self.add_photos(&r.id);
                            }
                        };
                        row(ui, buttons, |ui| entry(ui, &r.title, &detail));
                    });
                }
            }
        });
        if chosen != now {
            self.tab = chosen;
            *self.message.lock().unwrap() = None;
        }
    }

    fn open_folder(&self) {
        let folder = server::scan_folder(&self.opt.data);
        let result = std::path::absolute(&folder).and_then(|f| Command::new("explorer").arg(f).spawn());
        *self.message.lock().unwrap() = result.err().map(|e| (ALERT, format!("Cannot open the folder: {e}")));
    }

    fn compute(&self, id: &str) {
        let Ok(app) = &self.server else { return };
        let (app, id, message) = (app.clone(), id.to_string(), self.message.clone());
        *message.lock().unwrap() = None;
        std::thread::spawn(move || {
            if let Err(e) = app.compute(&id) {
                *message.lock().unwrap() = Some((ALERT, format!("Cannot compute the recording: {e:#}")));
            }
        });
    }

    fn add_photos(&self, id: &str) {
        let Ok(app) = &self.server else { return };
        *self.message.lock().unwrap() =
            app.open_door(id).err().map(|e| (ALERT, format!("Cannot take photos from a phone: {e:#}")));
    }

    /// Asks for a file with `choose`, then runs `work` with it. One at a time.
    fn transfer(
        &self,
        text: String,
        choose: impl FnOnce() -> Option<PathBuf> + Send + 'static,
        work: impl FnOnce(&Path, raw::Watch) -> Result<(Color32, String)> + Send + 'static,
    ) {
        let (slot, message) = (self.transfer.clone(), self.message.clone());
        let mut now = slot.lock().unwrap();
        if now.is_some() {
            return;
        }
        let cancel = Arc::<AtomicBool>::default();
        *now = Some(Transfer { cancel: cancel.clone(), ..Default::default() });
        drop(now);
        *message.lock().unwrap() = None;
        let app = self.server.as_ref().ok().cloned();
        std::thread::spawn(move || {
            if let Some(file) = choose() {
                let show = |part: f32| *slot.lock().unwrap() = Some(Transfer { text: text.clone(), part, cancel: cancel.clone() });
                show(0.0);
                let (color, said) = match work(&file, &raw::until(&cancel, show)) {
                    Ok(said) => said,
                    Err(_) if cancel.load(Ordering::Relaxed) => (WEAK, "Cancelled".into()),
                    Err(e) => (ALERT, format!("{text} failed: {e:#}")),
                };
                if let Some(app) = app {
                    app.note(&said);
                }
                *message.lock().unwrap() = Some((color, said));
            }
            *slot.lock().unwrap() = None;
        });
    }

    fn export(&self, list: &[RecordingInfo]) {
        let ids: Vec<String> = list.iter().map(|r| r.id.clone()).collect();
        let name = match list {
            [one] => file_name(&one.title),
            _ => format!("HoloFlat {}", chrono::Local::now().format("%Y-%m-%d")),
        };
        let data = self.opt.data.clone();
        let choose = move || {
            let dialog = file_dialog().set_title("Export recordings").set_file_name(format!("{name}.{}", raw::EXTENSION));
            dialog.save_file().map(|f| if f.extension().is_some() { f } else { f.with_extension(raw::EXTENSION) })
        };
        self.transfer(format!("Exporting {}", raw::count(ids.len())), choose, move |file, watch| {
            let bytes = raw::export(&data, &ids, file, watch)?;
            Ok((ACCENT, format!("{} exported to {} ({})", raw::count(ids.len()), file.display(), size(bytes))))
        });
    }

    fn import(&self) {
        let data = self.opt.data.clone();
        let choose = || file_dialog().set_title("Import recordings").pick_file();
        self.transfer("Importing recordings".into(), choose, move |file, watch| {
            let result = raw::import(&data, file, watch)?;
            Ok((if result.broken.is_empty() { ACCENT } else { ALERT }, result.to_string()))
        });
    }

    fn optimize(&self, list: &[ScanInfo]) {
        let folder = server::scan_folder(&self.opt.data);
        let files: Vec<PathBuf> = list.iter().map(|s| folder.join(format!("{}.holo", s.id))).collect();
        let data = self.opt.data.clone();
        self.transfer("Optimizing the scans".into(), || Some(PathBuf::new()), move |_, watch| {
            let result = crate::optimize_all(&data, &files, false, watch)?;
            Ok((if result.broken.is_empty() { ACCENT } else { ALERT }, result.to_string()))
        });
    }

    fn view(&self, id: &str) {
        let file = server::scan_folder(&self.opt.data).join(format!("{id}.holo"));
        let (data, viewer, godot) = (self.opt.data.clone(), self.opt.viewer.clone(), self.opt.godot.clone());
        let message = self.message.clone();
        *message.lock().unwrap() = None;
        std::thread::spawn(move || {
            if let Err(e) = crate::view(Some(&file), &data, &viewer, &godot) {
                *message.lock().unwrap() = Some((ALERT, format!("Cannot show the scan: {e:#}")));
            }
        });
    }

    fn close_dialog(&mut self, ctx: &egui::Context, computing: bool) {
        let frame = Frame::new().fill(CARD).stroke(Stroke::new(1.0, LINE)).corner_radius(14).inner_margin(22.0);
        let dialog = egui::Modal::new(Id::unique("close")).frame(frame).show(ctx, |ui| {
            ui.set_width(380.0);
            ui.label(strong("Still computing", 18.0));
            ui.add_space(4.0);
            ui.label(RichText::new("If you quit HoloFlat now, this computation is lost. The recording is kept.").color(WEAK));
            ui.add_space(14.0);
            ui.horizontal(|ui| {
                let stay = accent_button(ui, "Keep computing").clicked();
                (stay, button(ui, "Cancel and quit").clicked())
            })
            .inner
        });
        let (stay, quit) = dialog.inner;
        if quit {
            ctx.send_viewport_cmd(ViewportCommand::Close);
        } else if stay || !computing || dialog.should_close() {
            self.ask_close = false;
        }
    }

    fn fixer_dialog(&mut self, ctx: &egui::Context) {
        let frame = Frame::new().fill(CARD).stroke(Stroke::new(1.0, LINE)).corner_radius(14).inner_margin(22.0);
        let dialog = egui::Modal::new(Id::unique("fixer")).frame(frame).show(ctx, |ui| {
            ui.set_width(400.0);
            ui.label(strong("Load NVIDIA Fixer?", 18.0));
            ui.add_space(4.0);
            let text = "About 8 GB from NVIDIA, PyTorch and GitHub, and 9 GB on the disk. The viewer uses the same files. The first \
                        minutes show little progress. New scans take longer with it.";
            ui.label(RichText::new(text).color(WEAK));
            ui.add_space(14.0);
            ui.horizontal(|ui| {
                let load = accent_button(ui, "Load").clicked();
                (load, button(ui, "Not now").clicked())
            })
            .inner
        });
        let (load, later) = dialog.inner;
        if load {
            self.load_fixer();
        }
        self.ask_fixer = !(load || later || dialog.should_close());
    }

    /// Shows the code that opens the page for photos on a phone. It is only good while this is open.
    fn phone_dialog(&mut self, ctx: &egui::Context, door: &Door, polled: &Polled, snap: Option<&Snapshot>) {
        let there = polled.recordings.iter().find(|r| r.id == door.id).map_or(0, |r| r.phone);
        let computing = snap.is_some_and(|s| s.jobs.iter().any(|j| j.id == door.id && j.status.state.is_open()));
        let compute = if polled.scans.iter().any(|s| s.id == door.id) { "Compute again" } else { "Compute" };
        let addresses = &polled.lan.main;
        let frame = Frame::new().fill(CARD).stroke(Stroke::new(1.0, LINE)).corner_radius(14).inner_margin(22.0);
        let dialog = egui::Modal::new(Id::unique("phone")).frame(frame).show(ctx, |ui| {
            ui.set_width(400.0);
            ui.add(Label::new(strong(format!("Photos for “{}”", short(&door.title, 30)), 18.0)).truncate());
            ui.add_space(4.0);
            match addresses.get(self.address % addresses.len().max(1)) {
                Some(ip) => {
                    ui.label(RichText::new("Scan this with the camera of a phone that is in the same Wi-Fi.").color(WEAK));
                    ui.add_space(8.0);
                    let page = format!("http://{}/phone", std::net::SocketAddr::new(*ip, self.opt.port));
                    ui.vertical_centered(|ui| qr_code(ui, &format!("{page}#{}", door.key), 230.0));
                    ui.add_space(6.0);
                    let other = |ui: &mut Ui| addresses.len() > 1 && button(ui, "Other address").clicked();
                    if row(ui, other, |ui| ui.add(Label::new(RichText::new(&page).size(12.5).color(WEAK)).truncate())) {
                        self.address += 1;
                    }
                }
                None => drop(ui.label(RichText::new("This PC is in no network that a phone could reach.").color(ALERT))),
            }
            ui.add_space(6.0);
            let text = match (door.received, door.used) {
                (0, None) if there == 0 => "No photos from a phone yet".into(),
                (0, None) => format!("{there} photos from a phone so far"),
                (0, Some(_)) => "Phone connected, choose the photos there".into(),
                (n, _) => format!("{n} received, {there} from a phone in all"),
            };
            ui.label(strong(text, 15.0).color(if door.used.is_some() { ACCENT } else { TEXT }));
            hint(ui, "20 to 100 photos of what looks blurred, in the same light as the scan and with some surroundings in the \
                      picture. They count when the room is computed again.");
            ui.add_space(12.0);
            ui.horizontal(|ui| {
                let compute = there > 0 && !computing && accent_button(ui, compute).clicked();
                let close = button(ui, "Close").clicked();
                let ask = if self.removing { "Really remove all?" } else { "Remove photos" };
                (compute, close, there > 0 && !computing && button(ui, ask).clicked())
            })
            .inner
        });
        let (compute, close, remove) = dialog.inner;
        let Ok(app) = &self.server else { return };
        if remove && self.removing {
            let failed = app.remove_phone_photos(&door.id).err();
            *self.message.lock().unwrap() = failed.map(|e| (ALERT, format!("Cannot remove the photos: {e:#}")));
        }
        self.removing = if remove { !self.removing } else { self.removing };
        if compute || close || dialog.should_close() {
            self.removing = false;
            app.close_door();
        }
        if compute {
            self.compute(&door.id);
        }
    }

    fn load_fixer(&self) {
        let Ok(app) = self.server.as_ref().cloned() else { return };
        let polled = self.polled.clone();
        self.transfer(LOADING_FIXER.into(), || Some(PathBuf::new()), move |_, watch| {
            Fixer::default().install(watch)?;
            polled.lock().unwrap().fixer = Some(fixer::State::Ready);
            app.set_fixer(true);
            Ok((ACCENT, "NVIDIA Fixer is ready and takes part in new scans".into()))
        });
    }

    fn shoot(&self, ctx: &egui::Context) {
        let Some(path) = self.opt.shot.clone().filter(|p| !p.exists() && ctx.cumulative_frame_nr() > 3) else { return };
        ctx.request_screenshot(move |img| {
            let [w, h] = img.resolution();
            if let Err(e) = image::save_buffer(&path, img.as_raw(), w as u32, h as u32, image::ColorType::Rgba8) {
                eprintln!("{}: {e}", path.display());
            }
        });
    }
}

fn qr_code(ui: &mut Ui, text: &str, size: f32) {
    let Ok(code) = qrcodegen::QrCode::encode_text(text, qrcodegen::QrCodeEcc::Medium) else { return };
    let (rect, _) = ui.allocate_exact_size(vec2(size, size), Sense::hover());
    ui.painter().rect_filled(rect, 6.0, Color32::WHITE);
    // Cameras need the light edge, four squares wide. Whole pixels keep the squares equal.
    let px = ui.ctx().pixels_per_point();
    let one = (size * px / (code.size() + 8) as f32).floor().max(1.0) / px;
    let start = ((rect.center() - Vec2::splat(one * code.size() as f32 / 2.0)) * px).round() / px;
    for (x, y) in (0..code.size()).flat_map(|y| (0..code.size()).map(move |x| (x, y))) {
        if code.get_module(x, y) {
            let at = start + vec2(x as f32, y as f32) * one;
            ui.painter().rect_filled(Rect::from_min_size(at, Vec2::splat(one)), 0.0, Color32::BLACK);
        }
    }
}

fn file_dialog() -> rfd::FileDialog {
    rfd::FileDialog::new().add_filter("HoloFlat recordings", &[raw::EXTENSION, "zip"])
}

/// A title without the characters that file names must not have.
fn file_name(title: &str) -> String {
    let name: String = title.chars().map(|c| if c.is_alphanumeric() || " -_()".contains(c) { c } else { '-' }).collect();
    let name = name.trim_matches([' ', '-']);
    if name.is_empty() { "Recording".into() } else { name.chars().take(80).collect() }
}

fn upload(s: &Snapshot) -> Option<&Upload> {
    s.upload.as_ref().filter(|u| u.last.elapsed() < OLD)
}

fn last_ended(s: &Snapshot) -> Option<&JobView> {
    s.jobs.iter().filter(|j| j.ended.is_some()).max_by_key(|j| j.ended)
}

/// Colour, headline and explanation of what is happening right now.
fn state(s: &Snapshot, hidden_error: Option<Instant>) -> (Color32, String, String) {
    if let Some(j) = s.jobs.iter().find(|j| j.status.state == JobState::Running) {
        if j.cancelling {
            return (WEAK, format!("Cancelling: {}", short(&j.title, 30)), "This only takes a moment.".into());
        }
        let rest = j.pace.rest().map_or(String::new(), |d| format!(", {}", about(d)));
        let title = format!("Computing: {}{}{rest}", short(&j.title, 22), share(", ", j.status.progress));
        return (ACCENT, title, "You can take the headset off meanwhile. The finished room appears in its list on its own.".into());
    }
    if let Some(u) = upload(s) {
        if u.live {
            let title = format!("Recording, {} files received", u.received);
            return (ACCENT, title, "The headset sends the photos while it is still recording.".into());
        }
        let title = match u.total {
            Some(t) => format!("Receiving recording, file {} of {t}", u.received),
            None => format!("Receiving recording, {} files so far", u.received),
        };
        return if u.last.elapsed() < STUCK {
            (ACCENT, title, "Keep the headset on and connected until everything has arrived.".into())
        } else if u.total == Some(u.received) {
            (ACCENT, "Recording received completely".into(), "The computation starts as soon as the headset asks for it.".into())
        } else {
            let since = span(u.last.elapsed());
            (ALERT, "The transfer has stalled".into(), format!("Nothing has arrived for {since}. Is the headset still on and connected?"))
        };
    }
    match last_ended(s) {
        Some(j) if j.status.state == JobState::Failed && j.ended != hidden_error => {
            let first = j.status.message.lines().next().unwrap_or_default();
            (ALERT, format!("Error: {first}"), format!("“{}” could not be computed. The recording is still there.", short(&j.title, 40)))
        }
        Some(j) if j.status.state == JobState::Done && j.ended.is_some_and(|t| t.elapsed() < OLD) => {
            (ACCENT, "Finished".into(), format!("You can now view “{}” in the headset or here.", short(&j.title, 40)))
        }
        _ => (ACCENT, "Ready, waiting for the headset".into(), "The server is running. Keep this window open while you scan.".into()),
    }
}

fn upload_row(ui: &mut Ui, u: &Upload) {
    ui.add(Label::new(strong(&u.title, 15.0)).truncate());
    let count = match u.total {
        Some(t) => format!("{} of {t} files", u.received),
        None => format!("{} files", u.received),
    };
    if let Some(t) = u.total {
        bar(ui, u.received as f32 / t as f32);
    }
    let live = u.last.elapsed() < STUCK;
    let rest = u.pace.rest().filter(|_| live).map_or(String::new(), |d| format!("  ·  {}", about(d)));
    let time = span(u.last - u.started);
    ui.label(RichText::new(format!("Received: {count}, {}  ·  {time}{rest}", size(u.bytes))).color(WEAK));
}

/// True if the job should be cancelled.
fn job_row(ui: &mut Ui, j: &JobView) -> bool {
    let stop = |ui: &mut Ui| match j.cancelling {
        true => ui.add_enabled(false, egui::Button::new("Cancelling")).clicked(),
        false => button(ui, "Cancel").clicked(),
    };
    let clicked = row(ui, stop, |ui| {
        ui.add(Label::new(strong(&j.title, 15.0)).truncate());
    });
    bar(ui, j.status.progress);
    let time = j.started.map_or(String::new(), |t| format!("  ·  running for {}", span(t.elapsed())));
    let rest = j.pace.rest().map_or(String::new(), |d| format!("  ·  {}", about(d)));
    let done = if j.status.progress > 0.0 { share("", j.status.progress) } else { "Duration not known yet".into() };
    ui.label(RichText::new(format!("{done}{time}{rest}")).color(WEAK));
    if !j.status.message.is_empty() {
        ui.add(Label::new(RichText::new(&j.status.message).size(12.5).color(WEAK)).truncate());
    }
    clicked
}

fn connection(ui: &mut Ui, s: &Snapshot, lan: &Lan, port: u16) {
    card(ui, "Connection", |_| {}, |ui| {
        ui.horizontal(|ui| {
            ui.vertical(|ui| {
                caption(ui, "IP address of this PC");
                if lan.main.is_empty() {
                    ui.label(RichText::new("No Wi-Fi or LAN").color(ALERT));
                }
                for ip in &lan.main {
                    ui.label(strong(ip.to_string(), 19.0));
                }
            });
            ui.add_space(12.0);
            ui.vertical(|ui| {
                caption(ui, "Port");
                ui.label(strong(port.to_string(), 19.0));
            });
        });
        if !lan.other.is_empty() {
            let list: Vec<String> = lan.other.iter().map(IpAddr::to_string).collect();
            let text = format!("Virtual networks and VPN: {}", list.join(", "));
            ui.add(Label::new(RichText::new(text).size(12.0).color(WEAK)).truncate());
        }
        ui.add_space(8.0);
        caption(ui, "Pairing code");
        let (a, b) = s.code.split_at(3);
        ui.label(strong(format!("{a} {b}"), 34.0).color(ACCENT));
        ui.add_space(6.0);
        let (color, text) = match &s.contact {
            None => (
                WEAK,
                "No headset seen yet. Plug it in over USB or bring it into the same Wi-Fi.".to_string(),
            ),
            Some(c) => {
                let recent = c.at.elapsed() < Duration::from_secs(30);
                let who = if c.paired { "Headset paired" } else { "Device found, not paired yet" };
                let when = if recent { "active now".into() } else { format!("last seen {} ago", span(c.at.elapsed())) };
                let ip = c.from.map_or(String::new(), |ip| {
                    if ip.is_loopback() { ", over USB".into() } else { format!(" ({ip})") }
                });
                (if recent { ACCENT } else { WEAK }, format!("{who}, {when}{ip}"))
            }
        };
        let cable = match s.cable {
            Cable::Ready => Some((ACCENT, "USB cable: headset connected and ready")),
            Cable::Refused => Some((ALERT, "USB cable: confirm “Allow USB debugging” in the headset.")),
            Cable::None => None,
        };
        for (color, text) in cable.map(|(c, t)| (c, t.to_string())).into_iter().chain([(color, text)]) {
            ui.horizontal_top(|ui| {
                let (rect, _) = ui.allocate_exact_size(vec2(8.0, 18.0), Sense::hover());
                ui.painter().circle_filled(rect.center(), 4.0, color);
                ui.add(Label::new(RichText::new(text).size(13.0).color(WEAK)).wrap());
            });
        }
    });
}

/// Who meets in which scan, with the code for others.
fn meetings(ui: &mut Ui, s: &Snapshot) {
    card(ui, "Meetings", |_| {}, |ui| {
        for m in &s.meetings {
            let (a, b) = m.code.split_at(3);
            row(ui, |ui| ui.label(strong(format!("{a} {b}"), 19.0).color(ACCENT)), |ui| {
                ui.add(Label::new(strong(&m.title, 14.5)).truncate());
            });
            let names: Vec<&str> = m.people.iter().map(|p| p.name.as_str()).collect();
            hint(ui, &if names.is_empty() { "Nobody is there".into() } else { names.join(", ") });
        }
    });
}

fn hint(ui: &mut Ui, text: &str) {
    ui.add(Label::new(RichText::new(text).size(12.5).color(WEAK)).wrap());
}

/// The switch for NVIDIA Fixer. True if somebody wants it, but it has to be loaded first.
fn fixer_switch(ui: &mut Ui, app: &App, state: Option<&fixer::State>, loading: bool) -> bool {
    use fixer::State::*;
    let (possible, text) = match state {
        _ if loading => (false, "It is being loaded."),
        None => (false, "Looking for an NVIDIA graphics card."),
        Some(Impossible(why)) => (false, why.as_str()),
        Some(Missing) => (true, "Takes repaired views from beside the photos as well. Has to be loaded first."),
        Some(Ready) => (true, "Takes repaired views from beside the photos as well. An attempt: it made little difference in tests."),
    };
    let before = app.fixer() && state == Some(&Ready);
    let mut on = before;
    ui.add_enabled_ui(possible, |ui| ui.checkbox(&mut on, RichText::new("Repair with NVIDIA Fixer").size(13.0)));
    hint(ui, text);
    if on != before && state == Some(&Missing) {
        return true;
    }
    if on != before {
        app.set_fixer(on);
    }
    false
}

/// `more` adds what else can be adjusted.
fn quality(ui: &mut Ui, app: &App, more: impl FnOnce(&mut Ui)) {
    card(ui, "Quality of new scans", |_| {}, |ui| {
        let (now, effort) = (app.quality(), app.effort());
        let changed = effort != now.effort();
        ui.horizontal(|ui| {
            for q in Quality::ALL {
                let clicked = if q == now { accent_button(ui, q.label()) } else { button(ui, q.label()) }.clicked();
                if clicked && (q != now || changed) {
                    app.set_quality(q);
                }
            }
        });
        let text = match now {
            _ if changed => "Changed by hand. A click on a quality brings its own numbers back.",
            Quality::Fast => "For a first look, in about a third of the time.",
            Quality::Good => "Recommended for most rooms.",
            Quality::Best => "Finest details on the PC. Takes more than twice as long as Good.",
        };
        hint(ui, text);
        egui::CollapsingHeader::new("Adjust").default_open(changed || app.fixer()).show_unindented(ui, |ui| {
            let mut new = effort;
            amount(ui, "Splats at most", &mut new.max_splats, 50_000..=10_000_000, 50_000);
            amount(ui, "Steps", &mut new.steps, 1_000..=100_000, 1_000);
            if new != effort {
                app.set_effort(new);
            }
            hint(ui, "More splats need more steps to grow. Small rooms stay below the limit. The headset shows as many as it draws smoothly, or as many as you choose there.");
            if new.max_splats > 1_000_000 {
                hint(ui, "To see more than 1,000,000, raise “Detail” in the settings of the viewer.");
            }
            ui.add_space(4.0);
            more(ui);
        });
    });
}

/// A number to drag or to type, with small steps at the lower end.
fn amount(ui: &mut Ui, name: &str, value: &mut u32, range: std::ops::RangeInclusive<u32>, step: u32) {
    let digits = |t: &str| t.chars().filter(char::is_ascii_digit).collect::<String>().parse().ok();
    let number = egui::DragValue::new(value)
        .range(range.clone())
        .speed(step)
        .custom_formatter(|v, _| thousands(v as u64))
        .custom_parser(digits);
    row(ui, |ui| ui.add(number), |ui| caption(ui, name));
    ui.spacing_mut().slider_width = ui.available_width();
    ui.add(egui::Slider::new(value, range).logarithmic(true).step_by(step.into()).trailing_fill(true).show_value(false));
}

fn gpu_card(ui: &mut Ui, g: &Gpu) {
    card(ui, "Graphics card", |_| {}, |ui| {
        ui.add(Label::new(strong(&g.name, 14.0)).truncate());
        let memory = format!("{:.1} of {:.0} GB", g.used_mib / 1024.0, g.total_mib / 1024.0);
        for (name, value, part) in
            [("Load", format!("{:.0}%", g.load), g.load / 100.0), ("Memory", memory, g.used_mib / g.total_mib)]
        {
            ui.add_space(2.0);
            row(ui, |ui| ui.label(RichText::new(value).size(13.0)), |ui| caption(ui, name));
            bar(ui, part);
        }
    });
}

fn log(ui: &mut Ui, s: &Snapshot, bottom: f32) {
    card(ui, "Activity", |_| {}, |ui| {
        fill(ui, bottom, 48.0, "log", |ui| {
            for (at, text) in s.log.iter().rev() {
                ui.horizontal_top(|ui| {
                    ui.label(RichText::new(clock(*at)).size(12.5).color(WEAK));
                    ui.add(Label::new(RichText::new(text).size(12.5)).wrap());
                });
            }
        });
    });
}

// ---- building blocks ----

fn column(ui: &mut Ui, width: f32, add: impl FnOnce(&mut Ui)) {
    ui.allocate_ui_with_layout(vec2(width, 0.0), Layout::top_down(Align::Min), |ui| {
        ui.set_width(width);
        ui.spacing_mut().item_spacing.y = GAP;
        add(ui);
    });
}

fn card(ui: &mut Ui, title: &str, corner: impl FnOnce(&mut Ui), add: impl FnOnce(&mut Ui)) {
    card_with(ui, |ui| drop(ui.label(strong(title, 13.0).color(WEAK))), corner, add);
}

fn card_with(ui: &mut Ui, title: impl FnOnce(&mut Ui), corner: impl FnOnce(&mut Ui), add: impl FnOnce(&mut Ui)) {
    Frame::new().fill(CARD).corner_radius(14).inner_margin(16.0).show(ui, |ui| {
        ui.set_width(ui.available_width());
        ui.spacing_mut().item_spacing = vec2(8.0, 5.0);
        row(ui, corner, title);
        ui.add_space(3.0);
        add(ui);
    });
}

fn tab_button(ui: &mut Ui, name: &str, active: bool) -> egui::Response {
    let text = strong(name, 13.0).color(if active { TEXT } else { WEAK });
    let r = ui.add(Label::new(text).selectable(false).sense(Sense::click())).on_hover_cursor(egui::CursorIcon::PointingHand);
    if active {
        let line = Rect::from_min_size(pos2(r.rect.left(), r.rect.bottom() + 3.0), vec2(r.rect.width(), 2.0));
        ui.painter().rect_filled(line, 1.0, ACCENT);
    }
    r
}

/// Entries of a list with a line between them.
fn lines<T>(ui: &mut Ui, bottom: f32, id: &str, list: &[T], add: impl Fn(&mut Ui, &T)) {
    fill(ui, bottom, 48.0, id, |ui| {
        for (i, item) in list.iter().enumerate() {
            if i > 0 {
                ui.add_space(4.0);
                let (r, _) = ui.allocate_exact_size(vec2(ui.available_width(), 1.0), Sense::hover());
                ui.painter().rect_filled(r, 0.0, LINE);
                ui.add_space(4.0);
            }
            add(ui, item);
        }
    });
}

fn entry(ui: &mut Ui, title: &str, detail: &str) {
    ui.vertical(|ui| {
        ui.spacing_mut().item_spacing.y = 1.0;
        ui.add(Label::new(strong(title, 14.5)).truncate());
        ui.add(Label::new(RichText::new(detail).size(12.5).color(WEAK)).truncate());
    });
}

/// List that takes the rest of the column down to `bottom`, but at least `min`.
fn fill(ui: &mut Ui, bottom: f32, min: f32, id: &str, add: impl FnOnce(&mut Ui)) {
    let height = (bottom - ui.cursor().top() - 16.0).max(min);
    ScrollArea::vertical().id_salt(id).max_height(height).min_scrolled_height(height).auto_shrink(false).show(ui, |ui| {
        ui.spacing_mut().item_spacing.y = 5.0;
        add(ui);
    });
}

/// Fixed part on the right, the rest of the line for a text that may be cut off.
fn row<R, L>(ui: &mut Ui, right: impl FnOnce(&mut Ui) -> R, left: impl FnOnce(&mut Ui) -> L) -> R {
    ui.allocate_ui_with_layout(vec2(ui.available_width(), 0.0), Layout::right_to_left(Align::Center), |ui| {
        let r = right(ui);
        ui.with_layout(Layout::left_to_right(Align::Center), left);
        r
    })
    .inner
}

fn bar(ui: &mut Ui, part: f32) {
    let (rect, _) = ui.allocate_exact_size(vec2(ui.available_width(), 8.0), Sense::hover());
    ui.painter().rect_filled(rect, 4.0, LINE);
    if part > 0.0 {
        let width = (rect.width() * part.min(1.0)).max(8.0);
        ui.painter().rect_filled(Rect::from_min_size(rect.min, vec2(width, 8.0)), 4.0, ACCENT);
    }
}

fn button(ui: &mut Ui, text: &str) -> egui::Response {
    ui.add(egui::Button::new(RichText::new(text).size(13.0)))
}

fn accent_button(ui: &mut Ui, text: &str) -> egui::Response {
    ui.add(egui::Button::new(strong(text, 13.0).color(BACK)).fill(ACCENT))
}

fn caption(ui: &mut Ui, text: &str) {
    ui.label(RichText::new(text).size(12.5).color(WEAK));
}

fn bold() -> FontFamily {
    FontFamily::Name("bold".into())
}

fn strong(text: impl Into<String>, size: f32) -> RichText {
    RichText::new(text).font(FontId::new(size, bold())).color(TEXT)
}

fn style(ctx: &egui::Context) {
    let mut fonts = FontDefinitions::default();
    let builtin = fonts.families[&FontFamily::Proportional].clone();
    for (family, file) in [(FontFamily::Proportional, "segoeui.ttf"), (bold(), "seguisb.ttf")] {
        let mut names = builtin.clone();
        if let Ok(data) = std::fs::read(Path::new(r"C:\Windows\Fonts").join(file)) {
            fonts.font_data.insert(file.into(), Arc::new(FontData::from_owned(data)));
            names.insert(0, file.into());
        }
        fonts.families.insert(family, names);
    }
    ctx.set_fonts(fonts);
    ctx.set_theme(egui::Theme::Dark);
    ctx.all_styles_mut(|s| {
        s.animation_time = 0.0; // animations would redraw at full rate
        s.text_styles.insert(TextStyle::Body, FontId::proportional(14.0));
        s.text_styles.insert(TextStyle::Button, FontId::proportional(13.0));
        s.spacing.button_padding = vec2(12.0, 6.0);
        let v = &mut s.visuals;
        v.panel_fill = BACK;
        v.selection.bg_fill = ACCENT.gamma_multiply(0.35);
        for (w, fill) in [
            (&mut v.widgets.noninteractive, CARD),
            (&mut v.widgets.inactive, LINE),
            (&mut v.widgets.hovered, Color32::from_rgb(56, 64, 77)),
            (&mut v.widgets.active, Color32::from_rgb(68, 77, 92)),
        ] {
            w.weak_bg_fill = fill;
            w.bg_fill = fill;
            w.bg_stroke = Stroke::NONE;
            w.fg_stroke.color = TEXT;
            w.corner_radius = 8.into();
            w.expansion = 0.0;
        }
    });
}

/// A room corner in the accent colour.
fn icon() -> egui::IconData {
    const N: usize = 64;
    let mut rgba = Vec::with_capacity(N * N * 4);
    for i in 0..N * N {
        let p = pos2((i % N) as f32 - 31.5, (i / N) as f32 - 31.5);
        let inside = Rect::from_center_size(pos2(0.0, 0.0), vec2(60.0, 60.0)).shrink(14.0).distance_to_pos(p) < 14.0;
        // Three edges meeting in the middle.
        let edge = [vec2(0.0, -1.0), vec2(-0.87, 0.5), vec2(0.87, 0.5)].iter().any(|d| {
            let along = p.to_vec2().dot(*d);
            (0.0..22.0).contains(&along) && (p.to_vec2() - *d * along).length() < 3.0
        });
        let c = if !inside { Color32::TRANSPARENT } else if edge { BACK } else { ACCENT };
        rgba.extend(c.to_array());
    }
    egui::IconData { rgba, width: N as u32, height: N as u32 }
}

// ---- numbers as text ----

/// Nothing at 0: some backends never report progress, and "0%" would look stuck.
fn share(before: &str, p: f32) -> String {
    if p > 0.0 { format!("{before}{}%", percent(p)) } else { String::new() }
}

fn percent(p: f32) -> u32 {
    (p * 100.0) as u32 // 100 only when it is done
}

fn span(d: Duration) -> String {
    match d.as_secs() {
        s @ 0..=59 => format!("{s} s"),
        s @ 60..=3599 => format!("{}:{:02} min", s / 60, s % 60),
        s => format!("{} h {:02} min", s / 3600, s / 60 % 60),
    }
}

fn about(d: Duration) -> String {
    match d.as_secs() {
        s @ 0..=54 => format!("about {} s left", (s / 5 + 1) * 5),
        s @ 55..=5399 => format!("about {} min left", (s + 30) / 60),
        s => format!("about {} h left", (s + 1800) / 3600),
    }
}

fn size(bytes: u64) -> String {
    match bytes as f64 / 1e6 {
        m if m < 1.0 => format!("{} KB", bytes / 1000),
        m if m < 1000.0 => format!("{m:.0} MB"),
        m => format!("{:.1} GB", m / 1000.0),
    }
}

fn thousands(n: u64) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    out
}

fn short(text: &str, max: usize) -> String {
    match text.char_indices().nth(max) {
        Some((i, _)) => format!("{}…", text[..i].trim_end_matches([' ', ',', '.'])),
        None => text.into(),
    }
}

fn clock(t: SystemTime) -> String {
    chrono::DateTime::<chrono::Local>::from(t).format("%H:%M:%S").to_string()
}

fn date(unix: u64) -> String {
    let t = chrono::DateTime::<chrono::Local>::from(SystemTime::UNIX_EPOCH + Duration::from_secs(unix));
    let today = t.date_naive() == chrono::Local::now().date_naive();
    t.format(if today { "Today, %H:%M" } else { "%-d %b %Y, %H:%M" }).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses_are_usable_from_outside() {
        let lan = lan::reachable([0, 0, 0, 0].into());
        println!("{:?}, other: {:?}", lan.main, lan.other);
        assert!(lan.main.iter().chain(&lan.other).all(|ip| !ip.is_loopback() && !ip.to_string().starts_with("169.254.")));
    }

    /// Runs until it is cancelled.
    struct Endless;
    impl crate::backend::Backend for Endless {
        fn id(&self) -> &str {
            "endless"
        }
        fn label(&self) -> &str {
            "Test"
        }
        fn compute(&self) -> &str {
            "cpu"
        }
        fn probe(&self) -> Result<()> {
            Ok(())
        }
        fn run(&self, _: &crate::recording::Recording, job: &crate::backend::Job, _: Option<&[holo_format::Splat]>) -> Result<PathBuf> {
            while !job.cancel.load(std::sync::atomic::Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(5));
            }
            anyhow::bail!("cancelled")
        }
    }

    fn window(data: &Path, runtime: tokio::runtime::Runtime, app: Arc<App>) -> Window {
        let opt = Options {
            backends: Some(PathBuf::new()),
            data: data.into(),
            bind: IpAddr::from([127, 0, 0, 1]),
            port: 0,
            viewer: PathBuf::new(),
            godot: PathBuf::new(),
            size: [980.0, 680.0],
            shot: None,
        };
        Window {
            opt,
            runtime,
            server: Ok(app),
            polled: Default::default(),
            hidden_error: None,
            ask_close: false,
            ask_fixer: false,
            address: 0,
            removing: false,
            tab: Tab::Scans,
            message: Default::default(),
            transfer: Default::default(),
        }
    }

    #[test]
    fn scans_are_optimized_in_the_background() {
        let data = std::env::temp_dir().join(format!("holoflat-ui-optimize-{}", std::process::id()));
        let app = App::start(data.clone(), "secret".into(), vec![]).unwrap();
        let one = holo_format::Splat {
            position: Default::default(),
            scale: glam::Vec3::splat(0.01),
            rotation: Default::default(),
            color: glam::Vec3::ONE,
            opacity: 0.5,
        };
        for (id, side) in [("0123456789abcdef", 450), ("fedcba9876543210", 10)] {
            let place = |i: usize| glam::Vec3::new((i % side) as f32, 0.0, (i / side) as f32) * 0.02;
            let splats: Vec<_> = (0..side * side).map(|i| holo_format::Splat { position: place(i), ..one }).collect();
            crate::save_holo(&app.scan(id), &splats, &Default::default()).unwrap();
        }
        let window = window(&data, tokio::runtime::Runtime::new().unwrap(), app.clone());
        let go = || {
            window.optimize(&server::scans(&data).unwrap());
            let end = Instant::now() + Duration::from_secs(60);
            while window.transfer.lock().unwrap().is_some() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(5));
            }
            window.message.lock().unwrap().take()
        };
        let results = [go(), go()];
        let log: Vec<String> = app.snapshot().log.into_iter().map(|l| l.1).collect();
        let _ = std::fs::remove_dir_all(data);
        let said = ["1 scan optimized, nothing to do for 1 scan", "0 scans optimized, nothing to do for 2 scans"];
        assert_eq!(results, said.map(|s| Some((ACCENT, s.to_string()))));
        assert_eq!(log, said);
    }

    #[test]
    fn cancel_button_stops_the_job() {
        let data = std::env::temp_dir().join(format!("holoflat-ui-{}", std::process::id()));
        let id = "0123456789abcdef";
        crate::demo::write(&data.join("recordings").join(id), 2).unwrap();
        let app = App::start(data.clone(), "secret".into(), vec![Arc::new(Endless)]).unwrap();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        // As the button beside a recording does it.
        app.compute(id).unwrap();
        assert!(app.compute(id).unwrap_err().to_string().contains("already"));
        assert!(app.compute("fedcba9876543210").is_err());
        assert_eq!(app.snapshot().jobs[0].status.backend, "endless", "better than the preview");
        while app.snapshot().jobs[0].status.state == JobState::Queued {
            std::thread::sleep(Duration::from_millis(5));
        }

        let mut window = window(&data, runtime, app.clone());
        let ctx = egui::Context::default();
        style(&ctx);
        let mut frame = eframe::Frame::_new_kittest();
        // The exact height depends on the font, so click down the column of the button.
        for y in (0..300).step_by(10) {
            let pos = pos2(587.0, y as f32);
            let button = |pressed| egui::Event::PointerButton {
                pos,
                button: egui::PointerButton::Primary,
                pressed,
                modifiers: Default::default(),
            };
            for events in [vec![egui::Event::PointerMoved(pos)], vec![button(true)], vec![button(false)]] {
                let screen_rect = Some(Rect::from_min_size(egui::Pos2::ZERO, vec2(980.0, 680.0)));
                let input = egui::RawInput { screen_rect, events, ..Default::default() };
                let mut out = ctx.run_ui(input, |ui| eframe::App::ui(&mut window, ui, &mut frame));
                out.textures_delta.clear();
            }
            if app.snapshot().jobs[0].cancelling {
                break; // further down are buttons that open other programs
            }
        }
        // Read before stop(), which cancels as well.
        let cancelled = app.snapshot().jobs[0].cancelling;
        app.stop();
        let state = app.snapshot().jobs[0].status.state;
        let _ = std::fs::remove_dir_all(data);
        assert!(cancelled);
        assert_eq!(state, JobState::Cancelled);
    }

    #[test]
    fn slider_changes_the_numbers_and_a_quality_brings_its_own_back() {
        let data = std::env::temp_dir().join(format!("holoflat-ui-quality-{}", std::process::id()));
        let app = App::start(data.clone(), "secret".into(), vec![]).unwrap();
        let before = server::Effort { max_splats: 300_000, steps: 10_000 };
        app.set_effort(before);
        let ctx = egui::Context::default();
        style(&ctx);
        let click = |pos: egui::Pos2| {
            let button = |pressed| egui::Event::PointerButton {
                pos,
                button: egui::PointerButton::Primary,
                pressed,
                modifiers: Default::default(),
            };
            for events in [vec![egui::Event::PointerMoved(pos)], vec![button(true)], vec![button(false)]] {
                let screen_rect = Some(Rect::from_min_size(egui::Pos2::ZERO, vec2(300.0, 600.0)));
                let input = egui::RawInput { screen_rect, events, ..Default::default() };
                let mut out = ctx.run_ui(input, |ui| quality(ui, &app, |_| {}));
                out.textures_delta.clear();
            }
        };
        // The exact height depends on the font, so click down the right end of the sliders, then down the buttons.
        let find = |x: f32, done: &dyn Fn() -> bool| (0..600).step_by(3).any(|y| {
            click(pos2(x, y as f32));
            done()
        });
        let moved = find(283.0, &|| app.effort() != before);
        let after = app.effort();
        let back = find(100.0, &|| app.effort() == app.quality().effort());
        drop(app);
        let _ = std::fs::remove_dir_all(data);
        assert!(moved && after.max_splats > 9_000_000 && after.steps == before.steps, "{after:?}");
        assert!(back);
    }

    #[test]
    fn fixer_can_only_be_switched_on_where_it_runs() {
        use fixer::State;
        let data = std::env::temp_dir().join(format!("holoflat-ui-fixer-{}", std::process::id()));
        let app = App::start(data.clone(), "secret".into(), vec![]).unwrap();
        let ctx = egui::Context::default();
        style(&ctx);
        // Clicks on the switch, and tells whether it has to be loaded first.
        let click = |state: Option<State>, loading: bool| {
            let mut load = false;
            for y in (0..40).step_by(20).skip(1) {
                let pos = pos2(12.0, y as f32 - 8.0);
                let button = |pressed| egui::Event::PointerButton {
                    pos,
                    button: egui::PointerButton::Primary,
                    pressed,
                    modifiers: Default::default(),
                };
                for events in [vec![egui::Event::PointerMoved(pos)], vec![button(true)], vec![button(false)]] {
                    let screen_rect = Some(Rect::from_min_size(egui::Pos2::ZERO, vec2(300.0, 200.0)));
                    let input = egui::RawInput { screen_rect, events, ..Default::default() };
                    let mut out = ctx.run_ui(input, |ui| load |= fixer_switch(ui, &app, state.as_ref(), loading));
                    out.textures_delta.clear();
                }
            }
            (app.fixer(), load)
        };
        let results = [
            click(None, false),
            click(Some(State::Impossible("Needs an NVIDIA graphics card".into())), false),
            click(Some(State::Missing), false),
            click(Some(State::Missing), true),
            click(Some(State::Ready), false),
            click(Some(State::Ready), false),
        ];
        drop(app);
        let _ = std::fs::remove_dir_all(data);
        assert_eq!(results, [(false, false), (false, false), (false, true), (false, false), (true, false), (false, false)]);
    }

    #[test]
    fn numbers_read_well() {
        assert_eq!(thousands(1_234_567), "1,234,567");
        assert_eq!(thousands(999), "999");
        assert_eq!(span(Duration::from_secs(80)), "1:20 min");
        assert_eq!(about(Duration::from_secs(3)), "about 5 s left");
        assert_eq!(about(Duration::from_secs(80)), "about 1 min left");
        assert_eq!(short("Café and bar", 5), "Café…");
        assert_eq!(file_name("Room 2026-12-26 21-14-00"), "Room 2026-12-26 21-14-00");
        assert_eq!(file_name("Küche: oben/unten?"), "Küche- oben-unten");
        assert_eq!(file_name("../.."), "Recording");
    }
}
