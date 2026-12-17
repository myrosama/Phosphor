//! `Core`: one per app process. It owns a small tokio runtime of its own
//! (the app's Dart side never blocks, and the core does not depend on the
//! bridge's executor) and the shared HTTP client.

use std::collections::HashMap;
use std::future::Future;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock};
use std::time::Duration;
use tokio::time::Instant;

use bytes::Bytes;
use tokio::sync::OnceCell;
use zeroize::Zeroizing;

use crate::chunk_plan::PartSlices;
use crate::disk_cache::DiskCache;
use crate::index::{Index, Month, Row};
use crate::keys::{KeyStore, MasterKey, ObjectKey};
use crate::media_server::{Listeners, MediaServer};
use crate::reader::{self, Image, Layout, PartCache, RangeReader, Rendition, Stored};
use crate::sched::{Class, Fetch, Limits, Scheduler};
use crate::session::{Deployment, Session};
use crate::telegram::Telegram;
use crate::timeline::Synced;
use crate::worker::{AssetManifest, Worker};
use crate::{CoreError, Secret};

pub const TELEGRAM_API: &str = "https://api.telegram.org";
/// Decrypted thumbnails and previews kept on disk (P1 decision C5).
const MEDIA_CACHE: u64 = 500 * 1024 * 1024;
/// Recently read parts kept in memory per account: a video's first part, its
/// last (the index) and the one playing (Task 1.6, Gate 2).
const PART_CACHE: u64 = 3 * crate::chunk_plan::PART_SIZE;
/// The largest image kept there (previews measured 1–2.2 MB on the test account).
const MAX_KEPT: usize = 4 * 1024 * 1024;
const MANIFEST_TTL: Duration = Duration::from_secs(10 * 60);
const MANIFESTS_MAX: usize = 4096;
/// Manifest requests a fling may have in flight; what the user opened and the
/// viewer's next item skip the queue (Task 1.9: behind ~2,000 of them a
/// tapped photo took 5–13 s).
const MANIFEST_GATE: usize = 16;
/// A manifest is a small answer; a worker that trickles it must not hold a
/// place in the gate for ever.
const MANIFEST_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone)]
pub struct CoreConfig {
    /// Private storage that persists (upload journals).
    pub data_dir: PathBuf,
    /// Private storage the OS may clear (thumbnails).
    pub cache_dir: PathBuf,
    /// Telegram's address: a setting, so tests can use a fake and a fallback
    /// can be added later (P1 decision C11).
    pub telegram_api: String,
    /// The read scheduler's numbers (SPEC §4.9): the app keeps the default;
    /// benches try others.
    pub limits: Limits,
}

impl CoreConfig {
    pub fn new(data_dir: PathBuf, cache_dir: PathBuf) -> Self {
        Self {
            data_dir,
            cache_dir,
            telegram_api: TELEGRAM_API.to_owned(),
            limits: Limits::default(),
        }
    }
}

pub struct Core {
    runtime: Option<tokio::runtime::Runtime>,
    handle: tokio::runtime::Handle,
    http: reqwest::Client,
    config: CoreConfig,
    /// The signed-in account; `None` when signed out.
    account: RwLock<Option<Account>>,
    media: Arc<DiskCache>,
    server: Mutex<Listeners>,
    uploading: Arc<Mutex<std::collections::HashSet<PathBuf>>>,
    manifest_gate: Arc<tokio::sync::Semaphore>,
    /// One library sync at a time (launch, return to the app, the watcher and edits all start one), and one bulk
    /// manifest pass at a time behind them.
    syncing: Arc<tokio::sync::Mutex<()>>,
    fetching: Arc<tokio::sync::Mutex<()>>,
    /// Where opened master keys are kept between launches (set once by the app).
    key_store: std::sync::OnceLock<Arc<dyn KeyStore>>,
    /// Anonymous usage data (D52), from launch on, signed in or not.
    insights: Arc<crate::insights::Insights>,
}

/// One signed-in session and what is made for it on first use. All of it
/// goes together, so one account's bot, key or files can never outlive it
/// or reach another.
struct Account {
    worker: Arc<Worker>,
    telegram: Arc<OnceCell<Arc<Telegram>>>,
    /// Every download; its fetch holds this account's bot and Photos key.
    scheduler: Arc<OnceCell<Arc<Scheduler>>>,
    manifests: Arc<Mutex<Manifests>>,
    /// The library index on the phone (K2): the timeline and the storage fields of assets seen.
    index: Arc<Index>,
    parts: Arc<Mutex<PartCache>>,
    /// The encryption settings' digest and what they give.
    encryption: Arc<Mutex<Option<(String, Encryption)>>>,
    /// False once this account is signed out or replaced: work still running for it (a sync) stops.
    alive: Arc<AtomicBool>,
    ahead: Arc<Ahead>,
    /// The library's master key, opened on the first v2 read (K4.3): a v1 library never runs the KDF.
    master: Arc<tokio::sync::Mutex<MasterState>>,
    /// v2 photos' keys, opened as they are read; dropped when a photo goes (D36).
    object_keys: Arc<Mutex<HashMap<String, Arc<ObjectKey>>>>,
    /// Where v2 photos' thumbnails sit in packs (K5b), from the index's pack rows opened this session.
    packs: Arc<tokio::sync::Mutex<PackRecords>>,
    /// v2 parts' headers by file id, so a range costs one request, not two.
    headers: Arc<Mutex<HashMap<String, Vec<u8>>>>,
    /// v2 videos whose start and `moov` were already fetched ahead.
    warmed: Arc<Mutex<std::collections::HashSet<String>>>,
    /// The worker's contract v2 capabilities and when they were asked.
    capabilities: Arc<Mutex<Option<(crate::worker::Capabilities, Instant)>>>,
}

/// The master id this phone's index first opened (K5b): uploads refuse another.
const MASTER_PIN: &str = "master_id";

/// The pin's rule: the first master opened is pinned; an upload refuses another
/// while the phone holds photos, and moves the pin only in an empty library;
/// a read never moves it.
fn pin_master(index: &Index, id: &str, create: bool) -> Result<(), CoreError> {
    match index.meta(MASTER_PIN)? {
        None => index.set_meta(MASTER_PIN, id),
        Some(pinned) if pinned != id && create => {
            if index.has_assets()? {
                return Err(CoreError::Corrupt(
                    "the library's master key is not the one its photos use".to_owned(),
                ));
            }
            index.set_meta(MASTER_PIN, id)
        }
        Some(_) => Ok(()),
    }
}

/// The library row's key fields over `/api/v2/library` (R10).
struct WorkerMasters(Arc<Worker>);

impl crate::keys::MasterStore for WorkerMasters {
    async fn read(&self) -> Result<Option<(String, String)>, CoreError> {
        let keys = self.0.library_keys().await?;
        Ok(keys.kdf.zip(keys.master_key_wrap))
    }

    async fn put_if_empty(&self, kdf: String, blob: String) -> Result<(String, String), CoreError> {
        let keys = self.0.put_library_if_empty(&kdf, &blob).await?;
        keys.kdf.zip(keys.master_key_wrap).ok_or_else(|| {
            CoreError::Server("the library row has no master after storing one".to_owned())
        })
    }
}

/// How long the worker's capabilities are trusted before they are asked again.
const CAPABILITIES_TTL: Duration = Duration::from_secs(3600);

/// Videos remembered as fetched ahead; past it the set starts again.
const WARMED_MAX: usize = 256;

/// The account's master key once opened, and the last attempt that failed (so
/// the same password, settings and wrap do not run the KDF again).
#[derive(Default)]
struct MasterState {
    key: Option<Arc<MasterKey>>,
    failed: Option<[u8; 32]>,
}

/// Opened photo keys kept per account; past it one is dropped (it is opened again when read).
const OBJECT_KEYS_MAX: usize = 4096;
/// v2 headers kept per account (89 bytes each).
const HEADERS_MAX: usize = 4096;

/// Telegram file paths fetched ahead (K4.2): every cold read waits ~0.45 s for
/// `getFile`, so the paths around what is on screen are asked for early, never
/// their bytes.
struct Ahead {
    /// File ids already asked for (reset when large: the path cache keeps them 55 minutes anyway).
    asked: Mutex<std::collections::HashSet<String>>,
    /// At most `PATHS_AT_ONCE` `getFile` calls at a time.
    slots: Arc<tokio::sync::Semaphore>,
    /// The latest picture asked for on screen, its rendition and how far around it.
    centre: Mutex<Option<(String, Rendition, usize)>>,
    /// A pass is running (one per account).
    running: AtomicBool,
}

/// Paths fetched ahead on each side of a thumbnail on screen, and of the photo opened.
const PATHS_AHEAD_GRID: usize = 150;
const PATHS_AHEAD_VIEWER: usize = 3;
const PATHS_AT_ONCE: usize = 16;
/// Lets the rest of a screen's reads mark their own pictures first, so the paths fetched ahead are beyond them.
const PATHS_SETTLE: Duration = Duration::from_millis(200);
const PATHS_ASKED_MAX: usize = 8192;

/// Whether the library is encrypted, and its Photos key when it can be made
/// (on without a key: unfinished settings — nothing may be uploaded).
#[derive(Clone)]
pub(crate) struct Encryption {
    pub(crate) enabled: bool,
    pub(crate) key: Option<Arc<crate::crypto::Key>>,
    /// The library password: the master key's KEK is derived from it (D41).
    pub(crate) password: Option<Secret<String>>,
}

/// Asset id → manifest and when it was fetched.
type Manifests = HashMap<String, (Arc<AssetManifest>, Instant)>;

impl Core {
    pub fn start(config: CoreConfig) -> Result<Self, CoreError> {
        crate::logging::install(None);
        let limits = &config.limits;
        // Numbers like these would stall reads (or a class of them) without
        // an error, or switch the rate limit off.
        let rate_ok = limits.reads_per_sec.is_finite() && limits.reads_per_sec >= 0.01;
        let burst_ok = limits.read_burst.is_finite() && limits.read_burst >= 1.0;
        let slots_ok = limits.max_running > limits.reserved_high
            && limits.max_next >= 1
            && limits.max_background >= 1
            && limits.max_sending >= 1;
        // Sends: an infinite burst would loop forever on a recent send mark, a zero or huge period panics or
        // switches pacing off.
        let send_ok = !limits.send_every.is_zero()
            && limits.send_every <= Duration::from_secs(3600)
            && limits.send_burst.is_finite()
            && (1.0..=100.0).contains(&limits.send_burst);
        if !(rate_ok && burst_ok && slots_ok && send_ok && !limits.job_timeout.is_zero()) {
            return Err(CoreError::Internal(
                "the read limits would stall every read".to_owned(),
            ));
        }
        for dir in [&config.data_dir, &config.cache_dir] {
            std::fs::create_dir_all(dir).map_err(|e| {
                CoreError::Internal(format!("cannot create the core's folders: {e}"))
            })?;
        }
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("dc-core")
            .enable_all()
            .build()
            .map_err(|e| CoreError::Internal(format!("cannot start the core's runtime: {e}")))?;
        let handle = runtime.handle().clone();
        let http = crate::http::client()?;
        let media = Arc::new(DiskCache::open_unmeasured(
            config.cache_dir.join("media"),
            MEDIA_CACHE,
        )?);
        // the cache folder is read off the caller's thread: the app opens the core on its main thread
        {
            let media = media.clone();
            if let Err(e) = std::thread::Builder::new()
                .name("dc-core-cache".to_owned())
                .spawn(move || media.measure())
            {
                log::warn!("the media cache is not measured: {e}");
            }
        }
        log::info!("core {} started", crate::version());
        let insights = Arc::new(crate::insights::Insights::open(config.data_dir.clone()));
        Ok(Self {
            runtime: Some(runtime),
            handle,
            http,
            config,
            account: RwLock::new(None),
            media,
            server: Mutex::default(),
            uploading: Arc::default(),
            manifest_gate: Arc::new(tokio::sync::Semaphore::new(MANIFEST_GATE)),
            syncing: Arc::default(),
            fetching: Arc::default(),
            key_store: std::sync::OnceLock::new(),
            insights,
        })
    }

    pub fn config(&self) -> &CoreConfig {
        &self.config
    }

    pub fn insights(&self) -> &crate::insights::Insights {
        &self.insights
    }

    /// Sends one batch of insights, if one is due; returns how many events left the queue.
    pub async fn flush_insights(&self) -> usize {
        let (insights, http) = (Arc::clone(&self.insights), self.http.clone());
        self.run(async move { insights.flush(&http).await })
            .await
            .unwrap_or(0)
    }

    /// Runs `future` on the core's runtime and waits for it.
    pub async fn run<F>(&self, future: F) -> Result<F::Output, CoreError>
    where
        F: Future + Send + 'static,
        F::Output: Send + 'static,
    {
        self.handle.spawn(future).await.map_err(|e| {
            // A panic's message can hold anything, a URL with the token
            // included, and errors reach logs and Dart: never pass it on.
            if e.is_panic() {
                CoreError::Internal("a core task panicked".to_owned())
            } else {
                CoreError::Internal(format!("a core task stopped: {e}"))
            }
        })
    }

    /// Signs in and keeps the session; the app stores the returned session in
    /// secure storage and hands it back to `restore` on the next start.
    pub async fn sign_in(
        &self,
        server: &str,
        deployment: Deployment,
        email: &str,
        password: &str,
    ) -> Result<Session, CoreError> {
        let http = self.http.clone();
        let (server, email, password) = (
            server.to_owned(),
            email.to_owned(),
            Secret::new(password.to_owned()),
        );
        let session = self
            .run(async move {
                crate::session::sign_in(&http, &server, deployment, &email, password.expose()).await
            })
            .await??;
        self.restore(session.clone())?;
        Ok(session)
    }

    pub fn restore(&self, session: Session) -> Result<(), CoreError> {
        // A stored session gets the same address check as a fresh sign-in.
        let session = Session {
            worker_url: crate::session::normalize_server(&session.worker_url)?,
            ..session
        };
        let mut account = self.account.write().map_err(|_| poisoned())?;
        // Another account on this phone without a sign-out: its pictures go.
        // Not on the app's next launch (no account yet): the cache stays.
        if let Some(current) = account.as_ref().map(|a| a.worker.session())
            && (current.user_id != session.user_id || current.worker_url != session.worker_url)
        {
            self.media.clear();
            // Uploads under way belong to the account that started them.
            let _ = std::fs::remove_dir_all(self.config.data_dir.join("uploads"));
        }
        if let Some(old) = account.as_ref() {
            old.alive.store(false, Ordering::SeqCst); // a sync still running for it stops before its next batch
        }
        // a master kept for another account never outlives it
        if let Some(store) = self.key_store.get()
            && store
                .get(MASTER_SLOT)
                .map(Zeroizing::new)
                .is_some_and(|kept| !kept.starts_with(&account_tag(&session)))
        {
            store.set(MASTER_SLOT, None);
        }
        let path = self.index_path(&session);
        // only this account's index stays: also one left by another account before this launch
        remove_indexes(&self.config.data_dir, Some(&path));
        // Derived data: an index that does not open (damaged, or a newer app's) is rebuilt from the worker.
        let index = Index::open(&path).or_else(|_| {
            remove_index(&path);
            Index::open(&path)
        })?;
        *account = Some(Account {
            worker: Arc::new(Worker::new(self.http.clone(), session)),
            telegram: Arc::default(),
            scheduler: Arc::default(),
            manifests: Arc::default(),
            index: Arc::new(index),
            parts: Arc::new(Mutex::new(PartCache::new(
                usize::try_from(PART_CACHE).unwrap_or(usize::MAX),
            ))),
            encryption: Arc::default(),
            alive: Arc::new(AtomicBool::new(true)),
            ahead: Arc::new(Ahead {
                asked: Mutex::default(),
                slots: Arc::new(tokio::sync::Semaphore::new(PATHS_AT_ONCE)),
                centre: Mutex::default(),
                running: AtomicBool::new(false),
            }),
            master: Arc::default(),
            object_keys: Arc::default(),
            packs: Arc::default(),
            headers: Arc::default(),
            warmed: Arc::default(),
            capabilities: Arc::default(),
        });
        Ok(())
    }

