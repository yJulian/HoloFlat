//! Repairs a recording before it is computed: where the photos were taken from, and how bright they
//! are. No step may make a scan impossible, so each one that fails or does not help is left out.

use crate::backend::Job;
use crate::recording::Recording;
use crate::{align, colors, photos};
use anyhow::Result;

pub fn run(rec: &mut Recording, job: &Job) -> Result<()> {
    depth_maps(rec, job)?;
    photos(rec, job)?;
    colors(rec, job)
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
            // Of the output of a program only the end tells what went wrong.
            let text = format!("{e:#}");
            let (first, last) = (text.lines().next().unwrap_or_default(), text.lines().last().unwrap_or_default());
            let more = if first == last { String::new() } else { format!(" {last}") };
            (job.note)(&format!("Correction left out: {first}{more}"));
        }
    }
    Ok(())
}

pub fn depth_maps(rec: &mut Recording, job: &Job) -> Result<()> {
    if rec.depths.len() < 2 {
        return Ok(());
    }
    attempt(rec, job, |rec| {
        let r = align::align(rec, |p| {
            job.check()?;
            (job.progress)(0.0, &format!("Correcting positions from the depth maps, {:.0}%", p * 100.0));
            Ok(())
        })?;
        anyhow::ensure!(r.pairs > 0 && r.after < r.before, "the depth maps already fit together");
        let [shift, before, after] = [r.largest_shift, r.before, r.after].map(|v| v * 100.0);
        Ok(format!("Depth maps: positions moved by up to {shift:.1} cm, surfaces {after:.2} instead of {before:.2} cm apart"))
    })
}

pub fn photos(rec: &mut Recording, job: &Job) -> Result<()> {
    let Some(colmap) = photos::program() else { return Ok(()) };
    attempt(rec, job, |rec| {
        let r = photos::refine(rec, &colmap, job)?;
        anyhow::ensure!(r.error < 1.5, "the photos do not fit together ({:.1} pixels)", r.error);
        let shift = r.largest_shift * 100.0;
        let (n, all) = (r.photos, rec.images.len());
        Ok(format!("Photos: {n} of {all} positions moved by up to {shift:.1} cm, {} details {:.2} pixels off", r.details, r.error))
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
