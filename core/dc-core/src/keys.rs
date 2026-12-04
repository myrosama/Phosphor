//! Keys for v2 (CORE_PLAN §5.1, K3 plan K3.2): every new photo has its own
//! random key, kept only wrapped, so destroying the wraps destroys the photo.
//!
//! ```text
//! password ─PBKDF2(kdf)→ KEK ─wraps→ master key            (library.masterKeyWrap)
//!                                      ├─wraps→ object key, one per photo (photos.objectKey)
//!                                      └─wraps→ the v1 library key (legacy, in masterKeyWrap)
//! ```
//!
//! The password is the one `zke-config` hands out today (operator's decision
//! 2026-12-02, QUESTIONS.md); only the master's wrap changes if that moves.

use aes_gcm::aead::{AeadInOut, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce, Tag};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use zeroize::Zeroizing;

/// PBKDF2 rounds for a new library's KEK (OWASP's figure for PBKDF2-HMAC-SHA256).
pub const KDF_ITERATIONS: u32 = 600_000;
/// What a worker may ask for: below, the key is too weak to accept; above, a
/// hostile worker could keep the phone busy for minutes.
const KDF_ITERATIONS_ACCEPTED: std::ops::RangeInclusive<u32> = 100_000..=10_000_000;
const KDF_ALG: &str = "pbkdf2-sha256";
/// The only `keySource` written; anything else is refused (K3 plan K3.2).
pub const KEY_SOURCE_WRAPPED: &str = "wrapped";
/// The wrap every object key carries (agreed with Linux 2026-12-01).
pub const MASTER_KEY_ID: &str = "master";
/// Wrapped keys and blobs come from the worker: bounded before parsing.
const JSON_CAP: usize = 64 * 1024;
const WRAP_VERSION: u8 = 1;
const WRAP_LEN: usize = 1 + 12 + 32 + 16;

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum KeyError {
    #[error("the library's key settings are not valid")]
    BadKdf,
    #[error("the library's password does not open its master key")]
    WrongPassword,
    #[error("a stored key is damaged or belongs elsewhere")]
    Corrupt,
    #[error("a photo's key belongs to another master key")]
    OtherMaster,
    #[error("a stored key needs a newer app ({0})")]
    Unsupported(&'static str),
    #[error("the system random number generator failed")]
    Random,
}

macro_rules! secret_key {
    ($name:ident) => {
        /// 32 secret bytes. Wiped on drop; never printed.
        pub struct $name {
            bytes: Zeroizing<[u8; 32]>,
        }

        impl std::fmt::Debug for $name {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str(concat!(stringify!($name), "([redacted])"))
            }
        }

        impl $name {
            pub(crate) fn bytes(&self) -> &[u8; 32] {
                &self.bytes
            }
        }
    };
}

secret_key!(ObjectKey);
// A master comes only from `ensure_master`/`open_master`, so nothing can wrap a
// photo's key with one that is not stored (invariant 2).
secret_key!(MasterKey);
secret_key!(Kek);

fn fresh_bytes() -> Result<Zeroizing<[u8; 32]>, KeyError> {
    let mut bytes = Zeroizing::new([0u8; 32]);
    crate::env::fill_random(&mut *bytes).map_err(|_| KeyError::Random)?;
    Ok(bytes)
}

impl ObjectKey {
    /// A key for one photo. Stored only through `new_object_key`'s wrap.
    pub fn random() -> Result<Self, KeyError> {
        Ok(Self {
            bytes: fresh_bytes()?,
        })
    }

    /// For fixtures and tests: a fixed key.
    #[cfg(test)]
    pub(crate) fn from_raw(raw: [u8; 32]) -> Self {
        Self {
            bytes: Zeroizing::new(raw),
        }
    }

    /// A key derived in the core (a pack key from the master), never stored.
    pub(crate) fn derived(bytes: Zeroizing<[u8; 32]>) -> Self {
        Self { bytes }
    }
}

/// Where the phone keeps an opened master key between launches (the iPhone's
/// Keychain, this device only), so the KDF runs once per device, not per
/// launch (K4 plan, the operator's heat concern).
pub trait KeyStore: Send + Sync {
    fn get(&self, name: &str) -> Option<Vec<u8>>;
    /// `None` erases it.
    fn set(&self, name: &str, value: Option<&[u8]>);
}

impl MasterKey {
    /// A master this device opened from its stored blob before and kept
    /// (`KeyStore`); a photo's key naming another master drops it.
    pub(crate) fn kept(bytes: &[u8]) -> Option<Self> {
        let raw: [u8; 32] = bytes.try_into().ok()?;
        Some(Self {
            bytes: Zeroizing::new(raw),
        })
    }

