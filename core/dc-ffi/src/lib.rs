//! What the native apps call (Swift on iOS, Kotlin on Android), made with
//! UniFFI. Deliberately thin: the logic lives in dc-core (SPEC D26).

use std::sync::Arc;

uniffi::setup_scaffolding!();

/// An error the app can show. The kind lets the app say it in the user's
/// language; `Failed` carries the core's own words (never a token or a URL).
#[derive(Debug, uniffi::Error)]
#[uniffi(flat_error)]
pub enum CoreError {
    WrongCredentials,
    NotProvisioned,
    BadAddress,
    Network,
    SignedOut,
    Failed(String),
}

impl std::fmt::Display for CoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let words = match self {
            Self::WrongCredentials => dc_core::CoreError::WrongCredentials.to_string(),
            Self::NotProvisioned => dc_core::CoreError::NotProvisioned.to_string(),
            Self::BadAddress => dc_core::CoreError::BadAddress.to_string(),
            Self::Network => "network problem".to_owned(),
            Self::SignedOut => dc_core::CoreError::SignedOut.to_string(),
            Self::Failed(message) => message.clone(),
        };
        f.write_str(&words)
    }
}

impl From<dc_core::CoreError> for CoreError {
    fn from(e: dc_core::CoreError) -> Self {
        match e {
            dc_core::CoreError::WrongCredentials => Self::WrongCredentials,
            dc_core::CoreError::NotProvisioned => Self::NotProvisioned,
            dc_core::CoreError::BadAddress => Self::BadAddress,
            dc_core::CoreError::Network(_) => Self::Network,
            dc_core::CoreError::SignedOut => Self::SignedOut,
            other => Self::Failed(other.to_string()),
        }
    }
}

/// What a sign-in gives the app. HomeRoll's own client needs the worker's
/// address and the session token until the core serves everything (I5–I8);
/// the storage credentials stay in the core (SPEC D21).
#[derive(uniffi::Record)]
pub struct SignedIn {
    pub worker_url: String,
    pub token: String,
    pub user_id: String,
    pub email: String,
    pub name: String,
}

/// The core's local media server: where the app reads every picture and
/// video, `http://127.0.0.1:<port>/<secret>` — the grid's thumbnails on one
/// listener, what the user opened on the other (SPEC D17).
#[derive(uniffi::Record)]
pub struct MediaAddresses {
    pub grid_base: String,
    pub viewer_base: String,
}

/// A month of the library as the worker lists it (K2).
#[derive(uniffi::Record)]
pub struct LibraryMonth {
    /// The worker's bucket id, e.g. "2026-08-01T00:00:00.000Z".
    pub bucket: String,
    pub count: u32,
}

/// One asset of a month, from the library index on the phone: what the grid needs (K2).
#[derive(uniffi::Record)]
pub struct LibraryAsset {
    pub id: String,
    pub is_image: bool,
    pub is_favorite: bool,
    /// UTC as the worker sends it (without the "Z"); add `local_offset_hours` for the wall clock.
    pub file_created_at: String,
    pub local_offset_hours: Option<f64>,
    pub ratio: Option<f64>,
    pub duration_ms: Option<i64>,
    pub live_photo_video_id: Option<String>,
    pub city: Option<String>,
    pub country: Option<String>,
    pub thumbhash: Option<String>,
    pub created_at: Option<String>,
    pub owner_id: Option<String>,
    /// "timeline", or "archive" for hidden items.
    pub visibility: Option<String>,
}

/// What a library sync changed: the months it fetched again (reload those), and months whose answer did not
/// add up (their previous rows stay).
#[derive(uniffi::Record)]
pub struct LibrarySynced {
    pub fetched: Vec<String>,
    pub refused: Vec<String>,
}

/// Receives the core's log lines (bot tokens scrubbed; the core logs no URL
/// or secret of its own).
#[uniffi::export(with_foreign)]
pub trait LogSink: Send + Sync {
    fn line(&self, line: String);
}

/// Where the core keeps an opened master key between launches: the app's
/// Keychain, this device only (K4). `None` erases.
/// A batch's progress, for the app's backup status (D49): bytes sent of the batch's total, both sealed sizes.
#[uniffi::export(with_foreign)]
pub trait BackupProgress: Send + Sync {
    fn sent(&self, sent_bytes: u64, total_bytes: u64);
}

#[uniffi::export(with_foreign)]
pub trait SecretStore: Send + Sync {
    fn get(&self, name: String) -> Option<Vec<u8>>;
    fn set(&self, name: String, value: Option<Vec<u8>>);
}

/// The core's side of `SecretStore`.
struct Secrets(Arc<dyn SecretStore>);

