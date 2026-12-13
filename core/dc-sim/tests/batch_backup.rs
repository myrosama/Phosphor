//! K5b.3: batches backed up in v2 against the fake, through lost answers (live
//! test 6: the send happened, its answer never came), lost and refused bulk
//! creates. Whatever fails, every photo ends created exactly once, and nothing
//! is left in the chat that no stored row points at.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation
)]

use std::collections::{BTreeMap, HashSet};
use std::time::Duration;

use dc_core::batch::{BatchItem, BatchOutcome};
use dc_core::sched::Limits;
use dc_core::session::Deployment;
use dc_core::{Core, CoreConfig};
use dc_sim::{Fake, Faults, Rng};
use serde_json::Value;

const SEEDS: &[u64] = &[1, 2, 3, 4, 5, 6];

async fn started(dir: &std::path::Path, fake: &Fake) -> Core {
    let mut c = CoreConfig::new(dir.join("data"), dir.join("cache"));
    c.telegram_api = fake.url.clone();
    c.limits = Limits {
        send_every: Duration::from_millis(2),
        send_burst: 8.0,
        ..Limits::default()
    };
    let core = Core::start(c).unwrap();
    core.sign_in(&fake.url, Deployment::SelfHosted, "sim@example.com", "pw")
        .await
        .unwrap();
    core
}

/// `min` to `min + spread - 1` random bytes.
fn bytes(rng: &mut Rng, min: usize, spread: u64) -> Vec<u8> {
    let len = min + rng.below(spread) as usize;
    (0..len).map(|_| rng.below(256) as u8).collect()
}

/// A video as MP4 boxes: `ftyp`, `mdat`, then `moov` at the returned offset.
fn mp4(rng: &mut Rng) -> (Vec<u8>, u64) {
    let mut out = vec![0, 0, 0, 16];
    out.extend_from_slice(b"ftypisom\0\0\0\0");
    let data = bytes(rng, 2_000, 50_000);
    out.extend_from_slice(&((data.len() + 8) as u32).to_be_bytes());
    out.extend_from_slice(b"mdat");
    out.extend_from_slice(&data);
    let moov_at = out.len() as u64;
    out.extend_from_slice(&[0, 0, 0, 24]);
    out.extend_from_slice(b"moov");
    out.extend_from_slice(&[7; 16]);
    (out, moov_at)
}

fn item(dir: &std::path::Path, rng: &mut Rng, n: usize, video: bool) -> (BatchItem, Option<u64>) {
    let (data, moov) = if video {
        let (d, m) = mp4(rng);
        (d, Some(m))
    } else {
        (bytes(rng, 1, 300_000), None)
    };
    let path = dir.join(format!("original-{n}"));
    std::fs::write(&path, &data).unwrap();
    let item = BatchItem {
        path,
        file_name: format!("IMG_{n}.{}", if video { "MOV" } else { "HEIC" }),
        mime: if video {
            "video/quicktime"
        } else {
            "image/heic"
        }
        .to_owned(),
        file_created_at: "2026-11-30T10:00:00.000Z".to_owned(),
        date_time_original: Some("2026-11-30T15:00:00".to_owned()),
        time_zone: Some("UTC+5".to_owned()),
        width: 4032,
        height: 3024,
        duration_ms: video.then_some(3_000),
        device_asset_id: format!("asset-{n}"),
        device_id: "sim-phone".to_owned(),
        thumbhash: Some("1QcSHQ".to_owned()),
        preview: bytes(rng, 1, 120_000),
        thumbnail: bytes(rng, 1, 20_000),
        micro: bytes(rng, 1, 2_000),
        ..BatchItem::default()
    };
    (item, moov)
}

