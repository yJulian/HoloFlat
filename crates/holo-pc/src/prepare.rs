//! Repairs a recording before it is computed: where the photos were taken from, what the depth sensor invented, and how
//! bright the photos are. No step may make a scan impossible, so each one that fails or does not help is left out.

use crate::backend::{brief, Job};
use crate::recording::Recording;
use crate::{colors, depth, phone, photos};
use anyhow::Result;

pub fn run(rec: &mut Recording, job: &Job) -> Result<()> {
    photos(rec, job)?;
    let placed = phone_places(rec, job);
    let _ = std::fs::remove_dir_all(job.work_dir.join("photos")); // hundreds of megabytes that nobody needs again
    let placed = placed?;
    depth_maps(rec, job)?;
    colors(rec, job)?;
    phone_colors(rec, job, placed)
}

/// They need the corrected positions of the headset.
fn phone_places(rec: &Recording, job: &Job) -> Result<Vec<phone::Placed>> {
    let files = phone::files(&job.phone.clone().unwrap_or_else(|| phone::folder(&rec.dir)));
    if files.is_empty() {
        let _ = std::fs::remove_dir_all(job.work_dir.join("phone")); // of photos that were removed since
        return Ok(vec![]);
    }
    let result = match photos::program() {
        Some(colmap) => phone::place(rec, &files, &colmap, job),
        None => Err(anyhow::anyhow!("COLMAP is missing")),
    };
    job.check()?;
    Ok(match result {
        Ok(placed) => {
            (job.note)(&format!("Phone: {} of {} photos placed", placed.len(), files.len()));
            placed
        }
        Err(e) => {
            (job.note)(&format!("Phone photos left out: {}", brief(&e)));
            vec![]
        }
    })
}

fn phone_colors(rec: &mut Recording, job: &Job, placed: Vec<phone::Placed>) -> Result<()> {
    if placed.is_empty() {
        return Ok(());
    }
    attempt(rec, job, |rec| {
        let r = phone::finish(rec, placed, job)?;
        let [before, after] = [r.before, r.after].map(|v| v * 100.0);
        Ok(format!("Phone: colours differ from the headset by {after:.1}% instead of {before:.1}%"))
    })
}

/// Keeps the change only if the step succeeds. Cancelling is the only error that gets through.
fn attempt(rec: &mut Recording, job: &Job, step: impl FnOnce(&mut Recording) -> Result<String>) -> Result<()> {
    let before = rec.clone();
    let result = step(rec);
    job.check()?;
    match result {
        Ok(text) => (job.note)(&text),
        Err(e) => {
            *rec = before;
            (job.note)(&format!("Correction left out: {}", brief(&e)));
        }
    }
    Ok(())
}

/// Straight from the positions of the headset. Laying the depth maps onto each other first makes them worse, since the
/// sensor is only right to some centimetres.
pub fn photos(rec: &mut Recording, job: &Job) -> Result<()> {
    let Some(colmap) = photos::program() else { return Ok(()) };
    attempt(rec, job, |rec| {
        let r = photos::refine(rec, &colmap, job)?;
        anyhow::ensure!(r.error < 1.5, "the photos do not fit together ({:.1} pixels)", r.error);
        let (n, all, details, error) = (r.photos, rec.images.len(), r.details, r.error);
        let (shift, percent) = (r.largest_shift * 100.0, (r.larger - 1.0) * 100.0);
        let moved = format!("Photos: {n} of {all} positions moved by up to {shift:.1} cm");
        let size = match percent {
            p if p >= 0.05 => format!(", room {p:.1}% larger"),
            p if p <= -0.05 => format!(", room {:.1}% smaller", -p),
            _ => String::new(),
        };
        Ok(format!("{moved}, {details} details {error:.2} pixels off{size}"))
    })
}

pub fn depth_maps(rec: &mut Recording, job: &Job) -> Result<()> {
    if rec.depths.is_empty() {
        return Ok(());
    }
    attempt(rec, job, |rec| {
        let wrong = 100.0 * depth::check(rec, |p| {
            job.check()?;
            (job.progress)(0.0, &format!("Comparing the depth maps, {:.0}%", p * 100.0));
            Ok(())
        })?;
        Ok(if wrong < 0.05 {
            "Depth maps: they agree with each other".into()
        } else {
            format!("Depth maps: {wrong:.1}% left out, others look right through there")
        })
    })
}

pub fn colors(rec: &mut Recording, job: &Job) -> Result<()> {
    if rec.depths.is_empty() {
        return Ok(());
    }
    attempt(rec, job, |rec| {
        let r = colors::even_out(rec, |p| {
            job.check()?;
            (job.progress)(0.0, &format!("Evening out the brightness, {:.0}%", p * 100.0));
            Ok(())
        })?;
        anyhow::ensure!(r.after < r.before * 0.9, "the photos are equally bright already");
        let [before, after] = [r.before, r.after].map(|v| v * 100.0);
        Ok(format!("Brightness: photos of the same spot differ by {after:.1}% instead of {before:.1}%"))
    })
}