    fn fresh() -> Result<Self, KeyError> {
        Ok(Self {
            bytes: fresh_bytes()?,
        })
    }

    /// For the fuzz targets only (`cargo fuzz` sets `fuzzing`): never stored.
    #[cfg(fuzzing)]
    pub fn for_fuzzing() -> Result<Self, KeyError> {
        Self::fresh()
    }

    #[cfg(test)]
    pub(crate) fn from_raw(raw: [u8; 32]) -> Self {
        Self {
            bytes: Zeroizing::new(raw),
        }
    }

    /// Names this master without revealing it, so a photo's key that belongs
    /// to another master (a library row reset or swapped) is told apart from
    /// a damaged one. K5 pins it on the phone.
    pub fn id(&self) -> String {
        let id = crate::v2::hkdf_expand32(self.bytes(), &[b"dc master id"]);
        crate::disk_cache::hex(id.get(..8).unwrap_or_default())
    }
}

/// How the KEK comes from the password: the worker's `kdf` field, as JSON.
/// Only `new` and `parse` make one, so its bounds always hold.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Kdf {
    alg: String,
    iterations: u32,
    salt: String,
}

impl Kdf {
    pub fn new() -> Result<Self, KeyError> {
        let mut salt = [0u8; 32];
        crate::env::fill_random(&mut salt).map_err(|_| KeyError::Random)?;
        Ok(Self::with(KDF_ITERATIONS, &salt))
    }

    pub(crate) fn with(iterations: u32, salt: &[u8]) -> Self {
        Self {
            alg: KDF_ALG.to_owned(),
            iterations,
            salt: base64::engine::general_purpose::STANDARD.encode(salt),
        }
    }

    /// The worker's `kdf` field. Settings this core cannot use, or that a
    /// hostile worker could use to stall the phone, are refused.
    pub fn parse(json: &str) -> Result<Self, KeyError> {
        if json.len() > JSON_CAP {
            return Err(KeyError::BadKdf);
        }
        let kdf: Self = serde_json::from_str(json).map_err(|_| KeyError::BadKdf)?;
        if kdf.alg != KDF_ALG {
            return Err(KeyError::Unsupported("key derivation"));
        }
        let salt = kdf.salt_bytes()?;
        if !KDF_ITERATIONS_ACCEPTED.contains(&kdf.iterations) || !(16..=64).contains(&salt.len()) {
            return Err(KeyError::BadKdf);
        }
        Ok(kdf)
    }

    pub fn iterations(&self) -> u32 {
        self.iterations
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }

    fn salt_bytes(&self) -> Result<Vec<u8>, KeyError> {
        crate::crypto::forgiving_base64(&self.salt).ok_or(KeyError::BadKdf)
    }

    /// Slow on purpose (~0.6 s on a phone): never on the async threads.
    pub(crate) fn derive(&self, password: &str) -> Result<Kek, KeyError> {
        let salt = self.salt_bytes()?;
        let mut out = Zeroizing::new([0u8; 32]);
        pbkdf2::pbkdf2_hmac::<sha2::Sha256>(password.as_bytes(), &salt, self.iterations, &mut *out);
        Ok(Kek { bytes: out })
    }
}

/// What a wrap is for: bound into it, so a wrap used for anything else fails.
#[derive(Clone, Copy)]
#[repr(u8)]
pub(crate) enum Purpose {
    MasterByKek = 1,
    ObjectByMaster = 2,
    LegacyByMaster = 3,
}

fn aad(purpose: Purpose, key_id: &str, subject: &str) -> Result<Vec<u8>, KeyError> {
    let mut out = b"dc wrap v1".to_vec();
    out.push(purpose as u8);
    for field in [key_id, subject] {
        let len = u16::try_from(field.len()).map_err(|_| KeyError::Corrupt)?;
        out.extend_from_slice(&len.to_be_bytes());
        out.extend_from_slice(field.as_bytes());
    }
    Ok(out)
}

/// `1 ‖ nonce (12) ‖ AES-256-GCM(wrapping, key) ‖ tag`, in base64.
fn wrap(
    wrapping: &[u8; 32],
    purpose: Purpose,
    key_id: &str,
    subject: &str,
    key: &[u8; 32],
) -> Result<String, KeyError> {
    let mut nonce = [0u8; 12];
    crate::env::fill_random(&mut nonce).map_err(|_| KeyError::Random)?;
    wrap_with(wrapping, purpose, key_id, subject, key, &nonce)
}

