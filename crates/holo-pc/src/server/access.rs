//! Who may use a server for several people. Everything is a small file in the data folder, so `holoflat user` works while the
//! server runs, and what it changes counts from the next request on:
//!
//! - `users/<id>/user.json`: the name. Beside it lies all that belongs to this person
//! - `users/<id>/removed`: this person is not here any more, and what is left will be deleted
//! - `access/codes/<hash>.json`: a code that lets one device in, once
//! - `access/devices/<hash>.json`: a device that is in
//!
//! Codes and keys themselves are written down nowhere, only their hashes.

use super::app::{new_code as digits, random_hex};
use crate::now_unix;
use anyhow::{ensure, Context, Result};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

pub const CODE_LENGTH: usize = 12;
/// A code that nobody used is good for a week.
const CODE_SECONDS: u64 = 7 * 24 * 3600;
const NAME_LENGTH: usize = 40;
const REMOVED: &str = "removed";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct User {
    /// The name of the folder.
    pub id: String,
    pub name: String,
}

#[derive(Serialize, Deserialize)]
struct About {
    name: String,
    since: u64,
}

#[derive(Serialize, Deserialize)]
struct Code {
    user: String,
    until: u64,
}

#[derive(Serialize, Deserialize)]
struct Device {
    user: String,
    since: u64,
}

pub fn folder(data: &Path, id: &str) -> PathBuf {
    data.join("users").join(id)
}

fn entry(data: &Path, kind: &str, secret: &str) -> PathBuf {
    let hash: String = Sha256::digest(secret.as_bytes()).iter().map(|b| format!("{b:02x}")).collect();
    data.join("access").join(kind).join(hash + ".json")
}

fn read<T: DeserializeOwned>(file: &Path) -> Option<T> {
    serde_json::from_slice(&std::fs::read(file).ok()?).ok()
}

/// Nobody ever sees half of it.
fn write(file: &Path, value: &impl Serialize) -> Result<()> {
    std::fs::create_dir_all(file.parent().context("no folder")?)?;
    let part = file.with_extension(format!("{}.part", random_hex(8)?));
    std::fs::write(&part, serde_json::to_vec_pretty(value)?)?;
    std::fs::rename(&part, file).with_context(|| format!("cannot write {}", file.display()))
}

pub fn user(data: &Path, id: &str) -> Option<User> {
    let here = super::is_id(id) && !folder(data, id).join(REMOVED).exists();
    here.then(|| read::<About>(&folder(data, id).join("user.json")))?.map(|a| User { id: id.into(), name: a.name })
}

/// By name.
pub fn list(data: &Path) -> Vec<User> {
    let folders = std::fs::read_dir(data.join("users")).into_iter().flatten().flatten();
    let mut all: Vec<User> = folders.filter_map(|e| user(data, &e.file_name().to_string_lossy())).collect();
    all.sort_by_key(|u| u.name.to_lowercase());
    all
}

pub fn find(data: &Path, name: &str) -> Result<User> {
    let name = name.trim().to_lowercase();
    list(data).into_iter().find(|u| u.name.to_lowercase() == name).with_context(|| format!("there is nobody called '{name}'"))
}

pub fn add(data: &Path, name: &str) -> Result<User> {
    let name = name.trim();
    let fine = !name.is_empty() && name.chars().count() <= NAME_LENGTH && !name.chars().any(char::is_control);
    ensure!(fine, "a name has 1 to {NAME_LENGTH} letters");
    ensure!(find(data, name).is_err(), "there is somebody called '{name}' already");
    let user = User { id: random_hex(8)?, name: name.into() };
    write(&folder(data, &user.id).join("user.json"), &About { name: name.into(), since: now_unix() })?;
    Ok(user)
}

/// Lets one more device in. An older code of the same person that nobody used does not work any more.
pub fn new_code(data: &Path, user: &User) -> Result<String> {
    forget(data, "codes", |c: &Code| c.user == user.id || c.until < now_unix())?;
    let code = digits(CODE_LENGTH)?;
    write(&entry(data, "codes", &code), &Code { user: user.id.clone(), until: now_unix() + CODE_SECONDS })?;
    Ok(code)
}

/// The key for a device that shows this code. None if the code is wrong, too old or was used already.
pub fn redeem(data: &Path, code: &str) -> Result<Option<(User, String)>> {
    let file = entry(data, "codes", code);
    let Some(c) = read::<Code>(&file) else { return Ok(None) };
    // Of two devices with the same code only one can delete it.
    if std::fs::remove_file(&file).is_err() || c.until < now_unix() {
        return Ok(None);
    }
    let Some(user) = user(data, &c.user) else { return Ok(None) };
    let key = random_hex(16)?;
    write(&entry(data, "devices", &key), &Device { user: user.id.clone(), since: now_unix() })?;
    Ok(Some((user, key)))
}

/// Whose key this is.
pub fn with_key(data: &Path, key: &str) -> Option<User> {
    user(data, &read::<Device>(&entry(data, "devices", key))?.user)
}

