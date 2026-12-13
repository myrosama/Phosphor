//! Uploads in v2 (K5b.3, design in the K5 plan): a batch of at most 10 photos
//! sealed under fresh keys, sent as Telegram albums with the batch's thumbnail
//! pack, then created on the worker in one request. A journal on disk is
//! written before every step, so a crash or a lost answer never sends a photo
//! twice into the library: a send whose answer is lost is "sent, ids unknown"
//! (live test 6), sent again under new names, and swept by its old names.

use std::io::Read;
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use sha1::Digest as _;

use crate::keys::{MasterKey, ObjectKey};
use crate::pack::{self, PackError};
use crate::telegram::{Sent, Telegram};
use crate::upload::{uploads_dir, write_atomically};
use crate::v2::{self, Context, Role};
use crate::worker::{Created, NewAsset, NewChunk, NewPack, Worker};
use crate::{Core, CoreError};

/// Documents one album takes (Telegram: 2 to 10).
pub const ALBUM_DOCUMENTS: usize = 10;
/// Bytes one album takes: 47.1 MB passed and 52.4 MB was refused (CORE_PLAN §6b).
pub const ALBUM_BYTES: u64 = 45 * 1000 * 1000;
/// Photos one batch holds: one bulk create (R10 takes at most 10 items).
pub const BATCH_PHOTOS: usize = 10;

/// The albums for documents of these sizes, in order, first fit: an album takes
/// documents until the next would pass 10 documents or 45 MB. A range of one
/// document is sent alone (`sendDocument`); one over the album limit goes alone
/// too (a part is never over 19.93 MB, so this does not happen with v2 parts).
pub fn albums(sizes: &[u64]) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    let (mut start, mut bytes) = (0, 0u64);
    for (i, &size) in sizes.iter().enumerate() {
        if i > start && (i - start == ALBUM_DOCUMENTS || bytes.saturating_add(size) > ALBUM_BYTES) {
            out.push(start..i);
            (start, bytes) = (i, 0);
        }
        bytes = bytes.saturating_add(size);
    }
    if start < sizes.len() {
        out.push(start..sizes.len());
    }
    out
}

/// D1 rows one photo writes (R10 measured 8 per item plus the pack's share).
pub const WRITES_PER_PHOTO: u64 = 9;
/// D1's free plan: rows written a day, per account.
pub const FREE_WRITES_PER_DAY: u64 = 100_000;
/// D46's bands for the daily cap's estimate bar, in photos a day.
pub const GREEN_UP_TO: u32 = 8_000;
pub const YELLOW_UP_TO: u32 = 11_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Band {
    Green,
    Yellow,
    Red,
}

/// What a daily cap of `photos` costs against the free plan (D46's bar).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Estimate {
    pub writes: u64,
    pub limit: u64,
    pub band: Band,
}

pub fn estimate(photos: u32) -> Estimate {
    Estimate {
        writes: u64::from(photos) * WRITES_PER_PHOTO,
        limit: FREE_WRITES_PER_DAY,
        band: match photos {
            p if p <= GREEN_UP_TO => Band::Green,
            p if p <= YELLOW_UP_TO => Band::Yellow,
            _ => Band::Red,
        },
    }
}

/// One photo or video to back up. The pictures and the metadata come from the
/// app's image engine (D23); the core seals and sends everything.
#[derive(Debug, Clone, Default)]
pub struct BatchItem {
    /// The original, sent byte for byte (sealed).
    pub path: PathBuf,
    pub file_name: String,
    pub mime: String,
    pub file_created_at: String,
    pub date_time_original: Option<String>,
    /// `UTC`, `UTC+5`, `UTC-3:30`, from EXIF's OffsetTimeOriginal.
    pub time_zone: Option<String>,
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u64>,
    /// A Live Photo's still names its video: an earlier item of the batch.
    pub live_photo_video: Option<usize>,
    pub favorite: bool,
    pub device_asset_id: String,
    pub device_id: String,
    pub thumbhash: Option<String>,
    pub exif: Option<serde_json::Value>,
    pub latitude: Option<f64>,
    pub longitude: Option<f64>,
    pub preview: Vec<u8>,
    pub thumbnail: Vec<u8>,
    pub micro: Vec<u8>,
}

/// What became of a batch, item by item (indexes into the items given).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BatchOutcome {
    /// Created, with the photo's id.
    pub created: Vec<(usize, String)>,
    /// The library had it already, under this id: the copy sent was deleted.
    pub duplicates: Vec<(usize, String)>,
    /// The worker refused it, with its words.
    pub failed: Vec<(usize, String)>,
    /// The daily cap (D46) is reached: nothing was done.
    pub capped: bool,
}

/// One document of the batch on disk, and where Telegram keeps it once sent.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Doc {
    file: String,
    size: u64,
    sent: Option<(i64, String)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Item {
    asset: NewAsset,
    /// Indexes into `Journal::docs`: the original's parts, then the preview.
    parts: Vec<usize>,
    preview: usize,
}

/// A send under these names whose answer never came: its messages may be in
/// the chat above `after` (test 6). Swept by name, then forgotten.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Lost {
    names: Vec<String>,
    after: Option<i64>,
}

/// Everything a batch did, kept before each step. No secrets: photo keys only
/// as wrapped by the master.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Journal {
    master_id: String,
    pack_id: String,
    items: Vec<Item>,
    /// The pack first, then each photo's parts and preview.
    docs: Vec<Doc>,
    pack_entries: String,
    albums: Vec<Range<usize>>,
    /// The send under way, written before it leaves.
    sending: Option<Lost>,
    lost: Vec<Lost>,
    /// The highest message id this batch knows of in the chat.
    last_seen: Option<i64>,
    /// Asked the worker to create the photos: from here, a retry sends the same request.
    creating: bool,
    created: Option<Created>,
    /// The created photos were counted for the day (D46), once.
    #[serde(default)]
    counted: bool,
    /// What the sweep found, kept so a run cut off afterwards never probes again.
    #[serde(default)]
    swept: Option<Vec<i64>>,
    /// Finished and cleaned up: only this journal is left, so the same items asked again get the same
    /// answer (a call cut off as its batch finished lost it) until `tidy` drops it after 48 h.
    #[serde(default)]
    done: bool,
}

impl Journal {
    // a journal is read back from disk: one that does not add up is an error, never a panic
    fn doc(&self, d: usize) -> Result<&Doc, CoreError> {
        self.docs.get(d).ok_or_else(broken)
    }

