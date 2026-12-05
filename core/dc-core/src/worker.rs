//! The user's worker: the metadata routes the core calls (RESEARCH §11).
//! Every call carries the session token; no file bytes go through here.

use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer, Serialize};

use crate::session::Session;
use crate::{CoreError, Secret, crypto};

pub struct Worker {
    http: reqwest::Client,
    session: Session,
}

impl Worker {
    pub fn new(http: reqwest::Client, session: Session) -> Self {
        Self { http, session }
    }

    pub fn session(&self) -> &Session {
        &self.session
    }

    async fn get<T: DeserializeOwned>(&self, path: &str, cap: usize) -> Result<T, CoreError> {
        let reply = self
            .http
            .get(format!("{}{path}", self.session.worker_url))
            .bearer_auth(self.session.token.expose())
            .send()
            .await?;
        read_json(reply, cap).await
    }

    /// Which contract v2 routes this worker serves. An old worker's `{}` (or a
    /// 404) is none of them.
    pub async fn capabilities(&self) -> Result<Capabilities, CoreError> {
        #[derive(Deserialize)]
        struct Answer {
            #[serde(default, deserialize_with = "lenient_number")]
            changes: Option<f64>,
            #[serde(default, deserialize_with = "lenient_number")]
            library: Option<f64>,
            #[serde(default, deserialize_with = "lenient_number")]
            assets: Option<f64>,
            #[serde(default, deserialize_with = "lenient_number")]
            packs: Option<f64>,
        }
        let a: Answer = match self.get("/api/v2/capabilities", JSON_CAP).await {
            Err(CoreError::NotFound) => return Ok(Capabilities::default()),
            other => other?,
        };
        let has = |v: Option<f64>| v.unwrap_or(0.0) >= 1.0;
        Ok(Capabilities {
            changes: has(a.changes),
            library: has(a.library),
            assets: has(a.assets),
            packs: has(a.packs),
        })
    }

    /// One page of the change feed after `cursor` (none: a first sync).
    pub async fn changes(&self, cursor: Option<&str>) -> Result<ChangesPage, CoreError> {
        let mut query = vec![("limit", "500")];
        if let Some(c) = cursor {
            query.push(("cursor", c));
        }
        let url = reqwest::Url::parse_with_params(
            &format!("{}/api/v2/changes", self.session.worker_url),
            query,
        )
        .map_err(|_| CoreError::BadAddress)?;
        let reply = self
            .http
            .get(url)
            .bearer_auth(self.session.token.expose())
            .send()
            .await?;
        // a real page is at most 256 KB, plus one row of up to 2 MB (a pack's entry list): never a 32 MiB tree
        match read_json(reply, CHANGES_CAP).await {
            // a worker without D1 advertises the feed but cannot serve it
            Err(CoreError::Server(text)) if text.starts_with("501") => Err(CoreError::NotFound),
            other => other,
        }
    }

    /// The library row's `kdf` and `masterKeyWrap` (WORKER_V2 §5). `NotFound`
    /// from a worker without contract v2.
    pub async fn library_keys(&self) -> Result<LibraryKeys, CoreError> {
        self.get("/api/v2/library", JSON_CAP).await
    }

    /// Creates up to 10 v2 photos and their pack in one request (R10's bulk
    /// create). A retry of the same request answers `duplicateOf` each photo's
    /// own id.
    pub async fn create_assets(
        &self,
        items: &[NewAsset],
        pack: Option<&NewPack>,
    ) -> Result<Created, CoreError> {
        let reply = self
            .http
            .post(format!("{}/api/v2/assets", self.session.worker_url))
            .bearer_auth(self.session.token.expose())
            .json(&serde_json::json!({ "items": items, "pack": pack }))
            .send()
            .await?;
        read_json(reply, JSON_CAP).await
    }

    /// Stores the library's `kdf` and `masterKeyWrap` only if none are stored
    /// (R10's set-if-empty), and answers with what is stored afterwards: ours,
    /// or another device's that was first.
    pub async fn put_library_if_empty(
        &self,
        kdf: &str,
        master_key_wrap: &str,
    ) -> Result<LibraryKeys, CoreError> {
        let reply = self
            .http
            .put(format!("{}/api/v2/library", self.session.worker_url))
            .bearer_auth(self.session.token.expose())
            .json(&serde_json::json!({ "kdf": kdf, "masterKeyWrap": master_key_wrap }))
            .send()
            .await?;
        read_json(reply, JSON_CAP).await
    }