/// The deterministic core of `wrap`, for fixtures. A real wrap never reuses a nonce.
pub(crate) fn wrap_with(
    wrapping: &[u8; 32],
    purpose: Purpose,
    key_id: &str,
    subject: &str,
    key: &[u8; 32],
    nonce: &[u8; 12],
) -> Result<String, KeyError> {
    let mut body = Zeroizing::new(*key);
    let tag = Aes256Gcm::new(wrapping.into())
        .encrypt_inout_detached(
            &Nonce::from(*nonce),
            &aad(purpose, key_id, subject)?,
            body.as_mut_slice().into(),
        )
        .map_err(|_| KeyError::Corrupt)?;
    let mut out = Vec::with_capacity(WRAP_LEN);
    out.push(WRAP_VERSION);
    out.extend_from_slice(nonce);
    out.extend_from_slice(&*body);
    out.extend_from_slice(&tag);
    Ok(base64::engine::general_purpose::STANDARD.encode(out))
}

fn unwrap(
    wrapping: &[u8; 32],
    purpose: Purpose,
    key_id: &str,
    subject: &str,
    wrapped: &str,
) -> Result<Zeroizing<[u8; 32]>, KeyError> {
    if wrapped.len() > JSON_CAP {
        return Err(KeyError::Corrupt);
    }
    let raw = crate::crypto::forgiving_base64(wrapped).ok_or(KeyError::Corrupt)?;
    let raw: &[u8; WRAP_LEN] = raw.as_slice().try_into().map_err(|_| KeyError::Corrupt)?;
    let (version, rest) = raw.split_first().ok_or(KeyError::Corrupt)?;
    if *version != WRAP_VERSION {
        return Err(KeyError::Unsupported("key wrap"));
    }
    let (nonce, rest) = rest.split_first_chunk::<12>().ok_or(KeyError::Corrupt)?;
    let (body, tag) = rest.split_first_chunk::<32>().ok_or(KeyError::Corrupt)?;
    let tag = Tag::try_from(tag).map_err(|_| KeyError::Corrupt)?;
    let mut key = Zeroizing::new(*body);
    Aes256Gcm::new(wrapping.into())
        .decrypt_inout_detached(
            &Nonce::from(*nonce),
            &aad(purpose, key_id, subject)?,
            key.as_mut_slice().into(),
            &tag,
        )
        .map_err(|_| KeyError::Corrupt)?;
    Ok(key)
}

