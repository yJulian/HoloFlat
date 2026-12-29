//! `.holo`: a ZIP with uncompressed entries, so any part can be read by byte range.

use crate::{chunk, Splat};
use anyhow::{ensure, Context, Result};
use glam::Vec3;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io::{Read, Seek, Write};
use zip::{write::SimpleFileOptions, CompressionMethod, ZipArchive, ZipWriter};

pub const VERSION: u32 = 1;
pub const MIMETYPE: &str = "application/x-holoflat";
const MAX_MANIFEST: u64 = 64 << 20;
const MAX_CHUNK: u64 = 1 << 30;

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    #[default]
    Room,
    Object,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Spawn {
    pub position: [f32; 3],
    /// Rotation around +Y in radians; 0 looks along -Z.
    pub yaw: f32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ChunkInfo {
    pub file: String,
    pub count: u32,
    pub min: [f32; 3],
    pub max: [f32; 3],
    /// The same chunk with fewer splats, the finest first. As many for each chunk of a file, or none at all.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub levels: Vec<Level>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Level {
    pub file: String,
    pub count: u32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Manifest {
    pub format: String,
    pub version: u32,
    pub title: String,
    pub kind: Kind,
    pub created_unix: u64,
    /// Backend that computed the scan.
    pub generator: String,
    pub splat_count: u64,
    pub min: [f32; 3],
    pub max: [f32; 3],
    pub spawn: Spawn,
    /// Edge length of a walkable cell in metres.
    pub walk_cell: f32,
    /// Floor points the viewer may teleport to. Empty means unknown.
    pub walkable: Vec<[f32; 3]>,
    /// Their heights come from the recording. Older scans only guess them, in whole storeys.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub floor_measured: bool,
    pub chunks: Vec<ChunkInfo>,
    /// The same scan with fewer splats, for devices that cannot draw all of them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lite: Option<Lite>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Lite {
    pub splat_count: u64,
    pub chunks: Vec<ChunkInfo>,
}

#[derive(Clone, Debug)]
pub struct WriteOptions {
    pub title: String,
    pub kind: Kind,
    pub generator: String,
    pub created_unix: u64,
    pub spawn: Spawn,
    pub walk_cell: f32,
    pub walkable: Vec<[f32; 3]>,
    pub floor_measured: bool,
    pub chunk_size: f32,
    /// Empty if every device can draw the whole scan.
    pub lite: Vec<Splat>,
}

impl Default for WriteOptions {
    fn default() -> Self {
        Self {
            title: "Scan".into(),
            kind: Kind::Room,
            generator: "unknown".into(),
            created_unix: 0,
            spawn: Spawn::default(),
            walk_cell: 0.25,
            walkable: Vec::new(),
            floor_measured: false,
            chunk_size: 2.0,
            lite: Vec::new(),
        }
    }
}

/// Contents of a chunk file. Most important first: every prefix of a chunk is a usable lower level of detail.
pub fn pack(mut splats: Vec<Splat>) -> Vec<u8> {
    splats.sort_by(|a, b| b.importance().total_cmp(&a.importance()));
    chunk::encode(&splats)
}

fn encode(splats: &[Splat], folder: &str, size: f32) -> (Vec<ChunkInfo>, Vec<Vec<u8>>) {
    let mut cells: BTreeMap<[i32; 3], Vec<Splat>> = BTreeMap::new();
    for s in splats {
        cells.entry((s.position / size).floor().as_ivec3().to_array()).or_default().push(*s);
    }
    let list = cells.into_values().enumerate().map(|(i, list)| {
        let (lo, hi) = chunk::bounds(&list);
        let info = ChunkInfo {
            file: format!("{folder}/{i:05}.hsp"),
            count: list.len() as u32,
            min: lo.to_array(),
            max: hi.to_array(),
            levels: vec![],
        };
        (info, pack(list))
    });
    list.unzip()
}

pub fn write_holo(out: impl Write + Seek, splats: &[Splat], opt: &WriteOptions) -> Result<Manifest> {
    ensure!(!splats.is_empty(), "the scan contains no splats");
    ensure!(splats.iter().chain(&opt.lite).all(Splat::is_finite), "the scan contains invalid splats");
    ensure!(opt.chunk_size > 0.0, "chunk size must be positive");

    let (chunks, mut blobs) = encode(splats, "splats", opt.chunk_size);
    let lite = (!opt.lite.is_empty()).then(|| {
        let (chunks, more) = encode(&opt.lite, "lite", opt.chunk_size);
        blobs.extend(more);
        Lite { splat_count: opt.lite.len() as u64, chunks }
    });
    let (lo, hi) = chunk::bounds(splats);
    let manifest = Manifest {
        format: "holoflat".into(),
        version: VERSION,
        title: opt.title.clone(),
        kind: opt.kind,
        created_unix: opt.created_unix,
        generator: opt.generator.clone(),
        splat_count: splats.len() as u64,
        min: lo.to_array(),
        max: hi.to_array(),
        spawn: opt.spawn.clone(),
        walk_cell: opt.walk_cell,
        walkable: opt.walkable.clone(),
        floor_measured: opt.floor_measured,
        chunks,
        lite,
    };

    let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
    let mut zip = ZipWriter::new(out);
    zip.start_file("mimetype", stored)?;
    zip.write_all(MIMETYPE.as_bytes())?;
    zip.start_file("manifest.json", stored)?;
    zip.write_all(&serde_json::to_vec_pretty(&manifest)?)?;
    let infos = manifest.chunks.iter().chain(manifest.lite.iter().flat_map(|l| &l.chunks));
    for (info, blob) in infos.zip(&blobs) {
        zip.start_file(info.file.as_str(), stored)?;
        zip.write_all(blob)?;
    }
    zip.finish()?.flush()?;
    Ok(manifest)
}

/// Copies a `.holo` with another manifest. Entries whose name `keep` refuses are left out, those in `more` are added at the
/// end. Everything else stays as it is, byte by byte.
pub fn rewrite(
    input: impl Read + Seek, out: impl Write + Seek, manifest: &Manifest, keep: impl Fn(&str) -> bool, more: &[(String, Vec<u8>)],
) -> Result<()> {
    let mut old = ZipArchive::new(input)?;
    manifest_of(&mut old)?;
    let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
    let mut zip = ZipWriter::new(out);
    zip.start_file("mimetype", stored)?;
    zip.write_all(MIMETYPE.as_bytes())?;
    zip.start_file("manifest.json", stored)?;
    zip.write_all(&serde_json::to_vec_pretty(manifest)?)?;
    for i in 0..old.len() {
        let file = old.by_index_raw(i)?;
        let name = file.name();
        if name != "mimetype" && name != "manifest.json" && keep(name) && more.iter().all(|m| m.0 != name) {
            zip.raw_copy_file(file)?;
        }
    }
    for (name, data) in more {
        zip.start_file(name.as_str(), stored)?;
        zip.write_all(data)?;
    }
    zip.finish()?.flush()?;
    Ok(())
}

fn entry<R: Read + Seek>(zip: &mut ZipArchive<R>, name: &str, limit: u64) -> Result<Vec<u8>> {
    let file = zip.by_name(name).with_context(|| format!("{name} is missing"))?;
    ensure!(file.size() <= limit, "{name} is too large");
    let mut data = Vec::new();
    file.take(limit).read_to_end(&mut data)?;
    Ok(data)
}

fn manifest_of<R: Read + Seek>(zip: &mut ZipArchive<R>) -> Result<Manifest> {
    let m: Manifest = serde_json::from_slice(&entry(zip, "manifest.json", MAX_MANIFEST)?)?;
    ensure!(m.format == "holoflat", "not a HoloFlat file");
    ensure!(m.version <= VERSION, "file version {} is newer than this program", m.version);
    Ok(m)
}

pub fn read_manifest(input: impl Read + Seek) -> Result<Manifest> {
    manifest_of(&mut ZipArchive::new(input)?)
}

fn part<R: Read + Seek>(zip: &mut ZipArchive<R>, file: &str, count: u32) -> Result<Vec<Splat>> {
    let part = chunk::decode(&entry(zip, file, MAX_CHUNK)?)?;
    ensure!(part.len() == count as usize, "{file} is incomplete");
    Ok(part)
}

fn whole<R: Read + Seek>(zip: &mut ZipArchive<R>, chunks: &[ChunkInfo], count: u64) -> Result<Vec<Splat>> {
    let mut all = Vec::new();
    for c in chunks {
        all.extend(part(zip, &c.file, c.count)?);
    }
    ensure!(all.len() as u64 == count, "splat count does not match the manifest");
    Ok(all)
}

/// Reads and checks everything (ZIP checksums included).
pub fn read_splats(input: impl Read + Seek) -> Result<(Manifest, Vec<Splat>)> {
    let mut zip = ZipArchive::new(input)?;
    let m = manifest_of(&mut zip)?;
    let all = whole(&mut zip, &m.chunks, m.splat_count)?;
    if let Some(l) = &m.lite {
        whole(&mut zip, &l.chunks, l.splat_count)?;
    }
    for c in &m.chunks {
        ensure!(c.levels.len() == m.chunks[0].levels.len(), "{} has another number of levels than the rest", c.file);
        for l in &c.levels {
            ensure!(l.count > 0, "{} is empty", l.file);
            part(&mut zip, &l.file, l.count)?;
        }
    }
    Ok((m, all))
}

/// Centre of the bounds, a neutral starting point for files without a recording.
pub fn default_spawn(splats: &[Splat]) -> Spawn {
    let (lo, hi) = chunk::bounds(splats);
    let c: Vec3 = (lo + hi) / 2.0;
    Spawn { position: [c.x, lo.y, c.z], yaw: 0.0 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use glam::Quat;
    use std::io::Cursor;

    fn some() -> Vec<Splat> {
        (0..500)
            .map(|i| Splat {
                position: Vec3::new((i % 10) as f32, (i % 3) as f32, -(i as f32) / 50.0),
                scale: Vec3::splat(0.005 + (i % 7) as f32 * 0.01),
                rotation: Quat::IDENTITY,
                color: Vec3::splat(0.5),
                opacity: 0.9,
            })
            .collect()
    }

    #[test]
    fn container_round_trip_orders_by_importance_and_detects_damage() {
        let splats = some();
        let mut buf = Cursor::new(Vec::new());
        let opt = WriteOptions { lite: splats[..100].to_vec(), ..Default::default() };
        write_holo(&mut buf, &splats, &opt).unwrap();
        let mut raw = buf.into_inner();
        let (m, back) = read_splats(Cursor::new(&raw)).unwrap();
        assert_eq!(back.len(), 500);
        let lite = m.lite.as_ref().unwrap();
        assert!(lite.splat_count == 100 && lite.chunks[0].file.starts_with("lite/"));
        assert!(m.chunks.len() > 1);
        let first = &back[..m.chunks[0].count as usize];
        assert!(first.windows(2).all(|w| w[0].importance() >= w[1].importance() * 0.95));

        let mut other = Cursor::new(Vec::new());
        let changed = Manifest { title: "Other".into(), lite: None, ..m.clone() };
        let more = [("note.txt".to_string(), b"hello".to_vec())];
        rewrite(Cursor::new(&raw), &mut other, &changed, |name| !name.starts_with("lite/"), &more).unwrap();
        let (n, same) = read_splats(Cursor::new(other.get_ref())).unwrap();
        assert!(n.title == "Other" && n.lite.is_none() && same.len() == 500);
        let zip = ZipArchive::new(other).unwrap();
        let names: Vec<_> = zip.file_names().collect();
        assert!(names[0] == "mimetype" && names.contains(&"note.txt") && !names.iter().any(|n| n.starts_with("lite/")));

        let at = raw.windows(4).position(|w| w == chunk::MAGIC).unwrap() + 60;
        raw[at] ^= 0xff;
        assert!(read_splats(Cursor::new(&raw)).is_err());
    }

    #[test]
    fn levels_are_optional_and_checked() {
        let mut plain = Cursor::new(Vec::new());
        let m = write_holo(&mut plain, &some(), &WriteOptions::default()).unwrap();
        // Exactly the manifest of before, so old files and old readers get along with it.
        assert!(!serde_json::to_string(&m).unwrap().contains("levels"));
        assert_eq!(read_splats(Cursor::new(plain.get_ref())).unwrap().0, m);

        // Writes levels as `change` leaves them, and reads the file again.
        let with = |change: &dyn Fn(&mut Manifest, &mut Vec<(String, Vec<u8>)>)| {
            let (mut n, mut files) = (m.clone(), vec![]);
            for (i, c) in n.chunks.iter_mut().enumerate() {
                let l = Level { file: format!("levels/1/{i:05}.hsp"), count: 2 };
                files.push((l.file.clone(), pack(some()[i..i + 2].to_vec())));
                c.levels = vec![l];
            }
            change(&mut n, &mut files);
            let mut out = Cursor::new(Vec::new());
            rewrite(Cursor::new(plain.get_ref()), &mut out, &n, |_| true, &files).unwrap();
            read_splats(out).map(|(back, all)| (back == n, all.len())).map_err(|e| format!("{e:#}"))
        };
        assert_eq!(with(&|_, _| {}).unwrap(), (true, 500), "the splats are still those of the whole scan");
        let broken = |change: &dyn Fn(&mut Manifest, &mut Vec<(String, Vec<u8>)>)| with(change).unwrap_err();
        assert!(broken(&|_, files| drop(files.pop())).contains("missing"));
        assert!(broken(&|_, files| files[1].1.truncate(chunk::HEADER_LEN + 30)).contains("incomplete"));
        assert!(broken(&|_, files| files[1].1[0] = 0).contains("HSP1"));
        assert!(broken(&|m, _| m.chunks[3].levels.clear()).contains("number of levels"));
        assert!(broken(&|m, files| {
            m.chunks[1].levels[0].count = 0;
            files[1].1 = pack(vec![]);
        })
        .contains("empty"));
    }
}