    /// The bot and channel; `NotProvisioned` when either is missing.
    pub async fn telegram_config(&self) -> Result<TelegramConfig, CoreError> {
        let raw: RawTelegramConfig = self.get("/api/server/telegram-config", JSON_CAP).await?;
        match (
            raw.bot_token.filter(|t| !t.expose().is_empty()),
            raw.channel_id.filter(|c| !c.is_empty()),
        ) {
            (Some(bot_token), Some(channel_id)) => Ok(TelegramConfig {
                bot_token,
                channel_id,
            }),
            _ => Err(CoreError::NotProvisioned),
        }
    }

    pub async fn zke_config(&self) -> Result<ZkeConfig, CoreError> {
        self.get("/api/server/zke-config", JSON_CAP).await
    }

    /// The Photos key, or `None` when the library is not encrypted.
    pub async fn photos_key(&self) -> Result<Option<crypto::Key>, CoreError> {
        Ok(self.encryption().await?.1)
    }

    /// Whether encryption is on, and the Photos key when it can be made — on
    /// without a key means the settings are unfinished (nothing may upload).
    pub async fn encryption(&self) -> Result<(bool, Option<crypto::Key>), CoreError> {
        key_from(self.zke_config().await?).await
    }

    /// Registers an asset whose bytes the phone sent to Telegram itself
    /// (`clientUpload`, D23): metadata only. Its id.
    pub async fn create_asset(
        &self,
        fields: Vec<(&'static str, String)>,
    ) -> Result<String, CoreError> {
        #[derive(Deserialize)]
        struct Created {
            id: String,
        }
        let form = fields
            .into_iter()
            .fold(reqwest::multipart::Form::new(), |form, (name, value)| {
                form.text(name, value)
            });
        let reply = self
            .http
            .post(format!("{}/api/assets", self.session.worker_url))
            .bearer_auth(self.session.token.expose())
            .multipart(form)
            .send()
            .await?;
        Ok(read_json::<Created>(reply, JSON_CAP).await?.id)
    }

    /// The timeline as the app shows it: the month list (`bucket` none) or one month's columns.
    /// The timeline as the app shows it: the month list (`bucket` none) or one month's columns, decoded straight
    /// into `T` (an answer that is not that shape is `Server`).
    pub async fn timeline<T: DeserializeOwned>(
        &self,
        bucket: Option<&str>,
    ) -> Result<T, CoreError> {
        let mut query = vec![
            ("visibility", "timeline"),
            ("withStacked", "true"),
            ("withPartners", "true"),
        ];
        let path = match bucket {
            Some(b) => {
                query.push(("timeBucket", b));
                "bucket"
            }
            None => "buckets",
        };
        let url = reqwest::Url::parse_with_params(
            &format!("{}/api/timeline/{path}", self.session.worker_url),
            query,
        )
        .map_err(|_| CoreError::BadAddress)?;
        let reply = self
            .http
            .get(url)
            .bearer_auth(self.session.token.expose())
            .send()
            .await?;
        read_json(reply, TIMELINE_CAP).await
    }

    pub async fn manifest(&self, asset_id: &str) -> Result<AssetManifest, CoreError> {
        if !valid_asset_id(asset_id) {
            return Err(CoreError::BadAddress);
        }
        self.get(&format!("/api/assets/{asset_id}/dc-manifest"), MANIFEST_CAP)
            .await
    }

    /// `items` are `(client id, SHA-1)`; the worker compares checksums as text.
    pub async fn bulk_upload_check(
        &self,
        items: &[(String, String)],
    ) -> Result<Vec<UploadCheck>, CoreError> {
        let assets: Vec<_> = items
            .iter()
            .map(|(id, checksum)| serde_json::json!({"id": id, "checksum": checksum}))
            .collect();
        let reply = self
            .http
            .post(format!(
                "{}/api/assets/bulk-upload-check",
                self.session.worker_url
            ))
            .bearer_auth(self.session.token.expose())
            .json(&serde_json::json!({ "assets": assets }))
            .send()
            .await?;
        Ok(read_json::<BulkCheckReply>(reply, JSON_CAP).await?.results)
    }

    /// Up to 500 manifests in one call (`POST /api/assets/dc-manifests`, Linux R8). Ids the worker does not
    /// have (deleted, another owner's) are left out. `NotFound` from a worker not yet updated.
    pub async fn manifests(
        &self,
        ids: &[String],
    ) -> Result<Vec<(String, AssetManifest)>, CoreError> {
        #[derive(Deserialize)]
        struct Entry {
            id: String,
            #[serde(flatten)]
            manifest: AssetManifest,
        }
        #[derive(Deserialize)]
        struct Reply {
            manifests: Vec<serde_json::Value>,
        }
        let reply = self
            .http
            .post(format!(
                "{}/api/assets/dc-manifests",
                self.session.worker_url
            ))
            .bearer_auth(self.session.token.expose())
            .json(&serde_json::json!({ "ids": ids }))
            .send()
            .await?;
        // a normal month is ~150 KB; 500 long videos with playback copies can reach 10-20 MB (Linux)
        let reply: Reply = read_json(reply, TIMELINE_CAP).await?;
        // The single route's limits hold per entry: none over MANIFEST_CAP, only ids asked for, each once.
        let mut wanted: std::collections::HashSet<&str> = ids.iter().map(String::as_str).collect();
        let mut out = Vec::new();
        for value in reply.manifests {
            if value.to_string().len() > MANIFEST_CAP {
                continue;
            }
            let Ok(entry) = serde_json::from_value::<Entry>(value) else {
                continue;
            };
            if wanted.remove(entry.id.as_str()) {
                out.push((entry.id, entry.manifest));
            }
        }
        Ok(out)
    }
}

/// An asset id as the worker makes them (UUID-like): 1–64 of `0-9 a-f -`. Anything else never reaches a URL or the index.
pub(crate) fn valid_asset_id(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b) || b == b'-')
}

