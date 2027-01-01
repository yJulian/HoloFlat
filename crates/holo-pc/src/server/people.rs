//! Who a server works for: the one person whose PC this is, or several who do not see anything of each other.
//!
//! Each person has an `App` of their own with a folder of their own. A request gets the one that belongs to its key, and no
//! handler knows about any other. So nothing has to be checked there, and nothing can be forgotten.

use super::app::{say, App, Effort, Limits};
use super::meeting::Meetings;
use super::worker::Worker;
use super::{access, ip, visitor, Fail, Peer, Shared};
use crate::backend::Backend;
use anyhow::Result;
use axum::extract::FromRequestParts;
use axum::http::{request::Parts, HeaderMap, StatusCode};
use std::collections::HashMap;
use std::net::IpAddr;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Wrong codes in a minute, from one address and from all together. A code has 12 digits, so the second number is only there to
/// keep the list short. If it was low, somebody with many addresses could lock out everybody.
pub(super) const WRONG_CODES: (u32, u32) = (10, 3000);
const MINUTE: Duration = Duration::from_secs(60);
/// How often the server looks for people who were removed or signed out with `holoflat user`.
const LOOK: Duration = Duration::from_secs(3);

#[derive(Clone)]
pub enum House {
    One(Shared),
    Several(Arc<People>),
}

impl From<Shared> for House {
    fn from(app: Shared) -> Self {
        Self::One(app)
    }
}

impl House {
    pub(super) fn visitor(&self, headers: &HeaderMap, peer: &Peer) -> IpAddr {
        let behind_proxy = matches!(self, House::Several(people) if people.options.behind_proxy);
        visitor(headers, ip(peer), behind_proxy)
    }

    pub(super) fn meetings(&self) -> &Meetings {
        match self {
            House::One(app) => &app.meetings,
            House::Several(people) => &people.meetings,
        }
    }

    pub(super) fn note(&self, text: &str) {
        match self {
            House::One(app) => app.note(text),
            House::Several(_) => say(text),
        }
    }

    /// Cancels everything, see `App::stop`.
    pub fn stop(&self) {
        match self {
            House::One(app) => app.stop(),
            House::Several(people) => {
                let all: Vec<Shared> = people.open.lock().unwrap().values().cloned().collect();
                all.iter().for_each(|app| app.cancel_all());
                all.iter().for_each(|app| app.stop());
            }
        }
    }
}

/// The part of the server that belongs to whoever asks.
pub(super) struct Me(pub Shared);

impl FromRequestParts<House> for Me {
    type Rejection = Fail;

    async fn from_request_parts(parts: &mut Parts, _: &House) -> Result<Self, Fail> {
        // Put there by `auth`. Without it, somebody forgot to protect an address.
        parts.extensions.get().cloned().map(Me).ok_or_else(|| Fail(StatusCode::UNAUTHORIZED, "not paired".into()))
    }
}

pub struct Options {
    pub data: PathBuf,
    /// The most a computation may use, whatever a device asks for.
    pub effort: Effort,
    /// Bytes of recordings and scans for each person.
    pub room: Option<u64>,
    /// Addresses come from a proxy in front of this server.
    pub behind_proxy: bool,
}

pub struct People {
    options: Options,
    worker: Arc<Worker>,
    meetings: Arc<Meetings>,
    /// By id, from their first request on.
    open: Mutex<HashMap<String, Shared>>,
    wrong: Mutex<Wrong>,
}

/// Counts wrong codes.
#[derive(Default)]
pub(super) struct Wrong {
    since: Option<Instant>,
    all: u32,
    from: HashMap<IpAddr, u32>,
}

impl Wrong {
    pub fn is_too_much(&mut self, from: IpAddr, (each, all): (u32, u32)) -> bool {
        if self.since.is_none_or(|t| t.elapsed() > MINUTE) {
            *self = Wrong { since: Some(Instant::now()), ..Default::default() };
        }
        self.all >= all || self.from.get(&from).is_some_and(|n| *n >= each)
    }

    pub fn count(&mut self, from: IpAddr) {
        self.all += 1;
        *self.from.entry(from).or_default() += 1;
    }
}

