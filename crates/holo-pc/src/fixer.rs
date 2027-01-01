//! NVIDIA Fixer, a neural network that repairs streaks, blur and holes in pictures of splats. It runs in a program of its
//! own, because it needs Python and CUDA: the one of the viewer, viewer/fixer/server.py. Both share what was loaded for
//! it, so changes here and in viewer/desktop/fixer.gd belong together.

use crate::hide_console;
use anyhow::{bail, ensure, Context, Result};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// The size it was trained with.
pub const WIDTH: u32 = 1024;
pub const HEIGHT: u32 = 576;

const SERVER: &str = include_str!("../../../viewer/fixer/server.py");
const PACKAGES: &str = include_str!("../../../viewer/fixer/requirements.txt");
/// MiB. Cards with 6 GB report a little less.
const LEAST_MEMORY: u32 = 5800;
/// An empty file that is written last. Another number loads everything again.
const DONE: &str = "complete-1";
const UV: &str = "https://github.com/astral-sh/uv/releases/download/0.14.0/uv-x86_64-pc-windows-msvc.zip";
const UV_SHA256: &str = "4599e5fcab7f4eb1c1524c2ead0a95f825971b5d32015cdc22477193b4b7e27f";
const PYTHON: &str = "3.12.16";
const MAGIC: &[u8; 4] = b"HFIX";
/// On a processor a picture takes half a minute. Whoever says nothing for this long never will.
const QUIET: Duration = Duration::from_secs(600);

/// Asked again and again while waiting. False ends the work.
pub type Going<'a> = &'a dyn Fn() -> bool;

/// Repairs pictures, one after the other.
pub trait Repairs {
    /// RGB, row by row from the top. Both sides have to be multiples of 16.
    fn repair(&mut self, w: u32, h: u32, rgb: &[u8], going: Going) -> Result<Vec<u8>>;
}

/// Something that can be started to repair pictures. Dropping what it returns frees the graphics card.
pub trait Repairer: Send + Sync {
    fn start(&self, going: Going) -> Result<Box<dyn Repairs>>;
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum State {
    Ready,
    /// Has to be loaded first.
    Missing,
    /// Why this PC cannot run it.
    Impossible(String),
}

/// What is installed in a folder, or can be.
#[derive(Clone, Debug)]
pub struct Fixer {
    folder: PathBuf,
}

impl Default for Fixer {
    /// Beside "data" in the folder of HoloFlat, where the viewer looks as well.
    fn default() -> Self {
        let given = std::env::var_os("HOLOFLAT_FIXER").filter(|f| !f.is_empty()).map(PathBuf::from);
        Self { folder: given.unwrap_or_else(|| home(&std::env::current_exe().unwrap_or_default()).join("fixer")) }
    }
}

/// The folder of HoloFlat, which holds the viewer, or that of the program if it is used alone.
fn home(exe: &Path) -> PathBuf {
    let viewer = |d: &&Path| ["HoloFlat-Viewer.exe", "project.godot"].iter().any(|f| d.join("viewer").join(f).is_file());
    let beside = exe.parent().unwrap_or(Path::new("."));
    beside.ancestors().find(viewer).unwrap_or(beside).into()
}

/// For tests on a PC without NVIDIA.
fn on_processor() -> bool {
    std::env::var("HOLOFLAT_FIXER_CPU").as_deref() == Ok("1")
}

fn system32(program: &str) -> PathBuf {
    PathBuf::from(std::env::var_os("SystemRoot").unwrap_or_default()).join("System32").join(program)
}

/// Why Fixer cannot run with these graphics cards. One line each, "NVIDIA GeForce RTX 5070 Ti, 16303".
fn judge(cards: &str) -> Option<String> {
    let memory = |line: &str| line.rsplit_once(',')?.1.trim().parse::<u32>().ok();
    match cards.lines().filter_map(memory).max() {
        None => Some("Needs an NVIDIA graphics card".into()),
        Some(m) if m < LEAST_MEMORY => {
            Some(format!("Needs a graphics card with 6 GB, this one has {:.0} GB", m as f32 / 1024.0))
        }
        Some(_) => None,
    }
}

impl Fixer {
    pub fn state(&self) -> State {
        if !cfg!(all(windows, target_arch = "x86_64")) {
            return State::Impossible("Only for Windows".into());
        }
        if !on_processor() {
            let mut cmd = Command::new(system32("nvidia-smi.exe")); // comes with every driver of NVIDIA
            cmd.args(["--query-gpu=name,memory.total", "--format=csv,noheader,nounits"]);
            hide_console(&mut cmd);
            let said = cmd.output().ok().filter(|o| o.status.success()).map(|o| o.stdout).unwrap_or_default();
            if let Some(why) = judge(&String::from_utf8_lossy(&said)) {
                return State::Impossible(why);
            }
        }
        if self.folder.join(DONE).is_file() { State::Ready } else { State::Missing }
    }