/// What a library's encryption settings give: on or off, and the key —
/// derived off the async threads (PBKDF2 is slow on purpose).
pub(crate) async fn key_from(zke: ZkeConfig) -> Result<(bool, Option<crypto::Key>), CoreError> {
    // The D1 worker sends "" for missing settings; the web treats that as no key too.
    let password = zke.password.filter(|p| !p.expose().is_empty());
    let salt = zke.salt.filter(|s| !s.is_empty());
    let (true, Some(password), Some(salt)) = (zke.enabled, password, salt) else {
        return Ok((zke.enabled, None));
    };
    // PBKDF2 is slow on purpose: keep it off the async threads.
    let key = tokio::task::spawn_blocking(move || crypto::derive_key(password.expose(), &salt))
        .await
        .map_err(|e| CoreError::Internal(format!("key derivation stopped: {e}")))?
        .map_err(|e| CoreError::Server(format!("unusable encryption settings: {e}")))?;
    Ok((true, Some(key)))
}

/// Tells whether the settings changed without keeping them (memory only).
pub(crate) fn settings_digest(zke: &ZkeConfig) -> String {
    use sha2::Digest;
    let password = zke
        .password
        .as_ref()
        .map(|p| p.expose().as_str())
        .unwrap_or_default();
    let digest = sha2::Sha256::new()
        .chain_update([u8::from(zke.enabled)])
        .chain_update(password.as_bytes())
        .chain_update(b"\0")
        .chain_update(zke.salt.as_deref().unwrap_or_default().as_bytes())
        .finalize();
    crate::disk_cache::hex(&digest)
}

use crate::http::JSON_CAP;

/// Manifests are kept in memory (up to 4,096): 1 MiB each at most. A part
/// entry is about 100 bytes, so that is ~9,500 parts — some 180 GB.
pub(crate) const MANIFEST_CAP: usize = 1024 * 1024;
/// A month of 50,000 items is ~10 MB of columns.
const TIMELINE_CAP: usize = 32 * 1024 * 1024;
/// One change-feed page: under 256 KB, or one row alone (a pack's entries, up to 1 MB). K5a Gate 3: 31 MiB
/// of tiny rows decoded to 1.3 GB.
const CHANGES_CAP: usize = 2 * 1024 * 1024;
/// Items one list of a page may hold (a real page has at most 500 rows); counted while reading.
pub const PAGE_LIST_CAP: usize = 2000;

/// A worker reply as `T`: `401` → `SignedOut`, `404` → `NotFound`, any other
/// failure → `Server` with the reply's own `message`, scrubbed and short.
pub(crate) async fn read_json<T: DeserializeOwned>(
    mut reply: reqwest::Response,
    cap: usize,
) -> Result<T, CoreError> {
    match reply.status() {
        s if s.is_success() => {
            let body = crate::http::body(&mut reply, cap).await?;
            serde_json::from_slice(&body)
                .map_err(|_| CoreError::Server("unexpected reply from the server".to_owned()))
        }
        reqwest::StatusCode::UNAUTHORIZED => Err(CoreError::SignedOut),
        reqwest::StatusCode::NOT_FOUND => Err(CoreError::NotFound),
        status => {
            let body = crate::http::body(&mut reply, crate::http::JSON_CAP)
                .await
                .ok();
            let body: Option<serde_json::Value> =
                body.and_then(|b| serde_json::from_slice(&b).ok());
            let message = body
                .as_ref()
                .and_then(|v| v.get("message"))
                .and_then(|m| m.as_str())
                .unwrap_or_default();
            let text = crate::error::clean(&format!("{} {message}", status.as_u16()));
            Err(CoreError::Server(text))
        }
    }
}

