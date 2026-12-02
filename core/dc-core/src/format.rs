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

/// The library holds v2 objects (K3's container and wrapped keys); older
/// cores cannot read them. Numbered now so every implementation agrees; it
/// joins `KNOWN`, and `READER_VERSION` becomes 2, when reads on v2 land (K4).
pub const INCOMPAT_V2_OBJECTS: u64 = 1 << 0;
/// How long a device may go unseen before it no longer holds back a new
/// incompat feature (D40's working default).
pub const MIN_READER_WINDOW_SECS: i64 = 30 * 24 * 3600;

impl Features {
    /// What this core understands. Grows by adding bits, never by reusing one.
    pub const KNOWN: Features = Features {
        compat: 0,
        ro_compat: 0,
        incompat: 0,
    };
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
            v.as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .ok_or_else(|| bad("minReader"))?;
        }
        Ok(Self { raw })
    }

    pub fn to_json(&self) -> String {
        Value::Object(self.raw.clone()).to_string()
    }

    pub fn features(&self) -> Features {
        self.raw
            .get("features")
            .and_then(|v| Features::deserialize(v).ok())
            .unwrap_or_default()
    }

    pub fn min_reader(&self) -> u32 {
        self.raw
            .get("minReader")
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok())
            .unwrap_or(0)
    }

    /// What this core may do with the whole library.
    pub fn access(&self, reader_version: u32, known: Features) -> Access {
        if self.min_reader() > reader_version {
            return Access::Refuse;
        }
        access(self.features(), known)
    }

    /// Sets the fields in `patch`, merging nested objects; every other field, known or not, stays. Feature bits
    /// are only ever added and `minReader` never falls: a stale core's patch cannot unlock what a newer one
    /// locked. A patch that leaves a known field of the wrong type is refused and nothing changes.
    pub fn merge(&mut self, patch: Map<String, Value>) -> Result<(), CoreError> {
        let (before, floor) = (self.features(), self.min_reader());
        let mut raw = self.raw.clone();
        deep_merge(&mut raw, patch);
        let mut merged = Self::parse(&Value::Object(raw).to_string())?;
        let after = merged.features();
        let union = [
            ("compat", before.compat | after.compat),
            ("roCompat", before.ro_compat | after.ro_compat),
            ("incompat", before.incompat | after.incompat),
        ];
        if union.iter().any(|(_, bits)| *bits != 0)
            && let Value::Object(f) = merged
                .raw
                .entry("features")
                .or_insert_with(|| Value::Object(Map::new()))
        {
            for (key, bits) in union.into_iter().filter(|(_, bits)| *bits != 0) {
                f.insert(key.to_owned(), bits.into());
            }
        }
        if floor > merged.min_reader() {
            merged.raw.insert("minReader".to_owned(), floor.into());
        }
        *self = merged;
        Ok(())
    }
}