    /// Ok if it can be started right away.
    pub fn check(&self) -> Result<()> {
        match self.state() {
            State::Ready => Ok(()),
            State::Missing => bail!("it has to be loaded first, in the window or in the settings of the viewer"),
            State::Impossible(why) => bail!("{why}"),
        }
    }

    fn write_program(&self) -> Result<()> {
        for (name, text) in [("server.py", SERVER), ("requirements.txt", PACKAGES)] {
            let file = self.folder.join(name);
            std::fs::write(&file, text).with_context(|| format!("cannot write {}", file.display()))?;
        }
        Ok(())
    }

    /// Not the one in env, which contains absolute paths: the folder may be moved. server.py finds the packages itself.
    fn python(&self) -> PathBuf {
        self.folder.join(format!("python/cpython-{PYTHON}-windows-x86_64-none/python.exe"))
    }

    fn open(&self, what: &str) -> Result<Helper> {
        self.write_program()?; // may come from another version
        let mut cmd = Command::new(self.python());
        cmd.args(["-I", "-B"]).arg(self.folder.join("server.py")).arg(what).arg(&self.folder);
        Helper::open(cmd)
    }

    /// Loads about 8 GB, and keeps finished parts if it is interrupted. `show` gets the finished share and returns false
    /// to end it.
    pub fn install(&self, show: &dyn Fn(f32) -> bool) -> Result<()> {
        // Measured with a quick connection: Python 10 s, PyTorch 140 s, the model 155 s.
        const START: f32 = 0.03;
        const PACKAGES: f32 = 0.45;
        std::fs::create_dir_all(&self.folder).with_context(|| format!("cannot write {}", self.folder.display()))?;
        self.write_program()?;
        let uv = self.folder.join("uv.exe"); // loads Python and its packages
        if !uv.is_file() {
            let zip = self.folder.join("uv.zip");
            run(Command::new(system32("curl.exe")).args(["-sSfL", "--retry", "3", "-o"]).arg(&zip).arg(UV), &|| show(0.0))?;
            ensure!(sha256(&zip)? == UV_SHA256, "a file arrived damaged, please try again");
            let unpacked = run(Command::new(system32("tar.exe")).arg("-xf").arg(&zip).arg("-C").arg(&self.folder).arg("uv.exe"), &|| show(0.01));
            let _ = std::fs::remove_file(&zip);
            unpacked?;
        }
        let packages = self.folder.join(format!("env/complete-{}", &sha256(&self.folder.join("requirements.txt"))?[..16]));
        if !packages.is_file() {
            // Python stays in the folder as well, and nothing that is installed on the PC is used or changed.
            let uv = |args: &[&str]| {
                let mut c = Command::new(&uv);
                c.args(args).args(["--quiet", "--no-config", "--no-cache"]).env("UV_PYTHON_INSTALL_DIR", self.folder.join("python"));
                c
            };
            let env = self.folder.join("env");
            run(uv(&["venv", "--clear", "--python", PYTHON, "--managed-python"]).arg(&env), &|| show(0.01))?;
            let list = ["pip", "install", "--require-hashes", "--torch-backend", "cu128"];
            run(uv(&list).arg("--python").arg(env.join("Scripts/python.exe")).arg("-r").arg(self.folder.join("requirements.txt")), &|| show(START))?;
            std::fs::write(&packages, "")?;
        }
        let helper = self.open("install")?;
        let part = std::cell::Cell::new(0.0);
        loop {
            match helper.wait(&|| show(PACKAGES + part.get() * (1.0 - PACKAGES)))? {
                Answer::Progress(p) => part.set(p),
                Answer::Ready => break,
                Answer::Picture(..) => bail!("the program sent a picture that nobody asked for"),
            }
        }
        std::fs::write(self.folder.join(DONE), "")?;
        Ok(())
    }
}

impl Repairer for Fixer {
    fn start(&self, going: Going) -> Result<Box<dyn Repairs>> {
        self.check()?;
        let helper = self.open("serve")?;
        ensure!(matches!(helper.wait(going)?, Answer::Ready), "the program did not get ready");
        Ok(Box::new(helper))
    }
}

/// With a program of Windows, so that no other package is needed for the two files.
fn sha256(file: &Path) -> Result<String> {
    let mut cmd = Command::new(system32("certutil.exe"));
    cmd.arg("-hashfile").arg(file).arg("SHA256");
    hide_console(&mut cmd);
    let said = String::from_utf8_lossy(&cmd.output().context("cannot start certutil")?.stdout).to_string();
    let hash = said.lines().map(|l| l.trim().replace(' ', "")).find(|l| l.len() == 64 && l.bytes().all(|b| b.is_ascii_hexdigit()));
    hash.map(|h| h.to_lowercase()).with_context(|| format!("cannot read {}", file.display()))
}

/// Runs a program that only says something when it fails.
fn run(cmd: &mut Command, going: Going) -> Result<()> {
    hide_console(cmd);
    let name = Path::new(cmd.get_program()).file_stem().unwrap_or_default().to_string_lossy().to_string();
    let mut child = cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped()).spawn()
        .with_context(|| format!("cannot start {name}"))?;
    let mut said = child.stderr.take().unwrap();
    let reader = std::thread::spawn(move || {
        let mut all = vec![];
        let _ = said.read_to_end(&mut all);
        String::from_utf8_lossy(&all).trim().to_string()
    });
    let status = loop {
        if !going() {
            let _ = child.kill();
            let _ = child.wait();
            bail!("cancelled");
        }
        if let Some(s) = child.try_wait()? {
            break s;
        }
        std::thread::sleep(Duration::from_millis(100));
    };
    let text = reader.join().unwrap_or_default();
    ensure!(status.success(), "{name} failed ({status}): {text}");
    Ok(())
}