    pub fn sign_out(&self) -> Result<(), CoreError> {
        // Drop the token even if the lock was poisoned.
        let gone = self
            .account
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        if let Some(gone) = gone {
            gone.alive.store(false, Ordering::SeqCst);
        }
        // also with no account loaded (signed out before any restore): the one slot goes
        if let Some(store) = self.key_store.get() {
            store.set(MASTER_SLOT, None);
        }
        // every account's index, also with no account loaded (signed out before any restore)
        remove_indexes(&self.config.data_dir, None);
        self.media.clear();
        let _ = std::fs::remove_dir_all(self.config.data_dir.join("uploads"));
        Ok(())
    }

    /// One file per account (worker and user), named by a digest so no address or id is in a file name.
    fn index_path(&self, session: &Session) -> PathBuf {
        use sha2::Digest;
        let digest = sha2::Sha256::digest(format!("{}\n{}", session.worker_url, session.user_id));
        let name = crate::disk_cache::hex(digest.get(..16).unwrap_or_default());
        self.config.data_dir.join(format!("library-{name}.sqlite"))
    }

    pub(crate) fn index(&self) -> Result<Arc<Index>, CoreError> {
        let account = self.account.read().map_err(|_| poisoned())?;
        account
            .as_ref()
            .map(|a| a.index.clone())
            .ok_or(CoreError::SignedOut)
    }

    /// Brings the library index up to date with the worker (`timeline::sync`'s rule) and says which months it
    /// fetched again.
    pub async fn sync_library(&self) -> Result<Synced, CoreError> {
        let (worker, index, alive) = self.library()?;
        // the change feed (K5a): only what changed; the months route reads the whole library on every call.
        // A phone already on the feed stays on it when the capabilities cannot be read: the months route would
        // drop rows it does not keep (archived ones), which the feed never sends again.
        let feed = match self.capabilities().await {
            Some(caps) => caps.changes,
            None => index.changes_cursor()?.is_some(),
        };
        let synced = if feed {
            let syncing = self.syncing.clone();
            let (i, w, a) = (index.clone(), worker.clone(), alive.clone());
            let result = self
                .run(async move {
                    let _one = syncing.lock().await;
                    crate::timeline::sync_changes(i, w, a).await
                })
                .await
                .and_then(|r| r);
            // removals committed before a failed page are purged all the same (D36)
            self.settle_feed(&index, &alive).await?;
            match result {
                // a worker that stopped serving the feed (rolled back, no D1)
                Err(CoreError::NotFound) => {
                    self.forget_capabilities();
                    self.months_sync(worker, index, alive).await?
                }
                other => other?,
            }
        } else {
            self.months_sync(worker, index, alive).await?
        };
        // the storage fields in bulk, behind: the grid does not wait for them; a failure waits for the next sync
        if let Ok((worker, index, alive)) = self.library() {
            let fetching = self.fetching.clone();
            self.handle.spawn(async move {
                let _one = fetching.lock().await;
                let now = crate::env::now_unix();
                if let Err(e) = crate::timeline::fetch_manifests(&index, &worker, now, &alive).await
                {
                    log::warn!("library manifests: {e}");
                }
            });
        }
        Ok(synced)
    }

    /// The bulk manifest pass `sync_library` starts behind itself, awaited (tests; a later "finish now").
    pub async fn library_manifests(&self) -> Result<(), CoreError> {
        let (worker, index, alive) = self.library()?;
        let fetching = self.fetching.clone();
        self.run(async move {
            let _one = fetching.lock().await;
            crate::timeline::fetch_manifests(&index, &worker, crate::env::now_unix(), &alive).await
        })
        .await?
    }

    /// K2's months route. The feed starts over if it comes back: its cursor would skip what this route dropped.
    async fn months_sync(
        &self,
        worker: Arc<Worker>,
        index: Arc<Index>,
        alive: Arc<AtomicBool>,
    ) -> Result<Synced, CoreError> {
        index.forget_changes_cursor()?;
        let syncing = self.syncing.clone();
        self.run(async move {
            let _one = syncing.lock().await;
            crate::timeline::sync(index, worker, crate::env::now_unix(), alive).await
        })
        .await?
    }

    /// After a feed sync, finished or not: purges what the phone keeps of the photos the index removed
    /// (queued with each removal, D36), and lets the stored library row reset a master it no longer names.
    /// Stops when the account changed meanwhile: the queue belongs to the index it came from.
    async fn settle_feed(&self, index: &Index, alive: &AtomicBool) -> Result<(), CoreError> {
        for (id, json) in index.pending_purges()? {
            if !alive.load(Ordering::Relaxed) {
                return Ok(());
            }
            let manifest = json
                .as_deref()
                .and_then(|j| serde_json::from_str::<AssetManifest>(j).ok())
                .map(Arc::new);
            self.purge_kept(&id, manifest)?;
            index.purged(&id)?;
        }
        if let Some(keys) = index.library_row()?
            && alive.load(Ordering::Relaxed)
        {
            self.library_row_changed(&keys).await?;
        }
        Ok(())
    }

    pub(crate) fn library(&self) -> Result<Library, CoreError> {
        let account = self.account.read().map_err(|_| poisoned())?;
        let a = account.as_ref().ok_or(CoreError::SignedOut)?;
        Ok((a.worker.clone(), a.index.clone(), a.alive.clone()))
    }

    /// The library's months, newest first, from the phone: no network.
    pub fn months(&self) -> Result<Vec<Month>, CoreError> {
        self.index()?.months()
    }

    /// The app changed something in this month (a favourite, a delete): the next sync fetches it again.
    pub fn month_changed(&self, bucket: &str) -> Result<(), CoreError> {
        self.index()?.month_changed(bucket)
    }

    /// The app took an asset out of the timeline (hidden, deleted): see `Index::remove_asset`.
    /// Also forgets what the phone holds of it: its key and its pictures on
    /// disk, so a deleted photo leaves nothing readable behind (D36).
    pub fn asset_removed(&self, asset_id: &str) -> Result<(), CoreError> {
        let index = self.index()?;
        let stored = index
            .manifest(asset_id, 0)?
            .and_then(|json| serde_json::from_str::<AssetManifest>(&json).ok())
            .map(Arc::new);
        self.purge_kept(asset_id, stored)?;
        index.remove_asset(asset_id)
    }

    /// Everything the phone keeps of a photo, except its index row: its key,
    /// its chunks and headers in memory, its pictures on disk (D36).
    fn purge_kept(
        &self,
        asset_id: &str,
        stored: Option<Arc<AssetManifest>>,
    ) -> Result<(), CoreError> {
        let (cached, headers) = {
            let account = self.account.read().map_err(|_| poisoned())?;
            let a = account.as_ref().ok_or(CoreError::SignedOut)?;
            lock(&a.object_keys).remove(asset_id);
            lock(&a.parts).remove_asset(asset_id);
            // where its thumbnail sat (no picture, no key): best effort, a lookup may hold the lock
            if let Ok(mut records) = a.packs.try_lock() {
                records.thumbnails.remove(asset_id);
            }
            (
                lock(&a.manifests).remove(asset_id).map(|(m, _)| m),
                a.headers.clone(),
            )
        };
        let session = self.worker()?.session().clone();
        // named by the photo alone: removed (and never written back) even when its manifest is gone (D36, Gate 3)
        self.media
            .remove(&v2_cache_name(&session, asset_id, PACKED_THUMBNAIL));
        if let Some(m) = stored.or(cached) {
            let mut headers = lock(&headers);
            for file_id in m
                .chunks
                .iter()
                .map(|c| &c.file_id)
                .chain([&m.preview_id, &m.original_id])
            {
                headers.remove(file_id);
            }
            drop(headers);
            if m.is_v2() {
                self.media
                    .remove(&v2_cache_name(&session, asset_id, &m.preview_id));
            }
            for rendition in [Rendition::Thumbnail, Rendition::Preview] {
                if let Ok((_, file_id, stored, true)) = image_file(&m, rendition) {
                    self.media.remove(&cache_name(&session, &file_id, stored));
                }
            }
        }
        Ok(())
    }

    /// Which contract v2 routes the account's worker serves, asked at most once
    /// an hour (the fleet rolls releases out over time). A failure answers none:
    /// today's routes still work.
    /// `None` when they could not be read: a failure is never kept, so one bad launch does not decide the hour.
    async fn capabilities(&self) -> Option<crate::worker::Capabilities> {
        let (worker, cache) = self.account.read().ok().and_then(|account| {
            account
                .as_ref()
                .map(|a| (a.worker.clone(), a.capabilities.clone()))
        })?;
        if let Some((caps, at)) = *lock(&cache)
            && at.elapsed() < CAPABILITIES_TTL
        {
            return Some(caps);
        }
        let caps = self
            .run(async move { worker.capabilities().await })
            .await
            .ok()
            .and_then(Result::ok)?;
        *lock(&cache) = Some((caps, Instant::now()));
        Some(caps)
    }

    /// Whether the worker takes v2 uploads (R10: the library row, bulk create and
    /// packs); `false` when that cannot be told now (the app backs up in v1).
    pub async fn v2_uploads(&self) -> bool {
        self.capabilities()
            .await
            .is_some_and(|c| c.library && c.assets && c.packs)
    }

    fn forget_capabilities(&self) {
        if let Ok(account) = self.account.read()
            && let Some(a) = account.as_ref()
        {
            *lock(&a.capabilities) = None;
        }
    }

    /// The library row changed in the feed: a master in hand that the row no
    /// longer names goes, with the kept copy (as `master_changed`, without the request).
    async fn library_row_changed(
        &self,
        keys: &crate::worker::LibraryKeys,
    ) -> Result<(), CoreError> {
        let state = {
            let account = self.account.read().map_err(|_| poisoned())?;
            account.as_ref().ok_or(CoreError::SignedOut)?.master.clone()
        };
        let row_id = keys
            .master_key_wrap
            .as_deref()
            .and_then(crate::keys::blob_master_id);
        let mut st = state.lock().await;
        if let (Some(held), Some(row_id)) = (&st.key, row_id)
            && held.id() != row_id
        {
            if let Some(store) = self.key_store.get() {
                store.set(MASTER_SLOT, None);
            }
            st.key = None;
            st.failed = None;
        }
        Ok(())
    }

    /// Where opened master keys are kept between launches: the app's Keychain.
    /// Set once, before the first v2 read; later calls change nothing.
    pub fn set_key_store(&self, store: Arc<dyn KeyStore>) {
        let _ = self.key_store.set(store);
    }

    /// Whether a video plays from the core (a v2 video, K4.4) or from the
    /// worker: v1 videos stay on the worker for good (D38), so the worker
    /// route is a permanent fallback. From the phone's stored manifest only:
    /// an asset never seen is v1 until the index says otherwise.
    pub fn video_from_core(&self, asset_id: &str) -> bool {
        // any stored manifest, however old: an asset written as v2 never becomes v1
        self.index()
            .ok()
            .and_then(|index| index.manifest(asset_id, 0).ok().flatten())
            .and_then(|json| serde_json::from_str::<AssetManifest>(&json).ok())
            .is_some_and(|m| m.is_v2())
    }

    /// One month's assets, in the order the worker sent them: no network.
    pub fn month(&self, bucket: &str) -> Result<Vec<Row>, CoreError> {
        self.index()?.month(bucket)
    }

    /// The signed-in account's worker, or `SignedOut`.
    pub fn worker(&self) -> Result<Arc<Worker>, CoreError> {
        let account = self.account.read().map_err(|_| poisoned())?;
        account
            .as_ref()
            .map(|a| a.worker.clone())
            .ok_or(CoreError::SignedOut)
    }

    /// The signed-in account's bot, its config fetched once per session even
    /// when several callers ask at the same moment.
    pub async fn telegram(&self) -> Result<Arc<Telegram>, CoreError> {
        let (worker, cell) = {
            let account = self.account.read().map_err(|_| poisoned())?;
            let account = account.as_ref().ok_or(CoreError::SignedOut)?;
            (account.worker.clone(), account.telegram.clone())
        };
        let make = self.telegram_maker(worker);
        let telegram = cell
            .get_or_try_init(|| async { self.run(make).await? })
            .await?
            .clone();
        self.still_signed_in(|a| Arc::ptr_eq(&a.telegram, &cell))?;
        Ok(telegram)
    }

    /// The session may have changed while something was being made for it:
    /// hand it out only if its account is still the signed-in one.
    fn still_signed_in(&self, owns: impl Fn(&Account) -> bool) -> Result<(), CoreError> {
        let account = self.account.read().map_err(|_| poisoned())?;
        match account.as_ref() {
            Some(account) if owns(account) => Ok(()),
            _ => Err(CoreError::SignedOut),
        }
    }

    /// The account's encryption settings, fetched once per session (the key
    /// derivation is slow on purpose: a library's uploads must not repeat it).
    pub(crate) async fn encryption(&self) -> Result<Encryption, CoreError> {
        let (worker, cache) = {
            let account = self.account.read().map_err(|_| poisoned())?;
            let account = account.as_ref().ok_or(CoreError::SignedOut)?;
            (account.worker.clone(), account.encryption.clone())
        };
        // Asked every time — a long background backup must see encryption
        // switched on at the website — but derived only when it changed.
        let zke = self.run(async move { worker.zke_config().await }).await??;
        let digest = crate::worker::settings_digest(&zke);
        if let Some((known, encryption)) = lock(&cache).as_ref()
            && *known == digest
        {
            return Ok(encryption.clone());
        }
        let password = zke.password.clone().filter(|p| !p.expose().is_empty());
        let (enabled, key) = self.run(crate::worker::key_from(zke)).await??;
        let encryption = Encryption {
            enabled,
            key: key.map(Arc::new),
            password,
        };
        *lock(&cache) = Some((digest, encryption.clone()));
        self.still_signed_in(|a| Arc::ptr_eq(&a.encryption, &cache))?;
        Ok(encryption)
    }

    /// Whether `worker`'s account is still the signed-in one.
    pub(crate) fn signed_in_as(&self, worker: &Arc<Worker>) -> Result<(), CoreError> {
        self.still_signed_in(|a| Arc::ptr_eq(&a.worker, worker))
    }

    /// The uploads under way in this process (one per file at a time).
    pub(crate) fn uploading(&self) -> &Arc<Mutex<std::collections::HashSet<PathBuf>>> {
        &self.uploading
    }

    /// The account's download scheduler, made on first read.
    pub(crate) async fn scheduler(&self) -> Result<Arc<Scheduler>, CoreError> {
        let cell = {
            let account = self.account.read().map_err(|_| poisoned())?;
            account
                .as_ref()
                .ok_or(CoreError::SignedOut)?
                .scheduler
                .clone()
        };
        let scheduler = cell
            .get_or_try_init(|| async {
                // two worker calls, at once: they are the first tile's wait (Gate 2 follow-up)
                let (telegram, encryption) = tokio::try_join!(self.telegram(), self.encryption())?;
                let key = encryption.key;
                let (object_keys, headers) = {
                    let account = self.account.read().map_err(|_| poisoned())?;
                    let a = account.as_ref().ok_or(CoreError::SignedOut)?;
                    (a.object_keys.clone(), a.headers.clone())
                };
                let fetch: Fetch = Arc::new(move |job: String| {
                    let (telegram, key) = (telegram.clone(), key.clone());
                    let (object_keys, headers) = (object_keys.clone(), headers.clone());
                    Box::pin(async move {
                        if let Some((file_id, size, start, end)) = reader::parse_pack_job(&job) {
                            return telegram
                                .download_range(file_id, start, end - 1, size)
                                .await
                                .map(Bytes::from);
                        }
                        if let Some(read) = reader::V2Read::parse(&job) {
                            return read_v2(&telegram, &object_keys, &headers, read).await;
                        }
                        let (file_id, how) = reader::parse_job_key(&job)
                            .ok_or_else(|| CoreError::Internal("a malformed read".to_owned()))?;
                        let key = match (how, key) {
                            (Stored::Plain, _) => None,
                            (_, Some(key)) => Some(key),
                            (_, None) => return Err(CoreError::NotProvisioned),
                        };
                        let stored = telegram.download(file_id).await?;
                        let Some(key) = key else {
                            return Ok(Bytes::from(stored));
                        };
                        // Decryption works in place: a picture keeps its bytes to fall back
                        // on — only when they are one, so no other read is copied.
                        let raw = (how == Stored::Picture && reader::is_picture(&stored))
                            .then(|| stored.clone());
                        // A part is 19 MiB of AES-GCM: off the async threads.
                        let decrypted = tokio::task::spawn_blocking(move || {
                            crate::crypto::decrypt_part(&key, stored)
                        })
                        .await
                        .map_err(|_| CoreError::Internal("decryption stopped".to_owned()))?;
                        match (decrypted, raw) {
                            (Ok(bytes), _) => Ok(bytes),
                            (Err(_), Some(raw)) => Ok(Bytes::from(raw)),
                            (Err(e), _) => Err(CoreError::from(e)),
                        }
                    })
                });
                let _runtime = self.handle.enter();
                Ok::<_, CoreError>(Arc::new(Scheduler::start(
                    self.config.limits.clone(),
                    fetch,
                )))
            })
            .await?
            .clone();
        self.still_signed_in(|a| Arc::ptr_eq(&a.scheduler, &cell))?;
        Ok(scheduler)
    }