#[derive(Debug, Clone)]
pub struct TelegramConfig {
    pub bot_token: Secret<String>,
    pub channel_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawTelegramConfig {
    #[serde(default, deserialize_with = "crate::secret::deserialize_option")]
    bot_token: Option<Secret<String>>,
    #[serde(default, deserialize_with = "optional_string_or_number")]
    channel_id: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ZkeConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default, deserialize_with = "crate::secret::deserialize_option")]
    pub password: Option<Secret<String>>,
    #[serde(default)]
    pub salt: Option<String>,
    #[serde(default)]
    pub mode: Option<String>,
}

/// Kept in the library index too (K2), so it is written back the way it is read.
#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetManifest {
    #[serde(default)]
    pub thumb_id: String,
    #[serde(default)]
    pub preview_id: String,
    #[serde(default)]
    pub original_id: String,
    #[serde(default)]
    pub chunks: Vec<ManifestChunk>,
    #[serde(default)]
    pub playback_chunks: Option<Vec<ManifestChunk>>,
    #[serde(default)]
    pub playback_size: Option<u64>,
    #[serde(default)]
    pub encryption_mode: String,
    #[serde(default)]
    pub mime_type: String,
    #[serde(default)]
    pub file_size: u64,
    #[serde(default)]
    pub is_heic: bool,
    /// `2`: the v2 container (K3); absent or `1`: today's format.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub encryption_version: Option<u32>,
    /// v2: `wrapped` (K3 plan K3.2).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_source: Option<String>,
    /// v2: the photo's key wrapped by the master, `[{keyId, masterId, wrap}]` (opaque to the worker).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub object_key: Option<String>,
    /// v2: the preview's plaintext length (the reader takes lengths from the index, never the storage).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview_size: Option<u64>,
    /// v2 video: where its `moov` box is (D37).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub moov_offset: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub moov_length: Option<u64>,
}

impl AssetManifest {
    pub fn is_v2(&self) -> bool {
        self.encryption_version == Some(2)
    }
}

/// One photo for bulk create (WORKER_V2 §3b): its storage, its key wrapped by
/// the master, and the metadata the grid needs.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct NewAsset {
    pub id: String,
    pub device_asset_id: String,
    pub device_id: String,
    /// The plaintext original's SHA-1, base64.
    pub checksum: String,
    pub file_name: String,
    pub file_size: u64,
    pub mime_type: String,
    pub file_created_at: String,
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u64>,
    pub live_photo_video_id: Option<String>,
    pub is_favorite: bool,
    pub visibility: String,
    pub thumbhash: Option<String>,
    pub date_time_original: Option<String>,
    pub time_zone: Option<String>,
    pub latitude: Option<f64>,
    pub longitude: Option<f64>,
    pub exif: Option<serde_json::Value>,
    pub encryption_version: u32,
    pub key_source: String,
    pub object_key: String,
    pub telegram_chunks: Vec<NewChunk>,
    pub telegram_preview_id: Option<String>,
    pub preview_size: Option<u64>,
    pub moov_offset: Option<u64>,
    pub moov_length: Option<u64>,
}

/// One part of a photo's original in Telegram (the worker's v1 shape).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct NewChunk {
    pub index: u64,
    pub message_id: i64,
    pub file_id: String,
}

/// A batch's thumbnail pack for bulk create (K5b.1's `entries`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct NewPack {
    pub id: String,
    pub file_id: String,
    pub message_id: i64,
    pub size: u64,
    pub entries: String,
}

/// What bulk create answered, per photo and for the pack.
#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct Created {
    #[serde(default)]
    pub results: Vec<CreatedItem>,
    #[serde(default)]
    pub pack: Option<CreatedPack>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CreatedItem {
    pub id: String,
    #[serde(default)]
    pub created: bool,
    #[serde(default)]
    pub duplicate_of: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct CreatedPack {
    pub id: String,
    #[serde(default)]
    pub created: bool,
}

/// The library row's keys (`GET /api/v2/library`, WORKER_V2 §5): opaque to the worker.
#[derive(Debug, Default, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LibraryKeys {
    #[serde(default, deserialize_with = "lenient_string")]
    pub kdf: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub master_key_wrap: Option<String>,
    #[serde(default, deserialize_with = "lenient_number")]
    pub version: Option<f64>,
}

/// What a worker serves of contract v2 (`GET /api/v2/capabilities`). A worker
/// before R9 answers `{}` with 200 (its catch-all), so the names decide, never
/// the status.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Capabilities {
    pub changes: bool,
    pub library: bool,
    pub assets: bool,
    pub packs: bool,
}