#[derive(Debug, PartialEq)]
enum Answer {
    Ready,
    Picture(u32, u32, Vec<u8>),
    Progress(f32),
}

/// The next answer: "HFIX", its kind, two numbers and the data.
fn hear(from: &mut impl Read) -> Result<Answer> {
    let mut head = [0; 16];
    from.read_exact(&mut head).context("the program ended unexpectedly")?;
    let number = |i: usize| u32::from_le_bytes(head[i..i + 4].try_into().unwrap());
    let (kind, a, b) = (number(4), number(8), number(12));
    let size = if kind == 1 { a as u64 * b as u64 * 3 } else { a as u64 };
    ensure!(&head[..4] == MAGIC && size < 1 << 28, "the program said something else than expected");
    let mut data = vec![0; size as usize];
    from.read_exact(&mut data).context("the program ended in the middle of an answer")?;
    match kind {
        0 => Ok(Answer::Ready),
        1 => Ok(Answer::Picture(a, b, data)),
        2 => bail!("{}", String::from_utf8_lossy(&data)),
        3 => Ok(Answer::Progress(b as f32 / 1000.0)),
        _ => bail!("the program said something unknown"),
    }
}

/// The running program. Threads talk to it, so that waiting for it can always be ended.
struct Helper {
    child: Option<Child>,
    ask: Option<Sender<Vec<u8>>>,
    answers: Receiver<Result<Answer>>,
    threads: Vec<JoinHandle<()>>,
}

impl Helper {
    fn open(mut cmd: Command) -> Result<Self> {
        hide_console(&mut cmd);
        let mut child = cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn()
            .with_context(|| format!("cannot start {}", cmd.get_program().to_string_lossy()))?;
        let (to, from) = (child.stdin.take().unwrap(), child.stdout.take().unwrap());
        let mut helper = Self::talk(to, from);
        helper.child = Some(child);
        Ok(helper)
    }

