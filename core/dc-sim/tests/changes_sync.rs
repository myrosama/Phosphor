//! K5a: the change feed into the core's index, against Linux's real SQL
//! (`dc_sim::feed`). Another device (or the website) changes the library by
//! SQL on the worker's tables, the triggers log it, and syncs cut short at any
//! page must still leave the phone's months and rows equal to the worker's.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation
)]

use std::collections::BTreeMap;

use dc_core::session::Deployment;
use dc_core::{Core, CoreConfig};
use dc_sim::feed::OWNER;
use dc_sim::{Fake, Faults, Rng};
use rusqlite::params;

const SEEDS: &[u64] = &[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
const MONTHS: &[&str] = &["2025-11", "2026-01", "2026-03", "2026-06", "2026-09"];

async fn started(dir: &std::path::Path, fake: &Fake) -> Core {
    let mut c = CoreConfig::new(dir.join("data"), dir.join("cache"));
    c.telegram_api = fake.url.clone();
    let core = Core::start(c).unwrap();
    core.sign_in(&fake.url, Deployment::SelfHosted, "sim@example.com", "pw")
        .await
        .unwrap();
    core
}

fn new_id(rng: &mut Rng) -> String {
    format!(
        "{:08x}-0000-4000-8000-{:012x}",
        rng.below(u64::from(u32::MAX)),
        rng.below(1 << 40)
    )
}

fn taken(rng: &mut Rng) -> String {
    let month = MONTHS[rng.below(MONTHS.len() as u64) as usize];
    format!(
        "{month}-{:02}T{:02}:00:00.000Z",
        1 + rng.below(28),
        rng.below(24)
    )
}

/// What the worker's library is, as the phone must show it, written from
/// K2's months route (`visibility=timeline`), not from the core's rule: months
/// (UTC capture month) of the timeline rows not trashed, Live Photo videos left
/// out, newest first.
fn expected(fake: &Fake) -> (BTreeMap<String, u32>, BTreeMap<String, Vec<String>>) {
    fake.with_feed(|feed| {
        let rows = feed.rows(
            "SELECT id, fileCreatedAt FROM photos WHERE ownerId = ?1 AND isTrashed = 0
               AND COALESCE(visibility, 'timeline') = 'timeline'
               AND id NOT IN (SELECT livePhotoVideoId FROM photos WHERE livePhotoVideoId IS NOT NULL AND isTrashed = 0)
             ORDER BY fileCreatedAt DESC, id",
            params![OWNER],
        );
        let (mut counts, mut months) = (BTreeMap::new(), BTreeMap::<String, Vec<String>>::new());
        for r in rows {
            let bucket = format!("{}-01T00:00:00.000Z", &r["fileCreatedAt"].as_str().unwrap()[..7]);
            *counts.entry(bucket.clone()).or_insert(0) += 1;
            months.entry(bucket).or_default().push(r["id"].as_str().unwrap().to_owned());
        }
        (counts, months)
    })
}

/// The core's own index file, read beside it (no API for tests).
fn index_db(dir: &std::path::Path) -> rusqlite::Connection {
    let file = std::fs::read_dir(dir.join("data"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| {
            let name = p.file_name().unwrap().to_str().unwrap();
            name.starts_with("library-") && name.ends_with(".sqlite") // not its -wal and -shm
        })
        .unwrap();
    rusqlite::Connection::open(file).unwrap()
}

fn queued_purges(dir: &std::path::Path) -> i64 {
    index_db(dir)
        .query_row("SELECT COUNT(*) FROM purges", [], |r| r.get(0))
        .unwrap()
}

fn check(core: &Core, fake: &Fake, seed: u64, round: usize) {
    let (counts, months) = expected(fake);
    let got: BTreeMap<String, u32> = core
        .months()
        .unwrap()
        .into_iter()
        .map(|m| (m.bucket, m.count))
        .collect();
    assert_eq!(got, counts, "seed {seed} round {round}: month counts");
    for (bucket, ids) in &months {
        let rows: Vec<String> = core
            .month(bucket)
            .unwrap()
            .into_iter()
            // the app's `isHidden`: anything but `timeline` stays out of the grid
            .filter(|r| r.visibility.as_deref().is_none_or(|v| v == "timeline"))
            .map(|r| r.id)
            .collect();
        assert_eq!(&rows, ids, "seed {seed} round {round}: {bucket}");
    }
}

/// One change another device or the website makes.
fn change(fake: &Fake, rng: &mut Rng, ids: &mut Vec<String>, albums: &mut Vec<String>) {
    let pick = |rng: &mut Rng, v: &Vec<String>| v[rng.below(v.len() as u64) as usize].clone();
    fake.with_feed(|feed| {
        let db = &feed.db;
        match rng.below(14) {
            0..=4 => {
                let id = new_id(rng);
                let vis = match rng.below(20) {
                    0 => "archive",
                    1 => "hidden",
                    2 => "locked",
                    _ => "timeline",
                };
                let video = rng.chance(0.1);
                db.execute(
                    "INSERT INTO photos (id, ownerId, mimeType, fileCreatedAt, visibility, width, height, telegramThumbId, thumbEncrypted)
                     VALUES (?1, ?2, ?3, ?4, ?5, 4032, 3024, ?6, 1)",
                    params![id, OWNER, if video { "video/quicktime" } else { "image/heic" }, taken(rng), vis, format!("t-{id}")],
                )
                .unwrap();
                ids.push(id.clone());
                if rng.chance(0.1) {
                    // a Live Photo: the still names its motion video, which the grid never shows
                    let still = new_id(rng);
                    db.execute(
                        "INSERT INTO photos (id, ownerId, mimeType, fileCreatedAt, livePhotoVideoId, width, height)
                         VALUES (?1, ?2, 'image/heic', ?3, ?4, 4032, 3024)",
                        params![still, OWNER, taken(rng), id],
                    )
                    .unwrap();
                    ids.push(still);
                }
            }
            5 if !ids.is_empty() => {
                db.execute("UPDATE photos SET isFavorite = 1 - isFavorite WHERE id = ?1", [pick(rng, ids)]).unwrap();
            }
            6 if !ids.is_empty() => {
                db.execute("UPDATE photos SET fileCreatedAt = ?2 WHERE id = ?1", params![pick(rng, ids), taken(rng)])
                    .unwrap();
            }
            7 if !ids.is_empty() => {
                db.execute("UPDATE photos SET isTrashed = 1 WHERE id = ?1", [pick(rng, ids)]).unwrap();
            }
            8 if !ids.is_empty() => {
                let id = pick(rng, ids);
                db.execute("DELETE FROM photos WHERE id = ?1", [&id]).unwrap();
                ids.retain(|i| *i != id);
            }
            9 if !ids.is_empty() => {
                // bookkeeping: logs nothing, changes nothing a phone shows
                db.execute("UPDATE photos SET exifChecked = 1 WHERE id = ?1", [pick(rng, ids)]).unwrap();
            }
            10 => {
                let id = new_id(rng);
                db.execute(
                    "INSERT INTO albums (id, albumName, createdAt, updatedAt) VALUES (?1, 'a', 'x', 'x')",
                    [&id],
                )
                .unwrap();
                albums.push(id);
            }
            11 if !albums.is_empty() && !ids.is_empty() => {
                db.execute(
                    "INSERT OR IGNORE INTO album_assets (albumId, assetId) VALUES (?1, ?2)",
                    params![pick(rng, albums), pick(rng, ids)],
                )
                .unwrap();
            }
            12 if !albums.is_empty() => {
                let id = pick(rng, albums);
                db.execute("DELETE FROM album_assets WHERE albumId = ?1", [&id]).unwrap();
                db.execute("DELETE FROM albums WHERE id = ?1", [&id]).unwrap();
                albums.retain(|a| *a != id);
            }
            13 if rng.chance(0.15) => feed.new_epoch(&format!("epoch-{}", rng.below(1 << 30))),
            _ => {
                db.execute(
                    "INSERT OR REPLACE INTO packs (id, fileId, messageId, size, entries, createdAt) VALUES (?1, 'f', 1, 10, 'e', 'x')",
                    [format!("p{}", rng.below(5))],
                )
                .unwrap();
            }
        }
    });
}

#[tokio::test(flavor = "multi_thread")]
async fn the_index_follows_the_feed_through_cut_syncs_and_resets() {
    for &seed in SEEDS {
        let mut rng = Rng::new(seed);
        let faults = Faults {
            changes_fail_every: [0, 2, 3, 5][rng.below(4) as usize],
            ..Faults::default()
        };
        let fake = Fake::start(seed, faults).await;
        fake.enable_feed();
        let dir = tempfile::tempdir().unwrap();
        let core = started(dir.path(), &fake).await;
        let (mut ids, mut albums) = (Vec::new(), Vec::new());
        // a library before the phone's first sync, big enough for several pages
        for _ in 0..(600 + rng.below(400)) {
            change(&fake, &mut rng, &mut ids, &mut albums);
        }
        for round in 0..30 {
            for _ in 0..rng.below(40) {
                change(&fake, &mut rng, &mut ids, &mut albums);
            }
            // a sync cut short by a failed page resumes next time; until one finishes, nothing is checked
            let ok = core.sync_library().await.is_ok();
            // but the removals it committed are purged either way (D36)
            assert_eq!(
                queued_purges(dir.path()),
                0,
                "seed {seed} round {round}: purges left"
            );
            if ok {
                check(&core, &fake, seed, round);
            }
        }
        // a quiet finish: a sync without faults must converge
        fake.set_faults(Faults::default());
        core.sync_library().await.unwrap();
        check(&core, &fake, seed, 99);
        let before = fake.snapshot().stats.changes_calls;
        core.sync_library().await.unwrap();
        assert_eq!(
            fake.snapshot().stats.changes_calls - before,
            1,
            "seed {seed}: an idle sync is one page"
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_phone_on_the_feed_stays_on_it_and_a_feed_gone_falls_back_cleanly() {
    let mut rng = Rng::new(77);
    let fake = Fake::start(77, Faults::default()).await;
    fake.enable_feed();
    let dir = tempfile::tempdir().unwrap();
    let mut c = CoreConfig::new(dir.path().join("data"), dir.path().join("cache"));
    c.telegram_api = fake.url.clone();
    let core = Core::start(c).unwrap();
    let session = core
        .sign_in(&fake.url, Deployment::SelfHosted, "sim@example.com", "pw")
        .await
        .unwrap();
    let (mut ids, mut albums) = (Vec::new(), Vec::new());
    for _ in 0..200 {
        change(&fake, &mut rng, &mut ids, &mut albums);
    }
    core.sync_library().await.unwrap();
    check(&core, &fake, 77, 0);
    let timeline = || fake.snapshot().stats.timeline_calls;
    assert_eq!(timeline(), 0);

    // the next launch cannot read the capabilities: the feed, never the months route (it would drop archived rows)
    fake.set_faults(Faults {
        capabilities_fail: true,
        ..Faults::default()
    });
    core.restore(session.clone()).unwrap();
    for _ in 0..20 {
        change(&fake, &mut rng, &mut ids, &mut albums);
    }
    core.sync_library().await.unwrap();
    assert_eq!(
        timeline(),
        0,
        "a failed capabilities read sent the phone to the months route"
    );
    check(&core, &fake, 77, 1);

    // a worker that advertises the feed but cannot serve it: the months route, and the cursor goes
    fake.set_faults(Faults {
        changes_unserved: true,
        ..Faults::default()
    });
    core.restore(session.clone()).unwrap();
    core.sync_library().await.unwrap();
    assert!(timeline() > 0, "the months route answered");
    let cursor: Option<String> = index_db(dir.path())
        .query_row(
            "SELECT value FROM meta WHERE key = 'changes_cursor'",
            [],
            |r| r.get(0),
        )
        .ok();
    assert_eq!(cursor, None, "the feed starts over when it comes back");

    // the feed back: a full sync puts the phone where the worker is
    fake.set_faults(Faults::default());
    core.restore(session).unwrap();
    core.sync_library().await.unwrap();
    check(&core, &fake, 77, 2);
    assert_eq!(queued_purges(dir.path()), 0);
}
