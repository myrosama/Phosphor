//! Format gates (CORE_PLAN §4.4): how devices on different core versions share
//! one library without misreading or rewriting what they do not understand.
//!
//! Every container and the library manifest carry feature bits in three sets,
//! as ext4 does: an unknown **compat** bit is ignored, an unknown **ro_compat**
//! bit makes the library read-only (shown, never written or maintained), an
//! unknown **incompat** bit makes the core refuse it. Bits are never reused.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::CoreError;

/// The newest manifest layout this core reads. A manifest asking for a newer
/// reader (`minReader`) is refused.
pub const READER_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Features {
    #[serde(default)]
    pub compat: u64,
    #[serde(default, rename = "roCompat")]
    pub ro_compat: u64,
    #[serde(default)]
    pub incompat: u64,
}

impl Features {
    /// What this core understands. Grows by adding bits, never by reusing one.
    pub const KNOWN: Features = Features { compat: 0, ro_compat: 0, incompat: 0 };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Access {
    ReadWrite,
    /// Show the library; never write, compact or convert it.
    ReadOnly,
    /// Ask for an update.
    Refuse,
}

/// What a core that knows `known` may do with data carrying `found`.
pub fn access(found: Features, known: Features) -> Access {
    if found.incompat & !known.incompat != 0 {
        Access::Refuse
    } else if found.ro_compat & !known.ro_compat != 0 {
        Access::ReadOnly
    } else {
        Access::ReadWrite
    }
}

/// The library's manifest row: held as JSON and changed only by merging, so
/// fields a newer core wrote survive an older core's update.
#[derive(Debug, Clone, PartialEq)]
pub struct LibraryManifest {
    raw: Map<String, Value>,
}

impl LibraryManifest {
    /// Rejects anything but an object whose known fields have the right types,
    /// so a damaged manifest never reads as "no features".
    pub fn parse(json: &str) -> Result<Self, CoreError> {
        let bad = |why: &str| CoreError::Corrupt(format!("library manifest: {why}"));
        let Value::Object(raw) = serde_json::from_str(json).map_err(|_| bad("not JSON"))? else {
            return Err(bad("not an object"));
        };
        if let Some(v) = raw.get("features") {
            Features::deserialize(v).map_err(|_| bad("features"))?;
        }
        if let Some(v) = raw.get("minReader") {
            v.as_u64().and_then(|n| u32::try_from(n).ok()).ok_or_else(|| bad("minReader"))?;
        }
        Ok(Self { raw })
    }

    pub fn to_json(&self) -> String {
        Value::Object(self.raw.clone()).to_string()
    }

    pub fn features(&self) -> Features {
        self.raw.get("features").and_then(|v| Features::deserialize(v).ok()).unwrap_or_default()
    }

    pub fn min_reader(&self) -> u32 {
        self.raw.get("minReader").and_then(Value::as_u64).and_then(|n| u32::try_from(n).ok()).unwrap_or(0)
    }

    /// What this core may do with the whole library.
    pub fn access(&self, reader_version: u32, known: Features) -> Access {
        if self.min_reader() > reader_version {
            return Access::Refuse;
        }
        access(self.features(), known)
    }

    /// Sets the fields in `patch`; every other field, known or not, stays.
    pub fn merge(&mut self, patch: Map<String, Value>) {
        self.raw.extend(patch);
    }
}

/// A device as the registry last saw it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DeviceSeen {
    /// The incompat bits its core understands.
    pub knows_incompat: u64,
    pub last_seen_unix: i64,
}

