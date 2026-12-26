//! cargo run --release --example poses -- <recording of "holoflat demo --rough">
//! Shows how close every correction comes to the true positions.
use holo_pc::{backend::Job, photos, prepare, recording::{Frame, Pose, Recording}};
use std::{path::PathBuf, sync::Arc, time::Instant};

fn main() -> anyhow::Result<()> {
    let dir = PathBuf::from(std::env::args().nth(1).expect("recording"));
    let truth: std::collections::HashMap<String, Pose> = std::fs::read_to_string(dir.join("truth.jsonl"))?
        .lines()
        .map(|l| match serde_json::from_str(l).unwrap() {
            Frame::Image(f) => (f.file, f.pose),
            Frame::Depth(f) => (f.file, f.pose),
        })
        .collect();
    let show = |what: &str, rec: &Recording| {
        let (a, b): (Vec<Pose>, Vec<Pose>) = rec.images.iter().map(|f| (f.pose, truth[&f.file])).unzip();
        let (turn, far) = photos::difference(&a, &b);
        println!("{what}: {:.1} mm, {:.3} degrees = {:.1} pixels", far * 1e3, turn.to_degrees(), turn * rec.images[0].fx as f64);
    };
    let mut rec = Recording::load(&dir)?;
    show("recorded ", &rec);
    let job = Job {
        recording: dir.clone(),
        work_dir: std::env::temp_dir().join("holoflat-poses"),
        max_splats: 0,
        steps: 0,
        correct: true,
        holdout: 0,
        progress: Arc::new(|_, t| eprint!("\r{t}          ")),
        note: Arc::new(|t| println!("\r{t}          ")),
        cancel: Default::default(),
    };
    let t = Instant::now();
    prepare::depth_maps(&mut rec, &job)?;
    show("depth maps", &rec);
    println!("{:.0} s", t.elapsed().as_secs_f32());
    let t = Instant::now();
    prepare::photos(&mut rec, &job)?;
    show("photos    ", &rec);
    println!("{:.0} s, focal lengths {:.1} and {:.1}", t.elapsed().as_secs_f32(), rec.images[0].fx, rec.images[1].fx);
    Ok(())
}
