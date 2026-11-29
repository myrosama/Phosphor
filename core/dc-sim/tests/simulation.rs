//! Seeded scenarios against the fakes (K1.4): uploads of awkward sizes, answers lost after the server did the
//! work, the core killed mid-upload and restarted on the same folders, reads of random ranges — and after every
//! scenario the invariants: everything committed reads back byte-identical, nothing is committed twice, no
//! committed file points at a deleted message, no asset appears that no upload asked for.
//!
//! `DC_SIM_SEEDS=n` runs n random seeds after the fixed ones; a failure prints its seed so it can be replayed
//! with `DC_SIM_SEED=<seed>`.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::indexing_slicing, clippy::cast_possible_truncation)]

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;

use dc_core::chunk_plan::{PART_SIZE, RangePlan, plan_range};
use dc_core::reader::Rendition;
use dc_core::sched::{Class, Limits};
use dc_core::session::Deployment;
use dc_core::upload::UploadRequest;
use dc_core::{Core, CoreConfig};
use dc_sim::{Fake, Faults, Rng};

/// Fixed seeds run on every test run; they are never changed, only added to.
const SEEDS: &[u64] = &[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];

struct Upload {
    request_id: String,
    bytes: Vec<u8>,
    path: PathBuf,
}

fn config(data: &std::path::Path, cache: &std::path::Path, api: &str) -> CoreConfig {
    let mut c = CoreConfig::new(data.to_owned(), cache.to_owned());
    c.telegram_api = api.to_owned();
    // the simulation does not wait 3.5 s between sends; the 429 budget in the fake still applies
    c.limits = Limits { send_every: Duration::from_millis(2), send_burst: 8.0, ..Limits::default() };
    c
}

async fn started(dir: &std::path::Path, fake: &Fake) -> Core {
    let core = Core::start(config(&dir.join("data"), &dir.join("cache"), &fake.url)).unwrap();
    core.sign_in(&fake.url, Deployment::SelfHosted, "sim@example.com", "pw").await.unwrap();
    core
}

fn request(u: &Upload, n: usize) -> UploadRequest {
    UploadRequest {
        path: u.path.clone(),
        file_name: format!("sim-{n}.bin"),
        mime: "application/octet-stream".to_owned(),
        created_at: "2026-11-30T00:00:00.000Z".to_owned(),
        modified_at: "2026-11-30T00:00:00.000Z".to_owned(),
        device_asset_id: u.request_id.clone(),
        device_id: "sim-device".to_owned(),
        width: 1,
        height: 1,
        duration: None,
        favorite: false,
        live_photo_video_id: None,
        thumbnail: n.is_multiple_of(2).then(|| vec![0xFF, 0xD8, n as u8, 0xFF, 0xD9]),
        preview: None,
        thumbhash: None,
        exif: None,
    }
}

/// Sizes that stress the part arithmetic: empty, tiny, around one part, around two.
fn size(rng: &mut Rng, big: bool) -> usize {
    let p = PART_SIZE as usize;
    let small = [0, 1, 1000, 64 * 1024, 300_000, 2_500_000];
    let large = [p - 1, p, p + 1, 2 * p + 17];
    if big && rng.chance(0.25) {
        large[rng.below(large.len() as u64) as usize]
    } else {
        small[rng.below(small.len() as u64) as usize]
    }
}

async fn read_back(core: &Core, asset_id: &str, want: &[u8], rng: &mut Rng) -> Result<(), String> {
    let layout = core.layout(asset_id, Rendition::Original).await.map_err(|e| format!("layout: {e}"))?;
    if layout.size != want.len() as u64 {
        return Err(format!("size {} != {}", layout.size, want.len()));
    }
    if want.is_empty() {
        return Ok(());
    }
    // the whole file, then one random range
    let n = want.len() as u64;
    let a = rng.below(n);
    let b = a + rng.below(n - a);
    for (start, end) in [(0, n - 1), (a, b)] {
        let RangePlan::Partial(slices) = plan_range(layout.size, start, end) else {
            return Err(format!("no range {start}-{end}"));
        };
        let mut reader = core
            .range(asset_id, Rendition::Original, layout.size, slices, Class::Opened)
            .await
            .map_err(|e| format!("range: {e}"))?;
        let mut got = Vec::new();
        while let Some(piece) = reader.next().await {
            got.extend_from_slice(&piece.map_err(|e| format!("read: {e}"))?);
        }
        if got != want[start as usize..=end as usize] {
            return Err(format!("bytes {start}-{end} differ"));
        }
    }
    Ok(())
}

