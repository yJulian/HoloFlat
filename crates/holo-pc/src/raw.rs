//! `.holoraw`: recordings in a single file, to compute them on another PC. A plain ZIP that holds the folders of the
//! recordings as they lie in the data folder, so any other program can open and make one as well.

use crate::phone;
use crate::recording::{allowed_file, Recording, Session};
use crate::server::{is_id, random_hex, recording_folder, MAX_UPLOAD};
use anyhow::{ensure, Context, Result};
use std::collections::BTreeMap;
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::SystemTime;
use zip::{write::SimpleFileOptions, CompressionMethod, ZipArchive, ZipWriter};

pub const EXTENSION: &str = "holoraw";

/// A recording that has arrived completely.
#[derive(Clone, Debug)]
pub struct RecordingInfo {
    pub id: String,
    pub title: String,
    pub photos: usize,
    /// Those that a phone added.
    pub phone: usize,
    pub bytes: u64,
    pub received: SystemTime,
}

/// Its last file, so the recording is complete once it is there.
const LAST: &str = "frames.jsonl";

/// Names and sizes in the order in which they are sent: the last one completes the recording.
fn files(dir: &Path) -> Result<Vec<(String, u64)>> {
    let mut list = vec![];
    for sub in ["", "images/", "depth/", "phone/"] {
        let Ok(entries) = std::fs::read_dir(dir.join(sub)) else { continue };
        for e in entries {
            let e = e?;
            let name = format!("{sub}{}", e.file_name().to_string_lossy());
            if allowed_file(&name) {
                list.push((name, e.metadata()?.len()));
            }
        }
    }
    list.sort_by(|a, b| (a.0 == LAST, &a.0).cmp(&(b.0 == LAST, &b.0)));
    Ok(list)
}

/// ZIP knows no time zone, so this is UTC, and only every second one.
fn to_zip(t: SystemTime) -> zip::DateTime {
    let t = time::OffsetDateTime::from(t);
    zip::DateTime::try_from(time::PrimitiveDateTime::new(t.date(), t.time())).unwrap_or_default()
}

fn from_zip(t: zip::DateTime) -> Option<SystemTime> {
    Some(time::PrimitiveDateTime::try_from(t).ok()?.assume_utc().into())
}

fn describe(dir: &Path) -> Result<RecordingInfo> {
    let received = std::fs::metadata(dir.join(LAST))?.modified()?;
    let session: Session = serde_json::from_slice(&std::fs::read(dir.join("session.json"))?)?;
    let files = files(dir)?;
    Ok(RecordingInfo {
        id: dir.file_name().unwrap_or_default().to_string_lossy().into(),
        title: if session.title.trim().is_empty() { "Untitled".into() } else { session.title },
        photos: files.iter().filter(|f| f.0.starts_with("images/")).count(),
        phone: files.iter().filter(|f| f.0.starts_with("phone/")).count(),
        bytes: files.iter().map(|f| f.1).sum(),
        received,
    })
}

/// Folders of the complete recordings and when their last file came. Quick, unlike `list`.
pub fn complete(data: &Path) -> Vec<(PathBuf, SystemTime)> {
    let Ok(entries) = std::fs::read_dir(recording_folder(data)) else { return vec![] };
    let mut all: Vec<_> = entries
        .filter_map(|e| {
            let e = e.ok()?;
            let at = is_id(&e.file_name().to_string_lossy()).then(|| std::fs::metadata(e.path().join(LAST)).ok())??;
            Some((e.path(), at.modified().ok()?))
        })
        .collect();
    all.sort();
    all
}

/// Complete recordings, newest first. A damaged one does not hide the others.
pub fn list(data: &Path) -> Vec<RecordingInfo> {
    let mut all: Vec<_> = complete(data).iter().filter_map(|(dir, _)| describe(dir).ok()).collect();
    all.sort_by(|a, b| (b.received, &b.title).cmp(&(a.received, &a.title)));
    all
}

/// Told the finished share from 0 to 1. Stops the work by returning false.
pub type Watch<'a> = &'a dyn Fn(f32) -> bool;