async fn backed_up(core: &Core, items: &[BatchItem], seed: u64) -> BatchOutcome {
    let mut rng = Rng::new(seed ^ 0x5eed);
    let mut last = String::new();
    for n in 0..80 {
        // the app cuts a call off at any point (odd seeds), as iOS does; the next call resumes
        let call = core.backup_batch(items.to_vec(), None);
        let answer = if seed % 2 == 1 && n % 2 == 0 {
            match tokio::time::timeout(Duration::from_millis(rng.below(40)), call).await {
                Ok(answer) => answer,
                Err(_) => continue,
            }
        } else {
            call.await
        };
        match answer {
            Ok(outcome) => return outcome,
            Err(e) => last = e.to_string(),
        }
        // a sealing cut off keeps its batch until it ends (Gate 3 H1): give it a moment
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("seed {seed}: a batch never finished: {last}");
}

fn chunks(fields: &BTreeMap<String, String>) -> Vec<String> {
    let list: Value = serde_json::from_str(&fields["telegramChunks"]).unwrap();
    list.as_array()
        .unwrap()
        .iter()
        .map(|c| c["file_id"].as_str().unwrap().to_owned())
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn every_photo_is_created_once_and_nothing_is_left_in_the_chat() {
    for &seed in SEEDS {
        let mut rng = Rng::new(seed);
        let faults = Faults {
            encrypted: true,
            drop_after_send: [0.0, 0.2, 0.35][rng.below(3) as usize],
            drop_after_create: [0.0, 0.3][rng.below(2) as usize],
            bulk_fail_every: [0, 2, 3][rng.below(3) as usize],
            bulk_unclear_every: [0, 3][rng.below(2) as usize],
            ..Faults::default()
        };
        let fake = Fake::start(seed, faults).await;
        let dir = tempfile::tempdir().unwrap();
        let core = started(dir.path(), &fake).await;
        let mut moovs = BTreeMap::new();
        let mut batches = Vec::new();
        let mut n = 0;
        for _ in 0..3 {
            let mut items = Vec::new();
            for _ in 0..(1 + rng.below(10)) {
                let video = rng.chance(0.2);
                let (mut it, moov) = item(dir.path(), &mut rng, n, video);
                // a Live Photo: the still names the video just before it
                if !video
                    && items
                        .last()
                        .is_some_and(|v: &BatchItem| v.mime.starts_with("video/"))
                {
                    it.live_photo_video = Some(items.len() - 1);
                }
                if let Some(m) = moov {
                    moovs.insert(format!("asset-{n}"), m);
                }
                items.push(it);
                n += 1;
            }
            let outcome = backed_up(&core, &items, seed).await;
            assert_eq!(
                outcome.created.len(),
                items.len(),
                "seed {seed}: {outcome:?}"
            );
            assert!(outcome.failed.is_empty() && outcome.duplicates.is_empty() && !outcome.capped);
            // every photo created reads back, whatever was cut off on the way (Gate 3 H1)
            for (i, id) in &outcome.created {
                let preview = core
                    .image(
                        id,
                        dc_core::reader::Rendition::Preview,
                        dc_core::sched::Class::Opened,
                    )
                    .await
                    .unwrap_or_else(|e| panic!("seed {seed}: photo {i} does not read back: {e}"));
                assert_eq!(
                    &preview.bytes[..],
                    &items[*i].preview[..],
                    "seed {seed}: photo {i}"
                );
            }
            batches.push(items);
        }
        // a batch never searches for a lost send's copies (each search forwards message after message, one every
        // 3.5 s, and held a backup 5-30 minutes, 2026-12-13); the tidy-up does, and then nothing is left
        assert_eq!(fake.snapshot().stats.forwards, 0, "seed {seed}: a batch searched");
        for _ in 0..20 {
            if core.tidy_lost_sends().await.is_ok() {
                break;
            }
        }
        let snap = fake.snapshot();
        let assets: Vec<BTreeMap<String, String>> = snap
            .assets
            .values()
            .map(|f| f.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
            .collect();
        // each photo once
        let devices: Vec<&String> = assets.iter().map(|a| &a["deviceAssetId"]).collect();
        let unique: HashSet<&&String> = devices.iter().collect();
        assert_eq!(
            (devices.len(), unique.len()),
            (n, n),
            "seed {seed}: every photo once"
        );
        // every stored photo points at messages still in the chat, and only those (plus the packs) are left
        let mut referenced = 0;
        for a in &assets {
            for file in chunks(a).iter().chain([&a["telegramPreviewId"]]) {
                assert!(
                    snap.live_files.contains(file),
                    "seed {seed}: a stored photo's file was deleted"
                );
                referenced += 1;
            }
            assert_eq!(a["encryptionVersion"], "2");
            if let Some(m) = moovs.get(&a["deviceAssetId"]) {
                assert_eq!(a["moovOffset"], m.to_string(), "seed {seed}: moov");
            }
        }
        for p in snap.packs.values() {
            assert!(snap.live_files.contains(p["fileId"].as_str().unwrap()));
            referenced += 1;
        }
        assert_eq!(snap.packs.len(), 3, "seed {seed}: one pack a batch");
        if snap.live_messages != referenced {
            let mut files: HashSet<String> = snap
                .packs
                .values()
                .map(|p| p["fileId"].as_str().unwrap().to_owned())
                .collect();
            for a in &assets {
                files.extend(chunks(a));
                files.insert(a["telegramPreviewId"].clone());
            }
            let mut seen = HashSet::new();
            for (id, file, name) in &snap.live {
                if !files.contains(file) {
                    eprintln!("seed {seed}: left: message {id} {name}");
                } else if !seen.insert(file.clone()) {
                    eprintln!(
                        "seed {seed}: left: message {id} {name}, a second copy of a stored file"
                    );
                }
            }
        }
        assert_eq!(
            snap.live_messages, referenced,
            "seed {seed}: messages left that no row points at (lost sends swept: {} forwards)",
            snap.stats.forwards
        );
        // a Live Photo's still names its video's id
        for items in &batches {
            for it in items.iter().filter(|i| i.live_photo_video.is_some()) {
                let still = assets
                    .iter()
                    .find(|a| a["deviceAssetId"] == it.device_asset_id)
                    .unwrap();
                let video_device = &items[it.live_photo_video.unwrap()].device_asset_id;
                let video = assets
                    .iter()
                    .find(|a| &a["deviceAssetId"] == video_device)
                    .unwrap();
                assert_eq!(still["livePhotoVideoId"], video["id"], "seed {seed}");
            }
        }
        // the day's count was taken once per photo (D46): a cap of exactly that stops the next batch
        fake.set_faults(Faults {
            encrypted: true,
            ..Faults::default()
        });
        let (next, _) = item(dir.path(), &mut rng, 10_000, false);
        let capped = core.backup_batch(vec![next], Some(n as u32)).await.unwrap();
        assert!(
            capped.capped,
            "seed {seed}: the day's count is {n}, not more"
        );
        // the same items asked again (the app lost the answer): the same answer, nothing sent
        fake.set_faults(Faults {
            encrypted: true,
            ..Faults::default()
        });
        let sends = fake.snapshot().stats.sends;
        let repeat = backed_up(&core, &batches[0], seed).await;
        assert_eq!(
            repeat.created.len(),
            batches[0].len(),
            "seed {seed}: {repeat:?}"
        );
        assert_eq!(
            fake.snapshot().stats.sends,
            sends,
            "seed {seed}: a finished batch sends nothing again"
        );
        // the same photos from another phone: the library has them; nothing new is left behind
        let elsewhere: Vec<BatchItem> = batches[0]
            .iter()
            .map(|i| BatchItem {
                device_id: "another-phone".to_owned(),
                ..i.clone()
            })
            .collect();
        let again = backed_up(&core, &elsewhere, seed).await;
        assert_eq!(
            again.duplicates.len(),
            batches[0].len(),
            "seed {seed}: {again:?}"
        );
        // its lost answers' copies too: by the tidy-up after the run, as the app calls it
        for _ in 0..20 {
            if core.tidy_lost_sends().await.is_ok() {
                break;
            }
        }
        let after = fake.snapshot();
        assert_eq!(after.assets.len(), n);
        assert_eq!(
            after.live_messages, referenced,
            "seed {seed}: the copies sent again were deleted"
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_daily_cap_stops_a_batch_before_anything_is_sent() {
    let mut rng = Rng::new(42);
    let fake = Fake::start(
        42,
        Faults {
            encrypted: true,
            ..Faults::default()
        },
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let core = started(dir.path(), &fake).await;
    let items: Vec<BatchItem> = (0..2)
        .map(|n| item(dir.path(), &mut rng, n, false).0)
        .collect();
    let first = core.backup_batch(items, Some(3)).await.unwrap();
    assert_eq!(first.created.len(), 2);
    let more: Vec<BatchItem> = (2..4)
        .map(|n| item(dir.path(), &mut rng, n, false).0)
        .collect();
    let sends = fake.snapshot().stats.sends;
    let capped = core.backup_batch(more.clone(), Some(3)).await.unwrap();
    assert!(capped.capped && capped.created.is_empty());
    assert_eq!(fake.snapshot().stats.sends, sends, "nothing sent");
    // no cap: it goes
    assert_eq!(
        core.backup_batch(more, None).await.unwrap().created.len(),
        2
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn what_a_batch_uploads_reads_back_through_the_v2_reader() {
    use dc_core::reader::Rendition;
    use dc_core::sched::Class;
    let mut rng = Rng::new(7);
    let fake = Fake::start(
        7,
        Faults {
            encrypted: true,
            ..Faults::default()
        },
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let core = started(dir.path(), &fake).await;
    let items: Vec<BatchItem> = (0..4)
        .map(|n| item(dir.path(), &mut rng, n, n == 0).0)
        .collect();
    let outcome = core.backup_batch(items.clone(), None).await.unwrap();
    assert_eq!(outcome.created.len(), 4);
    for (i, id) in &outcome.created {
        let preview = core
            .image(id, Rendition::Preview, Class::Opened)
            .await
            .unwrap();
        assert_eq!(
            &preview.bytes[..],
            &items[*i].preview[..],
            "item {i}: the preview as given"
        );
        // every v2 object reads from the core, never the worker (the app asks this of videos only)
        assert!(core.video_from_core(id));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn copies_older_than_48_hours_never_hold_up_a_batch() {
    let mut rng = Rng::new(9);
    let fake = Fake::start(
        9,
        Faults {
            encrypted: true,
            ..Faults::default()
        },
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let core = started(dir.path(), &fake).await;
    let items: Vec<BatchItem> = (0..3)
        .map(|n| item(dir.path(), &mut rng, n, false).0)
        .collect();
    assert_eq!(
        core.backup_batch(items.clone(), None)
            .await
            .unwrap()
            .created
            .len(),
        3
    );
    // the same photos from another phone: sent, then the create waits two days (Cloudflare refusing)
    let items: Vec<BatchItem> = items
        .into_iter()
        .map(|i| BatchItem {
            device_id: "another-phone".to_owned(),
            ..i
        })
        .collect();
    fake.set_faults(Faults {
        encrypted: true,
        bulk_fail_every: 1,
        ..Faults::default()
    });
    assert!(core.backup_batch(items.clone(), None).await.is_err());
    fake.advance(49 * 3600);
    fake.set_faults(Faults {
        encrypted: true,
        ..Faults::default()
    });
    // test 1c: the copies are too old to delete, and that holds nothing up
    let again = core.backup_batch(items, None).await.unwrap();
    assert_eq!(again.duplicates.len(), 3);
    assert!(
        fake.snapshot().stats.deletes_refused > 0,
        "Telegram refused the old copies"
    );
}

/// The app's FFI calls are polled by UniFFI on the app's own threads, never inside a tokio runtime: a batch
/// must do all its network work on the core's runtime (Gate 3: a direct send panicked "no reactor running").
#[tokio::test(flavor = "multi_thread")]
async fn a_batch_called_from_outside_any_runtime_works() {
    let mut rng = Rng::new(11);
    let fake = Fake::start(
        11,
        Faults {
            encrypted: true,
            ..Faults::default()
        },
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let core = std::sync::Arc::new(started(dir.path(), &fake).await);
    let items: Vec<BatchItem> = (0..2)
        .map(|n| item(dir.path(), &mut rng, n, false).0)
        .collect();
    let (tx, rx) = tokio::sync::oneshot::channel();
    let c = core.clone();
    // a plain thread, as UniFFI's callers are: no runtime entered
    std::thread::spawn(move || {
        assert!(tokio::runtime::Handle::try_current().is_err());
        block_on(c.warm()); // a launch's warm-up, called the same way
        let _ = tx.send(block_on(c.backup_batch(items, None)));
    });
    assert_eq!(rx.await.unwrap().unwrap().created.len(), 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_tidy_up_called_from_outside_any_runtime_searches_and_cleans() {
    // lost answers leave copies to search for; the app calls the tidy-up from a plain thread (Gate 3, 2026-12-13: its
    // Telegram calls ran on the caller, and with no runtime there they never reached Telegram)
    let mut rng = Rng::new(5);
    let fake = Fake::start(
        5,
        Faults {
            encrypted: true,
            drop_after_send: 0.5,
            ..Faults::default()
        },
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let core = std::sync::Arc::new(started(dir.path(), &fake).await);
    let items: Vec<BatchItem> = (0..6)
        .map(|n| item(dir.path(), &mut rng, n, false).0)
        .collect();
    backed_up(&core, &items, 5).await;
    assert_eq!(fake.snapshot().stats.forwards, 0, "a batch searched");
    let (tx, rx) = tokio::sync::oneshot::channel();
    let c = core.clone();
    std::thread::spawn(move || {
        assert!(tokio::runtime::Handle::try_current().is_err());
        let _ = tx.send(block_on(c.tidy_lost_sends()));
    });
    let tidied = rx.await.unwrap().unwrap();
    assert!(tidied >= 1, "nothing to tidy: pick a seed with lost answers");
    assert!(fake.snapshot().stats.forwards > 0, "the search never reached Telegram");
    // done once: a second call finds nothing left to search
    assert_eq!(core.tidy_lost_sends().await.unwrap(), 0);
}

/// The smallest executor: polls on this thread, parks until woken.
fn block_on<F: std::future::Future>(f: F) -> F::Output {
    struct Unpark(std::thread::Thread);
    impl std::task::Wake for Unpark {
        fn wake(self: std::sync::Arc<Self>) {
            self.0.unpark();
        }
    }
    let waker = std::sync::Arc::new(Unpark(std::thread::current())).into();
    let mut cx = std::task::Context::from_waker(&waker);
    let mut f = std::pin::pin!(f);
    loop {
        if let std::task::Poll::Ready(v) = f.as_mut().poll(&mut cx) {
            return v;
        }
        std::thread::park();
    }
}

/// The app's backup status (D49) follows a batch's bytes: reports never go back, the total never changes, and the
/// last one is the whole batch (a long video's batch shows moving, not frozen).
#[tokio::test(flavor = "multi_thread")]
async fn a_batch_reports_its_bytes_as_its_albums_go() {
    let mut rng = Rng::new(11);
    let fake = Fake::start(
        11,
        Faults {
            encrypted: true,
            ..Faults::default()
        },
    )
    .await;
    let dir = tempfile::tempdir().unwrap();
    let core = started(dir.path(), &fake).await;
    let items: Vec<BatchItem> = (0..6)
        .map(|n| item(dir.path(), &mut rng, n, n == 0).0)
        .collect();
    let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::<(u64, u64)>::new()));
    let sink = seen.clone();
    let progress: dc_core::batch::Progress =
        std::sync::Arc::new(move |sent, total| sink.lock().unwrap().push((sent, total)));
    let outcome = core
        .backup_batch_with(items, None, Some(progress))
        .await
        .unwrap();
    assert_eq!(outcome.created.len(), 6);
    let seen = seen.lock().unwrap().clone();
    assert!(seen.len() >= 2, "a start and at least one album: {seen:?}");
    let total = seen[0].1;
    assert!(total > 0);
    assert!(seen.iter().all(|&(_, t)| t == total), "one total: {seen:?}");
    assert!(
        seen.windows(2).all(|w| w[0].0 <= w[1].0),
        "never back: {seen:?}"
    );
    assert_eq!(seen[0].0, 0, "nothing sent at the start");
    assert_eq!(seen.last().unwrap().0, total, "all of it at the end");
}