/// An incompat feature may be switched on only when every device seen within
/// `window_secs` can read it (SQLite's WAL lesson; staged as Git does).
/// Devices not seen for longer must update before they can open the library.
pub fn can_enable_incompat(bit: u64, devices: &[DeviceSeen], now_unix: i64, window_secs: i64) -> bool {
    devices
        .iter()
        .filter(|d| now_unix.saturating_sub(d.last_seen_unix) <= window_secs)
        .all(|d| d.knows_incompat & bit == bit)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const A: u64 = 1 << 0;
    const B: u64 = 1 << 1;

    fn f(compat: u64, ro_compat: u64, incompat: u64) -> Features {
        Features { compat, ro_compat, incompat }
    }

    #[test]
    fn unknown_compat_bits_are_ignored() {
        assert_eq!(access(f(A | B, 0, 0), f(0, 0, 0)), Access::ReadWrite);
    }

    #[test]
    fn an_unknown_ro_compat_bit_makes_it_read_only() {
        assert_eq!(access(f(0, B, 0), f(0, A, 0)), Access::ReadOnly);
        assert_eq!(access(f(0, A, 0), f(0, A, 0)), Access::ReadWrite);
    }

    #[test]
    fn an_unknown_incompat_bit_refuses_even_with_ro_compat_unknown_too() {
        assert_eq!(access(f(0, B, B), f(0, 0, A)), Access::Refuse);
        assert_eq!(access(f(0, 0, A), f(0, 0, A)), Access::ReadWrite);
    }

    #[test]
    fn every_combination_of_one_found_bit_per_set() {
        for known in 0..4u64 {
            for found in 0..4u64 {
                let unknown = found & !known != 0;
                assert_eq!(access(f(found, 0, 0), f(known, 0, 0)), Access::ReadWrite);
                assert_eq!(access(f(0, found, 0), f(0, known, 0)), if unknown { Access::ReadOnly } else { Access::ReadWrite });
                assert_eq!(access(f(0, 0, found), f(0, 0, known)), if unknown { Access::Refuse } else { Access::ReadWrite });
            }
        }
    }

    fn manifest(v: Value) -> LibraryManifest {
        LibraryManifest::parse(&v.to_string()).unwrap()
    }

    #[test]
    fn a_manifest_reads_its_features_and_min_reader() {
        let m = manifest(json!({"formatVersion": 1, "minReader": 1, "features": {"compat": 1, "roCompat": 2, "incompat": 4}}));
        assert_eq!(m.features(), f(1, 2, 4));
        assert_eq!(m.min_reader(), 1);
    }

    #[test]
    fn missing_fields_mean_nothing_special() {
        let m = manifest(json!({}));
        assert_eq!(m.features(), Features::default());
        assert_eq!(m.min_reader(), 0);
        assert_eq!(m.access(READER_VERSION, Features::KNOWN), Access::ReadWrite);
    }

    #[test]
    fn a_newer_min_reader_refuses() {
        let m = manifest(json!({"minReader": READER_VERSION + 1}));
        assert_eq!(m.access(READER_VERSION, Features::KNOWN), Access::Refuse);
        assert_eq!(m.access(READER_VERSION + 1, Features::KNOWN), Access::ReadWrite);
    }

    #[test]
    fn manifest_access_combines_min_reader_and_features() {
        let m = manifest(json!({"minReader": 1, "features": {"roCompat": B}}));
        assert_eq!(m.access(1, f(0, A, 0)), Access::ReadOnly);
        assert_eq!(m.access(0, f(0, B, 0)), Access::Refuse);
    }

    #[test]
    fn merging_keeps_fields_this_core_does_not_know() {
        let mut m = manifest(json!({"minReader": 1, "futureField": {"x": [1, 2]}, "features": {"compat": 1}}));
        m.merge(json!({"minReader": 2}).as_object().unwrap().clone());
        let back: Value = serde_json::from_str(&m.to_json()).unwrap();
        assert_eq!(back["minReader"], 2);
        assert_eq!(back["futureField"], json!({"x": [1, 2]}));
        assert_eq!(back["features"], json!({"compat": 1}));
    }

    #[test]
    fn a_manifest_that_is_not_an_object_is_rejected() {
        assert!(LibraryManifest::parse("[1]").is_err());
        assert!(LibraryManifest::parse("not json").is_err());
        assert!(LibraryManifest::parse(r#"{"minReader": "x"}"#).is_err());
        assert!(LibraryManifest::parse(r#"{"features": 3}"#).is_err());
    }

    #[test]
    fn a_feature_is_enabled_only_when_every_recent_device_reads_it() {
        let now = 1_000_000;
        let day = 86_400;
        let fresh_knows = DeviceSeen { knows_incompat: A, last_seen_unix: now - day };
        let fresh_doesnt = DeviceSeen { knows_incompat: 0, last_seen_unix: now - day };
        let stale_doesnt = DeviceSeen { knows_incompat: 0, last_seen_unix: now - 40 * day };
        assert!(can_enable_incompat(A, &[fresh_knows], now, 30 * day));
        assert!(!can_enable_incompat(A, &[fresh_knows, fresh_doesnt], now, 30 * day));
        assert!(can_enable_incompat(A, &[fresh_knows, stale_doesnt], now, 30 * day));
        assert!(can_enable_incompat(A, &[], now, 30 * day));
    }

    #[test]
    fn a_device_seen_in_the_future_counts_as_recent() {
        let now = 1_000_000;
        let ahead = DeviceSeen { knows_incompat: 0, last_seen_unix: now + 3600 };
        assert!(!can_enable_incompat(A, &[ahead], now, 86_400));
    }
}