/// The worker's `masterKeyWrap`: versioned JSON, opaque to the worker. Fields
/// a newer core adds are kept when this one rewrites it (CORE_PLAN §4.2).
#[derive(Serialize, Deserialize)]
struct MasterBlob {
    v: u32,
    /// `MasterKey::id`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    id: Option<String>,
    master: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    legacy: Option<String>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

/// A new master for a library, wrapped by the password's KEK, with the
/// library's v1 key (if it has one) wrapped by the master: the `kdf` and
/// `masterKeyWrap` to store. The master itself is not returned: the one used
/// is read back from the store (`ensure_master`). Slow (the KEK).
fn create_master(
    password: &str,
    legacy: Option<&crate::crypto::Key>,
) -> Result<(Kdf, String), KeyError> {
    let kdf = Kdf::new()?;
    let master = MasterKey::fresh()?;
    let blob = MasterBlob {
        v: 1,
        id: Some(master.id()),
        master: wrap(
            kdf.derive(password)?.bytes(),
            Purpose::MasterByKek,
            MASTER_KEY_ID,
            "",
            master.bytes(),
        )?,
        legacy: legacy
            .map(|k| wrap(master.bytes(), Purpose::LegacyByMaster, "v1", "", k.raw()))
            .transpose()?,
        extra: Map::new(),
    };
    Ok((
        kdf,
        serde_json::to_string(&blob).map_err(|_| KeyError::Corrupt)?,
    ))
}

fn parse_blob(blob: &str) -> Result<MasterBlob, KeyError> {
    if blob.len() > JSON_CAP {
        return Err(KeyError::Corrupt);
    }
    let parsed: MasterBlob = serde_json::from_str(blob).map_err(|_| KeyError::Corrupt)?;
    if parsed.v != 1 {
        return Err(KeyError::Unsupported("master key"));
    }
    Ok(parsed)
}

/// A library's master and its stored `kdf` and `masterKeyWrap`, with the
/// lowest round count `Kdf::parse` accepts (tests elsewhere in the core).
#[cfg(test)]
pub(crate) fn test_library(password: &str) -> (MasterKey, String, String) {
    #![allow(clippy::unwrap_used)]
    let kdf = Kdf::with(100_000, &[9; 32]);
    let master = MasterKey::fresh().unwrap();
    let kek = kdf.derive(password).unwrap();
    let blob = MasterBlob {
        v: 1,
        id: Some(master.id()),
        master: wrap(
            kek.bytes(),
            Purpose::MasterByKek,
            MASTER_KEY_ID,
            "",
            master.bytes(),
        )
        .unwrap(),
        legacy: None,
        extra: Map::new(),
    };
    (master, kdf.to_json(), serde_json::to_string(&blob).unwrap())
}

/// The master id a stored `masterKeyWrap` names, read without the KDF.
pub fn blob_master_id(blob: &str) -> Option<String> {
    parse_blob(blob).ok()?.id
}

/// Opens a library's master key (and its v1 key, kept for old files). A
/// wrong password is an error, never a reason to make a new master. Slow
/// (the KEK): off the async threads.
pub fn open_master(
    password: &str,
    kdf: &str,
    blob: &str,
) -> Result<(MasterKey, Option<crate::crypto::Key>), KeyError> {
    open_with(password, &Kdf::parse(kdf)?, blob)
}

fn open_with(
    password: &str,
    kdf: &Kdf,
    blob: &str,
) -> Result<(MasterKey, Option<crate::crypto::Key>), KeyError> {
    let blob = parse_blob(blob)?;
    let master = MasterKey {
        bytes: unwrap(
            kdf.derive(password)?.bytes(),
            Purpose::MasterByKek,
            MASTER_KEY_ID,
            "",
            &blob.master,
        )
        .map_err(|e| match e {
            KeyError::Corrupt => KeyError::WrongPassword,
            other => other,
        })?,
    };
    if blob.id.as_ref().is_some_and(|id| *id != master.id()) {
        return Err(KeyError::Corrupt);
    }
    let legacy = blob
        .legacy
        .as_deref()
        .map(|w| unwrap(master.bytes(), Purpose::LegacyByMaster, "v1", "", w))
        .transpose()?
        .map(crate::crypto::Key::from_secret);
    Ok((master, legacy))
}

/// A password change: the master the old password opens, under a new KEK.
/// Its v1 key's wrap is kept as stored (it is wrapped by the master, which
/// does not change), so old files stay readable; one key is rewritten, never
/// the photos. Slow (two KEKs): off the async threads.
pub fn rewrap_master(
    old_password: &str,
    old_kdf: &str,
    old_blob: &str,
    new_password: &str,
) -> Result<(Kdf, String), KeyError> {
    rewrap_with(
        old_password,
        &Kdf::parse(old_kdf)?,
        old_blob,
        new_password,
        Kdf::new()?,
    )
}

fn rewrap_with(
    old_password: &str,
    old_kdf: &Kdf,
    old_blob: &str,
    new_password: &str,
    new_kdf: Kdf,
) -> Result<(Kdf, String), KeyError> {
    // the old password must open the old wrap first (invariant 3's one exception)
    let (master, _) = open_with(old_password, old_kdf, old_blob)?;
    let old = parse_blob(old_blob)?;
    let blob = MasterBlob {
        v: 1,
        id: Some(master.id()),
        master: wrap(
            new_kdf.derive(new_password)?.bytes(),
            Purpose::MasterByKek,
            MASTER_KEY_ID,
            "",
            master.bytes(),
        )?,
        legacy: old.legacy,
        extra: old.extra,
    };
    Ok((
        new_kdf,
        serde_json::to_string(&blob).map_err(|_| KeyError::Corrupt)?,
    ))
}

/// One photo's `objectKey`: a list of `{keyId, wrap}`, read loosely so a
/// future kind of entry (album keys) never breaks an older core.
fn master_entry(object_key: &str) -> Result<(String, Option<String>), KeyError> {
    if object_key.len() > JSON_CAP {
        return Err(KeyError::Corrupt);
    }
    let entries: Vec<Value> = serde_json::from_str(object_key).map_err(|_| KeyError::Corrupt)?;
    let entry = entries
        .iter()
        .find(|e| e.get("keyId").and_then(Value::as_str) == Some(MASTER_KEY_ID))
        .ok_or(KeyError::Corrupt)?;
    let wrap = entry
        .get("wrap")
        .and_then(Value::as_str)
        .ok_or(KeyError::Corrupt)?;
    let master_id = entry
        .get("masterId")
        .and_then(Value::as_str)
        .map(str::to_owned);
    Ok((wrap.to_owned(), master_id))
}

/// A new photo's key and its `objectKey` value (`[{keyId: "master", masterId, wrap}]`).
pub fn new_object_key(
    master: &MasterKey,
    object_id: &str,
) -> Result<(ObjectKey, String), KeyError> {
    let key = ObjectKey::random()?;
    let entry = serde_json::json!([{
        "keyId": MASTER_KEY_ID,
        "masterId": master.id(),
        "wrap": wrap(master.bytes(), Purpose::ObjectByMaster, MASTER_KEY_ID, object_id, key.bytes())?,
    }]);
    Ok((key, entry.to_string()))
}

/// A photo's key from its `objectKey` and `keySource`. Wraps under other
/// keys (album keys, later) are skipped; the master's is required.
pub fn open_object_key(
    master: &MasterKey,
    object_id: &str,
    key_source: &str,
    object_key: &str,
) -> Result<ObjectKey, KeyError> {
    if key_source != KEY_SOURCE_WRAPPED {
        return Err(KeyError::Unsupported("key source"));
    }
    let (wrapped, master_id) = master_entry(object_key)?;
    if master_id.is_some_and(|id| id != master.id()) {
        return Err(KeyError::OtherMaster);
    }
    let bytes = unwrap(
        master.bytes(),
        Purpose::ObjectByMaster,
        MASTER_KEY_ID,
        object_id,
        &wrapped,
    )?;
    Ok(ObjectKey { bytes })
}

/// Where a library's `kdf` and `masterKeyWrap` live (the worker's `library`
/// row; the simulation's fake in tests).
pub trait MasterStore {
    /// `(kdf, masterKeyWrap)` as stored, `None` while the library has no master.
    fn read(
        &self,
    ) -> impl Future<Output = Result<Option<(String, String)>, crate::CoreError>> + Send;
    /// Stores both only if none is stored yet, and returns what is stored
    /// afterwards: ours if we won, the other device's if it was first.
    fn put_if_empty(
        &self,
        kdf: String,
        blob: String,
    ) -> impl Future<Output = Result<(String, String), crate::CoreError>> + Send;
}

/// The library's master key, created on first use. The data-loss trap
/// (K3 plan K3.2), as invariants:
/// 1. a master is created only by compare-and-swap on an empty slot, and the
///    one used is always read back from the store (another device may have won);
/// 2. so nothing is wrapped with a master that is not stored (a `MasterKey`
///    exists only once opened from a stored blob);
/// 3. a failed unwrap is an error, never a new master.
///
/// The KEK work runs on the blocking pool, never on the async threads.
pub async fn ensure_master<S: MasterStore>(
    store: &S,
    password: &str,
    legacy: Option<&crate::crypto::Key>,
) -> Result<(MasterKey, Option<crate::crypto::Key>), crate::CoreError> {
    let (kdf, blob) = match store.read().await? {
        Some(stored) => stored,
        None => {
            let password = Zeroizing::new(password.to_owned());
            let legacy = legacy.map(|k| Zeroizing::new(*k.raw()));
            let (kdf, blob) = blocking(move || {
                let legacy = legacy.map(crate::crypto::Key::from_secret);
                create_master(&password, legacy.as_ref())
            })
            .await?;
            store.put_if_empty(kdf.to_json(), blob).await?
        }
    };
    let password = Zeroizing::new(password.to_owned());
    blocking(move || open_master(&password, &kdf, &blob)).await
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, KeyError> + Send + 'static,
) -> Result<T, crate::CoreError> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|e| crate::CoreError::Internal(format!("key work stopped: {e}")))?
        .map_err(core_error)
}