    /// `gated`: anything but what the user opened waits for a place.
    async fn manifest(&self, asset_id: &str, gated: bool) -> Result<Arc<AssetManifest>, CoreError> {
        let (worker, manifests, index) = {
            let account = self.account.read().map_err(|_| poisoned())?;
            let account = account.as_ref().ok_or(CoreError::SignedOut)?;
            (
                account.worker.clone(),
                account.manifests.clone(),
                account.index.clone(),
            )
        };
        if let Some((manifest, at)) = lock(&manifests).get(asset_id)
            && at.elapsed() < MANIFEST_TTL
        {
            return Ok(manifest.clone());
        }
        // Fetched before on this phone: no worker call (K2).
        let fresh_since = crate::env::now_unix().saturating_sub(crate::index::MANIFEST_KEEP_SECS);
        if let Some(manifest) = index
            .manifest(asset_id, fresh_since)
            .ok()
            .flatten()
            .filter(|json| json.len() <= crate::worker::MANIFEST_CAP)
            .and_then(|json| serde_json::from_str::<AssetManifest>(&json).ok())
        {
            let manifest = Arc::new(manifest);
            remember(&manifests, asset_id, &manifest);
            return Ok(manifest);
        }
        let place = match gated {
            true => {
                let place = self
                    .manifest_gate
                    .clone()
                    .acquire_owned()
                    .await
                    .map_err(|_| CoreError::Internal("the manifest gate closed".to_owned()))?;
                // A fetch queued before a sign-out (or another account) ends here.
                self.still_signed_in(|a| Arc::ptr_eq(&a.manifests, &manifests))?;
                Some(place)
            }
            false => None,
        };
        let id = asset_id.to_owned();
        let manifest = Arc::new(
            self.run(async move {
                // Held until the request ends, even if its caller gave up.
                let _place = place;
                tokio::time::timeout(MANIFEST_TIMEOUT, worker.manifest(&id))
                    .await
                    .map_err(|_| CoreError::Network("the worker took too long".to_owned()))?
            })
            .await??,
        );
        remember(&manifests, asset_id, &manifest);
        let _ = index.keep_manifest(asset_id, &manifest, crate::env::now_unix());
        Ok(manifest)
    }

    /// A read with this asset's manifest found its files changed: ask the worker again next time.
    pub(crate) fn forget_manifest(&self, asset_id: &str) {
        if let Ok(account) = self.account.read()
            && let Some(account) = account.as_ref()
        {
            lock(&account.manifests).remove(asset_id);
            let _ = account.index.forget_manifest(asset_id);
        }
    }

    /// A thumbnail or preview (or the one-file original standing in for it):
    /// from the disk cache, else downloaded, decrypted and kept. Never a
    /// video: a video with no preview gets its grid thumbnail.
    pub async fn image(
        &self,
        asset_id: &str,
        rendition: Rendition,
        class: Class,
    ) -> Result<Image, CoreError> {
        self.paths_ahead(asset_id, rendition, class);
        let image = self.image_once(asset_id, rendition, class).await;
        // a file id the storage refuses: the stored manifest may be out of date (a damaged file is not: asking
        // the worker again would not mend it, only cost a call on every try)
        if let Err(CoreError::TelegramRejected(_)) = &image {
            self.forget_manifest(asset_id);
        }
        image
    }

    async fn image_once(
        &self,
        asset_id: &str,
        rendition: Rendition,
        class: Class,
    ) -> Result<Image, CoreError> {
        // Taken first: a sign-out or another account from here on drops the write.
        let generation = self.media.generation();
        let manifest = self.manifest(asset_id, class <= Class::Visible).await?;
        if manifest.is_v2() {
            return self
                .image_v2(asset_id, &manifest, rendition, class, generation)
                .await;
        }
        let (selection, file_id, stored, keep) = image_file(&manifest, rendition)?;
        // this read fetches its own path: the paths fetched ahead skip it
        if let Ok(account) = self.account.read()
            && let Some(a) = account.as_ref()
        {
            let mut asked = lock(&a.ahead.asked);
            if asked.len() > PATHS_ASKED_MAX {
                asked.clear();
            }
            asked.insert(file_id.clone());
        }
        let name = cache_name(self.worker()?.session(), &file_id, stored);
        if keep {
            let (media, name) = (self.media.clone(), name.clone());
            if let Ok(Some(bytes)) = self.handle.spawn_blocking(move || media.get(&name)).await {
                return Ok(Image {
                    bytes,
                    mime: selection.mime,
                });
            }
        }
        let scheduler = Arc::downgrade(&self.scheduler().await?);
        let bytes = reader::read_file(&scheduler, &selection, stored, 0, class).await?;
        // A worker may name anything its thumbnail: nothing over 4 MiB is kept.
        if keep && bytes.len() <= MAX_KEPT {
            let (media, kept) = (self.media.clone(), bytes.clone());
            let _ = self
                .handle
                .spawn_blocking(move || media.put(&name, &kept, generation))
                .await;
        }
        Ok(Image {
            bytes,
            mime: selection.mime,
        })
    }

    /// A v2 photo's picture (K4.3). Its thumbnail comes from its pack (K5b);
    /// without one the preview stands in, as v1 does for a photo without one.
    async fn image_v2(
        &self,
        asset_id: &str,
        manifest: &AssetManifest,
        rendition: Rendition,
        class: Class,
        generation: u64,
    ) -> Result<Image, CoreError> {
        if rendition == Rendition::Thumbnail {
            match self
                .packed_thumbnail(asset_id, manifest, class, generation)
                .await
            {
                Ok(Some(image)) => return Ok(image),
                Ok(None) => {}
                // the preview would meet the same failure
                Err(
                    e @ (CoreError::Network(_)
                    | CoreError::RateLimited { .. }
                    | CoreError::SignedOut),
                ) => {
                    return Err(e);
                }
                // never silent: a pack path that keeps failing would cost a preview per tile (Gate 2)
                Err(e) => {
                    log::warn!("a v2 thumbnail falls back to its preview: {e}");
                    if matches!(e, CoreError::Corrupt(_) | CoreError::TelegramRejected(_)) {
                        self.forget_pack_record(asset_id).await;
                    }
                }
            }
        }
        let len = manifest
            .preview_size
            .filter(|_| !manifest.preview_id.is_empty())
            .ok_or(CoreError::NotFound)?;
        let file_id = manifest.preview_id.clone();
        let name = v2_cache_name(self.worker()?.session(), asset_id, &file_id);
        let image = |bytes| Image {
            bytes,
            mime: "image/jpeg".to_owned(),
        };
        let (media, cached) = (self.media.clone(), name.clone());
        if let Ok(Some(bytes)) = self.handle.spawn_blocking(move || media.get(&cached)).await {
            return Ok(image(bytes));
        }
        self.object_key(asset_id, manifest).await?;
        let read = reader::V2Read {
            file_id,
            asset_id: asset_id.to_owned(),
            role: crate::v2::Role::Preview,
            tier: 0,
            part: 0,
            parts: 1,
            len,
            first: 0,
            last: crate::v2::block_count(len) - 1,
        };
        let scheduler = self.scheduler().await?;
        let bytes = scheduler.read(read.key(), class).wait().await?;
        if bytes.len() <= MAX_KEPT {
            let (media, kept) = (self.media.clone(), bytes.clone());
            let _ = self
                .handle
                .spawn_blocking(move || media.put(&name, &kept, generation))
                .await;
        }
        Ok(image(bytes))
    }

    /// A v2 photo's thumbnail from its pack: one ranged read of the pack file,
    /// opened with the photo's key, kept on disk. `None` when no pack the phone
    /// knows holds it.
    async fn packed_thumbnail(
        &self,
        asset_id: &str,
        manifest: &AssetManifest,
        class: Class,
        generation: u64,
    ) -> Result<Option<Image>, CoreError> {
        let name = v2_cache_name(self.worker()?.session(), asset_id, PACKED_THUMBNAIL);
        let image = |bytes| Image {
            bytes,
            mime: "image/jpeg".to_owned(),
        };
        let (media, cached) = (self.media.clone(), name.clone());
        if let Ok(Some(bytes)) = self.handle.spawn_blocking(move || media.get(&cached)).await {
            return Ok(Some(image(bytes)));
        }
        let Some(record) = self.pack_record(asset_id).await? else {
            return Ok(None);
        };
        self.object_key(asset_id, manifest).await?;
        let key = {
            let account = self.account.read().map_err(|_| poisoned())?;
            let a = account.as_ref().ok_or(CoreError::SignedOut)?;
            lock(&a.object_keys).get(asset_id).cloned()
        }
        .ok_or_else(|| CoreError::Internal("a v2 read without its key".to_owned()))?;
        let job = reader::pack_job(&record.file_id, record.size, &record.entry.range());
        // shortcut: one read per tile; neighbours in one 64 KiB range come with the iOS phase (CORE_PLAN)
        let sealed = self.scheduler().await?.read(job, class).wait().await?;
        let entry = record.entry;
        let bytes = self
            .handle
            .spawn_blocking(move || crate::pack::open_record(&key, &entry, sealed.to_vec()))
            .await
            .map_err(|_| CoreError::Internal("decryption stopped".to_owned()))?
            .map(Bytes::from)
            .map_err(|e| CoreError::Corrupt(format!("a thumbnail pack: {e}")))?;
        if bytes.len() <= MAX_KEPT {
            let (media, kept) = (self.media.clone(), bytes.clone());
            let _ = self
                .handle
                .spawn_blocking(move || media.put(&name, &kept, generation))
                .await;
        }
        Ok(Some(image(bytes)))
    }

    /// Readies what a launch's first pictures need, started as soon as a
    /// session is restored: the grid asks for tiles a moment later and waits on
    /// this work instead of starting it. The storage and encryption settings;
    /// for a library with packs, its master, the packs' indexes and the newest
    /// pack's file path, which also opens the connection to Telegram. Best effort.
    pub async fn warm(&self) {
        if self.scheduler().await.is_err() {
            return;
        }
        let Ok(index) = self.index() else { return };
        // a library without packs (all v1) needs no master
        if !matches!(
            self.handle.spawn_blocking(move || index.has_packs()).await,
            Ok(Ok(true))
        ) {
            return;
        }
        let Ok(records) = self.pack_records() else {
            return;
        };
        let newest = {
            let mut records = records.lock().await;
            if let Err(e) = self.open_new_packs(&mut records).await {
                log::warn!("warming the thumbnail packs: {e}");
                return;
            }
            records.newest.as_ref().map(|(_, file_id)| file_id.clone())
        };
        if let (Some(file_id), Ok(telegram)) = (newest, self.telegram().await) {
            let _ = self
                .run(async move { telegram.get_file(&file_id).await })
                .await;
        }
    }

    /// Where a photo's thumbnail sits, from the index's pack rows; a photo in
    /// no pack the phone knows is logged once a session.
    async fn pack_record(&self, asset_id: &str) -> Result<Option<PackedThumbnail>, CoreError> {
        let records = self.pack_records()?;
        let mut records = records.lock().await;
        if let Some(record) = records.thumbnails.get(asset_id) {
            return Ok(Some(record.clone()));
        }
        if !self.open_new_packs(&mut records).await? && !records.warned {
            records.warned = true;
            log::warn!(
                "a v2 photo's thumbnail is in no pack the phone knows: its preview stands in"
            );
        }
        Ok(records.thumbnails.get(asset_id).cloned())
    }

    fn pack_records(&self) -> Result<Arc<tokio::sync::Mutex<PackRecords>>, CoreError> {
        let account = self.account.read().map_err(|_| poisoned())?;
        Ok(account.as_ref().ok_or(CoreError::SignedOut)?.packs.clone())
    }

    /// Opens the pack rows not opened yet this session, under the caller's
    /// lock, so a screen of tiles opens each once; false when there were none.
    /// A pack whose row or index does not open is set aside, a failure to reach
    /// the master or the index is not. Records opened under another master are
    /// dropped and opened again (Gate 3).
    async fn open_new_packs(&self, records: &mut PackRecords) -> Result<bool, CoreError> {
        let index = self.index()?;
        let master = self.master().await?;
        if records.master_id.as_deref() != Some(master.id().as_str()) {
            *records = PackRecords {
                master_id: Some(master.id()),
                ..PackRecords::default()
            };
        }
        let known = records.opened.clone();
        let rows = self
            .handle
            .spawn_blocking(move || index.packs_not_in(&known))
            .await
            .map_err(|_| CoreError::Internal("the index read stopped".to_owned()))??;
        if rows.is_empty() {
            return Ok(false);
        }
        // the newest pack holds the newest photos, the first on screen (`warm`)
        for pack in rows.iter().filter_map(|(_, row)| row.as_ref()) {
            if let Some(message_id) = pack.message_id
                && records
                    .newest
                    .as_ref()
                    .is_none_or(|(newest, _)| message_id > *newest)
            {
                records.newest = Some((message_id, pack.file_id.as_str().into()));
            }
        }
        // up to 4,096 records a pack, a thousand packs on a first screen: off the async threads
        let opened = self
            .handle
            .spawn_blocking(move || {
                rows.into_iter()
                    .map(|(id, row)| {
                        let found = row.map_or_else(Vec::new, |p| open_pack(&master, &p));
                        (id, found)
                    })
                    .collect::<Vec<_>>()
            })
            .await
            .map_err(|_| CoreError::Internal("opening packs stopped".to_owned()))?;
        for (id, found) in opened {
            for record in found {
                records
                    .thumbnails
                    .insert(record.entry.object_id.clone(), record);
            }
            records.opened.insert(id);
        }
        Ok(true)
    }

    /// A pack gone or damaged: its record for this photo is not tried again this session.
    async fn forget_pack_record(&self, asset_id: &str) {
        let records = self
            .account
            .read()
            .ok()
            .and_then(|a| a.as_ref().map(|a| a.packs.clone()));
        if let Some(records) = records {
            records.lock().await.thumbnails.remove(asset_id);
        }
    }

    /// A v2 video's first chunk and the chunks holding its `moov` box, asked
    /// for at once when a player opens it (K4.4): a player reads both before
    /// its first frame, and `moov` is usually at the end (RESEARCH R-4). They
    /// land in the account's memory cache, where the player's ranges find them.
    async fn video_ahead(
        &self,
        asset_id: &str,
        manifest: &AssetManifest,
        selection: &reader::Selection,
    ) -> Result<(), CoreError> {
        let mut wanted = vec![(0usize, 0u64)];
        if let (Some(offset), Some(len)) = (manifest.moov_offset, manifest.moov_length)
            && len > 0
            && offset < selection.size
        {
            let last = offset.saturating_add(len - 1).min(selection.size - 1);
            // shortcut: a `moov` over 4 chunks is read when asked for; recordings keep it far smaller (6–87 KB measured)
            for at in [offset, last] {
                let part = at / crate::chunk_plan::PART_SIZE;
                let chunk = reader::v2_chunk_of(at % crate::chunk_plan::PART_SIZE);
                if let Ok(part) = usize::try_from(part)
                    && !wanted.contains(&(part, chunk))
                {
                    wanted.push((part, chunk));
                }
            }
        }
        let scheduler = self.scheduler().await?;
        let parts = {
            let account = self.account.read().map_err(|_| poisoned())?;
            account.as_ref().ok_or(CoreError::SignedOut)?.parts.clone()
        };
        for (part, chunk) in wanted {
            let Ok(read) = reader::v2_chunk(selection, asset_id, part, chunk) else {
                continue;
            };
            let key = read.key();
            if lock(&parts).contains(&key) {
                continue;
            }
            // what the tapped video needs before its first frame: the opened class, like the playhead
            let ticket = scheduler.read(key.clone(), Class::Opened);
            let parts = Arc::downgrade(&parts);
            // the ticket is held until the chunk is in, or the read would be dropped
            self.handle.spawn(async move {
                if let (Ok(bytes), Some(parts)) = (ticket.wait().await, parts.upgrade()) {
                    lock(&parts).put(key, bytes);
                }
            });
        }
        Ok(())
    }

