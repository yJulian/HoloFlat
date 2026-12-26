//! What the commands print, and how they are stopped.

use holo_pc::backend::Progress;
use holo_pc::server::{App, JobState};
use std::collections::HashSet;
use std::io::IsTerminal;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Resolves on Ctrl+C or when the system asks the program to end, as `docker stop` does.
pub async fn stopped() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        if let Ok(mut end) = signal(SignalKind::terminate()) {
            tokio::select! {
                _ = end.recv() => {}
                _ = tokio::signal::ctrl_c() => {}
            }
            return;
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}

/// Set as soon as the program should end, so that no helper program outlives it.
pub fn cancel_when_stopped() -> anyhow::Result<Arc<AtomicBool>> {
    let cancel = Arc::<AtomicBool>::default();
    let set = cancel.clone();
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    std::thread::spawn(move || {
        runtime.block_on(stopped());
        set.store(true, Ordering::Relaxed);
    });
    Ok(cancel)
}

/// Decides which steps are worth a line of their own: a new task, or another tenth of the way.
#[derive(Default)]
struct Steps {
    task: String,
    tenth: u32,
}

impl Steps {
    fn line(&mut self, p: f32, text: &str) -> Option<String> {
        // "Comparing the photos, 37%" belongs to the same task as before.
        let task = text.split(", ").next().unwrap_or_default();
        let tenth = (p * 10.0) as u32;
        if task.is_empty() || (task == self.task && tenth == self.tenth) {
            return None;
        }
        (self.task, self.tenth) = (task.into(), tenth);
        Some(format!("{:3.0}% {task}", p * 100.0))
    }
}

/// One line that keeps changing in a terminal, otherwise a few lines for a log.
pub fn progress() -> Progress {
    if std::io::stderr().is_terminal() {
        return Arc::new(|p, t| eprint!("\r{:3.0}% {t}   ", p * 100.0));
    }
    let steps = Mutex::<Steps>::default();
    Arc::new(move |p, t| {
        if let Some(l) = steps.lock().unwrap().line(p, t) {
            eprintln!("{l}");
        }
    })
}

/// Lines that stay, printed over the changing one.
pub fn notes() -> Arc<dyn Fn(&str) + Send + Sync> {
    let terminal = std::io::stderr().is_terminal();
    Arc::new(move |t| if terminal { eprintln!("\r{t}          ") } else { eprintln!("{t}") })
}

/// Prints what the window would show, as long as the server lives.
pub fn follow(app: &Arc<App>) {
    app.print_notes();
    let (app, mut code) = (Arc::downgrade(app), app.pairing_code());
    std::thread::spawn(move || {
        let (mut steps, mut running, mut failed) = (Steps::default(), String::new(), HashSet::new());
        while let Some(app) = app.upgrade() {
            let now = app.snapshot();
            if now.code != code {
                code = now.code;
                println!("Pairing code: {code}");
            }
            for j in now.jobs {
                match j.status.state {
                    JobState::Running => {
                        if running != j.id {
                            (running, steps) = (j.id.clone(), Steps::default());
                        }
                        failed.remove(&j.id);
                        if let Some(l) = steps.line(j.status.progress, &j.status.message) {
                            println!("{}: {l}", j.title);
                        }
                    }
                    JobState::Failed if failed.insert(j.id) => println!("{}: {}", j.title, j.status.message),
                    _ => {}
                }
            }
            drop(app);
            std::thread::sleep(Duration::from_millis(500));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_log_gets_few_lines() {
        let mut s = Steps::default();
        let lines: Vec<String> = (0..=100)
            .filter_map(|i| s.line(0.0, &format!("Comparing the photos, {i}%")))
            .chain((0..=100).filter_map(|i| Steps::default().line(i as f32 / 100.0, "")))
            .collect();
        assert_eq!(lines, ["  0% Comparing the photos"]);
        assert_eq!((0..=100).filter_map(|i| s.line(i as f32 / 100.0, "Computing")).count(), 11);
    }
}