fn core_error(e: KeyError) -> crate::CoreError {
    crate::CoreError::from(e)
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;

    /// A fast KDF for tests (the real one takes ~0.6 s; debug builds far more).
    fn quick_kdf() -> Kdf {
        Kdf::with(1_000, &[5; 32])
    }

    fn quick_master(
        password: &str,
        legacy: Option<&crate::crypto::Key>,
    ) -> (MasterKey, String, String) {
        let kdf = quick_kdf();
        let master = MasterKey::fresh().unwrap();
        let blob = MasterBlob {
            v: 1,
            id: Some(master.id()),
            master: wrap(
                kdf.derive(password).unwrap().bytes(),
                Purpose::MasterByKek,
                MASTER_KEY_ID,
                "",
                master.bytes(),
            )
            .unwrap(),
            legacy: legacy
                .map(|k| wrap(master.bytes(), Purpose::LegacyByMaster, "v1", "", k.raw()).unwrap()),
            extra: Map::new(),
        };
        (master, kdf.to_json(), serde_json::to_string(&blob).unwrap())
    }

    /// `open_master` with the test KDF (`Kdf::parse` refuses 1,000 rounds).
    fn open_quick(
        password: &str,
        kdf: &str,
        blob: &str,
    ) -> Result<(MasterKey, Option<crate::crypto::Key>), KeyError> {
        open_with(password, &serde_json::from_str(kdf).unwrap(), blob)
    }

    #[test]
    fn a_photo_key_round_trips_through_its_wrap() {
        let master = MasterKey::fresh().unwrap();
        let (key, json) = new_object_key(&master, "photo-1").unwrap();
        let opened = open_object_key(&master, "photo-1", KEY_SOURCE_WRAPPED, &json).unwrap();
        assert_eq!(opened.bytes(), key.bytes());
        let list: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(list[0]["keyId"], "master");
        assert_eq!(
            crate::crypto::forgiving_base64(list[0]["wrap"].as_str().unwrap())
                .unwrap()
                .len(),
            WRAP_LEN
        );
    }

    #[test]
    fn a_wrap_moved_to_another_photo_or_purpose_fails() {
        let master = MasterKey::fresh().unwrap();
        let (_, json) = new_object_key(&master, "photo-1").unwrap();
        assert_eq!(
            open_object_key(&master, "photo-2", KEY_SOURCE_WRAPPED, &json).err(),
            Some(KeyError::Corrupt)
        );
        let other = MasterKey::fresh().unwrap();
        assert_eq!(
            open_object_key(&other, "photo-1", KEY_SOURCE_WRAPPED, &json).err(),
            Some(KeyError::OtherMaster)
        );
        let mut list: Vec<Value> = serde_json::from_str(&json).unwrap();
        // without its id, the wrap itself still refuses another master
        let unnamed =
            serde_json::json!([{ "keyId": "master", "wrap": list[0]["wrap"] }]).to_string();
        assert_eq!(
            open_object_key(&other, "photo-1", KEY_SOURCE_WRAPPED, &unnamed).err(),
            Some(KeyError::Corrupt)
        );
        list[0]["masterId"] = Value::Null;
        // the same bytes unwrapped as a legacy key: the purpose is bound
        assert_eq!(
            unwrap(
                master.bytes(),
                Purpose::LegacyByMaster,
                MASTER_KEY_ID,
                "photo-1",
                list[0]["wrap"].as_str().unwrap()
            )
            .err(),
            Some(KeyError::Corrupt)
        );
    }

    #[test]
    fn album_wraps_and_unknown_fields_are_tolerated_and_the_master_wrap_required() {
        let master = MasterKey::fresh().unwrap();
        let (key, json) = new_object_key(&master, "p").unwrap();
        let mut list: Vec<Value> = serde_json::from_str(&json).unwrap();
        list.insert(
            0,
            serde_json::json!({"keyId": "album-1", "wrap": "AAAA", "future": 1}),
        );
        let opened = open_object_key(
            &master,
            "p",
            KEY_SOURCE_WRAPPED,
            &Value::from(list.clone()).to_string(),
        )
        .unwrap();
        assert_eq!(opened.bytes(), key.bytes());
        list.remove(1);
        assert_eq!(
            open_object_key(
                &master,
                "p",
                KEY_SOURCE_WRAPPED,
                &Value::from(list).to_string()
            )
            .err(),
            Some(KeyError::Corrupt)
        );
    }

    #[test]
    fn hostile_key_fields_are_refused_without_a_crash() {
        let master = MasterKey::fresh().unwrap();
        for bad in [
            "",
            "[]",
            "{}",
            "[{\"keyId\":\"master\",\"wrap\":\"!!\"}]",
            "[{\"keyId\":\"master\",\"wrap\":\"AQ==\"}]",
        ] {
            assert!(
                open_object_key(&master, "p", KEY_SOURCE_WRAPPED, bad).is_err(),
                "{bad}"
            );
        }
        let huge = format!(
            "[{{\"keyId\":\"master\",\"wrap\":\"{}\"}}]",
            "A".repeat(JSON_CAP)
        );
        assert_eq!(
            open_object_key(&master, "p", KEY_SOURCE_WRAPPED, &huge).err(),
            Some(KeyError::Corrupt)
        );
        let (_, json) = new_object_key(&master, "p").unwrap();
        assert_eq!(
            open_object_key(&master, "p", "derived", &json).err(),
            Some(KeyError::Unsupported("key source"))
        );
        // a wrap of a newer version
        let mut raw = crate::crypto::forgiving_base64(
            serde_json::from_str::<Vec<Value>>(&json).unwrap()[0]["wrap"]
                .as_str()
                .unwrap(),
        )
        .unwrap();
        raw[0] = 2;
        let newer = format!(
            "[{{\"keyId\":\"master\",\"wrap\":\"{}\"}}]",
            base64::engine::general_purpose::STANDARD.encode(raw)
        );
        assert_eq!(
            open_object_key(&master, "p", KEY_SOURCE_WRAPPED, &newer).err(),
            Some(KeyError::Unsupported("key wrap"))
        );
    }

    #[test]
    fn kdf_settings_from_the_worker_are_bounded() {
        let ok = Kdf::with(KDF_ITERATIONS, &[1; 32]).to_json();
        assert_eq!(Kdf::parse(&ok).unwrap().iterations, KDF_ITERATIONS);
        for (iterations, salt) in [
            (99_999u32, 32usize),
            (10_000_001, 32),
            (600_000, 15),
            (600_000, 65),
        ] {
            let bad = Kdf::with(iterations, &vec![1; salt]).to_json();
            assert_eq!(
                Kdf::parse(&bad).err(),
                Some(KeyError::BadKdf),
                "{iterations} {salt}"
            );
        }
        let argon = r#"{"alg":"argon2id","iterations":3,"salt":"AAAAAAAAAAAAAAAAAAAAAA=="}"#;
        assert_eq!(
            Kdf::parse(argon).err(),
            Some(KeyError::Unsupported("key derivation"))
        );
        assert_eq!(Kdf::parse("not json").err(), Some(KeyError::BadKdf));
    }

    #[test]
    fn the_master_opens_with_its_password_only_and_keeps_the_v1_key() {
        let v1 = crate::crypto::Key::from_raw([3; 32]);
        let (master, kdf, blob) = quick_master("pw", Some(&v1));
        let (opened, legacy) = open_quick("pw", &kdf, &blob).unwrap();
        assert_eq!(opened.bytes(), master.bytes());
        assert_eq!(legacy.unwrap().raw(), v1.raw());
        assert_eq!(
            open_quick("other", &kdf, &blob).err(),
            Some(KeyError::WrongPassword)
        );
        let (_, _, plain) = quick_master("pw", None);
        assert!(open_quick("pw", &kdf, &plain).unwrap().1.is_none());
    }

    #[test]
    fn a_password_change_rewraps_one_key_and_keeps_unknown_fields() {
        let v1 = crate::crypto::Key::from_raw([3; 32]);
        let (master, kdf, blob) = quick_master("old", Some(&v1));
        let mut with_extra: Value = serde_json::from_str(&blob).unwrap();
        with_extra["recovery"] = Value::from("kept");
        let old_kdf: Kdf = serde_json::from_str(&kdf).unwrap();
        let new = Kdf::with(1_000, &[6; 32]);
        let (new_kdf, new_blob) =
            rewrap_with("old", &old_kdf, &with_extra.to_string(), "new", new).unwrap();
        assert_ne!(new_kdf.to_json(), kdf);
        let (opened, legacy) = open_quick("new", &new_kdf.to_json(), &new_blob).unwrap();
        assert_eq!(opened.bytes(), master.bytes());
        assert_eq!(legacy.unwrap().raw(), v1.raw());
        assert_eq!(
            serde_json::from_str::<Value>(&new_blob).unwrap()["recovery"],
            "kept"
        );
        assert_eq!(
            open_quick("old", &new_kdf.to_json(), &new_blob).err(),
            Some(KeyError::WrongPassword)
        );
        // the old password must open the old wrap: a wrong one changes nothing
        assert_eq!(
            rewrap_with("guess", &old_kdf, &blob, "new", Kdf::with(1_000, &[6; 32])).err(),
            Some(KeyError::WrongPassword)
        );
    }

    #[test]
    fn a_photo_key_of_another_master_is_named_as_such() {
        let (master, kdf, blob) = quick_master("pw", None);
        let (_, json) = new_object_key(&master, "p").unwrap();
        let other = MasterKey::fresh().unwrap();
        assert_eq!(
            open_object_key(&other, "p", KEY_SOURCE_WRAPPED, &json).err(),
            Some(KeyError::OtherMaster)
        );
        let list: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(list[0]["masterId"], master.id());
        assert_eq!(master.id().len(), 16);
        // a blob whose id does not match its master is damaged
        let mut v: Value = serde_json::from_str(&blob).unwrap();
        v["id"] = Value::from(other.id());
        assert_eq!(
            open_quick("pw", &kdf, &v.to_string()).err(),
            Some(KeyError::Corrupt)
        );
        assert_eq!(open_quick("pw", &kdf, &blob).unwrap().0.id(), master.id());
    }

    #[test]
    fn master_blobs_of_a_newer_or_damaged_kind_are_refused() {
        let (_, kdf, blob) = quick_master("pw", None);
        let mut v: Value = serde_json::from_str(&blob).unwrap();
        v["v"] = Value::from(2);
        assert_eq!(
            open_quick("pw", &kdf, &v.to_string()).err(),
            Some(KeyError::Unsupported("master key"))
        );
        assert_eq!(open_quick("pw", &kdf, "{").err(), Some(KeyError::Corrupt));
    }

    /// The worker's library row, as the store sees it. `stale_reads` answers
    /// "empty" that many times even when a master is stored: two devices that
    /// both read before either wrote.
    #[derive(Default)]
    struct Store {
        slot: Mutex<Option<(String, String)>>,
        stale_reads: Mutex<u32>,
        puts: Mutex<u32>,
    }

    impl MasterStore for Store {
        async fn read(&self) -> Result<Option<(String, String)>, crate::CoreError> {
            let mut stale = self.stale_reads.lock().unwrap();
            if *stale > 0 {
                *stale -= 1;
                return Ok(None);
            }
            Ok(self.slot.lock().unwrap().clone())
        }

        async fn put_if_empty(
            &self,
            kdf: String,
            blob: String,
        ) -> Result<(String, String), crate::CoreError> {
            *self.puts.lock().unwrap() += 1;
            let mut slot = self.slot.lock().unwrap();
            Ok(slot.get_or_insert((kdf, blob)).clone())
        }
    }

    // These run the real KDF (600,000 rounds): in a debug build each takes a few seconds.

    #[tokio::test]
    async fn two_devices_racing_end_with_one_master() {
        let store = Store {
            stale_reads: Mutex::new(2),
            ..Store::default()
        };
        let (a, _) = ensure_master(&store, "pw", None).await.unwrap();
        let (b, _) = ensure_master(&store, "pw", None).await.unwrap();
        assert_eq!(a.bytes(), b.bytes(), "the loser uses the winner's master");
        assert_eq!(*store.puts.lock().unwrap(), 2);
        let (c, _) = ensure_master(&store, "pw", None).await.unwrap();
        assert_eq!(c.bytes(), a.bytes());
        assert_eq!(
            *store.puts.lock().unwrap(),
            2,
            "a stored master is never replaced"
        );
    }

    #[tokio::test]
    async fn a_stale_password_is_an_error_never_a_new_master() {
        let store = Store::default();
        let (first, _) = ensure_master(&store, "pw", None).await.unwrap();
        let before = store.slot.lock().unwrap().clone();
        assert!(matches!(
            ensure_master(&store, "changed elsewhere", None).await,
            Err(crate::CoreError::Corrupt(_))
        ));
        assert_eq!(*store.slot.lock().unwrap(), before);
        assert_eq!(*store.puts.lock().unwrap(), 1);
        let (again, _) = ensure_master(&store, "pw", None).await.unwrap();
        assert_eq!(again.bytes(), first.bytes());
    }

    #[tokio::test]
    async fn a_failed_store_leaves_nothing_and_the_next_try_starts_clean() {
        struct Failing;
        impl MasterStore for Failing {
            async fn read(&self) -> Result<Option<(String, String)>, crate::CoreError> {
                Ok(None)
            }
            async fn put_if_empty(
                &self,
                _: String,
                _: String,
            ) -> Result<(String, String), crate::CoreError> {
                Err(crate::CoreError::Network("gone".into()))
            }
        }
        // the crash case: the new master was never stored, so nothing was ever wrapped with it
        assert!(matches!(
            ensure_master(&Failing, "pw", None).await,
            Err(crate::CoreError::Network(_))
        ));
    }

    #[tokio::test]
    async fn a_master_stored_but_its_answer_lost_is_found_next_time() {
        /// Stores, then loses the reply once.
        #[derive(Default)]
        struct Lossy {
            inner: Store,
            lost: Mutex<bool>,
        }
        impl MasterStore for Lossy {
            async fn read(&self) -> Result<Option<(String, String)>, crate::CoreError> {
                self.inner.read().await
            }
            async fn put_if_empty(
                &self,
                kdf: String,
                blob: String,
            ) -> Result<(String, String), crate::CoreError> {
                let stored = self.inner.put_if_empty(kdf, blob).await?;
                let mut lost = self.lost.lock().unwrap();
                if !*lost {
                    *lost = true;
                    return Err(crate::CoreError::Network("timeout".into()));
                }
                Ok(stored)
            }
        }
        let store = Lossy::default();
        assert!(ensure_master(&store, "pw", None).await.is_err());
        let (first, _) = ensure_master(&store, "pw", None).await.unwrap();
        let (again, _) = ensure_master(&store, "pw", None).await.unwrap();
        assert_eq!(first.bytes(), again.bytes());
        assert_eq!(
            *store.inner.puts.lock().unwrap(),
            1,
            "the stored one is used, never a second"
        );
    }
}