    /// The library's master key, opened once per account on the first v2
    /// read. Reads never create one (K4 plan): a v2 photo in a library with
    /// no stored master is damage. The KDF runs off the async threads.
    async fn master(&self) -> Result<Arc<MasterKey>, CoreError> {
        self.open_master(false).await
    }

    /// The master for new photos (K5b): created the library's first time, only
    /// by set-if-empty and then the stored one opened (K3's `ensure_master`).
    /// Refused when the library row names another master than the one this
    /// phone pinned while it holds photos: new photos would be wrapped where
    /// the others are not.
    pub(crate) async fn master_for_upload(&self) -> Result<Arc<MasterKey>, CoreError> {
        let key = self.open_master(true).await?;
        // a master held from a read, or kept from an earlier launch, is checked too (K5b Gate 3)
        pin_master(&*self.index()?, &key.id(), true)?;
        // and against the row as stored now (one read a batch): a kept master never wraps new photos
        // after the row changed under it
        let worker = self.worker()?;
        let keys = self
            .run(async move { worker.library_keys().await })
            .await??;
        let stored = keys
            .master_key_wrap
            .as_deref()
            .and_then(crate::keys::blob_master_id);
        if stored.as_deref() != Some(key.id().as_str()) {
            return Err(CoreError::Corrupt(
                "the library's stored master key is not the one this phone holds".to_owned(),
            ));
        }
        Ok(key)
    }

    async fn open_master(&self, create: bool) -> Result<Arc<MasterKey>, CoreError> {
        let (worker, state, alive, index) = {
            let account = self.account.read().map_err(|_| poisoned())?;
            let a = account.as_ref().ok_or(CoreError::SignedOut)?;
            (
                a.worker.clone(),
                a.master.clone(),
                a.alive.clone(),
                a.index.clone(),
            )
        };
        // one open at a time: the tiles of a screen wait for it instead of each running the KDF
        let mut st = state.lock().await;
        if let Some(key) = &st.key {
            return Ok(key.clone());
        }
        let tag = account_tag(worker.session());
        let store = self.key_store.get().cloned();
        // kept for this account only: the tag in front names it
        if let Some(kept) = store
            .as_ref()
            .and_then(|s| s.get(MASTER_SLOT))
            .map(Zeroizing::new)
            .and_then(|bytes| bytes.strip_prefix(tag.as_slice()).and_then(MasterKey::kept))
        {
            let key = Arc::new(kept);
            st.key = Some(key.clone());
            return Ok(key);
        }
        let encryption = self.encryption().await?;
        let password = encryption.password.ok_or(CoreError::NotProvisioned)?;
        let keys = {
            let worker = worker.clone();
            self.run(async move { worker.library_keys().await })
                .await??
        };
        let (Some(kdf), Some(blob)) = (keys.kdf, keys.master_key_wrap) else {
            if !create {
                return Err(CoreError::Corrupt(
                    "a v2 photo in a library with no master key".to_owned(),
                ));
            }
            let legacy = encryption.key;
            let (opened, _) = self
                .run(async move {
                    let pw = password.expose().to_owned();
                    crate::keys::ensure_master(&WorkerMasters(worker), &pw, legacy.as_deref()).await
                })
                .await??;
            return self.keep_master(opened, &mut st, &state, &alive, &tag, &index, create);
        };
        // the same password, settings and wrap that failed before fail again: not another KDF for it
        let attempt: [u8; 32] = <sha2::Sha256 as sha2::Digest>::digest(
            [
                password.expose().as_bytes(),
                b"\0",
                kdf.as_bytes(),
                b"\0",
                blob.as_bytes(),
            ]
            .concat(),
        )
        .into();
        if st.failed == Some(attempt) {
            return Err(CoreError::Corrupt(
                "the library's password does not open its master key".to_owned(),
            ));
        }
        let opened = self
            .run(async move {
                tokio::task::spawn_blocking(move || {
                    crate::keys::open_master(password.expose(), &kdf, &blob)
                })
                .await
            })
            .await?
            .map_err(|_| CoreError::Internal("key work stopped".to_owned()))?;
        let opened = match opened {
            Ok(opened) => opened,
            Err(e) => {
                st.failed = Some(attempt);
                return Err(e.into());
            }
        };
        self.keep_master(opened.0, &mut st, &state, &alive, &tag, &index, create)
    }

    /// An opened master checked against the pin, then kept: in memory, and in the
    /// key store for this account.
    #[allow(clippy::too_many_arguments)]
    fn keep_master(
        &self,
        opened: MasterKey,
        st: &mut MasterState,
        state: &Arc<tokio::sync::Mutex<MasterState>>,
        alive: &AtomicBool,
        tag: &[u8],
        index: &Index,
        create: bool,
    ) -> Result<Arc<MasterKey>, CoreError> {
        pin_master(index, &opened.id(), create)?;
        let store = self.key_store.get().cloned();
        if let Some(store) = &store {
            let mut value = Zeroizing::new(tag.to_vec());
            value.extend_from_slice(opened.bytes());
            store.set(MASTER_SLOT, Some(&value));
            // a sign-out between the open and this store erased the slot first: erase what it missed
            if !alive.load(Ordering::SeqCst) {
                store.set(MASTER_SLOT, None);
            }
        }
        let key = Arc::new(opened);
        st.key = Some(key.clone());
        self.still_signed_in(|a| Arc::ptr_eq(&a.master, state))?;
        Ok(key)
    }

    /// A photo's key names another master than the one in hand. Only if the
    /// library row names another one too (one request, no KDF) was the kept
    /// copy wrong: then it goes, and the next read opens the row's. A single
    /// damaged photo key changes nothing.
    async fn master_changed(&self, held: &MasterKey) -> Result<(), CoreError> {
        let (worker, state) = {
            let account = self.account.read().map_err(|_| poisoned())?;
            let a = account.as_ref().ok_or(CoreError::SignedOut)?;
            (a.worker.clone(), a.master.clone())
        };
        let keys = self
            .run(async move { worker.library_keys().await })
            .await??;
        let row_id = keys
            .master_key_wrap
            .as_deref()
            .and_then(crate::keys::blob_master_id);
        if row_id.is_some_and(|id| id != held.id()) {
            if let Some(store) = self.key_store.get() {
                store.set(MASTER_SLOT, None);
            }
            let mut st = state.lock().await;
            st.key = None;
            st.failed = None;
        }
        Ok(())
    }

    /// A v2 photo's key, opened once and kept for the scheduler's reads.
    async fn object_key(&self, asset_id: &str, manifest: &AssetManifest) -> Result<(), CoreError> {
        let keys = {
            let account = self.account.read().map_err(|_| poisoned())?;
            account
                .as_ref()
                .ok_or(CoreError::SignedOut)?
                .object_keys
                .clone()
        };
        if lock(&keys).contains_key(asset_id) {
            return Ok(());
        }
        let (Some(source), Some(wrapped)) = (
            manifest.key_source.as_deref(),
            manifest.object_key.as_deref(),
        ) else {
            return Err(CoreError::Corrupt("a v2 photo without its key".to_owned()));
        };
        let master = self.master().await?;
        let key = match crate::keys::open_object_key(&master, asset_id, source, wrapped) {
            Ok(key) => Arc::new(key),
            Err(crate::keys::KeyError::OtherMaster) => {
                self.master_changed(&master).await?;
                return Err(crate::keys::KeyError::OtherMaster.into());
            }
            Err(e) => return Err(e.into()),
        };
        let mut keys = lock(&keys);
        if keys.len() >= OBJECT_KEYS_MAX {
            // one no read holds (a read under way holds its key); shortcut: any such one, not the least used
            if let Some(unused) = keys
                .iter()
                .find(|(_, k)| Arc::strong_count(k) == 1)
                .map(|(id, _)| id.clone())
            {
                keys.remove(&unused);
            }
        }
        keys.insert(asset_id.to_owned(), key);
        Ok(())
    }

    /// What makes an account's Telegram client from its worker's settings
    /// (`telegram`, and the paths fetched ahead before any read made it).
    fn telegram_maker(
        &self,
        worker: Arc<Worker>,
    ) -> impl Future<Output = Result<Arc<Telegram>, CoreError>> + Send + 'static {
        let (http, api) = (self.http.clone(), self.config.telegram_api.clone());
        let (every, burst) = (self.config.limits.send_every, self.config.limits.send_burst);
        // Per account: a restart within a minute of a send must not spend a fresh burst (Task 1.9).
        let session = worker.session().clone();
        let account = <sha2::Sha256 as sha2::Digest>::digest(format!(
            "{}\n{}",
            session.worker_url, session.user_id
        ));
        let mark = self.config.data_dir.join(format!(
            "sent-{}",
            crate::disk_cache::hex(account.get(..8).unwrap_or_default())
        ));
        async move {
            let config = worker.telegram_config().await?;
            Ok(Arc::new(
                Telegram::new(http, api, config.bot_token, config.channel_id)?
                    .paced(every, burst)
                    .remembering(mark),
            ))
        }
    }

    /// Asks Telegram for the file paths of the pictures around `asset_id`
    /// (K4.2), in the background: from the phone's index and stored manifests
    /// only (never a worker call), skipping pictures already on disk, a few at
    /// a time. Only a thumbnail on screen or the photo opened starts it.
    fn paths_ahead(&self, asset_id: &str, rendition: Rendition, class: Class) {
        let n = match (rendition, class) {
            (Rendition::Thumbnail, Class::Visible) => PATHS_AHEAD_GRID,
            (Rendition::Preview, Class::Opened) => PATHS_AHEAD_VIEWER,
            _ => return,
        };
        let Ok(account) = self.account.read() else {
            return;
        };
        let Some(a) = account.as_ref() else { return };
        {
            let mut centre = lock(&a.ahead.centre);
            if centre.as_ref().is_some_and(|(id, ..)| id == asset_id) {
                return; // nothing moved
            }
            *centre = Some((asset_id.to_owned(), rendition, n));
        }
        // one pass at a time per account (Gate 3): a running pass takes the latest centre when it ends
        if a.ahead.running.swap(true, Ordering::SeqCst) {
            return;
        }
        // the screen's own reads may not have made the Telegram client yet: whoever is first makes it
        let (cell, make) = (a.telegram.clone(), self.telegram_maker(a.worker.clone()));
        let (index, ahead, alive) = (a.index.clone(), a.ahead.clone(), a.alive.clone());
        let (session, media) = (a.worker.session().clone(), self.media.clone());
        drop(account);
        let mut make = Some(make);
        self.handle.spawn(async move {
            tokio::time::sleep(PATHS_SETTLE).await;
            loop {
                let Some((centre, rendition, n)) = lock(&ahead.centre).clone() else {
                    break;
                };
                if !alive.load(Ordering::SeqCst) {
                    break;
                }
                let (index, ahead_b, session, media, from) = (
                    index.clone(),
                    ahead.clone(),
                    session.clone(),
                    media.clone(),
                    centre.clone(),
                );
                let wanted = tokio::task::spawn_blocking(move || {
                    let fresh =
                        crate::env::now_unix().saturating_sub(crate::index::MANIFEST_KEEP_SECS);
                    let wanted: Vec<String> = index
                        .neighbours(&from, n)
                        .unwrap_or_default()
                        .into_iter()
                        .filter_map(|id| {
                            let json = index.manifest(&id, fresh).ok().flatten()?;
                            let m = serde_json::from_str::<AssetManifest>(&json).ok()?;
                            if m.is_v2() {
                                let on_disk =
                                    media.contains(&v2_cache_name(&session, &id, &m.preview_id));
                                return (!on_disk && !m.preview_id.is_empty())
                                    .then(|| m.preview_id.clone());
                            }
                            let (_, file_id, stored, keep) = image_file(&m, rendition).ok()?;
                            (!(keep && media.contains(&cache_name(&session, &file_id, stored))))
                                .then_some(file_id)
                        })
                        .collect();
                    let mut asked = lock(&ahead_b.asked);
                    if asked.len() > PATHS_ASKED_MAX {
                        asked.clear();
                    }
                    wanted
                        .into_iter()
                        .filter(|f| asked.insert(f.clone()))
                        .collect::<Vec<_>>()
                })
                .await
                .unwrap_or_default();
                // before any worker call (the Telegram settings): a signed-out account asks for nothing
                if !wanted.is_empty() && alive.load(Ordering::SeqCst) {
                    let telegram = match (cell.get(), make.take()) {
                        (Some(t), _) => t.clone(),
                        (None, Some(make)) => match cell.get_or_try_init(|| make).await {
                            Ok(t) => t.clone(),
                            Err(_) => break,
                        },
                        (None, None) => break,
                    };
                    let mut lookups = tokio::task::JoinSet::new();
                    for file_id in wanted {
                        let Ok(slot) = ahead.slots.clone().acquire_owned().await else {
                            break;
                        };
                        if !alive.load(Ordering::SeqCst) {
                            break;
                        }
                        let telegram = telegram.clone();
                        lookups.spawn(async move {
                            // a failure costs nothing: the real read asks again
                            let _ = telegram.get_file(&file_id).await;
                            drop(slot);
                        });
                    }
                    while lookups.join_next().await.is_some() {}
                }
                // the centre moved while this pass ran: one more for the latest, else done
                if lock(&ahead.centre)
                    .as_ref()
                    .is_some_and(|(c, ..)| *c == centre)
                {
                    break;
                }
            }
            ahead.running.store(false, Ordering::SeqCst);
        });
    }

    /// The size, part count and type of an original or of a video's playback.
    pub async fn layout(&self, asset_id: &str, rendition: Rendition) -> Result<Layout, CoreError> {
        let manifest = self.manifest(asset_id, false).await?;
        let selection = reader::select(&manifest, rendition)?;
        if manifest.is_v2() && selection.mime.starts_with("video/") {
            self.object_key(asset_id, &manifest).await?;
            // once per video while it is open: the player asks for its layout on every request (Gate 3)
            let first = {
                let account = self.account.read().map_err(|_| poisoned())?;
                let a = account.as_ref().ok_or(CoreError::SignedOut)?;
                let mut warmed = lock(&a.warmed);
                if warmed.len() >= WARMED_MAX {
                    warmed.clear();
                }
                warmed.insert(asset_id.to_owned())
            };
            if first {
                self.video_ahead(asset_id, &manifest, &selection).await?;
            }
        }
        let mut size = selection.size;
        if size == 0 {
            // An older upload whose size was never stored: one file, measured.
            let scheduler = Arc::downgrade(&self.scheduler().await?);
            size = reader::read_file(
                &scheduler,
                &selection,
                Stored::of(&manifest),
                0,
                Class::Opened,
            )
            .await?
            .len() as u64;
        }
        Ok(Layout {
            size,
            parts: selection.file_ids.len(),
            mime: selection.mime,
        })
    }

    /// Reads `slices` (planned with `chunk_plan` on `layout`'s `size`) of an
    /// original or a video's playback, a part at a time.
    pub async fn range(
        &self,
        asset_id: &str,
        rendition: Rendition,
        size: u64,
        slices: PartSlices,
        class: Class,
    ) -> Result<RangeReader, CoreError> {
        let manifest = self.manifest(asset_id, class <= Class::Visible).await?;
        let selection = reader::select(&manifest, rendition)?;
        // `slices` were planned on `size`: a manifest renewed since (a
        // rendition added, say) must not have its bytes sent under them.
        if selection.size != 0 && selection.size != size {
            return Err(CoreError::Corrupt(
                "the file changed while it was being read".to_owned(),
            ));
        }
        if manifest.is_v2() {
            self.object_key(asset_id, &manifest).await?;
        }
        let scheduler = Arc::downgrade(&self.scheduler().await?);
        let parts = {
            let account = self.account.read().map_err(|_| poisoned())?;
            Arc::downgrade(&account.as_ref().ok_or(CoreError::SignedOut)?.parts)
        };
        Ok(RangeReader {
            scheduler,
            selection,
            stored: Stored::of(&manifest),
            slices,
            class,
            ahead: None,
            parts,
            v2: manifest.is_v2().then(|| asset_id.to_owned()),
            pending: None,
            ahead_v2: None,
        })
    }

    /// The local media server's addresses (design §5.7, `ensure_running`):
    /// both listeners open on first use; one that no longer answers as ours —
    /// iOS closes a suspended app's sockets, another app may take the port,
    /// or it is too busy to answer — opens again on a new port with a new
    /// secret, and its old connections end. The app must use the addresses
    /// returned and reload what failed. Blocks up to ~2 s per listener: call
    /// it off the core's async threads and off the UI thread.
    pub fn media_server(self: &Arc<Self>) -> Result<MediaServer, CoreError> {
        crate::media_server::ensure_running(self, &mut lock(&self.server))
    }

    #[cfg(test)]
    pub(crate) fn close_listeners_for_test(&self) {
        lock(&self.server).close(&self.handle);
    }

    pub(crate) fn data_dir(&self) -> &std::path::Path {
        &self.config.data_dir
    }

    pub(crate) fn handle(&self) -> &tokio::runtime::Handle {
        &self.handle
    }

    /// One HTTPS request to Telegram; its HTTP status. The device check of
    /// task 1.0, later a diagnostics screen.
    pub async fn check_telegram(&self) -> Result<u16, CoreError> {
        let http = self.http.clone();
        let url = format!("{}/", self.config.telegram_api.trim_end_matches('/'));
        self.run(async move { Ok(http.get(url).send().await?.status().as_u16()) })
            .await?
    }
}