impl dc_core::keys::KeyStore for Secrets {
    fn get(&self, name: &str) -> Option<Vec<u8>> {
        self.0.get(name.to_owned())
    }
    fn set(&self, name: &str, value: Option<&[u8]>) {
        self.0.set(name.to_owned(), value.map(<[u8]>::to_vec));
    }
}

/// The core's version, shown in the app so a build can be traced.
#[uniffi::export]
pub fn core_version() -> String {
    dc_core::version().to_owned()
}

/// Sends the core's log lines to `sink`. Call once, before the first `Core`.
/// False when a logger was already installed in this process.
#[uniffi::export]
pub fn set_log_sink(sink: Arc<dyn LogSink>) -> bool {
    dc_core::logging::install(Some(Box::new(move |line: &str| sink.line(line.to_owned()))))
}

/// One photo or video to back up in v2 (K5b): the original's file, the
/// pictures the app made of it, and its metadata.
#[derive(uniffi::Record)]
pub struct BackupItem {
    pub path: String,
    pub file_name: String,
    pub mime: String,
    pub file_created_at: String,
    pub date_time_original: Option<String>,
    pub time_zone: Option<String>,
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u64>,
    /// A Live Photo's still: the index of its video, earlier in the batch.
    pub live_photo_video: Option<u32>,
    pub favorite: bool,
    pub device_asset_id: String,
    pub device_id: String,
    pub thumbhash: Option<String>,
    /// The worker's EXIF shape, as JSON.
    pub exif_json: Option<String>,
    pub latitude: Option<f64>,
    pub longitude: Option<f64>,
    pub preview: Vec<u8>,
    pub thumbnail: Vec<u8>,
    pub micro: Vec<u8>,
}

/// One item's result: its index in the batch, and the photo's id (or the
/// worker's words when it was refused).
#[derive(uniffi::Record)]
pub struct BackupResult {
    pub index: u32,
    pub value: String,
}

#[derive(uniffi::Record)]
pub struct BackupOutcome {
    pub created: Vec<BackupResult>,
    /// The library had these already, under these ids.
    pub duplicates: Vec<BackupResult>,
    pub failed: Vec<BackupResult>,
    /// The daily cap (D46) is reached: nothing was done.
    pub capped: bool,
}

#[derive(uniffi::Enum)]
pub enum CapBand {
    Green,
    Yellow,
    Red,
}

/// What a daily cap costs against the free plan's writes (D46's bar).
#[derive(uniffi::Record)]
pub struct CapEstimate {
    pub writes: u64,
    pub limit: u64,
    pub band: CapBand,
}

/// A picture's ThumbHash from at most 100 × 100 RGBA pixels, in base64;
/// `None` for a size it does not take (K5b.4).
#[uniffi::export]
pub fn thumbhash(width: u32, height: u32, rgba: Vec<u8>) -> Option<String> {
    dc_core::thumbhash::encode(width as usize, height as usize, &rgba)
}

/// The bar under the daily cap setting: the numbers live in the core alone.
#[uniffi::export]
pub fn backup_estimate(photos_per_day: u32) -> CapEstimate {
    let e = dc_core::batch::estimate(photos_per_day);
    CapEstimate {
        writes: e.writes,
        limit: e.limit,
        band: match e.band {
            dc_core::batch::Band::Green => CapBand::Green,
            dc_core::batch::Band::Yellow => CapBand::Yellow,
            dc_core::batch::Band::Red => CapBand::Red,
        },
    }
}

/// One per app process.
#[derive(uniffi::Object)]
pub struct Core {
    inner: Arc<dc_core::Core>,
}

#[uniffi::export]
impl Core {
    /// Starts the core with its folders: `data_dir` for what must survive
    /// (the upload journal), `cache_dir` for what may go (pictures).
    #[uniffi::constructor]
    pub fn new(data_dir: String, cache_dir: String) -> Result<Arc<Self>, CoreError> {
        let config = dc_core::CoreConfig::new(data_dir.into(), cache_dir.into());
        Ok(Arc::new(Self {
            inner: Arc::new(dc_core::Core::start(config)?),
        }))
    }

    /// Anonymous usage data (D52, `docs/plan/INSIGHTS.md`): what the app is, said once at launch.
    pub fn insights_start(&self, app: String, version: String, os: String, device: String) {
        let insights = self.inner.insights();
        insights.set_header(dc_core::insights::Header::new(&app, &version, &os, &device));
    }

    /// Queues an event if its name, screen and code are on the contract's lists; anything else is dropped.
    pub fn insights_record(
        &self,
        name: String,
        screen: Option<String>,
        code: Option<String>,
        value: Option<f64>,
    ) {
        self.inner
            .insights()
            .record(&name, screen.as_deref(), code.as_deref(), value);
    }

    /// The Settings switch: off drops the queue and records nothing more.
    pub fn insights_set_enabled(&self, on: bool) {
        self.inner.insights().set_enabled(on);
    }