async fn scenario(seed: u64) -> Result<String, String> {
    let mut rng = Rng::new(seed);
    let faults = Faults {
        drop_after_send: [0.0, 0.1, 0.3][rng.below(3) as usize],
        drop_after_create: [0.0, 0.2][rng.below(2) as usize],
        // a tight send budget on some seeds, so the core's pause on `retry_after` is exercised
        sends_per_minute: rng.chance(0.2).then_some(8),
        encrypted: rng.chance(0.7),
    };
    let big = seed.is_multiple_of(4); // multi-part files on a quarter of the seeds (they take longer)
    let fake = Fake::start(seed, faults.clone()).await;
    let dir = tempfile::tempdir().unwrap();
    let mut core = started(dir.path(), &fake).await;
    let mut committed: BTreeMap<String, Vec<u8>> = BTreeMap::new(); // asset id → bytes
    let mut asked: Vec<String> = Vec::new(); // every device asset id the scenario uploaded
    let mut crashes = 0;

    let ops = 6 + rng.below(6) as usize;
    for n in 0..ops {
        let mut bytes = vec![0u8; size(&mut rng, big)];
        rng.fill(&mut bytes);
        let path = dir.path().join(format!("file-{n}"));
        std::fs::write(&path, &bytes).unwrap();
        let u = Upload { request_id: format!("dev-{seed}-{n}"), bytes, path };
        asked.push(u.request_id.clone());

        // sometimes the app dies mid-upload and starts again on the same folders
        if rng.chance(0.3) {
            let req = request(&u, n);
            let delay = Duration::from_millis(rng.below(400));
            let _ = tokio::time::timeout(delay, core.upload(req)).await;
            drop(core);
            crashes += 1;
            core = started(dir.path(), &fake).await;
        }
        // the app retries until the upload is through (lost answers and 429s are expected)
        let mut done = None;
        let mut errors = Vec::new();
        for _ in 0..12 {
            match core.upload(request(&u, n)).await {
                Ok(up) => {
                    done = Some(up.asset_id);
                    break;
                }
                Err(e) => {
                    errors.push(e.to_string());
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            }
        }
        let Some(id) = done else {
            errors.dedup();
            return Err(format!("upload {n} ({} bytes) never went through: {}", u.bytes.len(), errors.join(" | ")));
        };
        if let Some(prev) = committed.get(&id)
            && prev != &u.bytes
        {
            return Err(format!("asset {id} came back for different bytes (upload {n})"));
        }
        committed.insert(id.clone(), u.bytes.clone());
        if rng.chance(0.5) {
            read_back(&core, &id, &u.bytes, &mut rng).await.map_err(|e| format!("upload {n} ({id}): {e}"))?;
        }
    }

    // invariants
    let snap = fake.snapshot();
    for (id, bytes) in &committed {
        read_back(&core, id, bytes, &mut rng).await.map_err(|e| format!("final read of {id}: {e}"))?;
        let fields = snap.assets.get(id).ok_or_else(|| format!("{id} is not on the worker"))?;
        let chunks: serde_json::Value = serde_json::from_str(fields.get("telegramChunks").map_or("[]", String::as_str)).unwrap();
        for c in chunks.as_array().unwrap() {
            let f = c["file_id"].as_str().unwrap();
            if snap.deleted_files.contains(f) {
                return Err(format!("{id} points at a deleted message ({f})"));
            }
        }
    }
    let mut per_device_asset: BTreeMap<&str, usize> = BTreeMap::new();
    for fields in snap.assets.values() {
        let d = fields.get("deviceAssetId").map_or("", String::as_str);
        if !asked.iter().any(|a| a == d) {
            return Err(format!("the worker holds an asset nobody uploaded ({d})"));
        }
        *per_device_asset.entry(d).or_default() += 1;
    }
    if let Some((d, n)) = per_device_asset.iter().find(|(_, n)| **n > 1) {
        return Err(format!("{d} was committed {n} times"));
    }
    Ok(format!(
        "{} uploads, {} crashes, {} sends ({} albums), {} answers lost, {} 429s, {} orphan deletes",
        committed.len(), crashes, snap.stats.sends, snap.stats.albums, snap.stats.dropped_answers,
        snap.stats.refused_429, snap.stats.deletes
    ))
}

fn seeds() -> Vec<u64> {
    if let Some(one) = std::env::var("DC_SIM_SEED").ok().and_then(|s| s.parse().ok()) {
        return vec![one];
    }
    let extra: u64 = std::env::var("DC_SIM_SEEDS").ok().and_then(|s| s.parse().ok()).unwrap_or(0);
    let start = dc_core::env::now_unix();
    SEEDS.iter().copied().chain((0..extra).map(|i| start.wrapping_mul(31).wrapping_add(i))).collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn nothing_committed_is_ever_lost_or_doubled() {
    let mut failures = Vec::new();
    for seed in seeds() {
        match tokio::time::timeout(Duration::from_secs(600), scenario(seed)).await {
            Ok(Ok(summary)) => println!("seed {seed}: ok — {summary}"),
            Ok(Err(e)) => failures.push(format!("seed {seed}: {e}")),
            Err(_) => failures.push(format!("seed {seed}: timed out")),
        }
    }
    assert!(failures.is_empty(), "{} failed (replay with DC_SIM_SEED=<seed>):\n{}", failures.len(), failures.join("\n"));
}
