//! K2: the library index against the worker. Another device adds, deletes, hides, favourites and re-dates assets
//! between syncs; after every sync the index must hold exactly what a model of the app's month rule says: the
//! month list as the worker sends it, every month that was due fetched again, the others as they were. A crash
//! during the first sync (before it ever completed) must leave the next sync a full one.
//!
//! `DC_SIM_SEEDS=n` adds random seeds; `DC_SIM_SEED=<seed>` replays one.

#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation
)]

use std::collections::{BTreeMap, HashMap};
use std::time::Duration;

use dc_core::session::Deployment;
use dc_core::{Core, CoreConfig};
use dc_sim::{Fake, Faults, Rng};

const SEEDS: &[u64] = &[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
const MONTHS: &[&str] = &[
    "2025-12", "2026-01", "2026-02", "2026-05", "2026-08", "2026-11",
];

async fn started(dir: &std::path::Path, fake: &Fake) -> Core {
    let mut c = CoreConfig::new(dir.join("data"), dir.join("cache"));
    c.telegram_api = fake.url.clone();
    let core = Core::start(c).unwrap();
    core.sign_in(&fake.url, Deployment::SelfHosted, "sim@example.com", "pw")
        .await
        .unwrap();
    core
}

fn asset(rng: &mut Rng) -> HashMap<String, String> {
    let month = MONTHS[rng.below(MONTHS.len() as u64) as usize];
    HashMap::from([
        (
            "fileCreatedAt".to_owned(),
            format!("{month}-{:02}T10:00:00.000", 1 + rng.below(28)),
        ),
        (
            "mimeType".to_owned(),
            if rng.chance(0.8) {
                "image/heic"
            } else {
                "video/quicktime"
            }
            .to_owned(),
        ),
        ("width".to_owned(), "4032".to_owned()),
        ("height".to_owned(), "3024".to_owned()),
        ("isFavorite".to_owned(), "false".to_owned()),
        (
            "telegramThumbId".to_owned(),
            format!("thumb-{}", rng.next_u64()),
        ),
        (
            "telegramOriginalId".to_owned(),
            format!("orig-{}", rng.next_u64()),
        ),
        ("encryptionMode".to_owned(), "server".to_owned()),
        ("fileSize".to_owned(), "1000".to_owned()),
    ])
}

/// What the worker shows now: the month list with counts, and each month's ids in the order sent.
#[derive(Debug, Clone, PartialEq, Default)]
struct View {
    counts: BTreeMap<String, u32>,
    months: BTreeMap<String, Vec<String>>,
}

async fn worker_view(fake: &Fake) -> View {
    let get = |q: &str| {
        let url = format!("{}/api/timeline/{q}", fake.url);
        async move { reqwest_get(&url).await }
    };
    let list = get("buckets").await;
    let mut view = View::default();
    for m in list.as_array().unwrap() {
        let bucket = m["timeBucket"].as_str().unwrap().to_owned();
        view.counts
            .insert(bucket.clone(), m["count"].as_u64().unwrap() as u32);
        let cols = get(&format!("bucket?timeBucket={bucket}")).await;
        let ids = cols["id"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_owned())
            .collect();
        view.months.insert(bucket, ids);
    }
    view
}

/// A plain GET with no client library: the fake speaks HTTP/1.1 on loopback.
async fn reqwest_get(url: &str) -> serde_json::Value {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let rest = url.trim_start_matches("http://");
    let (host, path) = rest.split_once('/').unwrap();
    let mut stream = tokio::net::TcpStream::connect(host).await.unwrap();
    let path = path.replace(':', "%3A");
    stream
        .write_all(
            format!("GET /{path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n").as_bytes(),
        )
        .await
        .unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    serde_json::from_slice(&raw[split + 4..]).unwrap()
}

fn index_view(core: &Core) -> View {
    let mut view = View::default();
    for m in core.months().unwrap() {
        let ids = core
            .month(&m.bucket)
            .unwrap()
            .into_iter()
            .map(|r| r.id)
            .collect();
        view.counts.insert(m.bucket.clone(), m.count);
        view.months.insert(m.bucket, ids);
    }
    view
}

/// The app's rule: due when never stored, its count changed, the stored rows the timeline shows do not match the
/// count, or it is one of the two newest. (A full sync — the first, or once a day — fetches every month.)
fn expected(before: &View, shown_before: &BTreeMap<String, u32>, now: &View, full: bool) -> View {
    let mut newest: Vec<&String> = now.counts.keys().collect();
    newest.sort_by(|a, b| b.cmp(a));
    let newest: Vec<&String> = newest.into_iter().take(2).collect();
    let mut out = View {
        counts: now.counts.clone(),
        months: BTreeMap::new(),
    };
    for (bucket, count) in &now.counts {
        let stored = before.months.get(bucket);
        let due = full
            || stored.is_none()
            || before.counts.get(bucket) != Some(count)
            || shown_before.get(bucket) != Some(count)
            || newest.contains(&bucket);
        let rows = if due {
            now.months[bucket].clone()
        } else {
            stored.unwrap().clone()
        };
        out.months.insert(bucket.clone(), rows);
    }
    // a row belongs to one month: an asset a fetched month lists leaves the month it was stored under
    let fetched: std::collections::HashSet<String> = out
        .months
        .iter()
        .filter(|(b, rows)| now.months.get(*b) == Some(rows))
        .flat_map(|(_, rows)| rows.iter().cloned())
        .collect();
    for (bucket, rows) in out.months.iter_mut() {
        if now.months.get(bucket) != Some(rows) {
            rows.retain(|id| !fetched.contains(id));
        }
    }
    out
}

/// How many of each stored month's rows the timeline shows, as stored (each row's visibility from its month's
/// last fetch) — the rule's count check reads exactly this.
fn shown(core: &Core) -> BTreeMap<String, u32> {
    core.months()
        .unwrap()
        .into_iter()
        .map(|m| {
            let rows = core.month(&m.bucket).unwrap();
            let n = rows
                .iter()
                .filter(|r| r.visibility.as_deref().is_none_or(|v| v != "archive"))
                .count();
            (m.bucket, n as u32)
        })
        .collect()
}

async fn scenario(seed: u64) -> Result<String, String> {
    let mut rng = Rng::new(seed);
    let old_worker = rng.chance(0.25);
    let fake = Fake::start(
        seed,
        Faults {
            encrypted: true,
            old_worker,
            ..Faults::default()
        },
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let mut core = started(dir.path(), &fake).await;
    let mut ids: Vec<String> = Vec::new();
    let mut hidden: HashMap<String, bool> = HashMap::new();
    for _ in 0..(15 + rng.below(40)) {
        ids.push(fake.put_asset(asset(&mut rng)));
    }

    // the first sync, maybe interrupted: until one completes, every sync is full
    let mut crashed = 0;
    if rng.chance(0.5) {
        let _ =
            tokio::time::timeout(Duration::from_millis(rng.below(30)), core.sync_library()).await;
        drop(core);
        core = started(dir.path(), &fake).await;
        crashed += 1;
    }
    core.sync_library()
        .await
        .map_err(|e| format!("first sync: {e}"))?;
    let now = worker_view(&fake).await;
    if index_view(&core) != now {
        return Err(format!(
            "after the first sync the index differs from the worker\nindex  {:?}\nworker {now:?}",
            index_view(&core)
        ));
    }
    // opening any synced asset needs no worker call: its manifest came in bulk (a worker without the bulk
    // route: one call per asset, as before)
    // the bulk pass runs behind the sync: wait for it
    core.library_manifests()
        .await
        .map_err(|e| format!("manifests: {e}"))?;
    let before_calls = fake.snapshot().stats.manifest_calls;
    for id in ids.iter().take(10) {
        core.layout(id, dc_core::reader::Rendition::Original)
            .await
            .map_err(|e| format!("layout {id}: {e}"))?;
    }
    let calls = fake.snapshot().stats.manifest_calls - before_calls;
    let opened = ids.len().min(10);
    match (old_worker, calls) {
        (false, 0) => {}
        (true, n) if n == opened => {}
        (_, n) => {
            return Err(format!(
                "{n} manifest calls for {opened} opened assets (old worker: {old_worker}, crashes: {crashed})"
            ));
        }
    }

    let rounds = 3 + rng.below(5);
    let mut changes = 0;
    for round in 0..rounds {
        let before = index_view(&core);
        // the index stores hidden rows too; the rule counts the ones the timeline shows, as they were at the last sync
        let shown_before = shown(&core);
        for _ in 0..rng.below(8) {
            changes += 1;
            let pick = |rng: &mut Rng, ids: &[String]| {
                (!ids.is_empty()).then(|| ids[rng.below(ids.len() as u64) as usize].clone())
            };
            match rng.below(5) {
                0 => ids.push(fake.put_asset(asset(&mut rng))),
                1 => {
                    if let Some(id) = pick(&mut rng, &ids) {
                        fake.remove_asset(&id);
                        ids.retain(|x| *x != id);
                    }
                }
                2 => {
                    if let Some(id) = pick(&mut rng, &ids) {
                        let h = !hidden.get(&id).copied().unwrap_or(false);
                        fake.set_field(&id, "visibility", if h { "archive" } else { "timeline" });
                        hidden.insert(id, h);
                    }
                }
                3 => {
                    if let Some(id) = pick(&mut rng, &ids) {
                        fake.set_field(&id, "isFavorite", "true");
                    }
                }
                _ => {
                    if let Some(id) = pick(&mut rng, &ids) {
                        let fields = asset(&mut rng);
                        fake.set_field(&id, "fileCreatedAt", &fields["fileCreatedAt"]);
                    }
                }
            }
        }
        let synced = core
            .sync_library()
            .await
            .map_err(|e| format!("round {round}: {e}"))?;
        if !synced.refused.is_empty() {
            return Err(format!(
                "round {round}: months refused {:?}",
                synced.refused
            ));
        }
        let want = expected(&before, &shown_before, &worker_view(&fake).await, false);
        let got = index_view(&core);
        if got != want {
            return Err(format!(
                "round {round}: the index is not what the rule gives\nindex {got:?}\nwant  {want:?}"
            ));
        }
    }
    let stats = fake.snapshot().stats;
    Ok(format!(
        "{} assets, {rounds} rounds, {changes} changes, {crashed} crashes, {} bulk manifest calls{}",
        ids.len(),
        stats.bulk_manifest_calls,
        if old_worker { " (old worker)" } else { "" }
    ))
}

fn seeds() -> Vec<u64> {
    if let Some(one) = std::env::var("DC_SIM_SEED")
        .ok()
        .and_then(|s| s.parse().ok())
    {
        return vec![one];
    }
    let extra: u64 = std::env::var("DC_SIM_SEEDS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let start = dc_core::env::now_unix();
    SEEDS
        .iter()
        .copied()
        .chain((0..extra).map(|i| start.wrapping_mul(31).wrapping_add(i)))
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_index_follows_the_worker_by_the_apps_rule() {
    let mut failures = Vec::new();
    for seed in seeds() {
        match tokio::time::timeout(Duration::from_secs(120), scenario(seed)).await {
            Ok(Ok(summary)) => println!("seed {seed}: ok — {summary}"),
            Ok(Err(e)) => failures.push(format!("seed {seed}: {e}")),
            Err(_) => failures.push(format!("seed {seed}: timed out")),
        }
    }
    assert!(
        failures.is_empty(),
        "{} failed (replay with DC_SIM_SEED=<seed>):\n{}",
        failures.len(),
        failures.join("\n")
    );
}