    fn doc_mut(&mut self, d: usize) -> Result<&mut Doc, CoreError> {
        self.docs.get_mut(d).ok_or_else(broken)
    }

    fn album(&self, a: usize) -> Result<Range<usize>, CoreError> {
        self.albums.get(a).cloned().ok_or_else(broken)
    }

    fn unsent(&self, a: usize) -> Result<bool, CoreError> {
        for d in self.album(a)? {
            if self.doc(d)?.sent.is_none() {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

struct Claim {
    set: Arc<std::sync::Mutex<std::collections::HashSet<PathBuf>>>,
    dir: PathBuf,
}

impl Drop for Claim {
    fn drop(&mut self) {
        crate::upload::lock(&self.set).remove(&self.dir);
    }
}

fn broken() -> CoreError {
    CoreError::Internal("a backup journal does not add up".to_owned())
}

impl Core {
    /// Backs up one batch of at most 10 photos, in the foreground: sealed, sent
    /// as albums, created on the worker. Calling again with the same items
    /// resumes it from its journal; nothing is sent twice into the library.
    pub async fn backup_batch(
        &self,
        items: Vec<BatchItem>,
        daily_cap: Option<u32>,
    ) -> Result<BatchOutcome, CoreError> {
        self.backup_batch_with(items, daily_cap, None).await
    }

    /// `backup_batch`, telling `progress` the bytes sent of the batch's total as its albums go (once
    /// sending starts, then after each album): an app shows a long video's batch moving, not frozen.
    pub async fn backup_batch_with(
        &self,
        items: Vec<BatchItem>,
        daily_cap: Option<u32>,
        progress: Option<Progress>,
    ) -> Result<BatchOutcome, CoreError> {
        check_items(&items)?;
        let (worker, index, alive) = self.library()?;
        let telegram = self.telegram().await?;
        self.signed_in_as(&worker)?;
        let dir = uploads_dir(self.data_dir(), &worker).join(batch_name(&items));
        let journal = read_journal(&dir.join("journal.json"))?;
        if let Some(j) = &journal
            && j.done
        {
            return Ok(outcome(j));
        }
        if journal.is_none()
            && let Some(cap) = daily_cap
            && uploaded_today(&index)?.saturating_add(items.len() as u64) > u64::from(cap)
        {
            return Ok(BatchOutcome {
                capped: true,
                ..BatchOutcome::default()
            });
        }
        // the master only for a batch that will seal or create; opened once, then held
        let master = match journal {
            Some(j) if j.created.is_some() => None,
            _ => Some(self.master_for_upload().await?),
        };
        let batch = Batch {
            items,
            worker,
            telegram,
            index,
            alive,
            scheduler: self.scheduler().await?,
            master,
            dir,
            uploading: self.uploading().clone(),
            progress,
        };
        // on the core's runtime (the app's calls are not on one), stopped when the caller drops the call
        let task = self.handle().spawn(batch.run());
        let _stop = AbortOnDrop(task.abort_handle());
        task.await.map_err(|e| {
            CoreError::Internal(if e.is_panic() {
                "a backup task panicked".to_owned()
            } else {
                "a backup task stopped".to_owned()
            })
        })?
    }
}

/// Set by `Core::stop_tidy` (iOS ending the night task): the tidy-up stops at
/// its next message. A call into the core cannot be cancelled from the app.
static TIDY_STOP: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

impl Core {
    /// Stops a tidy-up under way between two messages; the next one starts afresh.
    pub fn stop_tidy(&self) {
        TIDY_STOP.store(true, std::sync::atomic::Ordering::SeqCst);
    }

    /// The tidy-up a backup never waits for: in each finished batch of the last
    /// 48 h (Telegram's delete window) with a lost send, the copies that send
    /// may have left are searched for and deleted. At night, on power, or with
    /// no backup running: a search forwards message after message, one every
    /// 3.5 s. It gives way at once to a batch that starts and stops at sign-out
    /// (between messages: the app cannot cancel a call into the core). Returns
    /// how many batches it tidied; the rest waits for the next time.
    pub async fn tidy_lost_sends(&self) -> Result<usize, CoreError> {
        let (worker, _, alive) = self.library()?;
        let telegram = self.telegram().await?;
        // one account's journals never with another account's bot (a switch between the two reads)
        self.signed_in_as(&worker)?;
        let root = uploads_dir(self.data_dir(), &worker);
        TIDY_STOP.store(false, std::sync::atomic::Ordering::SeqCst);
        // on the core's runtime: the app's calls are not on one (Gate 3, 2026-12-13)
        self.run(tidy_lost(telegram, root, self.uploading().clone(), alive))
            .await?
    }
}

async fn tidy_lost(
    telegram: Arc<Telegram>,
    root: PathBuf,
    uploading: Arc<std::sync::Mutex<std::collections::HashSet<PathBuf>>>,
    alive: Arc<std::sync::atomic::AtomicBool>,
) -> Result<usize, CoreError> {
    const DELETE_WINDOW: std::time::Duration = std::time::Duration::from_secs(48 * 3600);
    let Ok(entries) = std::fs::read_dir(&root) else {
        return Ok(0);
    };
    // a batch that starts (any folder claimed but the one being tidied) or a sign-out: stop
    let keep_going = |mine: usize| {
        alive.load(std::sync::atomic::Ordering::SeqCst)
            && !TIDY_STOP.load(std::sync::atomic::Ordering::SeqCst)
            && crate::upload::lock(&uploading).len() <= mine
    };
    let mut tidied = 0;
    for entry in entries.flatten() {
        if !keep_going(0) {
            break;
        }
        let dir = entry.path();
        if !entry.file_name().to_string_lossy().starts_with("v2-") {
            continue;
        }
        let path = dir.join("journal.json");
        let young = std::fs::metadata(&path)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .is_some_and(|age| age <= DELETE_WINDOW);
        if !young {
            continue;
        }
        // claimed like a batch, so a batch's own clean-up never rewrites this journal meanwhile; released however
        // this ends; read only once claimed (a batch's `tidy()` may have just written it)
        if !crate::upload::lock(&uploading).insert(dir.clone()) {
            continue;
        }
        let _claim = Claim {
            set: uploading.clone(),
            dir: dir.clone(),
        };
        let Ok(Some(mut journal)) = read_journal(&path) else {
            continue;
        };
        if journal.created.is_none() || journal.lost.is_empty() || journal.swept.is_some() {
            continue;
        }
        let outcome = outcome(&journal);
        match clean_up(&telegram, &mut journal, &path, &outcome, Some(&|| keep_going(1))).await {
            Ok(true) => tidied += 1,
            Ok(false) => break, // gave way
            Err(e) => return Err(e),
        }
    }
    Ok(tidied)
}

/// Everything a batch's task needs, owned: it runs on the core's runtime.
struct Batch {
    items: Vec<BatchItem>,
    worker: Arc<Worker>,
    telegram: Arc<Telegram>,
    index: Arc<crate::index::Index>,
    alive: Arc<std::sync::atomic::AtomicBool>,
    scheduler: Arc<crate::sched::Scheduler>,
    master: Option<Arc<MasterKey>>,
    dir: PathBuf,
    uploading: Arc<std::sync::Mutex<std::collections::HashSet<PathBuf>>>,
    progress: Option<Progress>,
}

/// Bytes sent so far and the batch's total, both sealed sizes.
pub type Progress = Arc<dyn Fn(u64, u64) + Send + Sync>;

impl Batch {
    fn report(&self, journal: &Journal) {
        let Some(progress) = &self.progress else {
            return;
        };
        let (sent, total) = journal.docs.iter().fold((0u64, 0u64), |(s, t), d| {
            (
                s.saturating_add(if d.sent.is_some() { d.size } else { 0 }),
                t.saturating_add(d.size),
            )
        });
        progress(sent, total);
    }
}

struct AbortOnDrop(tokio::task::AbortHandle);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// The journal, `None` when there is none yet; one that cannot be read is an
/// error, never thrown away (its sends would never be swept).
fn read_journal(path: &Path) -> Result<Option<Journal>, CoreError> {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(io(e)),
    };
    match serde_json::from_slice(&bytes) {
        Ok(journal) => Ok(Some(journal)),
        // never a dead end for its photos: the folder is set aside (`tidy` drops it after a week) and the
        // batch starts over; what that journal sent can no longer be swept
        Err(_) => {
            let dir = path.parent().ok_or_else(broken)?;
            let name = dir
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let aside = dir.with_file_name(format!("broken-{name}-{}", crate::env::now_unix()));
            std::fs::rename(dir, aside).map_err(io)?;
            log::warn!("an unreadable backup journal was set aside; its batch starts over");
            Ok(None)
        }
    }
}

impl Batch {
    async fn run(self) -> Result<BatchOutcome, CoreError> {
        if !crate::upload::lock(&self.uploading).insert(self.dir.clone()) {
            return Err(CoreError::Internal(
                "this batch is already being backed up".to_owned(),
            ));
        }
        // released however the task ends, an abort included, and not before a sealing under way ends
        let claim = Arc::new(Claim {
            set: self.uploading.clone(),
            dir: self.dir.clone(),
        });
        tidy(&self.telegram, &self.index, &self.uploading, &self.dir).await;
        let Self {
            items,
            worker,
            telegram,
            index,
            alive,
            scheduler,
            master,
            dir,
            ..
        } = &self;
        let (worker, telegram, index, dir) = (worker, telegram, &**index, dir.as_path());
        let signed_in = || {
            if alive.load(std::sync::atomic::Ordering::SeqCst) {
                Ok(())
            } else {
                Err(CoreError::SignedOut)
            }
        };
        let journal_path = dir.join("journal.json");
        let mut journal = match read_journal(&journal_path)? {
            Some(journal) => journal,
            None => {
                let master = master.clone().ok_or_else(broken)?;
                let (items, dir2, path2, hold) = (
                    items.clone(),
                    dir.to_path_buf(),
                    journal_path.clone(),
                    claim.clone(),
                );
                // a sealing cannot be stopped: it keeps the claim and writes the journal itself, so a call
                // dropped meanwhile and made again waits for it, then resumes from its journal (Gate 3 H1)
                tokio::task::spawn_blocking(move || {
                    let _hold = hold;
                    let journal = plan(&items, &master, &dir2)?;
                    write_atomically(&path2, &to_json(&journal)?)?;
                    Ok::<_, CoreError>(journal)
                })
                .await
                .map_err(|_| CoreError::Internal("sealing stopped".to_owned()))??
            }
        };
        if journal.done {
            return Ok(outcome(&journal));
        }
        // a send under way when the app stopped: its answer never came (test 6)
        if let Some(sending) = journal.sending.take() {
            journal.lost.push(sending);
            write_atomically(&journal_path, &to_json(&journal)?)?;
        }
        if journal.created.is_none() && !journal.creating {
            // planned under a master uploads no longer use: its keys would open nowhere (once the create
            // was asked it may have landed: the same request goes again instead)
            let master = master.as_ref().ok_or_else(broken)?;
            if master.id() != journal.master_id {
                abandon(telegram, &journal, dir).await;
                return Err(CoreError::Corrupt(
                    "the library's master key changed under a backup; it starts over".to_owned(),
                ));
            }
        }
        self.report(&journal);
        for a in 0..journal.albums.len() {
            let mut tries = 0;
            while journal.unsent(a)? {
                signed_in()?;
                let _slot = scheduler.send_slot().await?;
                match send_album(telegram, dir, &journal_path, &mut journal, a).await {
                    Ok(()) => self.report(&journal),
                    Err(CoreError::RateLimited { .. }) if tries < 5 => tries += 1,
                    Err(CoreError::Network(_)) if tries < 3 => {
                        tries += 1;
                        tokio::time::sleep(std::time::Duration::from_millis(500 << tries)).await;
                    }
                    Err(e) => return Err(e),
                }
            }
        }
        if journal.created.is_none() {
            journal.creating = true;
            write_atomically(&journal_path, &to_json(&journal)?)?;
            let (assets, pack) = request(&journal)?;
            let created = match worker.create_assets(&assets, pack.as_ref()).await {
                Ok(created) => created,
                // a pack id taken refuses the request before anything is written: plan afresh
                Err(CoreError::Server(text)) if text.starts_with("409") => {
                    abandon(telegram, &journal, dir).await;
                    return Err(CoreError::Server(text));
                }
                Err(e) => return Err(e),
            };
            // an answer that does not say what became of a photo deletes nothing: the same request goes again
            if !answers_every_item(&journal, &created) {
                return Err(CoreError::Server(
                    "the worker's answer left photos out".to_owned(),
                ));
            }
            journal.created = Some(created);
            write_atomically(&journal_path, &to_json(&journal)?)?;
        }
        let outcome = outcome(&journal);
        if !journal.counted {
            add_uploaded_today(index, outcome.created.len() as u64)?;
            journal.counted = true;
            write_atomically(&journal_path, &to_json(&journal)?)?;
        }
        // the photos are in the library: a clean-up that fails now waits for a later run (`tidy`)
        match clean_up(telegram, &mut journal, &journal_path, &outcome, None).await {
            Ok(_) => finish(&mut journal, &journal_path, dir)?,
            Err(e) => log::warn!("a backup's clean-up waits for the next run: {e}"),
        }
        Ok(outcome)
    }
}

/// The copies the library did not take go from the chat (within 48 h, test
/// 1c); a lost send's copies too when `sweep_lost`. Searching for those
/// forwards message after message, one every 3.5 s, and held a backup 5 to 30
/// minutes (the operator, 2026-12-13): a backup never asks for it, only the
/// tidy-up (`Core::tidy_lost_sends`), which may stop it between messages:
/// `false`, nothing deleted, the search again next time. What the sweep found
/// is kept first, so a
/// run cut off after it only deletes.
async fn clean_up(
    telegram: &Arc<Telegram>,
    journal: &mut Journal,
    journal_path: &Path,
    outcome: &BatchOutcome,
    sweep_lost: Option<&(dyn Fn() -> bool + Sync)>,
) -> Result<bool, CoreError> {
    if let Some(keep_going) = sweep_lost
        && journal.swept.is_none()
    {
        let Some(found) = sweep(telegram, journal, keep_going).await? else {
            return Ok(false);
        };
        journal.swept = Some(found);
        write_atomically(journal_path, &to_json(journal)?)?;
    }
    let mut orphans = orphan_messages(journal, outcome);
    orphans.extend(journal.swept.iter().flatten());
    if !orphans.is_empty() {
        telegram.delete_messages(&orphans).await?;
    }
    Ok(true)
}

/// A batch done: its sealed files go, its journal stays marked done.
fn finish(journal: &mut Journal, journal_path: &Path, dir: &Path) -> Result<(), CoreError> {
    journal.done = true;
    write_atomically(journal_path, &to_json(journal)?)?;
    for doc in &journal.docs {
        let _ = std::fs::remove_file(dir.join(&doc.file));
    }
    Ok(())
}

/// A batch given up: what it sent goes from the chat, as far as Telegram lets,
/// and its folder goes. A lost send's copy stays (no search on a backup's way:
/// `clean_up`); encrypted, it is never shown and costs the person nothing.
async fn abandon(telegram: &Arc<Telegram>, journal: &Journal, dir: &Path) {
    let all: Vec<i64> = journal
        .docs
        .iter()
        .filter_map(|d| d.sent.as_ref().map(|s| s.0))
        .collect();
    if !all.is_empty() {
        let _ = telegram.delete_messages(&all).await;
    }
    let _ = std::fs::remove_dir_all(dir);
}

/// Other batches' folders, a few a run, never one in use: a finished batch
/// whose clean-up failed tries it again (counted first, if it was not); after
/// 48 h nothing more can be deleted and the folder goes; a batch never finished
/// goes after a week (what it sent is over 48 h old: only the folder goes); a
/// journal set aside as unreadable goes after a week too.
async fn tidy(
    telegram: &Arc<Telegram>,
    index: &crate::index::Index,
    uploading: &std::sync::Mutex<std::collections::HashSet<PathBuf>>,
    current: &Path,
) {
    const DELETE_WINDOW: std::time::Duration = std::time::Duration::from_secs(48 * 3600);
    const ABANDONED: std::time::Duration = std::time::Duration::from_secs(7 * 24 * 3600);
    let Some(root) = current.parent() else { return };
    let Ok(entries) = std::fs::read_dir(root) else {
        return;
    };
    let mut done = 0;
    for entry in entries.flatten() {
        let dir = entry.path();
        let name = entry.file_name().to_string_lossy().into_owned();
        if dir == current || done >= 3 || crate::upload::lock(uploading).contains(&dir) {
            continue;
        }
        let set_aside = name.starts_with("broken-");
        let path = dir.join("journal.json");
        let age = std::fs::metadata(if set_aside { &dir } else { &path })
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .unwrap_or_default();
        if set_aside {
            if age > ABANDONED {
                let _ = std::fs::remove_dir_all(&dir);
            }
            continue;
        }
        if !name.starts_with("v2-") {
            continue;
        }
        let Ok(Some(mut journal)) = read_journal(&path) else {
            continue;
        };
        done += 1;
        if journal.done {
            if age > DELETE_WINDOW {
                let _ = std::fs::remove_dir_all(&dir);
            }
            continue;
        }
        let finished = journal.created.is_some();
        if finished && !journal.counted {
            let created = outcome(&journal).created.len() as u64;
            if add_uploaded_today(index, created).is_ok() {
                journal.counted = true;
                let _ = to_json(&journal).and_then(|j| write_atomically(&path, &j));
            }
        }
        if finished && age <= DELETE_WINDOW {
            let outcome = outcome(&journal);
            if clean_up(telegram, &mut journal, &path, &outcome, None)
                .await
                .is_ok()
            {
                let _ = finish(&mut journal, &path, &dir);
            }
        } else if finished || age > ABANDONED {
            let _ = std::fs::remove_dir_all(&dir);
        }
    }
}

/// Whether the worker said, for every photo, that it was created, is a copy of
/// a photo it names, or was refused.
fn answers_every_item(journal: &Journal, created: &Created) -> bool {
    journal.items.iter().all(|item| {
        created.results.iter().any(|r| {
            r.id == item.asset.id
                && (r.created
                    || r.duplicate_of
                        .as_deref()
                        .is_some_and(crate::worker::valid_asset_id)
                    || r.error.is_some())
        })
    })
}

fn check_items(items: &[BatchItem]) -> Result<(), CoreError> {
    let bad = |why: &str| Err(CoreError::Internal(format!("a backup batch {why}")));
    if items.is_empty() || items.len() > BATCH_PHOTOS {
        return bad("holds 1 to 10 photos");
    }
    for (i, item) in items.iter().enumerate() {
        if item.device_asset_id.is_empty() || item.device_id.is_empty() {
            return bad("needs every item's device ids");
        }
        if item.file_name.is_empty() || item.mime.is_empty() {
            return bad("needs every item's file name and type");
        }
        if item.thumbnail.is_empty() || item.micro.is_empty() || item.preview.is_empty() {
            return bad("needs every item's preview, thumbnail and micro");
        }
        // a Live Photo's video comes first in the batch, and is a video
        if let Some(v) = item.live_photo_video
            && !(v < i && items.get(v).is_some_and(|x| x.mime.starts_with("video/")))
        {
            return bad("names a Live Photo video that is not an earlier video");
        }
    }
    Ok(())
}

/// The same items always find the same folder.
fn batch_name(items: &[BatchItem]) -> String {
    let mut h = sha2::Sha256::new();
    for item in items {
        sha2::Digest::update(&mut h, item.device_id.as_bytes());
        sha2::Digest::update(&mut h, b"\n");
        sha2::Digest::update(&mut h, item.device_asset_id.as_bytes());
        sha2::Digest::update(&mut h, b"\n");
    }
    format!("v2-{}", crate::disk_cache::hex(&sha2::Digest::finalize(h)))
}

/// Ids, keys and sealed files for every document of the batch.
fn plan(items: &[BatchItem], master: &MasterKey, dir: &Path) -> Result<Journal, CoreError> {
    let _ = std::fs::remove_dir_all(dir); // what a crash before the journal left
    std::fs::create_dir_all(dir).map_err(io)?;
    let pack_id = uuid()?;
    let mut docs = vec![Doc {
        file: "pack.bin".to_owned(),
        size: 0,
        sent: None,
    }];
    let mut planned: Vec<Item> = Vec::new();
    let mut keys: Vec<(String, ObjectKey)> = Vec::new();
    for item in items {
        let id = uuid()?;
        let (key, object_key) = crate::keys::new_object_key(master, &id)?;
        let size = std::fs::metadata(&item.path).map_err(io)?.len();
        let count = crate::chunk_plan::part_count(size).max(1);
        let parts_total =
            u32::try_from(count).map_err(|_| CoreError::Internal("too many parts".to_owned()))?;
        let mut file = std::fs::File::open(&item.path).map_err(io)?;
        let mut sha1 = sha1::Sha1::new();
        let mut parts = Vec::new();
        for part in 0..parts_total {
            let mut plain = Vec::new();
            (&mut file)
                .take(crate::chunk_plan::PART_SIZE)
                .read_to_end(&mut plain)
                .map_err(io)?;
            sha1.update(&plain);
            let ctx = Context {
                object_id: &id,
                role: Role::Original,
                tier: 0,
                part,
                parts: parts_total,
            };
            let sealed = v2::seal_part(&key, &ctx, &plain)?;
            parts.push(write_doc(dir, &mut docs, &sealed)?);
        }
        let ctx = Context {
            object_id: &id,
            role: Role::Preview,
            tier: 0,
            part: 0,
            parts: 1,
        };
        let preview = write_doc(dir, &mut docs, &v2::seal_part(&key, &ctx, &item.preview)?)?;
        let moov = if item.mime.starts_with("video/") {
            moov_of(&item.path).map_err(io)?
        } else {
            None
        };
        let asset = NewAsset {
            id: id.clone(),
            device_asset_id: item.device_asset_id.clone(),
            device_id: item.device_id.clone(),
            checksum: base64::engine::general_purpose::STANDARD.encode(sha1.finalize()),
            file_name: item.file_name.clone(),
            file_size: size,
            mime_type: item.mime.clone(),
            file_created_at: item.file_created_at.clone(),
            width: item.width,
            height: item.height,
            duration_ms: item.duration_ms,
            live_photo_video_id: item
                .live_photo_video
                .and_then(|v| planned.get(v))
                .map(|v| v.asset.id.clone()),
            is_favorite: item.favorite,
            visibility: "timeline".to_owned(),
            thumbhash: item.thumbhash.clone(),
            // one the worker cannot read would refuse the photo after it was sent: none instead
            date_time_original: item.date_time_original.clone().filter(|d| wall_clock(d)),
            time_zone: item.time_zone.clone(),
            latitude: item.latitude,
            longitude: item.longitude,
            exif: item.exif.clone(),
            encryption_version: 2,
            key_source: crate::keys::KEY_SOURCE_WRAPPED.to_owned(),
            object_key,
            preview_size: Some(item.preview.len() as u64),
            moov_offset: moov.map(|m| m.0),
            moov_length: moov.map(|m| m.1),
            ..NewAsset::default()
        };
        planned.push(Item {
            asset,
            parts,
            preview,
        });
        keys.push((id, key));
    }
    let records: Vec<pack::Record> = items
        .iter()
        .zip(&keys)
        .flat_map(|(item, (id, key))| {
            [
                pack::Record {
                    object_id: id,
                    role: Role::Micro,
                    key,
                    plaintext: &item.micro,
                },
                pack::Record {
                    object_id: id,
                    role: Role::Thumbnail,
                    key,
                    plaintext: &item.thumbnail,
                },
            ]
        })
        .collect();
    let sealed = pack::seal(master, &pack_id, &records).map_err(pack_error)?;
    write_atomically(&dir.join("pack.bin"), &sealed.bytes)?;
    if let Some(pack) = docs.first_mut() {
        pack.size = sealed.bytes.len() as u64;
    }
    let sizes: Vec<u64> = docs.iter().map(|d| d.size).collect();
    Ok(Journal {
        master_id: master.id(),
        pack_id,
        items: planned,
        albums: albums(&sizes),
        docs,
        pack_entries: sealed.entries,
        sending: None,
        lost: Vec::new(),
        last_seen: None,
        creating: false,
        created: None,
        counted: false,
        swept: None,
        done: false,
    })
}

fn write_doc(dir: &Path, docs: &mut Vec<Doc>, sealed: &[u8]) -> Result<usize, CoreError> {
    let file = format!("d{}.bin", docs.len());
    write_atomically(&dir.join(&file), sealed)?;
    docs.push(Doc {
        file,
        size: sealed.len() as u64,
        sent: None,
    });
    Ok(docs.len() - 1)
}

/// Sends album `a` once, under fresh names written to the journal first: an
/// answer lost after the send leaves them for the sweep (test 6); a refusal
/// sent nothing (test 6a).
async fn send_album(
    telegram: &Telegram,
    dir: &Path,
    journal_path: &Path,
    journal: &mut Journal,
    a: usize,
) -> Result<(), CoreError> {
    let range = journal.album(a)?;
    let names: Vec<String> = range
        .clone()
        .map(|_| random_name())
        .collect::<Result<_, _>>()?;
    journal.sending = Some(Lost {
        names: names.clone(),
        after: journal.last_seen,
    });
    write_atomically(journal_path, &to_json(journal)?)?;
    let mut files = Vec::with_capacity(range.len());
    for (d, name) in range.clone().zip(&names) {
        files.push((
            name.clone(),
            std::fs::read(dir.join(&journal.doc(d)?.file)).map_err(io)?,
        ));
    }
    let result = if files.len() == 1 {
        let (name, bytes) = files.remove(0);
        telegram.send_document(&name, bytes).await.map(|s| vec![s])
    } else {
        telegram.send_media_group(files).await
    };
    let sending = journal.sending.take();
    match result {
        Ok(sent) if sent.len() == range.len() => {
            for (
                d,
                Sent {
                    message_id,
                    file_id,
                },
            ) in range.zip(sent)
            {
                journal.last_seen = journal.last_seen.max(Some(message_id));
                journal.doc_mut(d)?.sent = Some((message_id, file_id));
            }
        }
        Ok(sent) => {
            // never seen: the documents that came back are known, and go
            journal.lost.extend(sending);
            write_atomically(journal_path, &to_json(journal)?)?;
            let ids: Vec<i64> = sent.iter().map(|s| s.message_id).collect();
            let _ = telegram.delete_messages(&ids).await;
            return Err(CoreError::Server("an album came back short".to_owned()));
        }
        // refused or paused: Telegram took nothing
        Err(e @ (CoreError::TelegramRejected(_) | CoreError::RateLimited { .. })) => {
            write_atomically(journal_path, &to_json(journal)?)?;
            return Err(e);
        }
        Err(e) => {
            journal.lost.extend(sending);
            write_atomically(journal_path, &to_json(journal)?)?;
            return Err(e);
        }
    }
    write_atomically(journal_path, &to_json(journal)?)
}

/// The messages of lost sends, in one pass over a bounded window: from just
/// above the earliest such send's last known id (or 64 below the batch's
/// highest) to a little above the highest, skipping the batch's own documents.
/// Every message there carrying a lost name goes, not only the first: a
/// forward a cut-off sweep left behind carries one too. A message Telegram will
/// not show is not ours; only a network failure or a pause stops the sweep.
async fn sweep(
    telegram: &Arc<Telegram>,
    journal: &Journal,
    keep_going: &(dyn Fn() -> bool + Sync),
) -> Result<Option<Vec<i64>>, CoreError> {
    let Some(top) = journal.last_seen else {
        return Ok(Some(Vec::new()));
    };
    let names: std::collections::HashSet<&str> = journal
        .lost
        .iter()
        .flat_map(|l| l.names.iter().map(String::as_str))
        .collect();
    if names.is_empty() {
        return Ok(Some(Vec::new()));
    }
    let ours: std::collections::HashSet<i64> = journal
        .docs
        .iter()
        .filter_map(|d| d.sent.as_ref().map(|s| s.0))
        .collect();
    let spread = i64::try_from(names.len())
        .unwrap_or(i64::MAX)
        .saturating_add(SWEEP_SLACK);
    // each lost send lies above its own last known id; one sent before any (the first album) lies just
    // below the batch's own documents, which came right after it
    let lowest_ours = ours.iter().min().copied();
    let floor = journal
        .lost
        .iter()
        .map(|l| match (l.after, lowest_ours) {
            (Some(after), _) => after,
            (None, Some(low)) => low.saturating_sub(spread),
            (None, None) => top.saturating_sub(SWEEP_WINDOW),
        })
        .min()
        .unwrap_or(top)
        .max(top.saturating_sub(SWEEP_MAX))
        .max(0);
    // a slow lost send can land after its retry, and a cut-off sweep's forwards above it all
    let ceiling = top.saturating_add(spread);
    let mut unmatched = names.clone();
    let mut found = Vec::new();
    for id in (floor + 1..=ceiling).rev() {
        // every lost name found, and the ids above the batch (where stray copies land) already looked at
        if unmatched.is_empty() && id <= top {
            break;
        }
        if !keep_going() {
            return Ok(None);
        }
        if !ours.contains(&id)
            && let Some(name) = probe(telegram, id).await?
            && names.contains(name.as_str())
        {
            unmatched.remove(name.as_str());
            found.push(id);
        }
    }
    Ok(Some(found))
}

/// A message's file name; `None` when it is not there, not a document, or not
/// Telegram's to show us.
async fn probe(telegram: &Arc<Telegram>, id: i64) -> Result<Option<String>, CoreError> {
    let stops = |e: &CoreError| matches!(e, CoreError::Network(_) | CoreError::RateLimited { .. });
    match telegram.message_exists(id).await {
        Ok(true) => {}
        Ok(false) => return Ok(None),
        Err(e) if stops(&e) => return Err(e),
        Err(_) => return Ok(None),
    }
    match telegram.document_name(id).await {
        Ok(name) => Ok(name),
        Err(e) if stops(&e) => Err(e),
        Err(_) => Ok(None),
    }
}

/// Message ids a sweep looks through below the batch's highest when it knows
/// no lower bound, and at most in all.
const SWEEP_WINDOW: i64 = 64;
const SWEEP_MAX: i64 = 512;
/// Ids looked at above the highest a batch knows (probing an id not yet used
/// costs one edit call and sends nothing).
const SWEEP_SLACK: i64 = 16;

/// The bulk-create request: every photo with its parts and preview as sent,
/// and the pack.
fn request(journal: &Journal) -> Result<(Vec<NewAsset>, Option<NewPack>), CoreError> {
    let sent = |d: usize| {
        journal
            .doc(d)?
            .sent
            .clone()
            .ok_or_else(|| CoreError::Internal("a document was never sent".to_owned()))
    };
    let mut assets = Vec::with_capacity(journal.items.len());
    for item in &journal.items {
        let mut asset = item.asset.clone();
        for (index, &d) in item.parts.iter().enumerate() {
            let (message_id, file_id) = sent(d)?;
            asset.telegram_chunks.push(NewChunk {
                index: index as u64,
                message_id,
                file_id,
            });
        }
        asset.telegram_preview_id = Some(sent(item.preview)?.1);
        assets.push(asset);
    }
    let (message_id, file_id) = sent(0)?;
    let pack = NewPack {
        id: journal.pack_id.clone(),
        file_id,
        message_id,
        size: journal.doc(0)?.size,
        entries: journal.pack_entries.clone(),
    };
    Ok((assets, Some(pack)))
}

fn outcome(journal: &Journal) -> BatchOutcome {
    let mut out = BatchOutcome::default();
    let answers = journal
        .created
        .as_ref()
        .map(|c| c.results.as_slice())
        .unwrap_or_default();
    for (i, item) in journal.items.iter().enumerate() {
        let id = &item.asset.id;
        match answers.iter().find(|r| r.id == *id) {
            Some(r) if r.created || r.duplicate_of.as_deref() == Some(id) => {
                out.created.push((i, id.clone()))
            }
            Some(r) if r.duplicate_of.is_some() => out
                .duplicates
                .push((i, r.duplicate_of.clone().unwrap_or_default())),
            Some(r) => out.failed.push((
                i,
                crate::error::clean(r.error.as_deref().unwrap_or("refused")),
            )),
            None => out.failed.push((i, "not answered".to_owned())),
        }
    }
    out
}

/// What the library did not take: the documents of photos it had already or
/// refused, and the pack when no photo of the batch was stored.
fn orphan_messages(journal: &Journal, outcome: &BatchOutcome) -> Vec<i64> {
    // a photo the library has in its trash (`deleted`) keeps its documents: restoring it needs them
    let trashed: std::collections::HashSet<&str> = journal
        .created
        .iter()
        .flat_map(|c| &c.results)
        .filter(|r| r.error.as_deref() == Some("deleted"))
        .map(|r| r.id.as_str())
        .collect();
    let gone: std::collections::HashSet<usize> = outcome
        .duplicates
        .iter()
        .map(|d| d.0)
        .chain(outcome.failed.iter().map(|f| f.0))
        .collect();
    let mut ids: Vec<i64> = journal
        .items
        .iter()
        .enumerate()
        .filter(|(i, item)| gone.contains(i) && !trashed.contains(item.asset.id.as_str()))
        .flat_map(|(_, item)| item.parts.iter().chain([&item.preview]))
        .filter_map(|&d| journal.docs.get(d)?.sent.as_ref().map(|s| s.0))
        .collect();
    let pack_kept = journal
        .created
        .as_ref()
        .and_then(|c| c.pack.as_ref())
        .is_some_and(|p| p.created)
        || !outcome.created.is_empty();
    if !pack_kept && let Some((id, _)) = journal.docs.first().and_then(|p| p.sent.as_ref()) {
        ids.push(*id);
    }
    ids
}

fn uploaded_today(index: &crate::index::Index) -> Result<u64, CoreError> {
    Ok(index
        .meta(&today_key())?
        .and_then(|v| v.parse().ok())
        .unwrap_or(0))
}

fn add_uploaded_today(index: &crate::index::Index, n: u64) -> Result<(), CoreError> {
    index.add_to_meta(&today_key(), i64::try_from(n).unwrap_or(i64::MAX))
}

/// Photos created per UTC day (D46), one meta row a day.
fn today_key() -> String {
    let day = crate::index::today_iso(crate::env::now_unix());
    format!("uploaded:{}", day.get(..10).unwrap_or_default())
}

/// The `moov` box of an MP4/MOV: where its index sits, for K4's seeking.
fn moov_of(path: &Path) -> std::io::Result<Option<(u64, u64)>> {
    use std::io::{Seek, SeekFrom};
    let mut f = std::fs::File::open(path)?;
    let len = f.metadata()?.len();
    let mut at = 0u64;
    while at + 8 <= len {
        f.seek(SeekFrom::Start(at))?;
        let mut head = [0u8; 16];
        f.read_exact(&mut head[..8])?;
        let size32 = u64::from(u32::from_be_bytes([head[0], head[1], head[2], head[3]]));
        let size = match size32 {
            0 => len - at,
            1 => {
                f.read_exact(&mut head[8..16])?;
                u64::from_be_bytes([
                    head[8], head[9], head[10], head[11], head[12], head[13], head[14], head[15],
                ])
            }
            n => n,
        };
        if size < 8 || at.saturating_add(size) > len {
            return Ok(None);
        }
        if &head[4..8] == b"moov" {
            return Ok(Some((at, size)));
        }
        at += size;
    }
    Ok(None)
}

/// `YYYY-MM-DDTHH:MM:SS`, with fractions and a `Z` or `±HH:MM` allowed: the
/// capture times the worker reads (R10's `WALL`).
fn wall_clock(d: &str) -> bool {
    let b = d.as_bytes();
    let digits =
        |r: std::ops::Range<usize>| b.get(r).is_some_and(|s| s.iter().all(u8::is_ascii_digit));
    let at = |i: usize, c: u8| b.get(i) == Some(&c);
    if !(digits(0..4)
        && at(4, b'-')
        && digits(5..7)
        && at(7, b'-')
        && digits(8..10)
        && at(10, b'T')
        && digits(11..13)
        && at(13, b':')
        && digits(14..16)
        && at(16, b':')
        && digits(17..19))
    {
        return false;
    }
    let mut rest = b.get(19..).unwrap_or_default();
    if let Some(frac) = rest.strip_prefix(b".") {
        let n = frac.iter().take_while(|c| c.is_ascii_digit()).count();
        if n == 0 {
            return false;
        }
        rest = frac.get(n..).unwrap_or_default();
    }
    match rest {
        [] | [b'Z'] => true,
        [b'+' | b'-', h1, h2, b':', m1, m2] | [b'+' | b'-', h1, h2, m1, m2] => {
            [h1, h2, m1, m2].iter().all(|c| c.is_ascii_digit())
        }
        _ => false,
    }
}

/// A version 4 UUID, lowercase: the ids R10 takes.
fn uuid() -> Result<String, CoreError> {
    let mut b = [0u8; 16];
    crate::env::fill_random(&mut b)
        .map_err(|_| CoreError::Internal("no random numbers".to_owned()))?;
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = crate::disk_cache::hex(&b);
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    ))
}

/// A document's name in the chat: random, so it says nothing (C3), and new for every send.
fn random_name() -> Result<String, CoreError> {
    let mut b = [0u8; 12];
    crate::env::fill_random(&mut b)
        .map_err(|_| CoreError::Internal("no random numbers".to_owned()))?;
    Ok(crate::disk_cache::hex(&b))
}

fn to_json(journal: &Journal) -> Result<Vec<u8>, CoreError> {
    serde_json::to_vec(journal).map_err(|e| CoreError::Internal(format!("journal: {e}")))
}

fn io(e: std::io::Error) -> CoreError {
    CoreError::Internal(format!("backup files: {e}"))
}

fn pack_error(e: PackError) -> CoreError {
    CoreError::Internal(format!("pack: {e}"))
}

#[cfg(test)]
#[allow(clippy::cast_possible_truncation, clippy::single_range_in_vec_init)] // small test sizes; one-album plans
mod tests {
    use super::*;