/// For `Watch`: goes on until `cancel` is set.
pub fn until<'a>(cancel: &'a AtomicBool, show: impl Fn(f32) + 'a) -> impl Fn(f32) -> bool + 'a {
    move |p| {
        show(p);
        !cancel.load(Ordering::Relaxed)
    }
}

struct Meter<'a> {
    done: u64,
    all: u64,
    watch: Watch<'a>,
}

impl Meter<'_> {
    fn add(&mut self, bytes: u64) -> Result<()> {
        self.done += bytes;
        ensure!((self.watch)((self.done as f64 / self.all.max(1) as f64).min(1.0) as f32), "cancelled");
        Ok(())
    }
}

/// Writes the recordings with these ids into one file, which appears only when it is complete.
pub fn export(data: &Path, ids: &[String], output: &Path, watch: Watch) -> Result<u64> {
    ensure!(!ids.is_empty(), "there is no complete recording");
    let mut all = vec![];
    for id in ids {
        let dir = recording_folder(data).join(id);
        ensure!(is_id(id) && dir.join(LAST).is_file(), "there is no complete recording {id}");
        all.push((id, files(&dir)?, dir));
    }
    let mut meter = Meter { done: 0, all: all.iter().flat_map(|r| &r.1).map(|f| f.1).sum(), watch };
    let mut part = output.as_os_str().to_owned();
    part.push(".part");
    let part = PathBuf::from(part);
    let mut write = || -> Result<()> {
        // Photos do not get any smaller.
        let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        let file = File::create(&part).with_context(|| format!("cannot write {}", part.display()))?;
        let mut zip = ZipWriter::new(BufWriter::with_capacity(1 << 20, file));
        for (id, files, dir) in &all {
            let received = std::fs::metadata(dir.join(LAST))?.modified()?;
            let stored = stored.last_modified_time(to_zip(received));
            for (name, _) in files {
                zip.start_file(format!("{id}/{name}"), stored)?;
                let data = std::fs::read(dir.join(name)).with_context(|| format!("cannot read {id}/{name}"))?;
                zip.write_all(&data)?;
                meter.add(data.len() as u64)?;
            }
        }
        zip.finish()?.flush()?;
        std::fs::rename(&part, output).with_context(|| format!("cannot write {}", output.display()))
    };
    write().inspect_err(|_| drop(std::fs::remove_file(&part)))?;
    Ok(std::fs::metadata(output)?.len())
}

#[derive(Debug, Default)]
pub struct Imported {
    /// Ids of the new recordings.
    pub added: Vec<String>,
    /// These were here before and stay as they are, except for photos from a phone.
    pub known: usize,
    /// Photos from a phone that were new for them.
    pub phone: usize,
    /// What is wrong with the others.
    pub broken: Vec<String>,
}

impl std::fmt::Display for Imported {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(f, "{} imported", count(self.added.len()))?;
        if self.known > 0 {
            write!(f, ", {} already here", self.known)?;
        }
        if self.phone > 0 {
            write!(f, ", {} new photos from a phone", self.phone)?;
        }
        if !self.broken.is_empty() {
            write!(f, ", {} unusable ({})", self.broken.len(), self.broken.join("; "))?;
        }
        Ok(())
    }
}

pub fn count(recordings: usize) -> String {
    format!("{recordings} recording{}", if recordings == 1 { "" } else { "s" })
}

/// Id and file of an entry. Folders around it do not matter, everything else in the archive is ignored.
fn place(name: &str) -> Option<(String, String)> {
    let name = name.replace('\\', "/");
    let parts: Vec<&str> = name.split('/').collect();
    let i = parts.iter().position(|p| is_id(p))?;
    let file = parts[i + 1..].join("/");
    // Together with the id the only names that ever become a path.
    allowed_file(&file).then(|| (parts[i].to_lowercase(), file))
}