    fn talk(mut to: impl Write + Send + 'static, mut from: impl Read + Send + 'static) -> Self {
        let (ask, asked) = channel::<Vec<u8>>();
        let (answer, answers) = channel();
        let writer = std::thread::spawn(move || {
            for request in asked {
                if to.write_all(&request).and_then(|_| to.flush()).is_err() {
                    break;
                }
            }
        });
        let reader = std::thread::spawn(move || loop {
            let heard = hear(&mut from);
            let last = heard.is_err();
            if answer.send(heard).is_err() || last {
                break;
            }
        });
        Self { child: None, ask: Some(ask), answers, threads: vec![writer, reader] }
    }

    fn wait(&self, going: Going) -> Result<Answer> {
        let since = Instant::now();
        loop {
            ensure!(going(), "cancelled");
            match self.answers.recv_timeout(Duration::from_millis(100)) {
                Ok(answer) => return answer,
                Err(RecvTimeoutError::Disconnected) => bail!("the program ended unexpectedly"),
                Err(RecvTimeoutError::Timeout) => {}
            }
            ensure!(since.elapsed() < QUIET, "the program said nothing for {} s", QUIET.as_secs());
        }
    }
}

impl Repairs for Helper {
    fn repair(&mut self, w: u32, h: u32, rgb: &[u8], going: Going) -> Result<Vec<u8>> {
        ensure!(w.is_multiple_of(16) && h.is_multiple_of(16) && rgb.len() == (w * h * 3) as usize, "a picture of an impossible size");
        let mut request = Vec::with_capacity(12 + rgb.len());
        for part in [MAGIC.as_slice(), &w.to_le_bytes(), &h.to_le_bytes(), rgb] {
            request.extend_from_slice(part);
        }
        let _ = self.ask.as_ref().unwrap().send(request); // if it is gone, the answer tells why
        match self.wait(going)? {
            Answer::Picture(a, b, data) if (a, b) == (w, h) => Ok(data),
            _ => bail!("the program sent something else than the picture"),
        }
    }
}