pub fn devices(data: &Path, user: &User) -> usize {
    entries::<Device>(data, "devices").iter().filter(|(_, d)| d.user == user.id).count()
}

/// No device of this person gets in any more, until there is a new code. Recordings and scans stay.
pub fn sign_out(data: &Path, user: &User) -> Result<()> {
    forget(data, "codes", |c: &Code| c.user == user.id)?;
    forget(data, "devices", |d: &Device| d.user == user.id)
}

/// With all recordings and scans. False if a computation still holds some of it: then the server deletes the rest.
pub fn remove(data: &Path, user: &User) -> Result<bool> {
    sign_out(data, user)?;
    std::fs::write(folder(data, &user.id).join(REMOVED), "")?;
    Ok(erase(data, &user.id).is_ok())
}

/// Everything of somebody who was removed. The mark goes last, so that it can be tried again.
pub(super) fn erase(data: &Path, id: &str) -> std::io::Result<()> {
    let dir = folder(data, id);
    let Ok(entries) = std::fs::read_dir(&dir) else { return Ok(()) };
    for e in entries {
        let e = e?;
        if e.file_type()?.is_dir() {
            std::fs::remove_dir_all(e.path())?;
        } else if e.file_name() != REMOVED {
            std::fs::remove_file(e.path())?;
        }
    }
    std::fs::remove_dir_all(dir)
}

/// What an earlier try has left.
pub(super) fn erase_removed(data: &Path, in_use: impl Fn(&str) -> bool) {
    for e in std::fs::read_dir(data.join("users")).into_iter().flatten().flatten() {
        let id = e.file_name().to_string_lossy().to_string();
        if super::is_id(&id) && e.path().join(REMOVED).exists() && !in_use(&id) {
            let _ = erase(data, &id);
        }
    }
}

fn entries<T: DeserializeOwned>(data: &Path, kind: &str) -> Vec<(PathBuf, T)> {
    let files = std::fs::read_dir(data.join("access").join(kind)).into_iter().flatten().flatten();
    files.filter_map(|e| Some((e.path(), read(&e.path())?))).collect()
}

fn forget<T: DeserializeOwned>(data: &Path, kind: &str, which: impl Fn(&T) -> bool) -> Result<()> {
    for (file, _) in entries(data, kind).iter().filter(|(_, e)| which(e)) {
        // The server may have taken a code in the same moment.
        if let Err(e) = std::fs::remove_file(file) {
            ensure!(e.kind() == std::io::ErrorKind::NotFound, "cannot delete {}: {e}", file.display());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_code_lets_one_device_in() {
        let data = std::env::temp_dir().join(format!("holoflat-access-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&data);
        let (ada, bo) = (add(&data, " Ada ").unwrap(), add(&data, "Bo").unwrap());
        assert!(add(&data, "ada").is_err() && add(&data, "  ").is_err() && add(&data, "a\nb").is_err());
        assert_eq!(list(&data), [ada.clone(), bo.clone()]);

        let old = new_code(&data, &ada).unwrap();
        let code = new_code(&data, &ada).unwrap();
        assert!(code.len() == CODE_LENGTH && code.bytes().all(|b| b.is_ascii_digit()));
        assert!(redeem(&data, &old).unwrap().is_none(), "only the newest code counts");
        let (who, key) = redeem(&data, &code).unwrap().unwrap();
        assert_eq!(who, ada);
        assert!(redeem(&data, &code).unwrap().is_none(), "once");
        assert_eq!(with_key(&data, &key), Some(ada.clone()));
        assert!(with_key(&data, "").is_none() && with_key(&data, "../../users").is_none());

        // Neither is on the disk.
        let mut text = String::new();
        for (f, _) in entries::<serde_json::Value>(&data, "devices") {
            text += &(f.display().to_string() + &std::fs::read_to_string(f).unwrap());
        }
        assert!(text.contains(&ada.id) && !text.contains(&key));

        write(&entry(&data, "codes", "000000000001"), &Code { user: bo.id.clone(), until: now_unix() - 1 }).unwrap();
        assert!(redeem(&data, "000000000001").unwrap().is_none(), "too old");

        let (_, second) = redeem(&data, &new_code(&data, &bo).unwrap()).unwrap().unwrap();
        assert_eq!((devices(&data, &ada), devices(&data, &bo)), (1, 1));
        sign_out(&data, &ada).unwrap();
        assert!(with_key(&data, &key).is_none() && with_key(&data, &second).is_some());
        assert!(remove(&data, &bo).unwrap());
        assert!(with_key(&data, &second).is_none() && !folder(&data, &bo.id).exists());
        assert_eq!(list(&data), [ada.clone()]);

        // As after a try that could not delete everything.
        std::fs::write(folder(&data, &ada.id).join(REMOVED), "").unwrap();
        assert!(list(&data).is_empty());
        erase_removed(&data, |_| true);
        assert!(folder(&data, &ada.id).exists());
        erase_removed(&data, |_| false);
        assert!(!folder(&data, &ada.id).exists());
        std::fs::remove_dir_all(&data).unwrap();
    }
}
