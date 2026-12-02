//! The worker's key fields as arbitrary text: `kdf` and a photo's `objectKey`.
#![no_main]
use dc_core::keys::{Kdf, KEY_SOURCE_WRAPPED, MasterKey, open_object_key};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let Ok(text) = std::str::from_utf8(data) else { return };
    let _ = Kdf::parse(text);
    let master = MasterKey::for_fuzzing().unwrap();
    assert!(open_object_key(&master, "p", KEY_SOURCE_WRAPPED, text).is_err());
});
