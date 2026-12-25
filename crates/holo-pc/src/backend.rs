//! Compute backends. Everything outside this file only knows the `Backend` trait.
//! GPU trainers run as separate programs described by backends/*.toml, so CUDA, Vulkan
//! or ROCm can be swapped without touching or recompiling HoloFlat.

use crate::recording::Recording;
use anyhow::{bail, ensure, Context, Result};
use glam::{Mat3, Quat, Vec3};
use holo_format::{ply, Splat};
use serde::Deserialize;
use std::collections::HashMap;
use std::fs::File;
use std::io::{BufRead, BufReader, BufWriter};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Takes the finished share from 0 to 1 and what is being done.
pub type Progress = Arc<dyn Fn(f32, &str) + Send + Sync>;

#[derive(Clone)]
pub struct Job {
    pub recording: PathBuf,
    pub work_dir: PathBuf,
    pub max_splats: u32,
    pub steps: u32,
    pub progress: Progress,
    pub cancel: Arc<AtomicBool>,
}

impl Job {
    fn check(&self) -> Result<()> {
        ensure!(!self.cancel.load(Ordering::Relaxed), "cancelled");
        Ok(())
    }
}

pub trait Backend: Send + Sync {
    fn id(&self) -> &str;
    fn label(&self) -> &str;
    /// Compute API: "cpu", "cuda", "vulkan", "rocm".
    fn compute(&self) -> &str;
    /// Err explains what is missing on this PC.
    fn probe(&self) -> Result<()>;
    /// Produces a splat PLY in the coordinate system of the recording.
    fn run(&self, job: &Job) -> Result<PathBuf>;
}

/// Fuses depth maps and photos on the CPU. Quick and always available, but not photorealistic.
pub struct Preview;

impl Backend for Preview {
    fn id(&self) -> &str {
        "preview"
    }
    fn label(&self) -> &str {
        "Quick preview"
    }
    fn compute(&self) -> &str {
        "cpu"
    }
    fn probe(&self) -> Result<()> {
        Ok(())
    }
    fn run(&self, job: &Job) -> Result<PathBuf> {
        let rec = Recording::load(&job.recording)?;
        let splats = fuse(&rec, job)?;
        let out = job.work_dir.join("preview.ply");
        ply::write(BufWriter::new(File::create(&out)?), &splats)?;
        Ok(out)
    }
}

#[derive(Default)]
struct Voxel {
    pos: Vec3,
    normal: Vec3,
    color: Vec3,
    n: f32,
    colored: f32,
}

