//! cargo run --release --example compare -- <recording> <name:steps:splats:growth percent[:splats to grow to]>...
//! Corrects a recording once, trains it with different settings and measures each on unseen photos.
use holo_format::{ply, Splat};
use holo_pc::{backend::{Backend, Job, ProcessBackend}, prepare, recording::Recording, score::score};
use std::{fs::File, io::BufReader, path::PathBuf, sync::Arc, time::Instant};

fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let dir = PathBuf::from(&args[0]);
    let mut rec = Recording::load(&dir)?;
    let mut job = Job {
        recording: dir.clone(),
        work_dir: dir.with_extension("compare"),
        max_splats: 0,
        steps: 0,
        correct: true,
        holdout: 8,
        phone: None,
        progress: Arc::new(|_, _| {}),
        note: Arc::new(|t| println!("{t}")),
        cancel: Default::default(),
    };
    prepare::run(&mut rec, &job)?;
    let unseen = rec.hold_out(job.holdout);
    let toml = std::fs::read_to_string("backends/brush.toml")?;
    let even = rec.clone();
    for a in &args[1..] {
        rec = even.clone();
        if a.starts_with("plain") {
            rec.images.iter_mut().for_each(|f| (f.gain, f.shade) = ([1.0; 3], Default::default()));
        }
        let v: Vec<&str> = a.split(':').collect();
        let growth: u32 = v[3].parse()?;
        (job.steps, job.max_splats) = (v[1].parse()?, v[2].parse()?);
        let mut b: ProcessBackend = toml::from_str(&toml)?;
        let set = |b: &mut ProcessBackend, steps: u32| {
            let at = b.args.iter().position(|a| a == "--growth-stop-iter").unwrap() + 1;
            b.args[at] = (steps * growth / 100).to_string();
        };
        set(&mut b, job.steps);
        let t = Instant::now();
        let read = |p| -> anyhow::Result<Vec<Splat>> { ply::read(BufReader::new(File::open(p)?)) };
        let full = read(b.run(&rec, &job, None)?)?;
        print!("{a}: {} splats {:.2} dB, {:.0} s", full.len(), score(&full, &rec, &unseen)?, t.elapsed().as_secs_f32());
        // A fifth number lets the result grow on to that many splats in half as many steps.
        if let Some(most) = v.get(4) {
            let more = Job { max_splats: most.parse()?, steps: job.steps / 2, ..job.clone() };
            set(&mut b, more.steps);
            let t = Instant::now();
            let big = read(b.run(&rec, &more, Some(&full))?)?;
            print!("; grown to {} splats {:.2} dB, {:.0} s", big.len(), score(&big, &rec, &unseen)?, t.elapsed().as_secs_f32());
        }
        println!();
    }
    Ok(())
}
