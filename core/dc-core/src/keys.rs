//! Keys for v2 (CORE_PLAN §5.1, K3 plan K3.2): every new photo has its own
//! random key, kept only wrapped, so destroying the wraps destroys the photo.
//!
//! ```text
//! password ─PBKDF2(kdf)→ KEK ─wraps→ master key            (library.masterKeyWrap)
//!                                      ├─wraps→ object key, one per photo (photos.objectKey)
//!                                      └─wraps→ the v1 library key (legacy, in masterKeyWrap)
//! ```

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
            pub fn random() -> Result<Self, KeyError> {
                let mut bytes = Zeroizing::new([0u8; 32]);
                crate::env::fill_random(&mut *bytes).map_err(|_| KeyError::Random)?;
                Ok(Self { bytes })
            }

            pub(crate) fn bytes(&self) -> &[u8; 32] {
                &self.bytes
            }
        }
    };
}

secret_key!(ObjectKey);

/// For fixtures and tests: fixed keys.
#[cfg(test)]
impl ObjectKey {
    pub(crate) fn from_raw(raw: [u8; 32]) -> Self {
        Self {
            bytes: Zeroizing::new(raw),
        }
    }
}

#[cfg(test)]
impl MasterKey {
    pub(crate) fn from_raw(raw: [u8; 32]) -> Self {
        Self {
            bytes: Zeroizing::new(raw),
        }
    }
}
secret_key!(MasterKey);
secret_key!(Kek);