/// What library work needs of the signed-in account: its worker, its index, and whether it is still signed in.
type Library = (Arc<Worker>, Arc<Index>, Arc<AtomicBool>);

fn remember(manifests: &Mutex<Manifests>, asset_id: &str, manifest: &Arc<AssetManifest>) {
    let mut cached = lock(manifests);
    if cached.len() >= MANIFESTS_MAX {
        cached.clear();
    }
    cached.insert(asset_id.to_owned(), (manifest.clone(), Instant::now()));
}

/// Every library index in `dir` but `keep`, with SQLite's companions.
fn remove_indexes(dir: &std::path::Path, keep: Option<&std::path::Path>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name.starts_with("library-") && name.ends_with(".sqlite") && Some(path.as_path()) != keep
        {
            remove_index(&path);
        }
    }
}

/// The index file and SQLite's companions, together (a stale journal must never meet a new database).
fn remove_index(path: &std::path::Path) {
    for suffix in ["", "-wal", "-shm"] {
        let mut p = path.as_os_str().to_owned();
        p.push(suffix);
        let _ = std::fs::remove_file(p);
    }
}

/// A cached picture's name: whose it is, and whether it was decrypted —
/// so no other account, and no other reading of the same file, can get it.
/// The stored file that answers an image request: its selection, its id, how
/// it is read, and whether it is kept on disk (real thumbnails and previews
/// only; originals never are, SPEC §4.7).
fn image_file(
    manifest: &AssetManifest,
    rendition: Rendition,
) -> Result<(reader::Selection, String, Stored, bool), CoreError> {
    let picture = |s: &reader::Selection| s.mime.starts_with("image/");
    let selection = match reader::select(manifest, rendition)? {
        s if picture(&s) => s,
        _ => reader::select(manifest, Rendition::Thumbnail)?,
    };
    if !picture(&selection) {
        return Err(CoreError::NotFound);
    }
    let [file_id] = selection.file_ids.as_slice() else {
        return Err(CoreError::Internal(
            "an image is one stored file".to_owned(),
        ));
    };
    let file_id = file_id.clone();
    let keep = file_id == manifest.thumb_id || file_id == manifest.preview_id;
    let stored = match Stored::of(manifest) {
        Stored::Encrypted if keep => Stored::Picture,
        other => other,
    };
    Ok((selection, file_id, stored, keep))
}

/// One v2 read (K4.3): the whole part in one download, or its header (kept)
/// and the blocks wanted in ranged requests at once. Only checked plaintext
/// leaves: the commitment before any block, every block on its own.
async fn read_v2(
    telegram: &Telegram,
    object_keys: &Mutex<HashMap<String, Arc<ObjectKey>>>,
    headers: &Mutex<HashMap<String, Vec<u8>>>,
    read: reader::V2Read,
) -> Result<Bytes, CoreError> {
    let key = lock(object_keys)
        .get(&read.asset_id)
        .cloned()
        .ok_or_else(|| CoreError::Internal("a v2 read without its key".to_owned()))?;
    let stored_len = crate::v2::sealed_len(read.len)
        .ok_or_else(|| CoreError::Corrupt("a v2 part over the part size".to_owned()))?;
    if read.is_whole() {
        let stored = telegram.download(&read.file_id).await?;
        return tokio::task::spawn_blocking(move || {
            let ctx = read.context();
            crate::v2::open_part(&key, &ctx, stored, read.len)
        })
        .await
        .map_err(|_| CoreError::Internal("decryption stopped".to_owned()))?
        .map(Bytes::from)
        .map_err(CoreError::from);
    }
    let first = crate::v2::block_range_of(read.len, read.first);
    let last = crate::v2::block_range_of(read.len, read.last);
    let known = lock(headers).get(&read.file_id).cloned();
    let header_len = crate::v2::HEADER_LEN as u64;
    let (header, blocks) = tokio::join!(
        async {
            match known {
                Some(h) => Ok(h),
                None => {
                    telegram
                        .download_range(&read.file_id, 0, header_len - 1, stored_len)
                        .await
                }
            }
        },
        telegram.download_range(&read.file_id, first.start, last.end - 1, stored_len)
    );
    let (header, blocks) = (header?, blocks?);
    let file_id = read.file_id.clone();
    tokio::task::spawn_blocking(move || {
        let ctx = read.context();
        let opened = crate::v2::Opened::open(&header, &key, &ctx, read.len)?;
        let mut blocks = blocks;
        let mut plain = Vec::with_capacity(blocks.len());
        let mut at = 0usize;
        for i in read.first..=read.last {
            let r = opened.block_range(i);
            let n = usize::try_from(r.end - r.start).unwrap_or(usize::MAX);
            let block = blocks
                .get_mut(at..at.saturating_add(n))
                .ok_or(crate::v2::V2Error::Block(i))?;
            let got = opened.block(i, block)?;
            plain.extend_from_slice(block.get(..got).unwrap_or_default());
            at += n;
        }
        Ok::<_, crate::v2::V2Error>((plain, header))
    })
    .await
    .map_err(|_| CoreError::Internal("decryption stopped".to_owned()))?
    .map_err(CoreError::from)
    .map(|(plain, header)| {
        let mut headers = lock(headers);
        if headers.len() >= HEADERS_MAX {
            headers.clear();
        }
        headers.insert(file_id, header);
        Bytes::from(plain)
    })
}

/// The key store's one slot for a kept master: one account is signed in at a
/// time, so a sign-out erases it whatever is loaded. Its value is the
/// account's tag, then the key.
const MASTER_SLOT: &str = "master";

/// Names an account (worker and user) without saying which.
fn account_tag(session: &Session) -> [u8; 8] {
    let id = <sha2::Sha256 as sha2::Digest>::digest(format!(
        "{}\n{}",
        session.worker_url, session.user_id
    ));
    let mut tag = [0u8; 8];
    tag.copy_from_slice(id.get(..8).unwrap_or(&[0; 8]));
    tag
}

/// The thumbnail packs opened this session, under which master, and where
/// each photo's thumbnail sits.
#[derive(Default)]
struct PackRecords {
    master_id: Option<String>,
    opened: std::collections::HashSet<String>,
    thumbnails: HashMap<String, PackedThumbnail>,
    /// A photo with no record was logged once this session.
    warned: bool,
    /// The newest pack's message id and file: its path is fetched at launch (`warm`).
    newest: Option<(f64, Arc<str>)>,
}

#[derive(Clone)]
struct PackedThumbnail {
    file_id: Arc<str>,
    /// The pack file's stored size: a ranged read must name it (`download_range`).
    size: u64,
    entry: crate::pack::Entry,
}

/// A v2 photo's thumbnail from its pack, kept on disk under one name whatever
/// pack holds it (a repack moves the record, never changes the picture). The
/// `:` keeps it apart from every file id (`[A-Za-z0-9_-]`), so no preview can share it.
const PACKED_THUMBNAIL: &str = "pack:thumbnail";

/// A live pack row's thumbnail records, opened with the master; none (logged)
/// for a row without a usable size or whose index does not open.
fn open_pack(master: &MasterKey, pack: &crate::worker::ChangedPack) -> Vec<PackedThumbnail> {
    if !(pack.state == "live" || pack.state.is_empty()) {
        return Vec::new();
    }
    let Some(size) = pack_size(pack.size) else {
        log::warn!("a thumbnail pack without its size is set aside");
        return Vec::new();
    };
    match crate::pack::open_entries(master, &pack.id, &pack.entries) {
        Ok(entries) => {
            let file_id: Arc<str> = pack.file_id.as_str().into();
            entries
                .into_iter()
                .filter(|e| e.role == crate::v2::Role::Thumbnail)
                .map(|entry| PackedThumbnail {
                    file_id: file_id.clone(),
                    size,
                    entry,
                })
                .collect()
        }
        Err(e) => {
            log::warn!("a thumbnail pack whose index does not open is set aside: {e}");
            Vec::new()
        }
    }
}

/// A pack's stored size from the feed: a whole number of bytes, at most 4 GiB.
#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)] // bounded just above
fn pack_size(size: Option<f64>) -> Option<u64> {
    size.filter(|s| s.fract() == 0.0 && (1.0..=f64::from(u32::MAX)).contains(s))
        .map(|s| s as u64)
}

/// Where a v2 picture is kept on disk: its own namespace beside v1's.
/// Named by the photo too: a manifest for another photo naming the same file
/// never gets this one's picture without its own key (Gate 3).
fn v2_cache_name(session: &Session, asset_id: &str, file_id: &str) -> String {
    format!(
        "{}\n{}\nv2:{asset_id}:{file_id}",
        session.user_id, session.worker_url
    )
}