/// One page of `GET /api/v2/changes` (K5a), decoded straight into types: a
/// hostile answer never becomes a JSON tree. Every field is read leniently: a
/// value of the wrong type is absent, never the end of the whole page.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangesPage {
    #[serde(default, deserialize_with = "lenient_string")]
    pub cursor: Option<String>,
    #[serde(default, deserialize_with = "lenient_bool")]
    pub has_more: bool,
    #[serde(default, deserialize_with = "lenient_bool")]
    pub reset: bool,
    #[serde(default, deserialize_with = "lenient_list")]
    pub assets: Vec<ChangedAsset>,
    #[serde(default, deserialize_with = "lenient_strings")]
    pub deleted: Vec<String>,
    #[serde(default, deserialize_with = "lenient_list")]
    pub albums: Vec<ChangedAlbum>,
    #[serde(default, deserialize_with = "lenient_strings")]
    pub albums_deleted: Vec<String>,
    #[serde(default)]
    pub album_assets: Memberships,
    #[serde(default, deserialize_with = "lenient_list")]
    pub packs: Vec<ChangedPack>,
    #[serde(default, deserialize_with = "lenient_strings")]
    pub packs_deleted: Vec<String>,
    #[serde(default, deserialize_with = "lenient_one")]
    pub library: Option<LibraryKeys>,
}

impl ChangesPage {
    /// Rows of every kind on the page (a real page holds at most 500).
    pub fn items(&self) -> usize {
        self.assets.len()
            + self.deleted.len()
            + self.albums.len()
            + self.albums_deleted.len()
            + self.album_assets.added.len()
            + self.album_assets.removed.len()
            + self.packs.len()
            + self.packs_deleted.len()
    }
}

/// A photo as the change feed sends it (CONTRACT_V2 §4, AssetRow). Without a string id it is skipped.
#[derive(Debug, Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangedAsset {
    #[serde(default, deserialize_with = "lenient_string")]
    pub id: Option<String>,
    #[serde(default, rename = "type", deserialize_with = "lenient_string")]
    pub kind: Option<String>,
    #[serde(default, deserialize_with = "lenient_number")]
    pub width: Option<f64>,
    #[serde(default, deserialize_with = "lenient_number")]
    pub height: Option<f64>,
    #[serde(default, deserialize_with = "lenient_number")]
    pub duration_ms: Option<f64>,
    /// UTC, as the worker groups months by it.
    #[serde(default, deserialize_with = "lenient_string")]
    pub taken_at: Option<String>,
    /// `UTC`, `UTC+5`, `UTC-3:30`; null when the photo has no capture time.
    #[serde(default, deserialize_with = "lenient_string")]
    pub time_zone: Option<String>,
    #[serde(default, deserialize_with = "lenient_bool")]
    pub is_favorite: bool,
    #[serde(default, deserialize_with = "lenient_string")]
    pub visibility: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub live_photo_video_id: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub thumbhash: Option<String>,
    #[serde(default, deserialize_with = "lenient_file_id")]
    pub thumb: Option<String>,
    #[serde(default, deserialize_with = "lenient_file_id")]
    pub preview: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub city: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub country: Option<String>,
    #[serde(default, deserialize_with = "lenient_number")]
    pub encryption_version: Option<f64>,
}

impl ChangedAsset {
    pub fn is_v2(&self) -> bool {
        self.encryption_version == Some(2.0)
    }
}

#[derive(Debug, Default, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangedAlbum {
    #[serde(default, deserialize_with = "lenient_string_or_empty")]
    pub id: String,
    #[serde(default, deserialize_with = "lenient_string_or_empty")]
    pub name: String,
    #[serde(default, deserialize_with = "lenient_string")]
    pub description: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub created_at: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub updated_at: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub thumbnail_asset_id: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub order: Option<String>,
}

/// Album memberships as `[albumId, assetId]` pairs; anything else in the lists is skipped.
#[derive(Debug, Default, Deserialize)]
pub struct Memberships {
    #[serde(default, deserialize_with = "lenient_pairs")]
    pub added: Vec<(String, String)>,
    #[serde(default, deserialize_with = "lenient_pairs")]
    pub removed: Vec<(String, String)>,
}

/// A thumbnail pack's directory row (K5); `entries` is sealed and opaque.
#[derive(Debug, Default, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangedPack {
    #[serde(default, deserialize_with = "lenient_string_or_empty")]
    pub id: String,
    #[serde(default, deserialize_with = "lenient_string_or_empty")]
    pub file_id: String,
    #[serde(default, deserialize_with = "lenient_number")]
    pub message_id: Option<f64>,
    #[serde(default, deserialize_with = "lenient_number")]
    pub size: Option<f64>,
    #[serde(default, deserialize_with = "lenient_string_or_empty")]
    pub entries: String,
    #[serde(default, deserialize_with = "lenient_string_or_empty")]
    pub state: String,
    #[serde(default, deserialize_with = "lenient_number")]
    pub version: Option<f64>,
}