impl Drop for Helper {
    /// Returns only when the program has ended, so that the memory of the graphics card is free again.
    fn drop(&mut self) {
        self.ask = None;
        if let Some(c) = &mut self.child {
            let _ = c.kill();
            let _ = c.wait();
        }
        for t in self.threads.drain(..) {
            let _ = t.join(); // Python itself is a program below that one, and holds the other end
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn lies_in_the_folder_of_holoflat() {
        let t = std::env::temp_dir().join(format!("holoflat-home-{}", std::process::id()));
        std::fs::create_dir_all(t.join("viewer")).unwrap();
        std::fs::create_dir_all(t.join("target/release")).unwrap();
        let (exe, deep) = (t.join("holoflat.exe"), t.join("target/release/holoflat.exe"));
        assert_eq!((home(&exe), home(&deep)), (t.clone(), t.join("target/release")), "the program alone");
        std::fs::write(t.join("viewer/HoloFlat-Viewer.exe"), "").unwrap();
        assert_eq!((home(&exe), home(&deep)), (t.clone(), t.clone()));
        std::fs::remove_dir_all(&t).unwrap();
    }

    /// What the program does with a picture.
    #[derive(Clone, Copy, PartialEq)]
    enum Does {
        TurnsOver,
        Fails,
        Ends,
        Hangs,
        OtherSize,
    }

    /// Speaks like server.py through real pipes. Ends when nobody asks any more.
    fn stand_in(does: Does) -> Helper {
        let (mut hears, to) = std::io::pipe().unwrap();
        let (from, mut says) = std::io::pipe().unwrap();
        std::thread::spawn(move || {
            let mut say = |kind: u32, a: u32, b: u32, data: &[u8]| {
                let head: Vec<u8> = [kind, a, b].iter().flat_map(|v| v.to_le_bytes()).collect();
                let _ = says.write_all(&[MAGIC, head.as_slice(), data].concat());
            };
            say(3, 7, 250, b"Loading");
            say(0, 4, 0, b"Fake");
            let mut head = [0; 12];
            while hears.read_exact(&mut head).is_ok() {
                let [w, h] = [4, 8].map(|i| u32::from_le_bytes(head[i..i + 4].try_into().unwrap()));
                let mut data = vec![0; (w * h * 3) as usize];
                hears.read_exact(&mut data).unwrap();
                data.iter_mut().for_each(|v| *v = 255 - *v);
                match does {
                    Does::TurnsOver => say(1, w, h, &data),
                    Does::OtherSize => say(1, h, w, &data),
                    Does::Fails => say(2, 9, 0, b"No memory"),
                    Does::Hangs => {}
                    Does::Ends => {
                        let half = data.len() / 2;
                        return say(1, w, h, &data[..half]);
                    }
                }
            }
        });
        let helper = Helper::talk(to, from);
        assert_eq!(helper.wait(&|| true).unwrap(), Answer::Progress(0.25));
        assert_eq!(helper.wait(&|| true).unwrap(), Answer::Ready);
        helper
    }

    #[test]
    fn pictures_go_there_and_back() {
        let mut h = stand_in(Does::TurnsOver);
        // More than fits into a pipe at once.
        let picture: Vec<u8> = (0..WIDTH * HEIGHT * 3).map(|i| i as u8).collect();
        for _ in 0..3 {
            let back = h.repair(WIDTH, HEIGHT, &picture, &|| true).unwrap();
            assert!(back.iter().zip(&picture).all(|(a, b)| *a == 255 - b));
        }
        assert!(h.repair(17, 16, &[0; 17 * 16 * 3], &|| true).is_err(), "not a multiple of 16");
    }

    #[test]
    fn whatever_goes_wrong_ends_with_a_reason() {
        for (does, why) in [
            (Does::Fails, "No memory"),
            (Does::Ends, "ended in the middle"),
            (Does::OtherSize, "something else than the picture"),
        ] {
            let e = stand_in(does).repair(32, 16, &[1; 32 * 16 * 3], &|| true).unwrap_err();
            assert!(format!("{e:#}").contains(why), "{e:#}");
        }
        assert!(hear(&mut &b"Traceback (most recent call last)"[..]).is_err());
        let mut gone = stand_in(Does::Ends);
        gone.repair(32, 16, &[1; 32 * 16 * 3], &|| true).unwrap_err();
        assert!(gone.repair(32, 16, &[1; 32 * 16 * 3], &|| true).is_err(), "and nobody waits for it later");
    }

    #[test]
    fn waiting_can_be_cancelled() {
        let (mut h, asked, began) = (stand_in(Does::Hangs), Cell::new(0), Instant::now());
        let going = || {
            asked.set(asked.get() + 1);
            asked.get() < 4
        };
        assert_eq!(h.repair(32, 16, &[1; 32 * 16 * 3], &going).unwrap_err().to_string(), "cancelled");
        drop(h);
        assert!(began.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn programs_are_run_watched_and_ended() {
        let shell = |script: &str| {
            let (program, flag) = if cfg!(windows) { ("cmd", "/C") } else { ("sh", "-c") };
            let mut c = Command::new(program);
            c.args([flag, script]);
            c
        };
        run(&mut shell("exit 0"), &|| true).unwrap();
        let e = run(&mut shell("echo no space left 1>&2&& exit 3"), &|| true).unwrap_err().to_string();
        assert!(e.contains("no space left"), "{e}");
        let began = Instant::now();
        let long = if cfg!(windows) { "ping -n 30 127.0.0.1" } else { "sleep 30" };
        assert_eq!(run(&mut shell(long), &|| began.elapsed() < Duration::from_millis(300)).unwrap_err().to_string(), "cancelled");
        assert!(began.elapsed() < Duration::from_secs(10));
    }

    /// The same cases as in viewer/tests/run.gd.
    #[test]
    fn only_cards_with_enough_memory_are_taken() {
        assert_eq!(judge("NVIDIA GeForce RTX 5070 Ti, 16303\r\n"), None);
        assert_eq!(judge("NVIDIA GeForce GTX 1050, 4096\nNVIDIA GeForce RTX 2060, 6144\n"), None);
        assert!(judge("NVIDIA GeForce GTX 1050, 4096\n").unwrap().contains("4 GB"));
        for odd in ["", "NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver.\n", "Tesla, [N/A]\n"] {
            assert_eq!(judge(odd).as_deref(), Some("Needs an NVIDIA graphics card"), "{odd}");
        }
    }

    #[cfg(windows)]
    #[test]
    fn files_are_checked() {
        let file = std::env::temp_dir().join(format!("holoflat-sha-{}", std::process::id()));
        std::fs::write(&file, "abc").unwrap();
        let hash = sha256(&file);
        std::fs::remove_file(&file).unwrap();
        assert_eq!(hash.unwrap(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assert!(sha256(&file).is_err());
    }
}