    /// The central worker's https address; none: events are only queued.
    pub fn insights_set_endpoint(&self, url: Option<String>) {
        self.inner.insights().set_endpoint(url.as_deref());
    }

    /// At sign-out: a new install id.
    pub fn insights_reset_install(&self) {
        self.inner.insights().reset_install();
    }

    /// Writes the queue to disk (the app going to the background).
    pub fn insights_persist(&self) {
        self.inner.insights().persist();
    }

    /// The backup's tidy-up (`Core::tidy_lost_sends`): after a run, at night; it gives way to a batch.
    pub async fn backup_tidy(&self) -> Result<u32, CoreError> {
        Ok(u32::try_from(self.inner.tidy_lost_sends().await?).unwrap_or(u32::MAX))
    }

    /// Stops a tidy-up under way at its next message (iOS ending the night task).
    pub fn backup_tidy_stop(&self) {
        self.inner.stop_tidy();
    }

    /// Sends one batch if one is due; how many events left the queue.
    pub async fn insights_flush(&self) -> u32 {
        u32::try_from(self.inner.flush_insights().await).unwrap_or(u32::MAX)
    }

    /// Signs in with the one form (SPEC D8): the hosted address, however
    /// typed, is the hosted service; any other address a self-hosted server.
    pub async fn sign_in(
        &self,
        address: String,
        email: String,
        password: String,
    ) -> Result<SignedIn, CoreError> {
        let deployment = dc_core::session::deployment_of(&address)?;
        let session = self
            .inner
            .sign_in(&address, deployment, &email, &password)
            .await?;
        Ok(SignedIn {
            worker_url: session.worker_url,
            token: session.token.expose().clone(),
            user_id: session.user_id,
            email: session.email,
            name: session.name,
        })
    }

    /// Resumes a session the app kept in the Keychain, without the password.
    pub fn restore(&self, session: SignedIn) -> Result<(), CoreError> {
        self.inner.restore(dc_core::session::Session {
            worker_url: session.worker_url,
            token: dc_core::Secret::new(session.token),
            user_id: session.user_id,
            email: session.email,
            name: session.name,
        })?;
        Ok(())
    }

    /// Forgets the session and empties what the core kept for it.
    pub fn sign_out(&self) -> Result<(), CoreError> {
        self.inner.sign_out()?;
        Ok(())
    }

    /// Readies what the first pictures of a launch need (settings, packs, a connection to Telegram); call it
    /// as soon as a session is restored or signed in. Best effort.
    pub async fn warm(&self) {
        self.inner.warm().await;
    }

    /// Whether this account's worker takes v2 uploads; the app backs up in v1 otherwise.
    pub async fn v2_uploads(&self) -> bool {
        self.inner.v2_uploads().await
    }

    /// Backs up 1 to 10 photos in v2 (K5b), in the foreground. Calling again
    /// with the same items resumes from the core's journal.
    pub async fn backup_batch(
        &self,
        items: Vec<BackupItem>,
        daily_cap: Option<u32>,
        progress: Option<Arc<dyn BackupProgress>>,
    ) -> Result<BackupOutcome, CoreError> {
        let mut batch = Vec::with_capacity(items.len());
        for i in items {
            let exif = match i.exif_json {
                Some(text) => Some(
                    serde_json::from_str(&text)
                        .map_err(|_| CoreError::Failed("the EXIF given is not JSON".to_owned()))?,
                ),
                None => None,
            };
            batch.push(dc_core::batch::BatchItem {
                path: i.path.into(),
                file_name: i.file_name,
                mime: i.mime,
                file_created_at: i.file_created_at,
                date_time_original: i.date_time_original,
                time_zone: i.time_zone,
                width: i.width,
                height: i.height,
                duration_ms: i.duration_ms,
                live_photo_video: i.live_photo_video.map(|v| v as usize),
                favorite: i.favorite,
                device_asset_id: i.device_asset_id,
                device_id: i.device_id,
                thumbhash: i.thumbhash,
                exif,
                latitude: i.latitude,
                longitude: i.longitude,
                preview: i.preview,
                thumbnail: i.thumbnail,
                micro: i.micro,
            });
        }
        let progress = progress.map(|p| -> dc_core::batch::Progress {
            Arc::new(move |sent, total| p.sent(sent, total))
        });
        let outcome = self
            .inner
            .backup_batch_with(batch, daily_cap, progress)
            .await?;
        let list = |v: Vec<(usize, String)>| {
            v.into_iter()
                .map(|(index, value)| BackupResult {
                    index: u32::try_from(index).unwrap_or(u32::MAX),
                    value,
                })
                .collect()
        };
        Ok(BackupOutcome {
            created: list(outcome.created),
            duplicates: list(outcome.duplicates),
            failed: list(outcome.failed),
            capped: outcome.capped,
        })
    }

