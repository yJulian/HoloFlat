//! cargo run --example align -- <recording> <new folder>
//! Writes a copy of a recording with corrected poses, to compare results with and without.
use holo_pc::{align, recording::{Frame, Recording}};
use std::path::PathBuf;

fn main() -> anyhow::Result<()> {
    let args: Vec<PathBuf> = std::env::args().skip(1).map(PathBuf::from).collect();
    let [from, to] = args.as_slice() else { anyhow::bail!("align <recording> <new folder>") };
    let mut rec = Recording::load(from)?;
    let start = std::time::Instant::now();
    let r = align::align(&mut rec, |_| Ok(()))?;
    println!("{} pairs, surfaces {:.1} -> {:.1} cm apart, moved up to {:.1} cm, {:.1} s",
        r.pairs, r.before * 100.0, r.after * 100.0, r.largest_shift * 100.0, start.elapsed().as_secs_f32());
    let frames = rec.images.iter().cloned().map(Frame::Image).chain(rec.depths.iter().cloned().map(Frame::Depth));
    let mut text = String::new();
    for f in frames {
        text += &(serde_json::to_string(&f)? + "\n");
    }
    for sub in ["images", "depth"] {
        std::fs::create_dir_all(to.join(sub))?;
        for e in std::fs::read_dir(from.join(sub))? {
            let e = e?;
            let _ = std::fs::hard_link(e.path(), to.join(sub).join(e.file_name()));
        }
    }
    std::fs::copy(from.join("session.json"), to.join("session.json"))?;
    std::fs::write(to.join("frames.jsonl"), text)?;
    Ok(())
}