impl People {
    pub fn start(options: Options, backends: Vec<Arc<dyn Backend>>) -> Result<Arc<Self>> {
        std::fs::create_dir_all(options.data.join("users"))?;
        let people = Arc::new(Self {
            options,
            worker: Worker::start(backends),
            meetings: Arc::new(Meetings::for_strangers()),
            open: Mutex::default(),
            wrong: Mutex::default(),
        });
        let weak = Arc::downgrade(&people);
        std::thread::spawn(move || {
            while let Some(people) = weak.upgrade() {
                people.look();
                drop(people);
                std::thread::sleep(LOOK);
            }
        });
        Ok(people)
    }

    /// Ends what is still going on for people who are not here any more.
    fn look(&self) {
        let data = &self.options.data;
        self.meetings.end_unless(|scans| {
            let id = scans.parent().and_then(|d| d.file_name()).unwrap_or_default().to_string_lossy();
            access::user(data, &id).is_some_and(|u| access::devices(data, &u) > 0)
        });
        let gone: Vec<(String, Shared)> = {
            let open = self.open.lock().unwrap();
            open.iter().filter(|(id, _)| access::user(data, id).is_none()).map(|(id, a)| (id.clone(), a.clone())).collect()
        };
        for (id, app) in gone {
            app.cancel_all();
            // Otherwise it is the turn of this one next time.
            if !app.is_working() && access::erase(data, &id).is_ok() {
                self.open.lock().unwrap().remove(&id);
            }
        }
        access::erase_removed(data, |id| self.open.lock().unwrap().contains_key(id));
    }

    /// Reads files, so not for a thread that others wait for.
    pub(super) fn with_key(&self, key: &str) -> Option<Shared> {
        let user = access::with_key(&self.options.data, key)?;
        if let Some(app) = self.open.lock().unwrap().get(&user.id) {
            return Some(app.clone());
        }
        // Without the lock, as it takes a while to add up what is stored.
        let limits = Limits { effort: Some(self.options.effort), room: self.options.room };
        let folder = access::folder(&self.options.data, &user.id);
        match App::of_person(folder, &user.name, limits, self.worker.clone(), self.meetings.clone()) {
            Ok(app) => Some(self.open.lock().unwrap().entry(user.id).or_insert(app).clone()),
            Err(e) => {
                say(&format!("{}: cannot be opened: {e:#}", user.name));
                None
            }
        }
    }

    /// The key for a device and the name of its person.
    pub(super) fn pair(&self, code: &str, from: IpAddr) -> Result<(String, String), Fail> {
        // One after the other, so that nobody gets more tries by asking a hundred times at once.
        let mut wrong = self.wrong.lock().unwrap();
        if wrong.is_too_much(from, WRONG_CODES) {
            return Err(Fail(StatusCode::TOO_MANY_REQUESTS, "too many wrong codes, try again in a minute".into()));
        }
        match access::redeem(&self.options.data, code)? {
            Some((user, key)) => {
                say(&format!("{}: a new device", user.name));
                Ok((key, user.name))
            }
            None => {
                wrong.count(from);
                Err(Fail(StatusCode::UNAUTHORIZED, "wrong pairing code".into()))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guessing_ends_soon() {
        let (mut wrong, a, b) = (Wrong::default(), IpAddr::from([1, 2, 3, 4]), IpAddr::from([1, 2, 3, 5]));
        for _ in 0..WRONG_CODES.0 {
            assert!(!wrong.is_too_much(a, WRONG_CODES));
            wrong.count(a);
        }
        assert!(wrong.is_too_much(a, WRONG_CODES) && !wrong.is_too_much(b, WRONG_CODES), "others can still come in");
        for i in 0..WRONG_CODES.1 {
            wrong.count(IpAddr::from(i.to_be_bytes()));
        }
        assert!(wrong.is_too_much(b, WRONG_CODES), "nor does it help to have many addresses");
        wrong.since = Instant::now().checked_sub(MINUTE * 2);
        assert!(!wrong.is_too_much(a, WRONG_CODES));
    }
}
