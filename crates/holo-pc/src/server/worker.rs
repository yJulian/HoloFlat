//! Computes one recording after the other, since each fills the graphics card.

use super::app::App;
use crate::backend::Backend;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Weak};

pub(super) struct Queued {
    pub app: Weak<App>,
    /// The data folder of the person who waits for it.
    pub who: PathBuf,
    pub id: String,
    pub backend: Arc<dyn Backend>,
    pub max_splats: u32,
    pub steps: u32,
    pub fixer: bool,
    pub cancel: Arc<AtomicBool>,
}

/// Shared by everybody on a server.
pub(super) struct Worker {
    pub backends: Vec<Arc<dyn Backend>>,
    queue: mpsc::Sender<Queued>,
}

impl Worker {
    /// The thread ends when nobody holds the worker any more.
    pub fn start(backends: Vec<Arc<dyn Backend>>) -> Arc<Self> {
        let (queue, rx) = mpsc::channel::<Queued>();
        std::thread::spawn(move || {
            let (mut waiting, mut turns) = (Vec::new(), Turns::default());
            loop {
                if waiting.is_empty() {
                    let Ok(q) = rx.recv() else { break };
                    waiting.push(q);
                }
                waiting.extend(rx.try_iter());
                waiting.retain(|q| !q.cancel.load(Ordering::Relaxed));
                let Some(i) = turns.next(waiting.iter().map(|q| &q.who)) else { continue };
                let q = waiting.remove(i);
                if let Some(app) = q.app.upgrade() {
                    app.work(q);
                }
            }
        });
        Arc::new(Self { backends, queue })
    }

    pub fn add(&self, q: Queued) -> anyhow::Result<()> {
        self.queue.send(q).map_err(|_| anyhow::anyhow!("computations are not possible any more"))
    }
}

/// Whoever had no turn for the longest time comes next, so ten recordings of one person do not hold up all others.
#[derive(Default)]
struct Turns {
    last: HashMap<PathBuf, u64>,
    now: u64,
}

impl Turns {
    fn next<'a>(&mut self, waiting: impl Iterator<Item = &'a PathBuf>) -> Option<usize> {
        let of = |who: &PathBuf| self.last.get(who).copied().unwrap_or(0);
        let (i, who) = waiting.enumerate().min_by_key(|(_, who)| of(who))?;
        self.now += 1;
        self.last.insert(who.clone(), self.now);
        Some(i)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn everybody_gets_a_turn() {
        let mut waiting: Vec<PathBuf> = ["ada", "ada", "ada", "bo", "cy", "bo"].map(PathBuf::from).to_vec();
        let (mut turns, mut order) = (Turns::default(), vec![]);
        while let Some(i) = turns.next(waiting.iter()) {
            order.push(waiting.remove(i).display().to_string());
        }
        assert_eq!(order, ["ada", "bo", "cy", "ada", "bo", "ada"]);
    }
}