    const PART: u64 = 19_929_000; // a sealed 19 MiB part

    #[test]
    fn documents_fill_albums_first_fit() {
        // the plan's example: a 190 KB pack, 12 originals of ~3 MB, 12 previews of ~1 MB
        let mut sizes = vec![190_000];
        sizes.extend([3_000_000; 12]);
        sizes.extend([1_000_000; 12]);
        assert_eq!(albums(&sizes), [0..10, 10..20, 20..25]);
        // big video parts go two to an album
        assert_eq!(albums(&[PART; 5]), [0..2, 2..4, 4..5]);
        assert_eq!(albums(&[]), Vec::<Range<usize>>::new());
        assert_eq!(albums(&[5]), [0..1]);
        assert_eq!(albums(&[ALBUM_BYTES + 1, 1]), [0..1, 1..2]);
    }

    #[test]
    fn every_document_goes_once_in_order_within_the_limits() {
        let mut rng = 0x9e37_79b9_7f4a_7c15u64;
        let mut next = |below: u64| {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            rng % below
        };
        for _ in 0..2_000 {
            let n = next(40) as usize;
            let sizes: Vec<u64> = (0..n)
                .map(|_| match next(4) {
                    0 => PART,
                    1 => 1 + next(4_000_000),
                    _ => 1 + next(300_000),
                })
                .collect();
            let plan = albums(&sizes);
            let flat: Vec<usize> = plan.iter().flat_map(Clone::clone).collect();
            assert_eq!(flat, (0..n).collect::<Vec<_>>(), "each once, in order");
            for (k, r) in plan.iter().enumerate() {
                let bytes: u64 = sizes[r.clone()].iter().sum();
                assert!(r.len() <= ALBUM_DOCUMENTS && (bytes <= ALBUM_BYTES || r.len() == 1));
                // first fit: the next document would not have fitted
                if let Some(next_range) = plan.get(k + 1) {
                    let more = bytes + sizes[next_range.start];
                    assert!(
                        r.len() == ALBUM_DOCUMENTS || more > ALBUM_BYTES,
                        "{sizes:?} {plan:?}"
                    );
                }
            }
        }
    }

