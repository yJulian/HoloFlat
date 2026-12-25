//! Connection over the USB cable. The adb server forwards a port of the headset to this PC, so the
//! headset reaches the program at 127.0.0.1. No WLAN is involved and no firewall rule is needed.
//! Requires USB debugging to be allowed in the headset.

use crate::server::App;
use anyhow::{bail, Context, Result};
use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

const ADB: u16 = 5037;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Cable {
    #[default]
    None,
    /// The headset is plugged in, but USB debugging has not been confirmed there.
    Refused,
    Ready,
}

/// Keeps the way open for every Quest that is or gets plugged in, as long as the server lives.
pub fn watch(app: &Arc<App>, port: u16) {
    let app: Weak<App> = Arc::downgrade(app);
    std::thread::spawn(move || {
        let mut tried: Option<Instant> = None;
        while let Some(app) = app.upgrade() {
            let mut list = devices(ADB);
            // Other tools stop the adb server now and then, for example the Godot editor.
            if list.is_err() && tried.is_none_or(|t| t.elapsed() > Duration::from_secs(20)) {
                tried = Some(Instant::now());
                start_adb();
                list = devices(ADB);
            }
            app.set_cable(connect(ADB, &list.unwrap_or_default(), port));
            drop(app);
            std::thread::sleep(Duration::from_secs(2));
        }
    });
}

fn connect(adb: u16, list: &str, port: u16) -> Cable {
    let mut cable = Cable::None;
    for line in list.lines() {
        let mut words = line.split_whitespace();
        let (Some(serial), Some(state)) = (words.next(), words.next()) else { continue };
        match state {
            "device" if line.contains("model:Quest") => {
                if forward(adb, serial, port).is_ok() {
                    return Cable::Ready;
                }
            }
            // The model stays unknown until debugging is confirmed.
            "unauthorized" => cable = Cable::Refused,
            _ => {}
        }
    }
    cable
}

fn devices(adb: u16) -> Result<String> {
    let mut s = open(adb)?;
    request(&mut s, "host:devices-l")?;
    let mut len = [0u8; 4];
    s.read_exact(&mut len)?;
    let mut text = vec![0u8; usize::from_str_radix(std::str::from_utf8(&len)?, 16)?];
    s.read_exact(&mut text)?;
    Ok(String::from_utf8(text)?)
}

/// Repeating it is harmless: adb just replaces the same rule.
fn forward(adb: u16, serial: &str, port: u16) -> Result<()> {
    let mut s = open(adb)?;
    request(&mut s, &format!("host:transport:{serial}"))?;
    request(&mut s, &format!("reverse:forward:tcp:{port};tcp:{port}"))?;
    // The first OKAY only says that the request arrived, the second that the port is open.
    status(&mut s)
}

fn open(adb: u16) -> Result<TcpStream> {
    let s = TcpStream::connect_timeout(&SocketAddr::from((Ipv4Addr::LOCALHOST, adb)), Duration::from_secs(1))?;
    s.set_read_timeout(Some(Duration::from_secs(3)))?;
    s.set_write_timeout(Some(Duration::from_secs(3)))?;
    Ok(s)
}

fn request(s: &mut TcpStream, text: &str) -> Result<()> {
    s.write_all(format!("{:04x}{text}", text.len()).as_bytes())?;
    status(s)
}

fn status(s: &mut TcpStream) -> Result<()> {
    let mut answer = [0u8; 4];
    s.read_exact(&mut answer).context("adb does not answer")?;
    if &answer != b"OKAY" {
        bail!("adb refused the request");
    }
    Ok(())
}

fn start_adb() {
    let name = if cfg!(windows) { "adb.exe" } else { "adb" };
    let mut places: Vec<PathBuf> = Vec::new();
    places.extend(std::env::var_os("HOLOFLAT_ADB").map(PathBuf::from));
    places.extend(std::env::var_os("ANDROID_HOME").map(|d| PathBuf::from(d).join("platform-tools").join(name)));
    places.push(name.into());
    for program in places {
        let mut cmd = Command::new(program);
        cmd.arg("start-server").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        #[cfg(windows)]
        std::os::windows::process::CommandExt::creation_flags(&mut cmd, 0x0800_0000); // no console window
        if cmd.status().is_ok_and(|s| s.success()) {
            return;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    /// Plays the adb server and returns the requests it got.
    fn fake(answers: Vec<Vec<&'static [u8]>>) -> (u16, std::thread::JoinHandle<Vec<String>>) {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let t = std::thread::spawn(move || {
            let mut seen = vec![];
            for connection in answers {
                let (mut s, _) = l.accept().unwrap();
                for a in connection {
                    let mut len = [0u8; 4];
                    s.read_exact(&mut len).unwrap();
                    let n = usize::from_str_radix(std::str::from_utf8(&len).unwrap(), 16).unwrap();
                    let mut text = vec![0u8; n];
                    s.read_exact(&mut text).unwrap();
                    seen.push(String::from_utf8(text).unwrap());
                    s.write_all(a).unwrap();
                }
            }
            seen
        });
        (port, t)
    }

    #[test]
    fn opens_the_port_only_on_a_quest() {
        let list = "PHONE1 device product:x model:Pixel_9 device:y\nQUEST1 device product:eureka model:Quest_3 device:eureka\n";
        let (adb, t) = fake(vec![vec![b"OKAY", b"OKAYOKAY"]]);
        assert_eq!(connect(adb, list, 47110), Cable::Ready);
        assert_eq!(t.join().unwrap(), ["host:transport:QUEST1", "reverse:forward:tcp:47110;tcp:47110"]);
    }

    #[test]
    fn tells_what_is_missing() {
        assert_eq!(connect(1, "QUEST1 unauthorized transport_id:1\n", 47110), Cable::Refused);
        assert_eq!(connect(1, "", 47110), Cable::None);
        let (adb, t) = fake(vec![vec![b"OKAY0005a b c"]]);
        assert_eq!(devices(adb).unwrap(), "a b c");
        t.join().unwrap();
    }
}