/// How the KEK comes from the password: the worker's `kdf` field, as JSON.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Kdf {
    pub alg: String,
    pub iterations: u32,
    pub salt: String,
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

    pub fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }

    fn salt_bytes(&self) -> Result<Vec<u8>, KeyError> {
        crate::crypto::forgiving_base64(&self.salt).ok_or(KeyError::BadKdf)
    }

    /// Slow on purpose (~0.6 s on a phone): call it off the async threads.
    pub fn derive(&self, password: &str) -> Result<Kek, KeyError> {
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
    master: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    legacy: Option<String>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

/// A new master key for a library, wrapped by the password's KEK, with the
/// library's v1 key (if it has one) wrapped by the master. Returns the key
/// and the `kdf` and `masterKeyWrap` values to store. Slow (the KEK).
pub fn create_master(
    password: &str,
    legacy: Option<&crate::crypto::Key>,
) -> Result<(MasterKey, Kdf, String), KeyError> {
    let kdf = Kdf::new()?;
    let master = MasterKey::random()?;
    let blob = seal_master(&master, &kdf.derive(password)?, legacy, Map::new())?;
    Ok((master, kdf, blob))
}

fn seal_master(
    master: &MasterKey,
    kek: &Kek,
    legacy: Option<&crate::crypto::Key>,
    extra: Map<String, Value>,
) -> Result<String, KeyError> {
    let blob = MasterBlob {
        v: 1,
        master: wrap(
            kek.bytes(),
            Purpose::MasterByKek,
            MASTER_KEY_ID,
            "",
            master.bytes(),
        )?,
        legacy: legacy
            .map(|k| wrap(master.bytes(), Purpose::LegacyByMaster, "v1", "", k.raw()))
            .transpose()?,
        extra,
    };
    serde_json::to_string(&blob).map_err(|_| KeyError::Corrupt)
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

/// Opens a library's master key (and its v1 key, kept for old files). A
/// wrong password is an error, never a reason to make a new master.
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
    let master = unwrap(
        kdf.derive(password)?.bytes(),
        Purpose::MasterByKek,
        MASTER_KEY_ID,
        "",
        &blob.master,
    )
    .map_err(|e| match e {
        KeyError::Corrupt => KeyError::WrongPassword,
        other => other,
    })?;
    let master = MasterKey { bytes: master };
    let legacy = blob
        .legacy
        .as_deref()
        .map(|w| unwrap(master.bytes(), Purpose::LegacyByMaster, "v1", "", w))
        .transpose()?
        .map(crate::crypto::Key::from_secret);
    Ok((master, legacy))
}

/// A password change: the same master under a new KEK (one key rewritten,
/// never the photos). Needs the master already open.
pub fn rewrap_master(
    master: &MasterKey,
    legacy: Option<&crate::crypto::Key>,
    old_blob: &str,
    new_password: &str,
) -> Result<(Kdf, String), KeyError> {
    let kdf = Kdf::new()?;
    let extra = parse_blob(old_blob)?.extra;
    let blob = seal_master(master, &kdf.derive(new_password)?, legacy, extra)?;
    Ok((kdf, blob))
}

/// One entry of a photo's `objectKey` list. Unknown fields are kept.
#[derive(Serialize, Deserialize)]
struct WrapEntry {
    #[serde(rename = "keyId")]
    key_id: String,
    wrap: String,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

/// A new photo's key and its `objectKey` value (`[{keyId: "master", wrap}]`).
pub fn new_object_key(
    master: &MasterKey,
    object_id: &str,
) -> Result<(ObjectKey, String), KeyError> {
    let key = ObjectKey::random()?;
    let entry = WrapEntry {
        key_id: MASTER_KEY_ID.to_owned(),
        wrap: wrap(
            master.bytes(),
            Purpose::ObjectByMaster,
            MASTER_KEY_ID,
            object_id,
            key.bytes(),
        )?,
        extra: Map::new(),
    };
    let json = serde_json::to_string(&[entry]).map_err(|_| KeyError::Corrupt)?;
    Ok((key, json))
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
    if object_key.len() > JSON_CAP {
        return Err(KeyError::Corrupt);
    }
    let entries: Vec<WrapEntry> =
        serde_json::from_str(object_key).map_err(|_| KeyError::Corrupt)?;
    let entry = entries
        .iter()
        .find(|e| e.key_id == MASTER_KEY_ID)
        .ok_or(KeyError::Corrupt)?;
    let bytes = unwrap(
        master.bytes(),
        Purpose::ObjectByMaster,
        MASTER_KEY_ID,
        object_id,
        &entry.wrap,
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
/// 2. so nothing is wrapped with a master that is not stored;
/// 3. a failed unwrap is an error, never a new master.
pub async fn ensure_master<S: MasterStore>(
    store: &S,
    password: &str,
    legacy: Option<&crate::crypto::Key>,
) -> Result<(MasterKey, Option<crate::crypto::Key>), crate::CoreError> {
    let (kdf, blob) = match store.read().await? {
        Some(stored) => stored,
        None => {
            // ours is wiped when it loses; only what the store holds is used
            let (_ours, kdf, blob) = create_master(password, legacy).map_err(core_error)?;
            store.put_if_empty(kdf.to_json(), blob).await?
        }
    };
    open_master(password, &kdf, &blob).map_err(core_error)
}

fn core_error(e: KeyError) -> crate::CoreError {
    match e {
        KeyError::WrongPassword | KeyError::Corrupt | KeyError::BadKdf => {
            crate::CoreError::Corrupt(e.to_string())
        }
        KeyError::Unsupported(_) | KeyError::Random => crate::CoreError::Internal(e.to_string()),
    }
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
        let master = MasterKey::random().unwrap();
        let blob =
            seal_master(&master, &kdf.derive(password).unwrap(), legacy, Map::new()).unwrap();
        (master, kdf.to_json(), blob)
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
        let master = MasterKey::random().unwrap();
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
        let master = MasterKey::random().unwrap();
        let (_, json) = new_object_key(&master, "photo-1").unwrap();
        assert_eq!(
            open_object_key(&master, "photo-2", KEY_SOURCE_WRAPPED, &json).err(),
            Some(KeyError::Corrupt)
        );
        let other = MasterKey::random().unwrap();
        assert_eq!(
            open_object_key(&other, "photo-1", KEY_SOURCE_WRAPPED, &json).err(),
            Some(KeyError::Corrupt)
        );
        let list: Vec<WrapEntry> = serde_json::from_str(&json).unwrap();
        // the same bytes unwrapped as a legacy key: the purpose is bound
        assert_eq!(
            unwrap(
                master.bytes(),
                Purpose::LegacyByMaster,
                MASTER_KEY_ID,
                "photo-1",
                &list[0].wrap
            )
            .err(),
            Some(KeyError::Corrupt)
        );
    }

    #[test]
    fn album_wraps_and_unknown_fields_are_tolerated_and_the_master_wrap_required() {
        let master = MasterKey::random().unwrap();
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
        let master = MasterKey::random().unwrap();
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
            serde_json::from_str::<Vec<WrapEntry>>(&json).unwrap()[0]
                .wrap
                .as_str(),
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
        let (new_kdf, new_blob) =
            rewrap_master(&master, Some(&v1), &with_extra.to_string(), "new").unwrap();
        assert_ne!(new_kdf.to_json(), kdf);
        let (opened, legacy) = open_master("new", &new_kdf.to_json(), &new_blob).unwrap();
        assert_eq!(opened.bytes(), master.bytes());
        assert_eq!(legacy.unwrap().raw(), v1.raw());
        assert_eq!(
            serde_json::from_str::<Value>(&new_blob).unwrap()["recovery"],
            "kept"
        );
        assert_eq!(
            open_master("old", &new_kdf.to_json(), &new_blob).err(),
            Some(KeyError::WrongPassword)
        );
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
}