    #[test]
    fn the_cap_estimate_follows_d46s_bands() {
        assert_eq!(
            estimate(500),
            Estimate {
                writes: 4_500,
                limit: 100_000,
                band: Band::Green
            }
        );
        assert_eq!(estimate(8_000).band, Band::Green);
        assert_eq!(estimate(8_001).band, Band::Yellow);
        assert_eq!(estimate(11_000).band, Band::Yellow);
        assert_eq!(
            estimate(20_000),
            Estimate {
                writes: 180_000,
                limit: 100_000,
                band: Band::Red
            }
        );
    }

    #[test]
    fn the_moov_box_is_found_among_the_top_level_boxes() {
        let dir = tempfile::tempdir().unwrap();
        let write = |bytes: &[u8]| {
            let p = dir.path().join("v.mov");
            std::fs::write(&p, bytes).unwrap();
            moov_of(&p).unwrap()
        };
        let mut v = [0, 0, 0, 16].to_vec();
        v.extend_from_slice(b"ftypqt  \0\0\0\0");
        // a 64-bit mdat size, then moov
        v.extend_from_slice(&[0, 0, 0, 1]);
        v.extend_from_slice(b"mdat");
        v.extend_from_slice(&20u64.to_be_bytes());
        v.extend_from_slice(&[9; 4]);
        v.extend_from_slice(&[0, 0, 0, 8]);
        v.extend_from_slice(b"moov");
        assert_eq!(write(&v), Some((36, 8)));
        // a box running past the end, or one too small to be a box: no moov, never a loop
        assert_eq!(write(&[0, 0, 1, 0, b'f', b't', b'y', b'p']), None);
        assert_eq!(
            write(&[0, 0, 0, 4, b'f', b't', b'y', b'p', 0, 0, 0, 0]),
            None
        );
        assert_eq!(write(b""), None);
    }

