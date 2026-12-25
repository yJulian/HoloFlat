//! Window that runs the server and shows what it is doing right now.

use crate::backend::load_all;
use crate::server::{self, App, JobView, ScanInfo, Snapshot, Upload};
use crate::usb::Cable;
use anyhow::Result;
use eframe::egui::{
    self, pos2, vec2, Align, Color32, FontData, FontDefinitions, FontFamily, FontId, Frame, Id, Label, Layout,
    Rect, RichText, ScrollArea, Sense, Stroke, TextStyle, Ui, ViewportCommand,
};
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::process::Command;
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

pub struct Options {
    pub backends: PathBuf,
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
    use std::os::windows::process::CommandExt;
    let mut ids = [0u32; 2];
    // SAFETY: the buffer is as long as stated.
    if unsafe { windows_sys::Win32::System::Console::GetConsoleProcessList(ids.as_mut_ptr(), 2) } != 1 {
        return Ok(false); // the console belongs to a shell
    }
    let mut args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.is_empty() {
        args.push("ui".into());
    }
    Command::new(std::env::current_exe()?).args(args).arg("--detached").creation_flags(NO_WINDOW).spawn()?;
    Ok(true)
}

#[cfg(not(windows))]
pub fn leave_console() -> Result<bool> {
    Ok(false)
}

#[cfg(windows)]
const NO_WINDOW: u32 = 0x0800_0000;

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
            Ok(Box::new(Window { opt, runtime, server, polled, hidden_error: None, ask_close: false, problem: Default::default() }))
        }),
    )
    .map_err(|e| anyhow::anyhow!("Das Fenster lässt sich nicht öffnen: {e}"))
}

fn start(runtime: &tokio::runtime::Runtime, opt: &Options) -> Result<Arc<App>> {
    // The port comes first: a second instance must not touch the data of the running one.
    let listener = runtime.block_on(tokio::net::TcpListener::bind((opt.bind, opt.port))).map_err(|e| {
        match e.kind() {
            // Windows reports a port held exclusively by another program as forbidden.
            std::io::ErrorKind::AddrInUse | std::io::ErrorKind::PermissionDenied => anyhow::anyhow!(
                "Port {} ist schon belegt. Wahrscheinlich läuft HoloFlat bereits in einem anderen Fenster. \
                 Schließ es und versuch es dann noch einmal.",
                opt.port
            ),
            _ => anyhow::anyhow!("Port {} lässt sich nicht öffnen: {e}", opt.port),
        }
    })?;
    let app = App::start(opt.data.clone(), server::load_token(&opt.data)?, load_all(&opt.backends)?)?;
    let shared = app.clone();
    runtime.spawn(async move {
        if let Err(e) = server::serve(shared.clone(), listener, std::future::pending()).await {
            shared.note(format!("Server beendet: {e:#}"));
        }
    });
    if opt.port == server::DEFAULT_PORT {
        crate::usb::watch(&app, opt.port);
    }
    app.note("Server gestartet");
    Ok(app)
}

// ---- values from outside the server ----

#[derive(Clone, Default)]
struct Polled {
    gpu: Option<Gpu>,
    lan: Lan,
    scans: Vec<ScanInfo>,
}

#[derive(Clone)]
struct Gpu {
    name: String,
    load: f32,
    used_mib: f32,
    total_mib: f32,
}

#[derive(Clone, Default)]
struct Lan {
    main: Vec<IpAddr>,
    /// Virtual adapters, VPNs and networks without a router.
    other: Vec<IpAddr>,
}