fn cache_name(session: &Session, file_id: &str, stored: Stored) -> String {
    format!(
        "{}\n{}\n{}",
        session.user_id,
        session.worker_url,
        reader::job_key(file_id, stored)
    )
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn poisoned() -> CoreError {
    CoreError::Internal("the session lock was poisoned".to_owned())
}

impl Drop for Core {
    fn drop(&mut self) {
        // A plain drop of a runtime panics inside async code (Dart's bridge
        // may drop us there); shutting down in the background does not.
        if let Some(runtime) = self.runtime.take() {
            runtime.shutdown_background();
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::chunk_plan::{PART_SIZE, RangePlan, plan_range};
    use crate::reader::Rendition;
    use crate::sched::Class;

    fn config_in(dir: &tempfile::TempDir) -> CoreConfig {
        CoreConfig::new(dir.path().join("data"), dir.path().join("cache"))
    }

    #[tokio::test]
    async fn starts_makes_its_folders_runs_work_and_drops_inside_async_code() {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::start(config_in(&dir)).unwrap();
        assert!(dir.path().join("data").is_dir() && dir.path().join("cache").is_dir());
        assert_eq!(core.run(async { 2 + 2 }).await.unwrap(), 4);
        drop(core); // inside an async test: must not panic
    }

    #[tokio::test]
    async fn checks_telegram_without_following_redirects() {
        let server = wiremock::MockServer::start().await;
        wiremock::Mock::given(wiremock::matchers::path("/"))
            .respond_with(
                wiremock::ResponseTemplate::new(302)
                    .insert_header("location", format!("{}/moved", server.uri())),
            )
            .expect(1)
            .mount(&server)
            .await;
        // Following the redirect would hit this; no internet needed to notice.
        wiremock::Mock::given(wiremock::matchers::path("/moved"))
            .respond_with(wiremock::ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let mut config = config_in(&dir);
        config.telegram_api = server.uri();
        let core = Core::start(config).unwrap();
        assert_eq!(core.check_telegram().await.unwrap(), 302);
    }

    #[tokio::test]
    async fn signing_in_keeps_the_session_and_signing_out_drops_it() {
        let server = wiremock::MockServer::start().await;
        wiremock::Mock::given(wiremock::matchers::path("/api/auth/login"))
            .respond_with(
                wiremock::ResponseTemplate::new(200).set_body_json(serde_json::json!({
                    "accessToken": "tok", "userId": "u1", "workerUrl": null
                })),
            )
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let core = Core::start(config_in(&dir)).unwrap();
        assert!(matches!(core.worker(), Err(CoreError::SignedOut)));
        let session = core
            .sign_in(&server.uri(), Deployment::SelfHosted, "a@b.uz", "pw")
            .await
            .unwrap();
        assert_eq!(core.worker().unwrap().session().worker_url, server.uri());
        core.sign_out().unwrap();
        assert!(matches!(core.worker(), Err(CoreError::SignedOut)));
        core.restore(session.clone()).unwrap();
        assert!(core.worker().is_ok());
        let mut tampered = session;
        tampered.worker_url = "http://example.com".to_owned();
        assert!(matches!(core.restore(tampered), Err(CoreError::BadAddress)));
    }

    async fn bot_server(
        delay_ms: u64,
        expected_config_fetches: impl Into<wiremock::Times>,
    ) -> wiremock::MockServer {
        let server = wiremock::MockServer::start().await;
        wiremock::Mock::given(wiremock::matchers::path("/api/auth/login"))
            .respond_with(
                wiremock::ResponseTemplate::new(200).set_body_json(serde_json::json!({
                    "accessToken": "tok", "userId": "u1", "workerUrl": null
                })),
            )
            .mount(&server)
            .await;
        wiremock::Mock::given(wiremock::matchers::path("/api/server/telegram-config"))
            .respond_with(
                wiremock::ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"botToken": "1:A", "channelId": "-1"}))
                    .set_delay(std::time::Duration::from_millis(delay_ms)),
            )
            .expect(expected_config_fetches)
            .mount(&server)
            .await;
        server
    }

    #[tokio::test]
    async fn the_bot_is_fetched_once_per_session() {
        let server = bot_server(0, 1).await;
        let dir = tempfile::tempdir().unwrap();
        let core = Core::start(config_in(&dir)).unwrap();
        core.sign_in(&server.uri(), Deployment::SelfHosted, "a@b.uz", "pw")
            .await
            .unwrap();
        let (a, b) = tokio::join!(core.telegram(), core.telegram());
        assert!(Arc::ptr_eq(&a.unwrap(), &b.unwrap()));
    }

    #[tokio::test]
    async fn signing_out_during_a_bot_fetch_keeps_nothing() {
        let server = bot_server(500, 1).await;
        let dir = tempfile::tempdir().unwrap();
        let core = Core::start(config_in(&dir)).unwrap();
        core.sign_in(&server.uri(), Deployment::SelfHosted, "a@b.uz", "pw")
            .await
            .unwrap();
        let (fetched, ()) = tokio::join!(core.telegram(), async {
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            core.sign_out().unwrap();
        });
        assert!(matches!(fetched, Err(CoreError::SignedOut)));
        assert!(matches!(core.telegram().await, Err(CoreError::SignedOut)));
    }

    const PASSWORD: &str = "correct horse battery staple";
    const SALT: &str = "c2FsdC1zYWx0LXNhbHQhIQ==";

    pub(crate) fn sealed(plain: &[u8]) -> Vec<u8> {
        crate::crypto::encrypt_part(&crate::crypto::derive_key(PASSWORD, SALT).unwrap(), plain)
            .unwrap()
    }

    /// A signed-in core whose worker serves asset `a1` with `manifest`, whose
    /// bot serves `files` (file_id, stored bytes, downloads expected).
    pub(crate) async fn library(
        manifest: serde_json::Value,
        encryption: bool,
        files: Vec<(&str, Vec<u8>, u64)>,
        manifest_fetches: u64,
    ) -> (wiremock::MockServer, Core, tempfile::TempDir) {
        library_with(
            manifest,
            encryption,
            files,
            manifest_fetches,
            Limits::default(),
        )
        .await
    }

    pub(crate) async fn library_with(
        manifest: serde_json::Value,
        encryption: bool,
        files: Vec<(&str, Vec<u8>, u64)>,
        manifest_fetches: u64,
        limits: Limits,
    ) -> (wiremock::MockServer, Core, tempfile::TempDir) {
        use wiremock::matchers::path;
        use wiremock::{Mock, ResponseTemplate};
        let server = bot_server(0, 0..=1).await; // HEAD needs no bot
        let zke = serde_json::json!({"enabled": encryption, "password": PASSWORD, "salt": SALT});
        Mock::given(path("/api/server/zke-config"))
            .respond_with(ResponseTemplate::new(200).set_body_json(zke))
            .mount(&server)
            .await;
        Mock::given(path("/api/assets/a1/dc-manifest"))
            .respond_with(ResponseTemplate::new(200).set_body_json(manifest))
            .expect(manifest_fetches)
            .mount(&server)
            .await;
        for (id, bytes, downloads) in files {
            mount_file(&server, id, bytes, downloads, std::time::Duration::ZERO).await;
        }
        let dir = tempfile::tempdir().unwrap();
        let mut config = config_in(&dir);
        config.telegram_api = server.uri();
        config.limits = limits;
        let core = Core::start(config).unwrap();
        core.sign_in(&server.uri(), Deployment::SelfHosted, "a@b.uz", "pw")
            .await
            .unwrap();
        (server, core, dir)
    }

    /// The bot serves `id` (getFile, then the file after `delay`), downloaded `downloads` times.
    pub(crate) async fn mount_file(
        server: &wiremock::MockServer,
        id: &str,
        bytes: Vec<u8>,
        downloads: u64,
        delay: std::time::Duration,
    ) {
        use wiremock::matchers::{path, query_param};
        use wiremock::{Mock, ResponseTemplate};
        Mock::given(path("/bot1:A/getFile"))
            .and(query_param("file_id", id))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                serde_json::json!({"ok": true, "result": {"file_path": format!("p/{id}")}}),
            ))
            .mount(server)
            .await;
        Mock::given(path(format!("/file/bot1:A/p/{id}")))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_bytes(bytes)
                    .set_delay(delay),
            )
            .expect(downloads)
            .mount(server)
            .await;
    }

    pub(crate) fn photo(fields: serde_json::Value) -> serde_json::Value {
        let mut m = serde_json::json!({"encryptionMode": "server", "mimeType": "image/heic", "fileSize": 10});
        if let (Some(m), Some(f)) = (m.as_object_mut(), fields.as_object()) {
            m.extend(f.clone());
        }
        m
    }

    async fn read_all(reader: &mut crate::reader::RangeReader) -> Result<Vec<u8>, CoreError> {
        let mut all = vec![];
        while let Some(bytes) = reader.next().await {
            all.extend_from_slice(&bytes?);
        }
        Ok(all)
    }

    #[tokio::test]
    async fn a_thumbnail_is_downloaded_once_then_read_from_disk() {
        let thumb = photo(serde_json::json!({"thumbId": "t"}));
        let (_server, core, _dir) = library(thumb, true, vec![("t", sealed(b"jpeg"), 1)], 1).await;
        for _ in 0..2 {
            let bytes = core
                .image("a1", Rendition::Thumbnail, Class::Visible)
                .await
                .unwrap();
            assert_eq!(&bytes.bytes[..], b"jpeg");
        }
    }

    #[tokio::test]
    async fn a_range_is_read_across_parts() {
        let size = PART_SIZE + 10;
        let manifest = photo(serde_json::json!({"fileSize": size,
            "chunks": [{"index": 0, "file_id": "c0"}, {"index": 1, "file_id": "c1"}]}));
        let first = vec![7u8; usize::try_from(PART_SIZE).unwrap()];
        let files = vec![("c0", sealed(&first), 1), ("c1", sealed(b"0123456789"), 1)];
        let (_server, core, _dir) = library(manifest, true, files, 1).await;
        let layout = core.layout("a1", Rendition::Original).await.unwrap();
        assert_eq!(
            (layout.size, layout.parts, layout.mime.as_str()),
            (size, 2, "image/heic")
        );
        let RangePlan::Partial(slices) = plan_range(size, PART_SIZE - 3, PART_SIZE + 2) else {
            panic!("no range")
        };
        let mut reader = core
            .range("a1", Rendition::Original, size, slices, Class::Opened)
            .await
            .unwrap();
        assert_eq!(read_all(&mut reader).await.unwrap(), b"\x07\x07\x07012");
    }

    /// A file server that answers `Range` as Telegram does (`206` with `Content-Range`).
    struct Ranged(Vec<u8>);

    impl wiremock::Respond for Ranged {
        fn respond(&self, request: &wiremock::Request) -> wiremock::ResponseTemplate {
            let len = self.0.len();
            let spec = request
                .headers
                .get("range")
                .and_then(|v| v.to_str().ok())
                .and_then(|v| v.strip_prefix("bytes="));
            let Some((a, b)) = spec.and_then(|s| s.split_once('-')) else {
                return wiremock::ResponseTemplate::new(200).set_body_bytes(self.0.clone());
            };
            let (a, b): (usize, usize) = (a.parse().unwrap(), b.parse().unwrap());
            wiremock::ResponseTemplate::new(206)
                .insert_header("content-range", format!("bytes {a}-{b}/{len}"))
                .set_body_bytes(self.0[a..=b].to_vec())
        }
    }

    #[tokio::test]
    #[allow(clippy::cast_possible_truncation)] // test sizes are small
    async fn a_v2_original_is_read_in_chunks_across_blocks_and_parts() {
        use wiremock::matchers::{path, query_param};
        use wiremock::{Mock, ResponseTemplate};
        let (master, kdf, blob) = crate::keys::test_library(PASSWORD);
        let (key, object_key) = crate::keys::new_object_key(&master, "a1").unwrap();
        let size = PART_SIZE + 1000;
        let plain: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
        let sealed: Vec<Vec<u8>> = plain
            .chunks(PART_SIZE as usize)
            .enumerate()
            .map(|(i, chunk)| {
                let ctx = crate::v2::Context {
                    object_id: "a1",
                    role: crate::v2::Role::Original,
                    tier: 0,
                    part: i as u32,
                    parts: 2,
                };
                crate::v2::seal_part(&key, &ctx, chunk).unwrap()
            })
            .collect();
        let manifest = photo(serde_json::json!({
            "fileSize": size, "mimeType": "video/mp4",
            "chunks": [{"index": 0, "file_id": "p0"}, {"index": 1, "file_id": "p1"}],
            "encryptionVersion": 2, "keySource": "wrapped", "objectKey": object_key,
        }));
        let (server, core, _dir) = library(manifest, true, vec![], 1).await;
        Mock::given(path("/api/v2/library"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"kdf": kdf, "masterKeyWrap": blob})),
            )
            .mount(&server)
            .await;
        for (id, bytes) in [("p0", &sealed[0]), ("p1", &sealed[1])] {
            Mock::given(path("/bot1:A/getFile"))
                .and(query_param("file_id", id))
                .respond_with(ResponseTemplate::new(200).set_body_json(
                    serde_json::json!({"ok": true, "result": {"file_path": format!("p/{id}")}}),
                ))
                .mount(&server)
                .await;
            Mock::given(path(format!("/file/bot1:A/p/{id}")))
                .respond_with(Ranged(bytes.clone()))
                .mount(&server)
                .await;
        }
        let layout = core.layout("a1", Rendition::Original).await.unwrap();
        assert_eq!((layout.size, layout.parts), (size, 2));
        let read = |start: u64, end: u64| {
            let core = &core;
            async move {
                let RangePlan::Partial(slices) = plan_range(size, start, end) else {
                    panic!("no range")
                };
                let mut reader = core
                    .range("a1", Rendition::Original, size, slices, Class::Opened)
                    .await
                    .unwrap();
                read_all(&mut reader).await.unwrap()
            }
        };
        let mib = 1024 * 1024;
        for (start, end) in [
            (0, 1),
            (mib - 10, mib + 10),           // across a chunk
            (65_530, 65_545),               // across a block inside a chunk
            (PART_SIZE - 5, PART_SIZE + 5), // across the parts
            (size - 100, size - 1),         // the end
            (0, size - 1),                  // the whole file
        ] {
            let got = read(start, end).await;
            assert!(
                got == plain[start as usize..=end as usize],
                "{start}..={end}"
            );
        }
        // a chunk already read is not downloaded again
        async fn downloads(server: &wiremock::MockServer) -> usize {
            let requests = server.received_requests().await.unwrap();
            requests
                .iter()
                .filter(|r| r.url.path().starts_with("/file/"))
                .count()
        }
        let before = downloads(&server).await;
        assert_eq!(
            read(size - 50, size - 1).await,
            plain[(size - 50) as usize..]
        );
        assert_eq!(downloads(&server).await, before);
    }

    #[tokio::test]
    #[allow(clippy::cast_possible_truncation)] // test sizes are small
    async fn opening_a_v2_video_fetches_its_start_and_its_moov_at_once() {
        use wiremock::matchers::{path, query_param};
        use wiremock::{Mock, ResponseTemplate};
        let (master, kdf, blob) = crate::keys::test_library(PASSWORD);
        let (key, object_key) = crate::keys::new_object_key(&master, "a1").unwrap();
        let size: u64 = 3 * 1024 * 1024 + 200;
        let plain: Vec<u8> = (0..size).map(|i| (i % 249) as u8).collect();
        let ctx = crate::v2::Context {
            object_id: "a1",
            role: crate::v2::Role::Original,
            tier: 0,
            part: 0,
            parts: 1,
        };
        let sealed = crate::v2::seal_part(&key, &ctx, &plain).unwrap();
        let moov = (size - 50_000, 50_000);
        let manifest = photo(serde_json::json!({
            "fileSize": size, "mimeType": "video/mp4", "originalId": "v0",
            "chunks": [{"index": 0, "file_id": "v0"}],
            "encryptionVersion": 2, "keySource": "wrapped", "objectKey": object_key,
            "moovOffset": moov.0, "moovLength": moov.1,
        }));
        let (server, core, _dir) = library(manifest, true, vec![], 1).await;
        Mock::given(path("/api/v2/library"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"kdf": kdf, "masterKeyWrap": blob})),
            )
            .mount(&server)
            .await;
        Mock::given(path("/bot1:A/getFile"))
            .and(query_param("file_id", "v0"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(
                    serde_json::json!({"ok": true, "result": {"file_path": "p/v0"}}),
                ),
            )
            .mount(&server)
            .await;
        Mock::given(path("/file/bot1:A/p/v0"))
            .respond_with(Ranged(sealed))
            .mount(&server)
            .await;
        async fn downloads(server: &wiremock::MockServer) -> usize {
            let requests = server.received_requests().await.unwrap();
            requests
                .iter()
                .filter(|r| r.url.path().starts_with("/file/"))
                .count()
        }
        core.layout("a1", Rendition::Original).await.unwrap();
        // the first chunk and moov's two (it spans the 3 MiB line): wait until they are all in
        // (the scheduler queues some of them behind the others: settled means unchanged for 0.5 s)
        let (mut fetched, mut still) = (0, 0);
        for _ in 0..200 {
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            let now = downloads(&server).await;
            still = if now == fetched { still + 1 } else { 0 };
            fetched = now;
            if still >= 10 && now >= 3 {
                break;
            }
        }
        assert!(fetched >= 3, "{fetched}");
        for (start, end) in [(0, 1), (moov.0, size - 1)] {
            let RangePlan::Partial(slices) = plan_range(size, start, end) else {
                panic!("no range")
            };
            let mut reader = core
                .range("a1", Rendition::Original, size, slices, Class::Opened)
                .await
                .unwrap();
            let got = read_all(&mut reader).await.unwrap();
            assert!(got == plain[start as usize..=end as usize]);
        }
        assert_eq!(
            downloads(&server).await,
            fetched,
            "both came from what was fetched ahead"
        );
    }

    #[tokio::test]
    async fn a_fling_cannot_hold_up_the_manifest_of_what_was_opened() {
        use wiremock::matchers::path_regex;
        use wiremock::{Mock, ResponseTemplate};
        let (server, core, _dir) = library(photo(serde_json::json!({})), true, vec![], 1).await;
        let slow = photo(serde_json::json!({"thumbId": "t"}));
        Mock::given(path_regex("^/api/assets/b[0-9]+/dc-manifest$"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(slow)
                    .set_delay(std::time::Duration::from_secs(3)),
            )
            .mount(&server)
            .await;
        let core = Arc::new(core);
        let fling: Vec<_> = (0..MANIFEST_GATE + 4)
            .map(|n| {
                let core = core.clone();
                tokio::spawn(async move {
                    let _ = core
                        .image(&format!("b{n}"), Rendition::Thumbnail, Class::Visible)
                        .await;
                })
            })
            .collect();
        let opened = {
            let core = core.clone();
            tokio::spawn(async move {
                let _ = core.image("a1", Rendition::Thumbnail, Class::Opened).await;
            })
        };
        // The viewer's next item does not wait behind a fling either.
        Mock::given(wiremock::matchers::path("/api/assets/c1/dc-manifest"))
            .respond_with(ResponseTemplate::new(200).set_body_json(photo(serde_json::json!({}))))
            .mount(&server)
            .await;
        let next = {
            let core = core.clone();
            tokio::spawn(async move {
                let _ = core.image("c1", Rendition::Thumbnail, Class::Next).await;
            })
        };
        // Until the requests stop arriving (a slow runner is slow to start them).
        let (mut asked, mut flung) = (Vec::new(), 0);
        for _ in 0..50 {
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            asked = server
                .received_requests()
                .await
                .unwrap()
                .iter()
                .map(|r| r.url.path().to_owned())
                .filter(|p| p.ends_with("/dc-manifest"))
                .collect::<Vec<String>>();
            let now = asked
                .iter()
                .filter(|p| p.starts_with("/api/assets/b"))
                .count();
            let opened_asked = asked.iter().any(|p| p == "/api/assets/a1/dc-manifest");
            let next_asked = asked.iter().any(|p| p == "/api/assets/c1/dc-manifest");
            let settled = now == flung && now > 0 && opened_asked && next_asked;
            flung = now;
            if settled {
                break;
            }
        }
        assert_eq!(flung, MANIFEST_GATE, "the rest of the fling waits");
        assert!(
            asked.iter().any(|p| p == "/api/assets/a1/dc-manifest"),
            "the opened one does not"
        );
        assert!(
            asked.iter().any(|p| p == "/api/assets/c1/dc-manifest"),
            "nor the next one"
        );
        for task in fling {
            task.abort();
        }
        opened.abort();
        next.abort();
    }

    #[tokio::test]
    async fn a_fetch_queued_at_the_gate_ends_at_sign_out() {
        use wiremock::matchers::path_regex;
        use wiremock::{Mock, ResponseTemplate};
        let (server, core, _dir) = library(photo(serde_json::json!({})), true, vec![], 0).await;
        Mock::given(path_regex("^/api/assets/b[0-9]+/dc-manifest$"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(photo(serde_json::json!({"thumbId": "t"})))
                    .set_delay(Duration::from_secs(2)),
            )
            .mount(&server)
            .await;
        let core = Arc::new(core);
        let tasks: Vec<_> = (0..=MANIFEST_GATE)
            .map(|n| {
                let core = core.clone();
                tokio::spawn(async move {
                    core.image(&format!("b{n}"), Rendition::Thumbnail, Class::Visible)
                        .await
                })
            })
            .collect();
        let asked = || async {
            server
                .received_requests()
                .await
                .unwrap()
                .iter()
                .filter(|r| r.url.path().starts_with("/api/assets/b"))
                .count()
        };
        for _ in 0..50 {
            if asked().await == MANIFEST_GATE {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        core.sign_out().unwrap();
        let mut signed_out = 0;
        for task in tasks {
            if matches!(task.await.unwrap(), Err(CoreError::SignedOut)) {
                signed_out += 1;
            }
        }
        assert!(signed_out >= 1, "the queued one ended at sign-out");
        assert_eq!(asked().await, MANIFEST_GATE, "and never reached the worker");
    }

    #[test]
    fn limits_that_would_stall_every_read_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        for bad in [
            Limits {
                reads_per_sec: 0.0,
                ..Limits::default()
            },
            Limits {
                reads_per_sec: f64::NAN,
                ..Limits::default()
            },
            Limits {
                read_burst: 0.5,
                ..Limits::default()
            },
            Limits {
                max_running: 1,
                reserved_high: 1,
                ..Limits::default()
            },
            Limits {
                reads_per_sec: 1e-300,
                ..Limits::default()
            },
            Limits {
                reads_per_sec: f64::INFINITY,
                ..Limits::default()
            },
            Limits {
                read_burst: f64::INFINITY,
                ..Limits::default()
            },
            Limits {
                send_every: Duration::ZERO,
                ..Limits::default()
            },
            Limits {
                send_every: Duration::MAX,
                ..Limits::default()
            },
            Limits {
                send_burst: f64::INFINITY,
                ..Limits::default()
            },
            Limits {
                send_burst: f64::NAN,
                ..Limits::default()
            },
            Limits {
                send_burst: 0.5,
                ..Limits::default()
            },
            Limits {
                max_next: 0,
                ..Limits::default()
            },
            Limits {
                max_background: 0,
                ..Limits::default()
            },
            Limits {
                max_sending: 0,
                ..Limits::default()
            },
            Limits {
                job_timeout: Duration::ZERO,
                ..Limits::default()
            },
        ] {
            let mut config = config_in(&dir);
            config.limits = bad;
            assert!(matches!(Core::start(config), Err(CoreError::Internal(_))));
        }
    }

    #[tokio::test]
    async fn the_configured_limits_reach_the_scheduler() {
        let size = PART_SIZE + 10;
        let manifest = photo(serde_json::json!({"fileSize": size,
            "chunks": [{"index": 0, "file_id": "c0"}, {"index": 1, "file_id": "c1"}]}));
        let first = vec![7u8; usize::try_from(PART_SIZE).unwrap()];
        let files = vec![("c0", sealed(&first), 1), ("c1", sealed(b"0123456789"), 1)];
        // One read every two seconds: the second part must wait for its token.
        let slow = Limits {
            reads_per_sec: 0.5,
            read_burst: 1.0,
            ..Limits::default()
        };
        let (_server, core, _dir) = library_with(manifest, true, files, 1, slow).await;
        let RangePlan::Partial(slices) = plan_range(size, 0, size - 1) else {
            panic!("no range")
        };
        let started = std::time::Instant::now();
        let mut reader = core
            .range("a1", Rendition::Original, size, slices, Class::Visible)
            .await
            .unwrap();
        read_all(&mut reader).await.unwrap();
        assert!(started.elapsed() >= std::time::Duration::from_millis(1500));
    }

    #[tokio::test]
    async fn a_part_of_the_wrong_length_or_key_is_damaged() {
        let one = photo(serde_json::json!({"originalId": "o"}));
        let (_server, core, _dir) =
            library(one.clone(), true, vec![("o", sealed(b"eleven byte"), 1)], 1).await;
        let RangePlan::Partial(slices) = plan_range(10, 0, 9) else {
            panic!("no range")
        };
        let mut reader = core
            .range("a1", Rendition::Original, 10, slices, Class::Opened)
            .await
            .unwrap();
        assert!(matches!(
            read_all(&mut reader).await,
            Err(CoreError::Corrupt(_))
        ));
        let (_server, core, _dir) =
            library(one.clone(), true, vec![("o", sealed(b"nine byte"), 1)], 1).await;
        let RangePlan::Partial(slices) = plan_range(10, 0, 9) else {
            panic!("no range")
        };
        let mut reader = core
            .range("a1", Rendition::Original, 10, slices, Class::Opened)
            .await
            .unwrap();
        assert!(
            matches!(read_all(&mut reader).await, Err(CoreError::Corrupt(_))),
            "short"
        );
        let wrong_key = crate::crypto::encrypt_part(
            &crate::crypto::derive_key("other", SALT).unwrap(),
            b"0123456789",
        )
        .unwrap();
        let (_server, core, _dir) = library(one, true, vec![("o", wrong_key, 1)], 1).await;
        let err = core
            .image("a1", Rendition::Preview, Class::Opened)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Corrupt(_)), "{err}");
    }

    #[tokio::test]
    async fn plain_assets_are_read_as_stored_and_encrypted_ones_need_the_key() {
        for mode in ["off", ""] {
            let m = photo(serde_json::json!({"thumbId": "t", "encryptionMode": mode}));
            let (_server, core, _dir) =
                library(m, true, vec![("t", b"plain".to_vec(), 1)], 1).await;
            assert_eq!(
                &core
                    .image("a1", Rendition::Thumbnail, Class::Visible)
                    .await
                    .unwrap()
                    .bytes[..],
                b"plain"
            );
        }
        let m = photo(serde_json::json!({"thumbId": "t"}));
        let (_server, core, _dir) = library(m, false, vec![("t", sealed(b"jpeg"), 0)], 1).await;
        let err = core
            .image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::NotProvisioned), "{err}");
    }

    #[tokio::test]
    async fn the_paths_around_a_thumbnail_on_screen_are_fetched_ahead() {
        use wiremock::matchers::{path, query_param};
        use wiremock::{Mock, ResponseTemplate};
        let thumb = photo(serde_json::json!({"thumbId": "t"}));
        let (server, core, _dir) = library(thumb, true, vec![("t", sealed(b"jpeg"), 1)], 1).await;
        // the timeline: a0 a1 a2 a3, plus a hidden one; each with a stored manifest
        let index = core.index().unwrap();
        let month = "2026-08-01T00:00:00.000Z";
        index
            .set_months(&[Month {
                bucket: month.into(),
                count: 5,
            }])
            .unwrap();
        let row = |id: &str| Row {
            id: id.into(),
            is_image: true,
            file_created_at: "x".into(),
            ..Row::default()
        };
        let hidden = Row {
            visibility: Some("archive".into()),
            ..row("h")
        };
        index
            .replace_month(month, &[row("a0"), row("a1"), row("a2"), row("a3"), hidden])
            .unwrap();
        let now = crate::env::now_unix();
        for (id, thumb) in [("a0", "t0"), ("a2", "t2"), ("a3", "t3"), ("h", "th")] {
            let m = photo(serde_json::json!({ "thumbId": thumb }));
            index.set_manifest(id, &m.to_string(), now).unwrap();
        }
        // a3's thumbnail is already on the phone
        let session = core.worker().unwrap().session().clone();
        core.media.put(
            &cache_name(&session, "t3", Stored::Picture),
            b"kept",
            core.media.generation(),
        );
        for (file_id, calls) in [("t0", 1), ("t2", 1), ("t3", 0), ("th", 0)] {
            Mock::given(path("/bot1:A/getFile"))
                .and(query_param("file_id", file_id))
                .respond_with(ResponseTemplate::new(200).set_body_json(
                    serde_json::json!({"ok": true, "result": {"file_path": format!("p/{file_id}")}}),
                ))
                .expect(calls)
                .mount(&server)
                .await;
        }
        // the first read makes the Telegram client; the next ones warm what is around them
        for _ in 0..3 {
            core.image("a1", Rendition::Thumbnail, Class::Visible)
                .await
                .unwrap();
        }
        // a background read warms nothing
        core.image("a1", Rendition::Thumbnail, Class::Background)
            .await
            .unwrap();
        async fn asked(server: &wiremock::MockServer) -> usize {
            let requests = server.received_requests().await.unwrap();
            requests
                .iter()
                .filter(|r| r.url.path() == "/bot1:A/getFile" && r.url.query() != Some("file_id=t"))
                .count()
        }
        for _ in 0..100 {
            if asked(&server).await >= 2 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert_eq!(
            asked(&server).await,
            2,
            "t0 and t2 once each; never t3 (on disk) or th (hidden)"
        );
    }

    #[tokio::test]
    async fn a_v2_preview_is_opened_with_its_photo_key_and_kept() {
        use wiremock::matchers::path;
        use wiremock::{Mock, ResponseTemplate};
        let (master, kdf, blob) = crate::keys::test_library(PASSWORD);
        let (key, object_key) = crate::keys::new_object_key(&master, "a1").unwrap();
        let jpeg = b"\xff\xd8 a preview".to_vec();
        let ctx = crate::v2::Context {
            object_id: "a1",
            role: crate::v2::Role::Preview,
            tier: 0,
            part: 0,
            parts: 1,
        };
        let sealed = crate::v2::seal_part(&key, &ctx, &jpeg).unwrap();
        let manifest = photo(serde_json::json!({
            "previewId": "pv", "previewSize": jpeg.len(), "encryptionVersion": 2,
            "keySource": "wrapped", "objectKey": object_key,
        }));
        let (server, core, _dir) = library(manifest, true, vec![("pv", sealed, 1)], 1).await;
        Mock::given(path("/api/v2/library"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"kdf": kdf, "masterKeyWrap": blob})),
            )
            .expect(1)
            .mount(&server)
            .await;
        for _ in 0..2 {
            let image = core
                .image("a1", Rendition::Preview, Class::Opened)
                .await
                .unwrap();
            assert_eq!(
                &image.bytes[..],
                &jpeg[..],
                "downloaded once, then from disk"
            );
        }
        // no pack holds its thumbnail yet: the preview stands in, as for a v1 photo without one
        let thumb = core
            .image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap();
        assert_eq!(&thumb.bytes[..], &jpeg[..]);
        // once the feed brings its pack (K5b) the thumbnail is the pack's record: one ranged read, then from disk
        let small = b"\xff\xd8 a 360 px thumbnail".to_vec();
        let pack_id = "6f1c2b9e-0d3a-4c5e-8f7a-1b2c3d4e5f60";
        // a1's thumbnail after another photo's and its own micro: read at a real offset, never the micro
        let (other, _) = crate::keys::new_object_key(&master, "b1").unwrap();
        let record = |object_id, role, key, plaintext| crate::pack::Record {
            object_id,
            role,
            key,
            plaintext,
        };
        let packed = crate::pack::seal(
            &master,
            pack_id,
            &[
                record("b1", crate::v2::Role::Thumbnail, &other, b"\xff\xd8 b1"),
                record("a1", crate::v2::Role::Micro, &key, b"\xff\xd8 a1 micro"),
                record("a1", crate::v2::Role::Thumbnail, &key, &small),
            ],
        )
        .unwrap();
        mount_file(&server, "pk_file", packed.bytes.clone(), 1, Duration::ZERO).await;
        let page = crate::worker::ChangesPage {
            packs: vec![crate::worker::ChangedPack {
                id: pack_id.to_owned(),
                file_id: "pk_file".to_owned(),
                message_id: Some(7.0),
                size: Some(f64::from(u32::try_from(packed.bytes.len()).unwrap())),
                entries: packed.entries.clone(),
                state: "live".to_owned(),
                version: Some(0.0),
            }],
            ..Default::default()
        };
        core.index().unwrap().apply_changes(&page).unwrap();
        assert_eq!(
            core.index().unwrap().packs().unwrap().len(),
            1,
            "the pack row was kept"
        );
        // a launch's warm-up opens the pack ahead of the first tile
        core.warm().await;
        let records = core.pack_records().unwrap();
        assert!(records.lock().await.thumbnails.contains_key("a1"));
        for _ in 0..2 {
            let thumb = core
                .image("a1", Rendition::Thumbnail, Class::Visible)
                .await
                .unwrap();
            assert_eq!(
                &thumb.bytes[..],
                &small[..],
                "the pack's record, downloaded once"
            );
        }
        // a v2 photo plays from the core; deleting it leaves nothing readable on the phone (D36)
        assert!(core.video_from_core("a1"));
        let session = core.worker().unwrap().session().clone();
        assert!(core.media.contains(&v2_cache_name(&session, "a1", "pv")));
        assert!(
            core.media
                .contains(&v2_cache_name(&session, "a1", PACKED_THUMBNAIL))
        );
        core.asset_removed("a1").unwrap();
        assert!(!core.media.contains(&v2_cache_name(&session, "a1", "pv")));
        assert!(
            !core
                .media
                .contains(&v2_cache_name(&session, "a1", PACKED_THUMBNAIL))
        );
        let keys = core
            .account
            .read()
            .unwrap()
            .as_ref()
            .unwrap()
            .object_keys
            .clone();
        assert!(!lock(&keys).contains_key("a1"));
        assert!(!core.video_from_core("a1"));
    }

    #[tokio::test]
    async fn a_deleted_v1_photo_leaves_no_picture_on_disk_and_its_video_stays_on_the_worker() {
        let thumb = photo(serde_json::json!({"thumbId": "t"}));
        let (_server, core, _dir) = library(thumb, true, vec![("t", sealed(b"jpeg"), 1)], 1).await;
        core.image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap();
        let session = core.worker().unwrap().session().clone();
        let name = cache_name(&session, "t", Stored::Picture);
        assert!(core.media.contains(&name));
        assert!(
            !core.video_from_core("a1"),
            "v1 video stays on the worker (D38)"
        );
        core.asset_removed("a1").unwrap();
        assert!(!core.media.contains(&name));
    }

    /// The app's Keychain, in memory.
    #[derive(Default)]
    struct Kept(Mutex<HashMap<String, Vec<u8>>>);

    impl KeyStore for Kept {
        fn get(&self, name: &str) -> Option<Vec<u8>> {
            lock(&self.0).get(name).cloned()
        }
        fn set(&self, name: &str, value: Option<&[u8]>) {
            match value {
                Some(v) => lock(&self.0).insert(name.to_owned(), v.to_vec()),
                None => lock(&self.0).remove(name),
            };
        }
    }

    #[tokio::test]
    async fn the_master_is_opened_once_per_device_and_kept_until_sign_out() {
        use wiremock::matchers::path;
        use wiremock::{Mock, ResponseTemplate};
        let (master, kdf, blob) = crate::keys::test_library(PASSWORD);
        let (key, object_key) = crate::keys::new_object_key(&master, "a1").unwrap();
        let jpeg = b"\xff\xd8 kept".to_vec();
        let ctx = crate::v2::Context {
            object_id: "a1",
            role: crate::v2::Role::Preview,
            tier: 0,
            part: 0,
            parts: 1,
        };
        let sealed = crate::v2::seal_part(&key, &ctx, &jpeg).unwrap();
        let manifest = photo(serde_json::json!({
            "previewId": "pv", "previewSize": jpeg.len(), "encryptionVersion": 2,
            "keySource": "wrapped", "objectKey": object_key,
        }));
        let (server, core, dir) = library(manifest, true, vec![("pv", sealed, 1)], 1).await;
        Mock::given(path("/api/v2/library"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"kdf": kdf, "masterKeyWrap": blob})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let kept = Arc::new(Kept::default());
        core.set_key_store(kept.clone());
        core.image("a1", Rendition::Preview, Class::Opened)
            .await
            .unwrap();
        assert_eq!(lock(&kept.0).len(), 1, "kept after the KDF");
        // the next launch: no KDF, no library call (the mock expects one in all)
        let session = core.worker().unwrap().session().clone();
        let session_again = session.clone();
        drop(core);
        let mut config = config_in(&dir);
        config.telegram_api = server.uri();
        let core = Core::start(config).unwrap();
        core.set_key_store(kept.clone());
        core.restore(session).unwrap();
        let reopened = core.master().await.unwrap();
        assert_eq!(reopened.bytes(), master.bytes(), "the kept master");
        core.sign_out().unwrap();
        assert!(lock(&kept.0).is_empty(), "signing out erases it");
        // also with no account loaded, and a key kept for another account is never used and goes
        kept.set(MASTER_SLOT, Some(&[7u8; 40]));
        core.sign_out().unwrap();
        assert!(lock(&kept.0).is_empty(), "signed out with nothing loaded");
        kept.set(MASTER_SLOT, Some(&[7u8; 40]));
        core.restore(session_again).unwrap();
        assert!(
            lock(&kept.0).is_empty(),
            "another account's key went at restore"
        );
    }

    #[tokio::test]
    async fn one_photo_key_of_another_master_keeps_a_good_kept_master() {
        use wiremock::matchers::path;
        use wiremock::{Mock, ResponseTemplate};
        let (master, kdf, blob) = crate::keys::test_library(PASSWORD);
        let (other, ..) = crate::keys::test_library(PASSWORD);
        // a photo key wrapped by another master (damage, or a worker's trick); the row still names ours
        let (_, object_key) = crate::keys::new_object_key(&other, "a1").unwrap();
        let manifest = photo(serde_json::json!({
            "previewId": "pv", "previewSize": 3, "encryptionVersion": 2,
            "keySource": "wrapped", "objectKey": object_key,
        }));
        let (server, core, _dir) = library(manifest, true, vec![("pv", vec![0; 108], 0)], 1).await;
        Mock::given(path("/api/v2/library"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"kdf": kdf, "masterKeyWrap": blob})),
            )
            .expect(1) // only the check, no open: the master is kept
            .mount(&server)
            .await;
        let kept = Arc::new(Kept::default());
        let tag = account_tag(core.worker().unwrap().session());
        kept.set(MASTER_SLOT, Some(&[&tag[..], master.bytes()].concat()));
        core.set_key_store(kept.clone());
        let err = core
            .image("a1", Rendition::Preview, Class::Opened)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Corrupt(_)), "{err}");
        assert_eq!(lock(&kept.0).len(), 1, "the kept master stays");
        // and a v2 video keeps playing from the core however old its stored manifest
        core.index()
            .unwrap()
            .set_manifest(
                "v9",
                &photo(serde_json::json!({"encryptionVersion": 2})).to_string(),
                1,
            )
            .unwrap();
        assert!(core.video_from_core("v9"));
    }

    #[tokio::test]
    async fn a_v2_photo_in_a_library_without_a_master_is_damage_never_a_new_master() {
        use wiremock::matchers::{method, path};
        use wiremock::{Mock, ResponseTemplate};
        let (master, ..) = crate::keys::test_library(PASSWORD);
        let (_, object_key) = crate::keys::new_object_key(&master, "a1").unwrap();
        let manifest = photo(serde_json::json!({
            "previewId": "pv", "previewSize": 3, "encryptionVersion": 2,
            "keySource": "wrapped", "objectKey": object_key,
        }));
        let (server, core, _dir) = library(manifest, true, vec![("pv", vec![0; 108], 0)], 1).await;
        Mock::given(path("/api/v2/library"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .mount(&server)
            .await;
        Mock::given(method("PUT"))
            .respond_with(ResponseTemplate::new(500))
            .expect(0)
            .mount(&server)
            .await;
        let err = core
            .image("a1", Rendition::Preview, Class::Opened)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Corrupt(_)), "{err}");
    }

    #[tokio::test]
    async fn a_restart_keeps_the_cache_and_another_account_clears_it() {
        let thumb = photo(serde_json::json!({"thumbId": "t"}));
        // one manifest call: the restarted core reads it from the library index (K2)
        let (server, core, dir) = library(thumb, true, vec![("t", sealed(b"jpeg"), 1)], 1).await;
        core.image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap();
        let session = core.worker().unwrap().session().clone();
        drop(core);
        let mut config = config_in(&dir);
        config.telegram_api = server.uri();
        let core = Core::start(config).unwrap();
        core.restore(session.clone()).unwrap(); // the app's next launch
        let bytes = core
            .image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap();
        assert_eq!(
            &bytes.bytes[..],
            b"jpeg",
            "from disk: the file was downloaded once"
        );
        core.restore(session.clone()).unwrap();
        let media = dir.path().join("cache").join("media");
        assert!(
            std::fs::read_dir(&media).unwrap().next().is_some(),
            "same account: kept"
        );
        core.restore(Session {
            user_id: "u2".into(),
            ..session
        })
        .unwrap();
        assert!(
            std::fs::read_dir(&media).unwrap().next().is_none(),
            "another account: emptied"
        );
    }

    #[tokio::test]
    async fn the_library_index_is_one_file_per_account_and_goes_at_sign_out() {
        let (_server, core, _dir) = library(photo(serde_json::json!({})), true, vec![], 0).await;
        let session = core.worker().unwrap().session().clone();
        let first = core.index_path(&session);
        assert!(first.exists());
        let other = Session {
            user_id: "u2".into(),
            ..session
        };
        core.restore(other.clone()).unwrap();
        let second = core.index_path(&other);
        assert_ne!(first, second, "two accounts never share a file");
        assert!(!first.exists(), "another account: the previous index goes");
        assert!(second.exists());
        core.sign_out().unwrap();
        assert!(!second.exists(), "signed out: no index left");
        // one left by another account before this launch goes too, at sign-in and at sign-out
        let stray = core
            .config
            .data_dir
            .join("library-0123456789abcdef0123456789abcdef.sqlite");
        std::fs::write(&stray, b"x").unwrap();
        core.restore(other.clone()).unwrap();
        assert!(
            !stray.exists() && second.exists(),
            "restore keeps only its own index"
        );
        core.sign_out().unwrap();
        std::fs::write(&stray, b"x").unwrap();
        core.sign_out().unwrap(); // no account loaded now
        assert!(
            !stray.exists(),
            "sign-out with no account loaded still removes every index"
        );
        assert!(matches!(core.months(), Err(CoreError::SignedOut)));
    }

    #[tokio::test]
    async fn a_manifest_without_its_thumbnail_is_kept_briefly() {
        // the worker makes some thumbnails later: kept minutes (index::THUMBLESS_KEEP_SECS), not a month
        let m = photo(serde_json::json!({"originalId": "o"}));
        let (server, core, dir) = library(m, true, vec![], 1).await;
        core.layout("a1", Rendition::Original).await.unwrap();
        let session = core.worker().unwrap().session().clone();
        drop(core);
        let mut config = config_in(&dir);
        config.telegram_api = server.uri();
        let core = Core::start(config).unwrap();
        core.restore(session).unwrap();
        core.layout("a1", Rendition::Original).await.unwrap();
    }

    #[tokio::test]
    async fn a_refused_file_id_makes_the_core_ask_the_worker_again() {
        use wiremock::matchers::{path, query_param};
        use wiremock::{Mock, ResponseTemplate};
        let (server, core, _dir) = library(
            photo(serde_json::json!({"thumbId": "gone"})),
            true,
            vec![],
            2,
        )
        .await;
        Mock::given(path("/bot1:A/getFile"))
            .and(query_param("file_id", "gone"))
            .respond_with(ResponseTemplate::new(400).set_body_json(
                serde_json::json!({"ok": false, "error_code": 400, "description": "Bad Request: invalid file_id"}),
            ))
            .mount(&server)
            .await;
        for _ in 0..2 {
            let err = core
                .image("a1", Rendition::Thumbnail, Class::Visible)
                .await
                .unwrap_err();
            assert!(matches!(err, CoreError::TelegramRejected(_)), "{err}");
        }
    }

    #[test]
    fn cached_files_are_named_per_account_and_encryption() {
        let session = |user: &str, url: &str| Session {
            worker_url: url.into(),
            token: Secret::new("tok".to_owned()),
            user_id: user.into(),
            email: "a@b.uz".into(),
            name: "A".into(),
        };
        let a = session("u1", "https://a.example");
        let names = [
            cache_name(&a, "t", Stored::Picture),
            cache_name(&a, "t", Stored::Plain),
            cache_name(&session("u2", "https://a.example"), "t", Stored::Picture),
            cache_name(&session("u1", "https://b.example"), "t", Stored::Picture),
        ];
        let distinct: std::collections::HashSet<_> = names.iter().collect();
        assert_eq!(distinct.len(), 4);
    }

    #[tokio::test]
    async fn a_thumbnail_over_four_mebibytes_is_not_kept() {
        let big = vec![1u8; 5 << 20];
        let thumb = photo(serde_json::json!({"thumbId": "t"}));
        let (_server, core, _dir) = library(thumb, true, vec![("t", sealed(&big), 2)], 1).await;
        for _ in 0..2 {
            assert_eq!(
                core.image("a1", Rendition::Thumbnail, Class::Visible)
                    .await
                    .unwrap()
                    .bytes
                    .len(),
                5 << 20
            );
        }
    }

    #[tokio::test]
    async fn an_older_plain_thumbnail_in_an_encrypted_library_is_shown_as_the_worker_does() {
        let jpeg = b"\xff\xd8\xff\xe0 a plain old thumbnail".to_vec();
        let m = photo(serde_json::json!({"thumbId": "t", "previewId": "p", "originalId": "o"}));
        let files = vec![
            ("t", jpeg.clone(), 1),
            ("p", b"not a picture".to_vec(), 1),
            ("o", b"0123456789".to_vec(), 1),
        ];
        let (_server, core, _dir) = library(m, true, files, 1).await;
        for _ in 0..2 {
            let bytes = core
                .image("a1", Rendition::Thumbnail, Class::Visible)
                .await
                .unwrap();
            assert_eq!(bytes.bytes.to_vec(), jpeg, "served raw, then from disk");
        }
        let err = core
            .image("a1", Rendition::Preview, Class::Opened)
            .await
            .unwrap_err();
        assert!(
            matches!(err, CoreError::Corrupt(_)),
            "not a picture: refused ({err})"
        );
        let RangePlan::Partial(slices) = plan_range(10, 0, 9) else {
            panic!("no range")
        };
        let mut reader = core
            .range("a1", Rendition::Original, 10, slices, Class::Opened)
            .await
            .unwrap();
        assert!(
            matches!(read_all(&mut reader).await, Err(CoreError::Corrupt(_))),
            "parts never fall back"
        );
    }

    #[tokio::test]
    async fn the_key_is_derived_again_only_when_the_settings_change() {
        let (_server, core, _dir) = library(photo(serde_json::json!({})), true, vec![], 0).await;
        let first = core.encryption().await.unwrap().key.unwrap();
        let again = core.encryption().await.unwrap().key.unwrap();
        assert!(
            Arc::ptr_eq(&first, &again),
            "same settings: the same key, not derived again"
        );
    }

    #[tokio::test]
    async fn a_part_read_again_comes_from_memory() {
        let one = photo(serde_json::json!({"originalId": "o"}));
        let (_server, core, _dir) =
            library(one, true, vec![("o", sealed(b"0123456789"), 1)], 1).await;
        for (first, last, want) in [(0, 1, &b"01"[..]), (2, 9, &b"23456789"[..])] {
            let RangePlan::Partial(slices) = plan_range(10, first, last) else {
                panic!("no range")
            };
            let mut reader = core
                .range("a1", Rendition::Original, 10, slices, Class::Opened)
                .await
                .unwrap();
            assert_eq!(read_all(&mut reader).await.unwrap(), want);
        }
    }

    #[tokio::test]
    async fn an_image_is_never_a_video() {
        let m = photo(serde_json::json!({"originalId": "o", "mimeType": "video/mp4"}));
        let (_server, core, _dir) =
            library(m, true, vec![("o", sealed(b"0123456789"), 0)], 1).await;
        let err = core
            .image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::NotFound), "{err}");
    }

    #[tokio::test]
    async fn a_range_planned_on_another_size_is_refused() {
        let one = photo(serde_json::json!({"originalId": "o"}));
        let (_server, core, _dir) =
            library(one, true, vec![("o", sealed(b"0123456789"), 0)], 1).await;
        let RangePlan::Partial(slices) = plan_range(11, 0, 10) else {
            panic!("no range")
        };
        let err = core
            .range("a1", Rendition::Original, 11, slices, Class::Opened)
            .await
            .err()
            .unwrap();
        assert!(
            matches!(err, CoreError::Corrupt(_)),
            "the file changed since its layout: {err}"
        );
    }

    #[tokio::test]
    async fn an_older_upload_without_a_size_is_measured() {
        let m = photo(serde_json::json!({"originalId": "o", "fileSize": 0}));
        let (_server, core, _dir) =
            library(m, true, vec![("o", sealed(b"0123456789"), 2)], 1).await;
        let layout = core.layout("a1", Rendition::Original).await.unwrap();
        assert_eq!((layout.size, layout.parts), (10, 1));
        let RangePlan::Partial(slices) = plan_range(layout.size, 2, 4) else {
            panic!("no range")
        };
        let mut reader = core
            .range("a1", Rendition::Original, 10, slices, Class::Opened)
            .await
            .unwrap();
        assert_eq!(read_all(&mut reader).await.unwrap(), b"234");
    }

    #[test]
    fn reads_go_on_after_the_callers_runtime_is_gone() {
        // The bridge calls from its own executor: the scheduler must live on
        // the core's runtime, not on whichever one first asked for a picture.
        let first = tokio::runtime::Runtime::new().unwrap();
        let m = photo(serde_json::json!({"thumbId": "t", "previewId": "p"}));
        let files = vec![("t", sealed(b"jpeg"), 1), ("p", sealed(b"preview"), 1)];
        let (_server, core, _dir) = first.block_on(library(m, true, files, 1));
        first
            .block_on(core.image("a1", Rendition::Thumbnail, Class::Visible))
            .unwrap();
        let second = tokio::runtime::Runtime::new().unwrap();
        drop(first);
        let bytes = second
            .block_on(core.image("a1", Rendition::Preview, Class::Opened))
            .unwrap();
        assert_eq!(&bytes.bytes[..], b"preview");
    }

    #[tokio::test]
    async fn signing_out_stops_reads_and_empties_the_media_cache() {
        let m = photo(serde_json::json!({"thumbId": "t", "originalId": "o"}));
        let files = vec![("t", sealed(b"jpeg"), 1), ("o", sealed(b"0123456789"), 0)];
        let (_server, core, dir) = library(m, true, files, 1).await;
        core.image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap();
        let RangePlan::Partial(slices) = plan_range(10, 0, 9) else {
            panic!("no range")
        };
        let mut reader = core
            .range("a1", Rendition::Original, 10, slices, Class::Opened)
            .await
            .unwrap();
        core.sign_out().unwrap();
        assert!(matches!(
            read_all(&mut reader).await,
            Err(CoreError::SignedOut)
        ));
        let err = core
            .image("a1", Rendition::Thumbnail, Class::Visible)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::SignedOut), "{err}");
        let media = dir.path().join("cache").join("media");
        assert!(std::fs::read_dir(media).map_or(true, |mut d| d.next().is_none()));
    }

    #[tokio::test]
    async fn a_panicking_task_never_reports_its_message() {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::start(config_in(&dir)).unwrap();
        let err = core
            .run(async { panic!("reply from https://api.telegram.org/bot123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw/x") })
            .await
            .unwrap_err()
            .to_string();
        assert!(!err.contains("AAHdq") && !err.contains("telegram"), "{err}");
    }

    #[tokio::test]
    async fn the_first_upload_stores_a_master_by_set_if_empty_and_a_replaced_one_is_refused() {
        use wiremock::matchers::{method, path};
        use wiremock::{Mock, ResponseTemplate};
        let (server, core, dir) = library(serde_json::json!({}), true, vec![], 0).await;
        let empty = serde_json::json!({"kdf": null, "masterKeyWrap": null, "version": 0});
        Mock::given(method("GET"))
            .and(path("/api/v2/library"))
            .respond_with(ResponseTemplate::new(200).set_body_json(&empty))
            .up_to_n_times(2) // the opening's read, then ensure_master's
            .mount(&server)
            .await;
        // another device stored its master first: the worker answers with that one
        let (winner, kdf, blob) = crate::keys::test_library(PASSWORD);
        Mock::given(method("PUT"))
            .and(path("/api/v2/library"))
            .and(|req: &wiremock::Request| {
                let body: serde_json::Value = serde_json::from_slice(&req.body).unwrap_or_default();
                body["kdf"].is_string() && body["masterKeyWrap"].is_string() && body.get("ifVersion").is_none()
            })
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"kdf": kdf, "masterKeyWrap": blob, "version": 1, "created": false})),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/api/v2/library"))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                serde_json::json!({"kdf": kdf, "masterKeyWrap": blob, "version": 1}),
            ))
            .up_to_n_times(1) // the check against the row as stored, once the master is open
            .mount(&server)
            .await;
        let opened = core.master_for_upload().await.unwrap();
        assert_eq!(
            opened.bytes(),
            winner.bytes(),
            "the stored master, never our own"
        );
        let index = core.index().unwrap();
        assert_eq!(index.meta(MASTER_PIN).unwrap(), Some(winner.id()));
        index
            .replace_month(
                "2026-08-01T00:00:00.000Z",
                &[Row {
                    id: "a1".into(),
                    ..Row::default()
                }],
            )
            .unwrap();
        // the row later names another master (a reset row): uploads stop, reads still open it
        let (other, kdf2, blob2) = crate::keys::test_library(PASSWORD);
        Mock::given(method("GET"))
            .and(path("/api/v2/library"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"kdf": kdf2, "masterKeyWrap": blob2})),
            )
            .mount(&server)
            .await;
        let session = core.worker().unwrap().session().clone();
        drop(core);
        let mut config = config_in(&dir);
        config.telegram_api = server.uri();
        let core = Core::start(config).unwrap();
        core.restore(session).unwrap();
        assert!(matches!(
            core.master_for_upload().await,
            Err(CoreError::Corrupt(_))
        ));
        assert_eq!(core.master().await.unwrap().bytes(), other.bytes());
        // the master a read opened and now holds is refused for uploads all the same
        assert!(matches!(
            core.master_for_upload().await,
            Err(CoreError::Corrupt(_))
        ));
        assert_eq!(
            core.index().unwrap().meta(MASTER_PIN).unwrap(),
            Some(winner.id()),
            "a read never moves the pin"
        );
    }
}