    #[test]
    fn ids_are_version_4_uuids_in_lowercase() {
        let id = uuid().unwrap();
        assert!(crate::worker::valid_asset_id(&id), "{id}");
        assert_eq!(id.len(), 36);
        assert_eq!(&id[14..15], "4");
        assert!("89ab".contains(&id[19..20]));
        assert_ne!(uuid().unwrap(), id);
    }

    #[test]
    fn a_batch_is_checked_before_anything_is_sealed() {
        let ok = BatchItem {
            device_asset_id: "a".into(),
            device_id: "d".into(),
            file_name: "IMG_1.HEIC".into(),
            mime: "image/heic".into(),
            preview: vec![1],
            thumbnail: vec![1],
            micro: vec![1],
            ..BatchItem::default()
        };
        assert!(check_items(std::slice::from_ref(&ok)).is_ok());
        assert!(check_items(&[]).is_err());
        assert!(
            check_items(&[BatchItem {
                file_name: String::new(),
                ..ok.clone()
            }])
            .is_err()
        );
        assert!(check_items(&vec![ok.clone(); 11]).is_err());
        assert!(
            check_items(&[BatchItem {
                micro: vec![],
                ..ok.clone()
            }])
            .is_err()
        );
        // a still naming a later item, or a photo, as its video
        let still = BatchItem {
            live_photo_video: Some(1),
            ..ok.clone()
        };
        assert!(check_items(&[still, ok.clone()]).is_err());
        let video = BatchItem {
            mime: "video/quicktime".into(),
            ..ok.clone()
        };
        assert!(
            check_items(&[
                video,
                BatchItem {
                    live_photo_video: Some(0),
                    ..ok.clone()
                }
            ])
            .is_ok()
        );
        assert!(
            check_items(&[
                ok.clone(),
                BatchItem {
                    live_photo_video: Some(0),
                    ..ok
                }
            ])
            .is_err()
        );
    }

    #[test]
    fn capture_times_are_the_ones_the_worker_reads() {
        for ok in [
            "2026-11-30T15:04:05",
            "2026-11-30T15:04:05.123",
            "2026-11-30T15:04:05Z",
            "2026-11-30T15:04:05+05:00",
            "2026-11-30T15:04:05-0330",
        ] {
            assert!(wall_clock(ok), "{ok}");
        }
        for bad in [
            "2026:11:30 15:04:05",
            "2026-11-30",
            "2026-11-30T15:04:05.",
            "2026-11-30T15:04:05+5",
            "",
        ] {
            assert!(!wall_clock(bad), "{bad}");
        }
    }
}