    /// Brings the library index up to date with the worker; the grid reads `months` and `month` meanwhile.
    pub async fn sync_library(&self) -> Result<LibrarySynced, CoreError> {
        let synced = self.inner.sync_library().await?;
        Ok(LibrarySynced {
            fetched: synced.fetched,
            refused: synced.refused,
        })
    }

    /// The library's months, newest first, from the phone: no network, instant.
    pub fn months(&self) -> Result<Vec<LibraryMonth>, CoreError> {
        Ok(self
            .inner
            .months()?
            .into_iter()
            .map(|m| LibraryMonth {
                bucket: m.bucket,
                count: m.count,
            })
            .collect())
    }

    /// The app changed something in this month (a favourite, a delete): the next sync fetches it again.
    pub fn month_changed(&self, bucket: String) -> Result<(), CoreError> {
        Ok(self.inner.month_changed(&bucket)?)
    }

    /// The app took an asset out of the timeline (hidden, deleted): gone from the index at once, so a launch
    /// before the next sync never shows it again.
    pub fn asset_removed(&self, asset_id: String) -> Result<(), CoreError> {
        Ok(self.inner.asset_removed(&asset_id)?)
    }

    /// Where opened master keys are kept between launches (the Keychain). Set
    /// once, right after starting the core.
    pub fn set_secret_store(&self, store: Arc<dyn SecretStore>) {
        self.inner.set_key_store(Arc::new(Secrets(store)));
    }

    /// Whether a video plays from the core's media server (a v2 video, K4.4)
    /// or from the worker (every v1 video, for good: D38). From the phone only.
    pub fn video_from_core(&self, asset_id: String) -> bool {
        self.inner.video_from_core(&asset_id)
    }

    /// One month's assets in the order the worker sent them, from the phone: no network.
    pub fn month(&self, bucket: String) -> Result<Vec<LibraryAsset>, CoreError> {
        Ok(self
            .inner
            .month(&bucket)?
            .into_iter()
            .map(|r| LibraryAsset {
                id: r.id,
                is_image: r.is_image,
                is_favorite: r.is_favorite,
                file_created_at: r.file_created_at,
                local_offset_hours: r.local_offset_hours,
                ratio: r.ratio,
                duration_ms: r.duration_ms,
                live_photo_video_id: r.live_photo_video_id,
                city: r.city,
                country: r.country,
                thumbhash: r.thumbhash,
                created_at: r.created_at,
                owner_id: r.owner_id,
                visibility: r.visibility,
            })
            .collect())
    }

    /// The local media server's addresses. Call at start and on every
    /// resume: a listener the phone closed opens again on a new port. May
    /// take ~2 s per listener — never on the main thread.
    pub fn media_server(&self) -> Result<MediaAddresses, CoreError> {
        let server = self.inner.media_server()?;
        Ok(MediaAddresses {
            grid_base: server.grid_base,
            viewer_base: server.viewer_base,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn core() -> (Arc<Core>, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data").to_string_lossy().into_owned();
        let cache = dir.path().join("cache").to_string_lossy().into_owned();
        (Core::new(data, cache).unwrap(), dir)
    }

    #[test]
    fn the_version_is_the_cores() {
        assert_eq!(core_version(), dc_core::version());
    }

    #[test]
    fn errors_carry_their_kind_and_the_cores_words() {
        let e: CoreError = dc_core::CoreError::WrongCredentials.into();
        assert!(matches!(e, CoreError::WrongCredentials));
        assert_eq!(e.to_string(), "wrong email or password");
        let e: CoreError = dc_core::CoreError::Network("the server answered 502".into()).into();
        assert!(matches!(e, CoreError::Network));
        let e: CoreError = dc_core::CoreError::NotFound.into();
        assert_eq!(e.to_string(), "not found");
    }

    #[test]
    fn a_stored_session_with_a_bad_address_is_refused() {
        let (core, _dir) = core();
        let refused = core.restore(SignedIn {
            worker_url: "not a url".into(),
            token: "t".into(),
            user_id: "u".into(),
            email: "e".into(),
            name: "n".into(),
        });
        assert!(refused.is_err());
    }

    #[test]
    fn the_library_needs_a_session() {
        let (core, _dir) = core();
        assert!(matches!(core.months(), Err(CoreError::SignedOut)));
        assert!(matches!(
            core.month("2026-08-01T00:00:00.000Z".into()),
            Err(CoreError::SignedOut)
        ));
    }

    #[test]
    fn the_media_server_answers_and_sign_out_without_a_session_is_fine() {
        let (core, _dir) = core();
        let media = core.media_server().unwrap();
        assert!(media.grid_base.starts_with("http://127.0.0.1:"));
        assert_ne!(media.grid_base, media.viewer_base);
        assert!(core.sign_out().is_ok());
    }
}