// The feed's lenient readers: a field of the wrong type reads as absent.
fn lenient_string<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Ok(match serde_json::Value::deserialize(d)? {
        serde_json::Value::String(s) => Some(s),
        _ => None,
    })
}
fn lenient_string_or_empty<'de, D: serde::Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    Ok(lenient_string(d)?.unwrap_or_default())
}
fn lenient_bool<'de, D: serde::Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    Ok(match serde_json::Value::deserialize(d)? {
        serde_json::Value::Bool(b) => b,
        serde_json::Value::Number(n) => n.as_f64().is_some_and(|f| f != 0.0),
        _ => false,
    })
}
/// Finite numbers only.
fn lenient_number<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<f64>, D::Error> {
    Ok(serde_json::Value::deserialize(d)?
        .as_f64()
        .filter(|f| f.is_finite()))
}
/// `{fileId, encrypted}` → the file id.
fn lenient_file_id<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Ok(serde_json::Value::deserialize(d)?
        .get("fileId")
        .and_then(serde_json::Value::as_str)
        .map(str::to_owned))
}
fn lenient_strings<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Vec<String>, D::Error> {
    lenient_list(d)
}
fn lenient_pairs<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> Result<Vec<(String, String)>, D::Error> {
    lenient_list(d)
}
/// A list read one item at a time, never as a whole tree: past `PAGE_LIST_CAP` items the page is refused, and
/// an item of the wrong shape is skipped. `null` is an empty list.
fn lenient_list<'de, D, T>(d: D) -> Result<Vec<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: serde::de::DeserializeOwned,
{
    struct Items<T>(std::marker::PhantomData<T>);
    impl<'de, T: serde::de::DeserializeOwned> serde::de::Visitor<'de> for Items<T> {
        type Value = Vec<T>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a list")
        }
        fn visit_unit<E: serde::de::Error>(self) -> Result<Vec<T>, E> {
            Ok(Vec::new())
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(self, mut seq: A) -> Result<Vec<T>, A::Error> {
            let mut out = Vec::new();
            let mut seen = 0;
            while let Some(item) = seq.next_element::<serde_json::Value>()? {
                seen += 1;
                if seen > PAGE_LIST_CAP {
                    return Err(serde::de::Error::custom("a change page out of bounds"));
                }
                out.extend(serde_json::from_value(item).ok());
            }
            Ok(out)
        }
    }
    d.deserialize_any(Items(std::marker::PhantomData))
}
fn lenient_one<'de, D, T>(d: D) -> Result<Option<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: serde::de::DeserializeOwned,
{
    Ok(serde_json::from_value(serde_json::Value::deserialize(d)?).ok())
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ManifestChunk {
    pub index: u64,
    pub file_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UploadCheck {
    pub id: String,
    pub action: String,
    #[serde(default)]
    pub asset_id: Option<String>,
    #[serde(default)]
    pub is_trashed: bool,
}

impl UploadCheck {
    /// `false` means the library already holds this checksum (`asset_id`).
    pub fn accepted(&self) -> bool {
        self.action == "accept"
    }
}

#[derive(Deserialize)]
struct BulkCheckReply {
    results: Vec<UploadCheck>,
}

/// Telegram channel ids arrive as a string or a number, depending on where
/// the worker read them from.
fn optional_string_or_number<'de, D: Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    match Option::<serde_json::Value>::deserialize(d)? {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::String(s)) => Ok(Some(s)),
        Some(serde_json::Value::Number(n)) => Ok(Some(n.to_string())),
        Some(_) => Err(serde::de::Error::custom("expected a string or a number")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use wiremock::matchers::{body_json, header, method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    fn worker(server: &MockServer) -> Worker {
        Worker::new(
            crate::http::client().unwrap(),
            Session {
                worker_url: server.uri(),
                token: Secret::new("tok".to_owned()),
                user_id: "u1".into(),
                email: "a@b.uz".into(),
                name: "A".into(),
            },
        )
    }

    async fn serve(server: &MockServer, route: &str, reply: ResponseTemplate) {
        Mock::given(method("GET"))
            .and(path(route))
            .and(header("authorization", "Bearer tok"))
            .respond_with(reply)
            .expect(1)
            .mount(server)
            .await;
    }

    #[tokio::test]
    async fn reads_the_telegram_config_with_a_numeric_channel_and_hides_the_token() {
        let server = MockServer::start().await;
        let body = json!({"botToken": "123456789:AAH", "channelId": -1001234567890_i64, "proxyUrl": "https://x/proxy"});
        serve(
            &server,
            "/api/server/telegram-config",
            ResponseTemplate::new(200).set_body_json(body),
        )
        .await;
        let cfg = worker(&server).telegram_config().await.unwrap();
        assert_eq!(cfg.bot_token.expose(), "123456789:AAH");
        assert_eq!(cfg.channel_id, "-1001234567890");
        assert!(!format!("{cfg:?}").contains("AAH"));
    }

    #[tokio::test]
    async fn an_account_without_a_bot_is_not_provisioned() {
        let server = MockServer::start().await;
        let body = json!({"proxyUrl": "https://x/proxy"});
        serve(
            &server,
            "/api/server/telegram-config",
            ResponseTemplate::new(200).set_body_json(body),
        )
        .await;
        assert!(matches!(
            worker(&server).telegram_config().await,
            Err(CoreError::NotProvisioned)
        ));
    }

    #[tokio::test]
    async fn an_expired_session_is_signed_out_and_other_failures_carry_the_message() {
        let server = MockServer::start().await;
        serve(
            &server,
            "/api/server/zke-config",
            ResponseTemplate::new(401),
        )
        .await;
        assert!(matches!(
            worker(&server).zke_config().await,
            Err(CoreError::SignedOut)
        ));
        let server = MockServer::start().await;
        let reply = ResponseTemplate::new(500).set_body_json(json!({"message": "D1 unavailable"}));
        serve(&server, "/api/server/zke-config", reply).await;
        let err = worker(&server).zke_config().await.unwrap_err();
        assert!(
            matches!(&err, CoreError::Server(m) if m.contains("D1 unavailable")),
            "{err}"
        );
    }

    #[tokio::test]
    async fn server_messages_are_scrubbed_before_they_are_cut_and_lose_control_characters() {
        let server = MockServer::start().await;
        let message = format!(
            "{}https://api.telegram.org/bot123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw/x\nFAKE LOG LINE\u{202e}",
            "x".repeat(130)
        );
        let reply = ResponseTemplate::new(500).set_body_json(json!({ "message": message }));
        serve(&server, "/api/server/zke-config", reply).await;
        let err = worker(&server).zke_config().await.unwrap_err().to_string();
        assert!(
            !err.contains("AAHdq") && !err.contains('\n') && !err.contains('\u{202e}'),
            "{err}"
        );
    }

    #[tokio::test]
    async fn a_reply_that_is_not_the_expected_json_is_a_server_error() {
        let server = MockServer::start().await;
        serve(
            &server,
            "/api/server/telegram-config",
            ResponseTemplate::new(200).set_body_string("<html>"),
        )
        .await;
        assert!(matches!(
            worker(&server).telegram_config().await,
            Err(CoreError::Server(_))
        ));
    }

    #[tokio::test]
    async fn refuses_a_manifest_over_one_mebibyte() {
        let server = MockServer::start().await;
        let huge = format!(
            "{{\"thumbId\": \"t\", \"pad\": \"{}\"}}",
            "x".repeat(3 << 19)
        );
        serve(
            &server,
            "/api/assets/abc/dc-manifest",
            ResponseTemplate::new(200).set_body_string(huge),
        )
        .await;
        assert!(matches!(
            worker(&server).manifest("abc").await,
            Err(CoreError::Server(_))
        ));
    }

    #[tokio::test]
    async fn refuses_a_reply_over_four_mebibytes() {
        let server = MockServer::start().await;
        let huge = format!(
            "{{\"enabled\": false, \"pad\": \"{}\"}}",
            "x".repeat(5 << 20)
        );
        serve(
            &server,
            "/api/server/zke-config",
            ResponseTemplate::new(200).set_body_string(huge),
        )
        .await;
        assert!(matches!(
            worker(&server).zke_config().await,
            Err(CoreError::Server(_))
        ));
    }

    #[tokio::test]
    async fn derives_the_photos_key_only_when_encryption_is_on() {
        let server = MockServer::start().await;
        let on = json!({"enabled": true, "password": "correct horse battery staple",
                        "salt": "c2FsdC1zYWx0LXNhbHQhIQ==", "mode": "auto"});
        serve(
            &server,
            "/api/server/zke-config",
            ResponseTemplate::new(200).set_body_json(on),
        )
        .await;
        let key = worker(&server).photos_key().await.unwrap().unwrap();
        // The key the JavaScript derives from these (compat vectors, key 0) opens its parts.
        let v: serde_json::Value =
            serde_json::from_str(include_str!("../../compat/vectors.json")).unwrap();
        let part =
            crypto::forgiving_base64(v["js_parts"][0]["part_b64"].as_str().unwrap()).unwrap();
        assert!(crypto::decrypt_part(&key, part).is_ok());
        let server = MockServer::start().await;
        serve(
            &server,
            "/api/server/zke-config",
            ResponseTemplate::new(200).set_body_json(json!({"enabled": false})),
        )
        .await;
        assert!(worker(&server).photos_key().await.unwrap().is_none());
        // The D1 worker sends empty strings for missing settings: that is no key, not a key from "".
        let server = MockServer::start().await;
        let incomplete = json!({"enabled": true, "password": "", "salt": "", "mode": "server"});
        serve(
            &server,
            "/api/server/zke-config",
            ResponseTemplate::new(200).set_body_json(incomplete),
        )
        .await;
        assert!(worker(&server).photos_key().await.unwrap().is_none());
    }

    #[tokio::test]
    async fn a_missing_asset_is_not_found_and_an_undecodable_reply_echoes_no_values() {
        let server = MockServer::start().await;
        serve(
            &server,
            "/api/assets/abc/dc-manifest",
            ResponseTemplate::new(404),
        )
        .await;
        assert!(matches!(
            worker(&server).manifest("abc").await,
            Err(CoreError::NotFound)
        ));
        let server = MockServer::start().await;
        let wrong_type = json!({"enabled": "hunter2-secret"});
        serve(
            &server,
            "/api/server/zke-config",
            ResponseTemplate::new(200).set_body_json(wrong_type),
        )
        .await;
        let err = worker(&server).zke_config().await.unwrap_err();
        assert!(
            matches!(&err, CoreError::Server(m) if !m.contains("hunter2")),
            "{err}"
        );
    }

    #[tokio::test]
    async fn reads_a_manifest_and_refuses_odd_asset_ids() {
        let server = MockServer::start().await;
        let body = json!({
            "thumbId": "t", "previewId": "", "originalId": "o",
            "chunks": [{"index": 0, "file_id": "f0"}, {"index": 1, "file_id": "f1"}],
            "playbackChunks": [{"index": 0, "file_id": "p0"}], "playbackSize": 123,
            "encryptionMode": "server", "mimeType": "video/mp4", "fileSize": 20000000, "isHeic": false
        });
        serve(
            &server,
            "/api/assets/0a1b-2c/dc-manifest",
            ResponseTemplate::new(200).set_body_json(body),
        )
        .await;
        let m = worker(&server).manifest("0a1b-2c").await.unwrap();
        assert_eq!(
            (
                m.thumb_id.as_str(),
                m.original_id.as_str(),
                m.chunks.len(),
                m.file_size
            ),
            ("t", "o", 2, 20_000_000)
        );
        assert_eq!(m.playback_size, Some(123));
        let long = "a".repeat(65);
        for bad in ["../x", "a/b", "", "ABC", long.as_str()] {
            assert!(
                matches!(
                    worker(&server).manifest(bad).await,
                    Err(CoreError::BadAddress)
                ),
                "{bad}"
            );
        }
    }

    #[tokio::test]
    async fn bulk_manifests_keep_only_what_was_asked_for_within_the_cap() {
        let server = MockServer::start().await;
        let big = "x".repeat(MANIFEST_CAP + 1);
        Mock::given(method("POST"))
            .and(path("/api/assets/dc-manifests"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"manifests": [
                {"id": "a", "thumbId": "t1"},
                {"id": "a", "thumbId": "again"},
                {"id": "not-asked", "thumbId": "t2"},
                {"id": "b", "thumbId": big},
                {"id": "c", "thumbId": 7},
            ], "missing": []})),
            )
            .mount(&server)
            .await;
        let got = worker(&server)
            .manifests(&["a".into(), "b".into(), "c".into()])
            .await
            .unwrap();
        assert_eq!(
            got.len(),
            1,
            "a once; not-asked, oversized and malformed left out"
        );
        assert_eq!((got[0].0.as_str(), got[0].1.thumb_id.as_str()), ("a", "t1"));
    }

    #[tokio::test]
    async fn bulk_checks_checksums() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/api/assets/bulk-upload-check"))
            .and(header("authorization", "Bearer tok"))
            .and(body_json(
                json!({"assets": [{"id": "a", "checksum": "c1"}, {"id": "b", "checksum": "c2"}]}),
            ))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"results": [
                {"id": "a", "action": "accept"},
                {"id": "b", "action": "reject", "assetId": "x", "isTrashed": false}
            ]})))
            .expect(1)
            .mount(&server)
            .await;
        let items = [
            ("a".to_owned(), "c1".to_owned()),
            ("b".to_owned(), "c2".to_owned()),
        ];
        let r = worker(&server).bulk_upload_check(&items).await.unwrap();
        assert!(r[0].accepted() && !r[1].accepted());
        assert_eq!(r[1].asset_id.as_deref(), Some("x"));
    }
}