/// Adds the recordings of a file to those of this PC. They keep their ids, so none is added twice, and a scan that was
/// computed elsewhere still belongs to its recording.
pub fn import(data: &Path, input: &Path, watch: Watch) -> Result<Imported> {
    let file = File::open(input).with_context(|| format!("cannot open {}", input.display()))?;
    let mut zip = ZipArchive::new(BufReader::with_capacity(1 << 20, file)).context("this is not a .holoraw file")?;
    let mut found: BTreeMap<String, Vec<(usize, String)>> = BTreeMap::new();
    let mut meter = Meter { done: 0, all: 0, watch };
    for i in 0..zip.len() {
        let Some((id, name)) = zip.name_for_index(i).and_then(place) else { continue };
        meter.all += zip.by_index_raw(i)?.size();
        found.entry(id).or_default().push((i, name));
    }
    ensure!(!found.is_empty(), "the file contains no recordings");
    let folder = recording_folder(data);
    std::fs::create_dir_all(&folder)?;
    let mut result = Imported::default();
    for (id, entries) in found {
        let target = folder.join(&id);
        if target.exists() {
            result.known += 1;
            for (i, name) in entries {
                let size = zip.by_index_raw(i)?.size();
                if name.starts_with("phone/") {
                    let mut bytes = vec![];
                    let read = zip.by_index(i).map(|e| e.take(MAX_UPLOAD as u64 + 1).read_to_end(&mut bytes));
                    let usable = matches!(read, Ok(Ok(n)) if n <= MAX_UPLOAD) && phone::check(&bytes).is_ok();
                    let added = if usable { phone::add(&phone::folder(&target), &bytes) } else { Ok(false) };
                    match added {
                        Ok(new) => result.phone += new as usize,
                        Err(e) => result.broken.push(format!("{id}/{name}: {e:#}")),
                    }
                }
                meter.add(size)?;
            }
            continue;
        }
        // Under another name first, so half a recording never shows up.
        let tmp = folder.join(format!("import-{}", random_hex(8)?));
        let unpack = || -> Result<Option<String>> {
            for sub in ["images", "depth", "phone"] {
                std::fs::create_dir_all(tmp.join(sub))?;
            }
            let mut received = None;
            for (i, name) in entries {
                let mut bytes = vec![];
                let read = zip.by_index(i).map_err(anyhow::Error::from).and_then(|e| {
                    if name == LAST {
                        received = e.last_modified().and_then(from_zip);
                    }
                    e.take(MAX_UPLOAD as u64 + 1).read_to_end(&mut bytes)?;
                    ensure!(bytes.len() <= MAX_UPLOAD, "too large");
                    Ok(())
                });
                if let Err(e) = read {
                    return Ok(Some(format!("{id}/{name}: {e:#}")));
                }
                std::fs::write(tmp.join(&name), &bytes)?;
                meter.add(bytes.len() as u64)?;
            }
            if let Err(e) = Recording::load(&tmp) {
                return Ok(Some(format!("{id}: {e:#}")));
            }
            // Keeps the order of the list. Without it the recording counts as new.
            if let Some(t) = received {
                let _ = File::options().write(true).open(tmp.join(LAST)).and_then(|f| f.set_modified(t));
            }
            std::fs::rename(&tmp, &target)?;
            Ok(None)
        };
        let problem = unpack();
        if !matches!(problem, Ok(None)) {
            let _ = std::fs::remove_dir_all(&tmp);
        }
        match problem? {
            Some(text) => result.broken.push(text),
            None => result.added.push(id),
        }
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Temp(PathBuf);
    impl Temp {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("holoflat-raw-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const A: &str = "00000000000000aa";
    const B: &str = "00000000000000bb";

    fn everything(dir: &Path) -> Vec<(String, Vec<u8>)> {
        files(dir).unwrap().into_iter().map(|(n, _)| (n.clone(), std::fs::read(dir.join(n)).unwrap())).collect()
    }

    fn names(dir: &Path) -> Vec<String> {
        let mut all: Vec<String> =
            std::fs::read_dir(dir).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into()).collect();
        all.sort();
        all
    }

    #[test]
    fn photos_from_a_phone_travel_along_and_reach_a_recording_that_is_there_already() {
        let t = Temp::new("phone");
        let (here, there, file) = (t.0.join("here"), t.0.join("there"), t.0.join("a.holoraw"));
        let dir = here.join("recordings").join(A);
        crate::demo::write(&dir, 2).unwrap();
        let photo = |light: u8| {
            let mut data = vec![];
            let img = image::RgbImage::from_pixel(640, 480, image::Rgb([light; 3]));
            image::codecs::jpeg::JpegEncoder::new(&mut data).encode_image(&img).unwrap();
            data
        };
        let send = || {
            export(&here, &[A.to_string()], &file, &|_| true).unwrap();
            import(&there, &file, &|_| true).unwrap()
        };
        assert!(phone::add(&dir.join("phone"), &photo(10)).unwrap());
        assert_eq!((list(&here)[0].photos, list(&here)[0].phone), (2, 1));
        assert_eq!((send().added.len(), list(&there)[0].phone), (1, 1));

        assert!(!phone::add(&dir.join("phone"), &photo(10)).unwrap(), "the same photo");
        assert!(phone::add(&dir.join("phone"), &photo(200)).unwrap());
        std::fs::write(dir.join("phone/broken.jpg"), "x").unwrap();
        let again = send();
        assert_eq!((again.known, again.phone, again.broken.len()), (1, 1, 0));
        assert_eq!(names(&there.join("recordings").join(A).join("phone")), ["0001.jpg", "0002.jpg"]);
    }

    #[test]
    fn recordings_arrive_unchanged_on_the_other_pc() {
        let t = Temp::new("round");
        let (here, there, file) = (t.0.join("here"), t.0.join("there"), t.0.join("all.holoraw"));
        crate::demo::write(&here.join("recordings").join(A), 3).unwrap();
        crate::demo::write(&here.join("recordings").join(B), 2).unwrap();
        // Neither belongs into the file: an upload that is still running, and what is no part of a recording.
        std::fs::create_dir_all(here.join("recordings/00000000000000cc/images")).unwrap();
        std::fs::write(here.join("recordings").join(A).join("upload-1.part"), "x").unwrap();
        let received = |id: &str, t: u64| {
            let f = File::options().write(true).open(here.join("recordings").join(id).join(LAST)).unwrap();
            f.set_modified(SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(t)).unwrap();
        };
        received(A, 1_800_000_000);
        received(B, 1_700_000_000);
        let ids: Vec<String> = list(&here).into_iter().map(|r| r.id).collect();
        assert_eq!(ids, [A, B], "newest first");
        assert_eq!(list(&here).iter().find(|r| r.id == A).unwrap().photos, 3);

        let seen = std::cell::RefCell::new(vec![]);
        let watch = |p| {
            seen.borrow_mut().push(p);
            true
        };
        export(&here, &ids, &file, &watch).unwrap();
        assert!(seen.borrow().is_sorted() && *seen.borrow().last().unwrap() == 1.0);
        assert_eq!(names(&t.0), ["all.holoraw", "here"], "nothing half finished is left");
        let zip = ZipArchive::new(File::open(&file).unwrap()).unwrap();
        assert!(zip.file_names().all(|n| place(n).is_some()), "nothing else is in the file");

        let got = import(&there, &file, &|_| true).unwrap();
        assert_eq!((got.added.len(), got.known, got.broken.len()), (2, 0, 0));
        for id in [A, B] {
            let (a, b) = (here.join("recordings").join(id), there.join("recordings").join(id));
            assert_eq!(everything(&a), everything(&b));
            assert_eq!(Recording::load(&b).unwrap().images.len(), Recording::load(&a).unwrap().images.len());
        }
        let times = |data: &Path| list(data).into_iter().map(|r| (r.id, r.received)).collect::<Vec<_>>();
        assert_eq!(times(&there), times(&here));
        // Again: nothing twice, and nothing overwritten.
        let changed = there.join("recordings").join(A).join("images/changed.jpg");
        std::fs::write(&changed, "mine").unwrap();
        let again = import(&there, &file, &|_| true).unwrap();
        assert_eq!((again.added.len(), again.known), (0, 2));
        assert_eq!(again.to_string(), "0 recordings imported, 2 already here");
        assert!(changed.is_file());
        assert_eq!(names(&there.join("recordings")), [A, B]);
    }

    #[test]
    fn stopping_leaves_nothing_behind() {
        let t = Temp::new("stop");
        let (here, there, file) = (t.0.join("here"), t.0.join("there"), t.0.join("a.holoraw"));
        crate::demo::write(&here.join("recordings").join(A), 3).unwrap();
        let half = |p| p < 0.5;
        assert_eq!(export(&here, &[A.into()], &file, &half).unwrap_err().to_string(), "cancelled");
        assert_eq!(names(&t.0), ["here"]);
        export(&here, &[A.into()], &file, &|_| true).unwrap();
        assert_eq!(import(&there, &file, &half).unwrap_err().to_string(), "cancelled");
        assert!(names(&there.join("recordings")).is_empty());
        assert!(export(&here, &[], &file, &|_| true).is_err());
        assert!(export(&here, &[B.into()], &file, &|_| true).is_err());
        assert!(export(&here, &["../here".into()], &file, &|_| true).is_err());
        assert!(file.is_file(), "a failed export does not touch an older file");
    }

    #[test]
    fn foreign_files_do_no_harm() {
        let t = Temp::new("foreign");
        let (rec, data, file) = (t.0.join("rec"), t.0.join("data"), t.0.join("x.zip"));
        crate::demo::write(&rec, 2).unwrap();
        let make = |list: &[(String, Vec<u8>)]| {
            let mut zip = ZipWriter::new(File::create(&file).unwrap());
            // As other programs do it.
            let packed = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            for (name, bytes) in list {
                zip.start_file(name.as_str(), packed).unwrap();
                zip.write_all(bytes).unwrap();
            }
            zip.finish().unwrap();
        };
        let at = |prefix: &str| -> Vec<(String, Vec<u8>)> {
            everything(&rec).into_iter().map(|(n, b)| (format!("{prefix}{n}"), b)).collect()
        };

        // Packed by hand, with a folder around it, and with entries that want to get out.
        let mut list = at(&format!("my scans/{A}/"));
        for name in ["../../evil.jpg", "images/../../../evil.jpg", "evil.exe", "images/evil.exe", "C:/evil.jpg"] {
            list.push((format!("{A}/{name}"), b"evil".to_vec()));
        }
        // A recording without its list of photos.
        list.extend(at(&format!("{B}/")).into_iter().filter(|f| !f.0.ends_with(LAST)));
        make(&list);
        let got = import(&data, &file, &|_| true).unwrap();
        assert_eq!(got.added, [A]);
        assert!(got.broken.len() == 1 && got.broken[0].contains(LAST), "{:?}", got.broken);
        assert_eq!(everything(&data.join("recordings").join(A)), everything(&rec));
        assert_eq!(names(&data.join("recordings")), [A]);
        assert_eq!(names(&t.0), ["data", "rec", "x.zip"]);

        make(&[("readme.txt".into(), b"hello".to_vec())]);
        assert!(import(&data, &file, &|_| true).unwrap_err().to_string().contains("no recordings"));
        std::fs::write(&file, "no zip").unwrap();
        assert!(import(&data, &file, &|_| true).unwrap_err().to_string().contains("not a .holoraw"));

        // A damaged photo is found by its checksum.
        export(&data, &[A.into()], &file, &|_| true).unwrap();
        let mut bytes = std::fs::read(&file).unwrap();
        let middle = bytes.len() / 2;
        bytes[middle] ^= 0xff;
        std::fs::write(&file, bytes).unwrap();
        let got = import(&t.0.join("other"), &file, &|_| true).unwrap();
        assert_eq!((got.added.len(), got.broken.len()), (0, 1));
        assert!(names(&t.0.join("other/recordings")).is_empty());
    }
}