fn fuse(rec: &Recording, job: &Job) -> Result<Vec<Splat>> {
    ensure!(!rec.depths.is_empty(), "the recording contains no depth maps");
    const MAX_COLOR_GAP_NS: u64 = 1_000_000_000;
    let mut size = 0.02f32;
    let mut voxels: HashMap<[i32; 3], Voxel> = HashMap::new();
    let mut photo: Option<(String, image::RgbImage)> = None;

    for (i, d) in rec.depths.iter().enumerate() {
        job.check()?;
        (job.progress)(i as f32 / rec.depths.len() as f32, "Merging depth maps");
        let depth = rec.read_depth(d)?;
        let img = rec.nearest_image(d.t_ns);
        if photo.as_ref().is_none_or(|p| p.0 != img.file) {
            let rgb = image::open(rec.dir.join(&img.file)).with_context(|| img.file.clone())?.to_rgb8();
            photo = Some((img.file.clone(), rgb));
        }
        let rgb = &photo.as_ref().unwrap().1;
        let color_ok = img.t_ns.abs_diff(d.t_ns) <= MAX_COLOR_GAP_NS;
        let (rot, origin) = (d.pose.rotation(), d.pose.position());
        let (cam_inv, cam_pos) = (img.pose.rotation().inverse(), img.pose.position());
        let (w, h) = (d.w as usize, d.h as usize);
        let point = |x: usize, y: usize| -> Option<Vec3> {
            let z = depth[y * w + x] as f32 / 1000.0;
            // Below 0.2 m the sensor is unreliable, far away it is too coarse.
            if !(0.2..=5.0).contains(&z) {
                return None;
            }
            let [l, r, u, dn] = d.tan;
            let tx = l + (x as f32 + 0.5) / w as f32 * (r - l);
            let ty = u + (y as f32 + 0.5) / h as f32 * (dn - u);
            Some(Vec3::new(tx * z, ty * z, -z))
        };
        for y in 0..h.saturating_sub(1) {
            for x in 0..w.saturating_sub(1) {
                let (Some(p), Some(px), Some(py)) = (point(x, y), point(x + 1, y), point(x, y + 1)) else {
                    continue;
                };
                // Skip object edges, where neighbouring pixels lie on different surfaces.
                let jump = 0.05 * -p.z;
                if (px.z - p.z).abs() > jump || (py.z - p.z).abs() > jump {
                    continue;
                }
                let n = (py - p).cross(px - p).normalize_or_zero();
                let world = origin + rot * p;
                let v = voxels.entry((world / size).floor().as_ivec3().to_array()).or_default();
                v.pos += world;
                v.normal += rot * n;
                v.n += 1.0;
                let c = cam_inv * (world - cam_pos);
                if color_ok && c.z < -0.05 {
                    let u = img.fx * c.x / -c.z + img.cx;
                    let t = img.cy - img.fy * c.y / -c.z;
                    if u >= 0.0 && t >= 0.0 && (u as u32) < rgb.width() && (t as u32) < rgb.height() {
                        let px = rgb.get_pixel(u as u32, t as u32).0;
                        v.color += Vec3::from(px.map(|b| b as f32 / 255.0));
                        v.colored += 1.0;
                    }
                }
            }
        }
        // Coarsen when the scan outgrows the budget.
        while voxels.len() > job.max_splats as usize * 2 {
            size *= 1.5;
            let mut merged: HashMap<[i32; 3], Voxel> = HashMap::new();
            for v in voxels.into_values() {
                let m = merged.entry((v.pos / v.n / size).floor().as_ivec3().to_array()).or_default();
                m.pos += v.pos;
                m.normal += v.normal;
                m.color += v.color;
                m.n += v.n;
                m.colored += v.colored;
            }
            voxels = merged;
        }
    }

    let mut list: Vec<Voxel> = voxels.into_values().filter(|v| v.colored > 0.0).collect();
    list.sort_by(|a, b| b.n.total_cmp(&a.n));
    list.truncate(job.max_splats as usize);
    ensure!(!list.is_empty(), "no depth point is covered by a photo");
    Ok(list
        .into_iter()
        .map(|v| {
            let normal = v.normal.normalize_or(Vec3::Y);
            let (a, b) = normal.any_orthonormal_pair();
            Splat {
                position: v.pos / v.n,
                scale: Vec3::new(size * 0.8, size * 0.8, size * 0.08),
                rotation: Quat::from_mat3(&Mat3::from_cols(a, b, normal)),
                color: v.color / v.colored,
                opacity: 0.95,
            }
        })
        .collect())
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProcessBackend {
    pub id: String,
    pub label: String,
    pub compute: String,
    pub program: String,
    /// Placeholders: {dataset}, {out}, {max_splats}, {steps}.
    pub args: Vec<String>,
    /// PLY the program leaves behind, relative to {out}.
    pub result: String,
    /// Arguments of a quick call that succeeds when the backend is usable.
    #[serde(default)]
    pub probe_args: Vec<String>,
    /// Extra environment variables for the computation.
    #[serde(default)]
    pub env: HashMap<String, String>,
    /// Text right before the number of finished steps, for programs without HOLO_PROGRESS lines.
    #[serde(default)]
    pub step_prefix: Option<String>,
}

/// 120 in "[INFO] Eval iter 120: ..." for the prefix "Eval iter ".
fn step_after(line: &str, prefix: &str) -> Option<u32> {
    let rest = line.split_once(prefix)?.1;
    rest.split(|c: char| !c.is_ascii_digit()).next()?.parse().ok()
}

impl Backend for ProcessBackend {
    fn id(&self) -> &str {
        &self.id
    }
    fn label(&self) -> &str {
        &self.label
    }
    fn compute(&self) -> &str {
        &self.compute
    }
    fn probe(&self) -> Result<()> {
        let status = Command::new(&self.program)
            .args(&self.probe_args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .with_context(|| format!("{} not found", self.program))?;
        ensure!(status.success(), "{} reports an error ({status})", self.program);
        Ok(())
    }
    fn run(&self, job: &Job) -> Result<PathBuf> {
        let rec = Recording::load(&job.recording)?;
        let dataset = std::path::absolute(job.work_dir.join("dataset"))?;
        let out = std::path::absolute(job.work_dir.join("out"))?;
        if out.exists() {
            std::fs::remove_dir_all(&out)?; // never mistake an older result for this one
        }
        std::fs::create_dir_all(&out)?;
        rec.write_dataset(&dataset)?;
        // Measured depth is a far better start than random points, above all on bare walls.
        if !rec.depths.is_empty() {
            // Unusable depth costs quality, not the scan.
            let quiet = Job { max_splats: job.max_splats / 2, progress: Arc::new(|_, _| {}), ..job.clone() };
            if let Ok(init) = fuse(&rec, &quiet) {
                ply::write(BufWriter::new(File::create(dataset.join("init.ply"))?), &init)?;
            }
            job.check()?;
        }
        let args = self.args.iter().map(|a| {
            a.replace("{dataset}", &dataset.to_string_lossy())
                .replace("{out}", &out.to_string_lossy())
                .replace("{max_splats}", &job.max_splats.to_string())
                .replace("{steps}", &job.steps.to_string())
        });
        (job.progress)(0.0, "Computing");
        let mut child = Command::new(&self.program)
            .args(args)
            .envs(&self.env)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("cannot start {}", self.program))?;

        let tail = Arc::new(Mutex::new(Vec::<String>::new()));
        let (o, e) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
        let readers: [Box<dyn BufRead + Send>; 2] = [Box::new(BufReader::new(o)), Box::new(BufReader::new(e))];
        let threads = readers.map(|mut r| {
            let (tail, progress) = (tail.clone(), job.progress.clone());
            let (steps, prefix) = (job.steps, self.step_prefix.clone());
            std::thread::spawn(move || {
                let mut raw = Vec::new();
                while matches!(r.read_until(b'\n', &mut raw), Ok(n) if n > 0) {
                    let line = String::from_utf8_lossy(&raw).trim().to_string();
                    raw.clear();
                    // Backends report progress as "HOLO_PROGRESS <0..1> <text>".
                    if let Some(rest) = line.strip_prefix("HOLO_PROGRESS ") {
                        let (v, text) = rest.split_once(' ').unwrap_or((rest, ""));
                        progress(v.parse().unwrap_or(0.0), text);
                    } else if let Some(n) = prefix.as_deref().and_then(|p| step_after(&line, p)) {
                        progress(n as f32 / steps as f32, "Computing");
                    } else if !line.is_empty() {
                        let mut t = tail.lock().unwrap();
                        t.push(line);
                        if t.len() > 20 {
                            t.remove(0);
                        }
                    }
                }
            })
        });
        let status = loop {
            if job.cancel.load(Ordering::Relaxed) {
                let _ = child.kill();
                let _ = child.wait();
                bail!("cancelled");
            }
            if let Some(s) = child.try_wait()? {
                break s;
            }
            std::thread::sleep(Duration::from_millis(100));
        };
        for t in threads {
            let _ = t.join();
        }
        ensure!(status.success(), "{} failed ({status}):\n{}", self.id, tail.lock().unwrap().join("\n"));
        let result = out.join(&self.result);
        ensure!(result.is_file(), "{} finished without writing {}", self.id, self.result);
        Ok(result)
    }
}

/// Built-in backend plus every backends/*.toml.
pub fn load_all(dir: &Path) -> Result<Vec<Arc<dyn Backend>>> {
    let mut list: Vec<Arc<dyn Backend>> = vec![Arc::new(Preview)];
    if dir.is_dir() {
        let mut files: Vec<PathBuf> = std::fs::read_dir(dir)?.filter_map(|e| Some(e.ok()?.path())).collect();
        files.sort();
        for f in files.iter().filter(|f| f.extension().is_some_and(|e| e == "toml")) {
            let b: ProcessBackend =
                toml::from_str(&std::fs::read_to_string(f)?).with_context(|| f.display().to_string())?;
            ensure!(list.iter().all(|x| x.id() != b.id), "backend id '{}' is used twice", b.id);
            list.push(Arc::new(b));
        }
    }
    Ok(list)
}