fn poll(target: &Mutex<Polled>, data: &Path, bind: IpAddr) {
    let mut changed = None;
    for n in 0u64.. {
        let gpu = gpu();
        target.lock().unwrap().gpu = gpu;
        if n % 10 == 0 {
            let lan = if bind.is_unspecified() { lan() } else { Lan { main: vec![bind], other: vec![] } };
            target.lock().unwrap().lan = lan;
        }
        // Reading every scan is only worth it when the folder has changed. A copy into the folder
        // changes it before the file is complete, hence the second look.
        let now = std::fs::metadata(server::scan_folder(data)).and_then(|m| m.modified()).ok();
        if now != changed || n % 30 == 0 {
            changed = now;
            let scans = server::scans(data).unwrap_or_default();
            target.lock().unwrap().scans = scans;
        }
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn gpu() -> Option<Gpu> {
    let mut cmd = Command::new("nvidia-smi");
    cmd.args(["--query-gpu=name,utilization.gpu,memory.used,memory.total", "--format=csv,noheader,nounits"]);
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(&mut cmd, NO_WINDOW);
    let out = String::from_utf8(cmd.output().ok()?.stdout).ok()?;
    let mut f = out.lines().next()?.split(", ");
    let name = f.next()?.trim_start_matches("NVIDIA ").to_string();
    let mut number = || f.next()?.trim().parse::<f32>().ok();
    Some(Gpu { name, load: number()?, used_mib: number()?, total_mib: number()? })
}

#[cfg(windows)]
fn lan() -> Lan {
    use ipconfig::{IfType, OperStatus};
    let mut adapters = ipconfig::get_adapters().unwrap_or_default();
    adapters.sort_by_key(|a| a.ipv4_metric());
    let mut lan = Lan::default();
    for a in adapters.iter().filter(|a| a.oper_status() == OperStatus::IfOperStatusUp) {
        let name = format!("{} {}", a.friendly_name(), a.description()).to_lowercase();
        let home = matches!(a.if_type(), IfType::EthernetCsmacd | IfType::Ieee80211)
            && a.gateways().iter().any(IpAddr::is_ipv4)
            && !["vpn", "tap-", "wireguard", "tailscale"].iter().any(|w| name.contains(w));
        for ip in a.ip_addresses() {
            match ip {
                IpAddr::V4(v) if v.is_loopback() || v.is_link_local() => {}
                IpAddr::V4(_) if home => lan.main.push(*ip),
                IpAddr::V4(_) => lan.other.push(*ip),
                IpAddr::V6(_) => {}
            }
        }
    }
    lan
}

#[cfg(not(windows))]
fn lan() -> Lan {
    // Connecting a UDP socket sends nothing, it only picks the interface of the default route.
    let ip = std::net::UdpSocket::bind("0.0.0.0:0")
        .and_then(|s| s.connect("192.0.2.1:9").and_then(|_| s.local_addr()))
        .map(|a| a.ip());
    Lan { main: ip.into_iter().collect(), other: vec![] }
}

// ---- window ----

struct Window {
    opt: Options,
    runtime: tokio::runtime::Runtime,
    server: Result<Arc<App>>,
    polled: Arc<Mutex<Polled>>,
    /// End of the failed job whose message was dismissed.
    hidden_error: Option<Instant>,
    ask_close: bool,
    /// Why the viewer did not open.
    problem: Arc<Mutex<Option<String>>>,
}

impl eframe::App for Window {
    fn ui(&mut self, ui: &mut Ui, _: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        let snap = self.server.as_ref().ok().map(|app| app.snapshot());
        let polled = self.polled.lock().unwrap().clone();
        let computing = snap.as_ref().is_some_and(|s| s.jobs.iter().any(open));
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
                        self.scans(ui, &polled.scans, if low { bottom - 130.0 } else { bottom });
                        if let Some(s) = snap.as_ref().filter(|_| low) {
                            log(ui, s, bottom);
                        }
                    });
                    column(ui, right, |ui| {
                        if let Some(s) = &snap {
                            connection(ui, s, &polled.lan, self.opt.port);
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
        // The GPU is busy computing, so draw no more often than the numbers change.
        ctx.request_repaint_after(Duration::from_millis(if computing || receiving { 400 } else { 1000 }));
        self.shoot(&ctx);
    }

    fn on_exit(&mut self, _: Option<&eframe::glow::Context>) {
        if let Ok(app) = &self.server {
            app.stop();
        }
    }
}

impl Window {
    fn headline(&mut self, ui: &mut Ui, snap: Option<&Snapshot>) {
        let (color, title, detail) = match (snap, &self.server) {
            (Some(s), _) => state(s, self.hidden_error),
            (None, Err(e)) => (ALERT, "Der Server läuft nicht".into(), format!("{e:#}")),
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
            if accent_button(ui, "Erneut versuchen").clicked() {
                self.server = start(&self.runtime, &self.opt);
            }
        }
    }

    fn activity(&mut self, ui: &mut Ui, s: &Snapshot) {
        let Ok(app) = &self.server else { return };
        card(ui, "Aktuell", |_| {}, |ui| {
            let (up, running) = (upload(s), s.jobs.iter().find(|j| j.status.state == "running"));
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
            let failed = s.jobs.iter().filter(|j| j.status.state == "failed").max_by_key(|j| j.ended);
            let failed = failed.filter(|j| j.ended != self.hidden_error);
            let ended = last_ended(s).filter(|j| j.status.state == "done");
            if up.is_none() && running.is_none() {
                match ended {
                    Some(j) => {
                        ui.add(Label::new(strong(&j.title, 15.0)).truncate());
                        let time = j.started.zip(j.ended).map_or(String::new(), |(a, b)| format!(" in {}", span(b - a)));
                        ui.label(RichText::new(format!("Fertig berechnet{time}")).color(WEAK));
                    }
                    None if failed.is_none() => {
                        ui.label(RichText::new("Gerade läuft nichts. Nimm in der Brille einen Raum auf und schick ihn an diesen PC.").color(WEAK));
                    }
                    None => {}
                }
            }
            for j in s.jobs.iter().filter(|j| j.status.state == "queued") {
                ui.add_space(10.0);
                row(ui, |ui| button(ui, "Entfernen").clicked().then(|| app.cancel(&j.id)), |ui| {
                    ui.add(Label::new(format!("Wartet: {}", j.title)).truncate());
                });
            }
            if let Some(j) = failed {
                ui.add_space(12.0);
                Frame::new().fill(ALERT.gamma_multiply(0.10)).corner_radius(10).inner_margin(12.0).show(ui, |ui| {
                    row(ui, |ui| button(ui, "Ausblenden").clicked().then(|| self.hidden_error = j.ended), |ui| {
                        ui.add(Label::new(strong(format!("Fehlgeschlagen: {}", j.title), 14.0).color(ALERT)).truncate());
                    });
                    ScrollArea::vertical().id_salt("error").max_height(110.0).auto_shrink([false, true]).show(ui, |ui| {
                        ui.add(Label::new(RichText::new(&j.status.message).size(13.0)).wrap());
                    });
                });
            }
        });
    }

    fn scans(&self, ui: &mut Ui, scans: &[ScanInfo], bottom: f32) {
        let folder = server::scan_folder(&self.opt.data);
        let open_folder = |ui: &mut Ui| {
            if button(ui, "Ordner öffnen").clicked() {
                let result = std::path::absolute(&folder).and_then(|f| Command::new("explorer").arg(f).spawn());
                *self.problem.lock().unwrap() = result.err().map(|e| format!("Der Ordner lässt sich nicht öffnen: {e}"));
            }
        };
        card(ui, "Fertige Scans", open_folder, |ui| {
            if let Some(p) = &*self.problem.lock().unwrap() {
                ui.add(Label::new(RichText::new(p).color(ALERT)).wrap());
            }
            if scans.is_empty() {
                ui.label(RichText::new("Noch keine. Fertige Räume erscheinen hier und in der Brille.").color(WEAK));
            }
            ui.add_space(4.0);
            fill(ui, bottom, 48.0, "scans", |ui| {
                for (i, s) in scans.iter().enumerate() {
                    if i > 0 {
                        ui.add_space(4.0);
                        let (r, _) = ui.allocate_exact_size(vec2(ui.available_width(), 1.0), Sense::hover());
                        ui.painter().rect_filled(r, 0.0, LINE);
                        ui.add_space(4.0);
                    }
                    row(ui, |ui| if accent_button(ui, "Ansehen").clicked() { self.view(&s.id) }, |ui| {
                        ui.vertical(|ui| {
                            ui.spacing_mut().item_spacing.y = 1.0;
                            ui.add(Label::new(strong(&s.title, 14.5)).truncate());
                            let detail = format!("{}  ·  {}  ·  {} Splats", date(s.created_unix), size(s.bytes), thousands(s.splat_count));
                            ui.add(Label::new(RichText::new(detail).size(12.5).color(WEAK)).truncate());
                        });
                    });
                }
            });
        });
    }

    fn view(&self, id: &str) {
        let file = server::scan_folder(&self.opt.data).join(format!("{id}.holo"));
        let (data, viewer, godot) = (self.opt.data.clone(), self.opt.viewer.clone(), self.opt.godot.clone());
        let problem = self.problem.clone();
        *problem.lock().unwrap() = None;
        std::thread::spawn(move || {
            if let Err(e) = crate::view(Some(&file), &data, &viewer, &godot) {
                *problem.lock().unwrap() = Some(format!("Ansehen geht nicht: {e:#}"));
            }
        });
    }

    fn close_dialog(&mut self, ctx: &egui::Context, computing: bool) {
        let frame = Frame::new().fill(CARD).stroke(Stroke::new(1.0, LINE)).corner_radius(14).inner_margin(22.0);
        let dialog = egui::Modal::new(Id::unique("close")).frame(frame).show(ctx, |ui| {
            ui.set_width(380.0);
            ui.label(strong("Es wird noch gerechnet", 18.0));
            ui.add_space(4.0);
            ui.label(RichText::new("Wenn du HoloFlat jetzt beendest, geht diese Berechnung verloren. Die Aufnahme bleibt erhalten.").color(WEAK));
            ui.add_space(14.0);
            ui.horizontal(|ui| {
                let stay = accent_button(ui, "Weiterrechnen").clicked();
                (stay, button(ui, "Abbrechen und beenden").clicked())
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

fn open(j: &JobView) -> bool {
    matches!(j.status.state, "queued" | "running")
}

fn upload(s: &Snapshot) -> Option<&Upload> {
    s.upload.as_ref().filter(|u| u.last.elapsed() < OLD)
}

fn last_ended(s: &Snapshot) -> Option<&JobView> {
    s.jobs.iter().filter(|j| j.ended.is_some()).max_by_key(|j| j.ended)
}

/// Colour, headline and explanation of what is happening right now.
fn state(s: &Snapshot, hidden_error: Option<Instant>) -> (Color32, String, String) {
    if let Some(j) = s.jobs.iter().find(|j| j.status.state == "running") {
        if j.cancelling {
            return (WEAK, format!("Wird abgebrochen: {}", short(&j.title, 30)), "Das dauert nur einen Moment.".into());
        }
        let rest = j.pace.rest().map_or(String::new(), |d| format!(", {}", about(d)));
        let title = format!("Berechnet: {}{}{rest}", short(&j.title, 22), share(", ", j.status.progress));
        return (ACCENT, title, "Du kannst die Brille solange absetzen. Der fertige Raum erscheint dort von selbst in der Liste.".into());
    }
    if let Some(u) = upload(s) {
        if u.live {
            let title = format!("Aufnahme läuft, {} Dateien empfangen", u.received);
            return (ACCENT, title, "Die Brille überträgt die Bilder schon während der Aufnahme.".into());
        }
        let title = match u.total {
            Some(t) => format!("Empfange Aufnahme, Datei {} von {t}", u.received),
            None => format!("Empfange Aufnahme, bisher {} Dateien", u.received),
        };
        return if u.last.elapsed() < STUCK {
            (ACCENT, title, "Lass die Brille an und verbunden, bis alles übertragen ist.".into())
        } else if u.total == Some(u.received) {
            (ACCENT, "Aufnahme vollständig empfangen".into(), "Die Berechnung startet, sobald die Brille sie anfordert.".into())
        } else {
            let since = span(u.last.elapsed());
            (ALERT, "Die Übertragung stockt".into(), format!("Seit {since} kam nichts mehr an. Ist die Brille noch an und verbunden?"))
        };
    }
    match last_ended(s) {
        Some(j) if j.status.state == "failed" && j.ended != hidden_error => {
            let first = j.status.message.lines().next().unwrap_or_default();
            (ALERT, format!("Fehler: {first}"), format!("„{}“ konnte nicht berechnet werden. Die Aufnahme ist noch da.", short(&j.title, 40)))
        }
        Some(j) if j.status.state == "done" && j.ended.is_some_and(|t| t.elapsed() < OLD) => {
            (ACCENT, "Fertig".into(), format!("„{}“ kannst du jetzt in der Brille oder hier ansehen.", short(&j.title, 40)))
        }
        _ => (ACCENT, "Bereit, warte auf die Brille".into(), "Der Server läuft. Dieses Fenster muss offen bleiben, solange du scannst.".into()),
    }
}

fn upload_row(ui: &mut Ui, u: &Upload) {
    ui.add(Label::new(strong(&u.title, 15.0)).truncate());
    let count = match u.total {
        Some(t) => format!("{} von {t} Dateien", u.received),
        None => format!("{} Dateien", u.received),
    };
    if let Some(t) = u.total {
        bar(ui, u.received as f32 / t as f32);
    }
    let live = u.last.elapsed() < STUCK;
    let rest = u.pace.rest().filter(|_| live).map_or(String::new(), |d| format!("  ·  {}", about(d)));
    let time = span(u.last - u.started);
    ui.label(RichText::new(format!("Empfangen: {count}, {}  ·  {time}{rest}", size(u.bytes))).color(WEAK));
}

/// True if the job should be cancelled.
fn job_row(ui: &mut Ui, j: &JobView) -> bool {
    let stop = |ui: &mut Ui| match j.cancelling {
        true => ui.add_enabled(false, egui::Button::new("Wird abgebrochen")).clicked(),
        false => button(ui, "Abbrechen").clicked(),
    };
    let clicked = row(ui, stop, |ui| {
        ui.add(Label::new(strong(&j.title, 15.0)).truncate());
    });
    bar(ui, j.status.progress);
    let time = j.started.map_or(String::new(), |t| format!("  ·  läuft seit {}", span(t.elapsed())));
    let rest = j.pace.rest().map_or(String::new(), |d| format!("  ·  {}", about(d)));
    let done = if j.status.progress > 0.0 { share("", j.status.progress) } else { "Dauer noch unbekannt".into() };
    ui.label(RichText::new(format!("{done}{time}{rest}")).color(WEAK));
    if !j.status.message.is_empty() {
        ui.add(Label::new(RichText::new(&j.status.message).size(12.5).color(WEAK)).truncate());
    }
    clicked
}

fn connection(ui: &mut Ui, s: &Snapshot, lan: &Lan, port: u16) {
    card(ui, "Verbindung", |_| {}, |ui| {
        ui.horizontal(|ui| {
            ui.vertical(|ui| {
                caption(ui, "IP-Adresse dieses PCs");
                if lan.main.is_empty() {
                    ui.label(RichText::new("Kein WLAN oder LAN").color(ALERT));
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
            let text = format!("Virtuelle Netze und VPN: {}", list.join(", "));
            ui.add(Label::new(RichText::new(text).size(12.0).color(WEAK)).truncate());
        }
        ui.add_space(8.0);
        caption(ui, "Kopplungscode");
        let (a, b) = s.code.split_at(3);
        ui.label(strong(format!("{a} {b}"), 34.0).color(ACCENT));
        ui.add_space(6.0);
        let (color, text) = match &s.contact {
            None => (
                WEAK,
                "Noch keine Brille gemeldet. Steck sie per USB an oder bring sie ins selbe WLAN."
                    .to_string(),
            ),
            Some(c) => {
                let recent = c.at.elapsed() < Duration::from_secs(30);
                let who = if c.paired { "Brille gekoppelt" } else { "Gerät gefunden, noch nicht gekoppelt" };
                let when = if recent { "gerade aktiv".into() } else { format!("zuletzt vor {}", span(c.at.elapsed())) };
                let ip = c.from.map_or(String::new(), |ip| {
                    if ip.is_loopback() { ", über USB".into() } else { format!(" ({ip})") }
                });
                (if recent { ACCENT } else { WEAK }, format!("{who}, {when}{ip}"))
            }
        };
        let cable = match s.cable {
            Cable::Ready => Some((ACCENT, "USB-Kabel: Brille angeschlossen und bereit")),
            Cable::Refused => Some((ALERT, "USB-Kabel: Bestätige in der Brille „USB-Debugging zulassen“.")),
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

fn gpu_card(ui: &mut Ui, g: &Gpu) {
    card(ui, "Grafikkarte", |_| {}, |ui| {
        ui.add(Label::new(strong(&g.name, 14.0)).truncate());
        let memory = format!("{:.1} von {:.0} GB", g.used_mib / 1024.0, g.total_mib / 1024.0).replace('.', ",");
        for (name, value, part) in
            [("Auslastung", format!("{:.0} %", g.load), g.load / 100.0), ("Speicher", memory, g.used_mib / g.total_mib)]
        {
            ui.add_space(2.0);
            row(ui, |ui| ui.label(RichText::new(value).size(13.0)), |ui| caption(ui, name));
            bar(ui, part);
        }
    });
}

fn log(ui: &mut Ui, s: &Snapshot, bottom: f32) {
    card(ui, "Verlauf", |_| {}, |ui| {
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
    Frame::new().fill(CARD).corner_radius(14).inner_margin(16.0).show(ui, |ui| {
        ui.set_width(ui.available_width());
        ui.spacing_mut().item_spacing = vec2(8.0, 5.0);
        row(ui, corner, |ui| ui.label(strong(title, 13.0).color(WEAK)));
        ui.add_space(3.0);
        add(ui);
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

/// Nothing at 0: some backends never report progress, and "0 %" would look stuck.
fn share(before: &str, p: f32) -> String {
    if p > 0.0 { format!("{before}{} %", percent(p)) } else { String::new() }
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
        s @ 0..=54 => format!("noch etwa {} s", (s / 5 + 1) * 5),
        s @ 55..=5399 => format!("noch etwa {} min", (s + 30) / 60),
        s => format!("noch etwa {} h", (s + 1800) / 3600),
    }
}

fn size(bytes: u64) -> String {
    match bytes as f64 / 1e6 {
        m if m < 1.0 => format!("{} KB", bytes / 1000),
        m if m < 1000.0 => format!("{m:.0} MB"),
        m => format!("{:.1} GB", m / 1000.0).replace('.', ","),
    }
}

fn thousands(n: u64) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i) % 3 == 0 {
            out.push('.');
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
    t.format(if today { "Heute, %H:%M" } else { "%d.%m.%Y, %H:%M" }).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses_are_usable_from_outside() {
        let lan = lan();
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
        fn run(&self, job: &crate::backend::Job) -> Result<PathBuf> {
            while !job.cancel.load(std::sync::atomic::Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(5));
            }
            anyhow::bail!("cancelled")
        }
    }

    #[test]
    fn cancel_button_stops_the_job() {
        use tower::ServiceExt;
        let data = std::env::temp_dir().join(format!("holoflat-ui-{}", std::process::id()));
        let id = "0123456789abcdef";
        crate::demo::write(&data.join("recordings").join(id), 2).unwrap();
        let app = App::start(data.clone(), "secret".into(), vec![Arc::new(Endless)]).unwrap();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let start = axum::http::Request::post(format!("/api/recordings/{id}/job"))
            .header("authorization", "Bearer secret")
            .header("content-type", "application/json")
            .body(axum::body::Body::from(r#"{"backend":"endless"}"#))
            .unwrap();
        assert!(runtime.block_on(server::router(app.clone()).oneshot(start)).unwrap().status().is_success());
        while app.snapshot().jobs[0].status.state == "queued" {
            std::thread::sleep(Duration::from_millis(5));
        }

        let opt = Options {
            backends: PathBuf::new(),
            data: data.clone(),
            bind: IpAddr::from([127, 0, 0, 1]),
            port: 0,
            viewer: PathBuf::new(),
            godot: PathBuf::new(),
            size: [980.0, 680.0],
            shot: None,
        };
        let mut window = Window {
            opt,
            runtime,
            server: Ok(app.clone()),
            polled: Default::default(),
            hidden_error: None,
            ask_close: false,
            problem: Default::default(),
        };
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
        }
        // Read before stop(), which cancels as well.
        let cancelled = app.snapshot().jobs[0].cancelling;
        app.stop();
        let state = app.snapshot().jobs[0].status.state;
        let _ = std::fs::remove_dir_all(data);
        assert!(cancelled);
        assert_eq!(state, "cancelled");
    }

    #[test]
    fn numbers_read_well() {
        assert_eq!(thousands(1_234_567), "1.234.567");
        assert_eq!(thousands(999), "999");
        assert_eq!(span(Duration::from_secs(80)), "1:20 min");
        assert_eq!(about(Duration::from_secs(3)), "noch etwa 5 s");
        assert_eq!(about(Duration::from_secs(80)), "noch etwa 1 min");
        assert_eq!(short("Küche und Bad", 5), "Küche…");
    }
}