fn deep_merge(into: &mut Map<String, Value>, patch: Map<String, Value>) {
    for (key, value) in patch {
        if let Value::Object(inner) = value {
            if let Some(Value::Object(existing)) = into.get_mut(&key) {
                deep_merge(existing, inner);
                continue;
            }
            into.insert(key, Value::Object(inner));
        } else {
            into.insert(key, value);
        }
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
/// `now_unix` must be the worker's clock, not the phone's (a phone set to 2030
/// would see every other device as stale). With no device seen within the
/// window — none known, a registry that failed to load, a clock far ahead — the
/// answer is no.
pub fn can_enable_incompat(
    bit: u64,
    devices: &[DeviceSeen],
    now_unix: i64,
    window_secs: i64,
) -> bool {
    let mut recent = devices
        .iter()
        .filter(|d| now_unix.saturating_sub(d.last_seen_unix) <= window_secs)
        .peekable();
    window_secs > 0 && recent.peek().is_some() && recent.all(|d| d.knows_incompat & bit == bit)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn v2_objects_wait_for_every_device_seen_within_30_days() {
        let now = 2_000_000_000;
        let day = 24 * 3600;
        let new = |days_ago: i64| DeviceSeen {
            knows_incompat: INCOMPAT_V2_OBJECTS,
            last_seen_unix: now - days_ago * day,
        };
        let old = |days_ago: i64| DeviceSeen {
            knows_incompat: 0,
            last_seen_unix: now - days_ago * day,
        };
        let gate = |devices: &[DeviceSeen]| {
            can_enable_incompat(INCOMPAT_V2_OBJECTS, devices, now, MIN_READER_WINDOW_SECS)
        };
        assert!(gate(&[new(0), new(29)]));
        assert!(!gate(&[new(0), old(30)]), "exactly 30 days still counts");
        assert!(
            !gate(&[new(0), old(29)]),
            "an old phone used this month holds it back"
        );
        assert!(
            gate(&[new(0), old(31)]),
            "one unseen for a month must update first"
        );
        assert!(!gate(&[]));
        assert_eq!(
            Features::KNOWN.incompat & INCOMPAT_V2_OBJECTS,
            0,
            "not before K4 reads v2"
        );
    }

    const A: u64 = 1 << 0;
    const B: u64 = 1 << 1;

    fn f(compat: u64, ro_compat: u64, incompat: u64) -> Features {
        Features {
            compat,
            ro_compat,
            incompat,
        }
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
                assert_eq!(
                    access(f(0, found, 0), f(0, known, 0)),
                    if unknown {
                        Access::ReadOnly
                    } else {
                        Access::ReadWrite
                    }
                );
                assert_eq!(
                    access(f(0, 0, found), f(0, 0, known)),
                    if unknown {
                        Access::Refuse
                    } else {
                        Access::ReadWrite
                    }
                );
            }
        }
    }

    fn manifest(v: Value) -> LibraryManifest {
        LibraryManifest::parse(&v.to_string()).unwrap()
    }

    #[test]
    fn a_manifest_reads_its_features_and_min_reader() {
        let m = manifest(
            json!({"formatVersion": 1, "minReader": 1, "features": {"compat": 1, "roCompat": 2, "incompat": 4}}),
        );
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
        assert_eq!(
            m.access(READER_VERSION + 1, Features::KNOWN),
            Access::ReadWrite
        );
    }

    #[test]
    fn manifest_access_combines_min_reader_and_features() {
        let m = manifest(json!({"minReader": 1, "features": {"roCompat": B}}));
        assert_eq!(m.access(1, f(0, A, 0)), Access::ReadOnly);
        assert_eq!(m.access(0, f(0, B, 0)), Access::Refuse);
    }

    #[test]
    fn merging_keeps_fields_this_core_does_not_know() {
        let mut m = manifest(
            json!({"minReader": 1, "futureField": {"x": [1, 2]}, "features": {"compat": 1}}),
        );
        m.merge(json!({"minReader": 2}).as_object().unwrap().clone())
            .unwrap();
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
        let fresh_knows = DeviceSeen {
            knows_incompat: A,
            last_seen_unix: now - day,
        };
        let fresh_doesnt = DeviceSeen {
            knows_incompat: 0,
            last_seen_unix: now - day,
        };
        let stale_doesnt = DeviceSeen {
            knows_incompat: 0,
            last_seen_unix: now - 40 * day,
        };
        assert!(can_enable_incompat(A, &[fresh_knows], now, 30 * day));
        assert!(!can_enable_incompat(
            A,
            &[fresh_knows, fresh_doesnt],
            now,
            30 * day
        ));
        assert!(can_enable_incompat(
            A,
            &[fresh_knows, stale_doesnt],
            now,
            30 * day
        ));
        assert!(
            !can_enable_incompat(A, &[], now, 30 * day),
            "nothing to check: no"
        );
        assert!(
            !can_enable_incompat(A, &[stale_doesnt], now, 30 * day),
            "only stale devices: no"
        );
        assert!(
            !can_enable_incompat(A, &[fresh_knows], now, 0),
            "no window: no"
        );
        assert!(
            !can_enable_incompat(A, &[fresh_knows], now + 400 * day, 30 * day),
            "a clock far ahead sees nobody recent: no"
        );
    }

    fn patch(v: Value) -> Map<String, Value> {
        v.as_object().unwrap().clone()
    }

    #[test]
    fn a_stale_patch_never_drops_feature_bits_or_lowers_min_reader() {
        let mut m = manifest(
            json!({"minReader": 3, "features": {"compat": 1, "roCompat": 2, "incompat": 4}}),
        );
        m.merge(patch(json!({"minReader": 1, "features": {"compat": 8}})))
            .unwrap();
        assert_eq!(m.features(), f(9, 2, 4));
        assert_eq!(m.min_reader(), 3);
    }

    #[test]
    fn a_wrongly_typed_patch_is_refused_and_changes_nothing() {
        let mut m = manifest(json!({"minReader": 1, "features": {"incompat": 4}}));
        let before = m.clone();
        for bad in [
            json!({"features": "x"}),
            json!({"minReader": -1}),
            json!({"features": null}),
            json!({"features": {"incompat": "4"}}),
        ] {
            assert!(m.merge(patch(bad.clone())).is_err(), "{bad}");
            assert_eq!(m, before);
        }
        assert_eq!(m.access(READER_VERSION, Features::KNOWN), Access::Refuse);
    }

    #[test]
    fn nested_unknown_fields_survive_a_merge() {
        let mut m = manifest(json!({"lease": {"holder": "a", "future": [1]}}));
        m.merge(patch(json!({"lease": {"holder": "b"}}))).unwrap();
        let back: Value = serde_json::from_str(&m.to_json()).unwrap();
        assert_eq!(back["lease"], json!({"holder": "b", "future": [1]}));
    }

    #[test]
    fn a_device_seen_in_the_future_counts_as_recent() {
        let now = 1_000_000;
        let ahead = DeviceSeen {
            knows_incompat: 0,
            last_seen_unix: now + 3600,
        };
        assert!(!can_enable_incompat(A, &[ahead], now, 86_400));
    }
}
