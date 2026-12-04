//! A pack's index as arbitrary bytes: the strict parser alone (a sealed index
//! never reaches it unauthenticated), and whole packs and `entries` text, which
//! must fail at the seal.
#![no_main]
use dc_core::keys::MasterKey;
use dc_core::pack::{decode_for_fuzzing, open_entries, open_trailer};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let _ = decode_for_fuzzing(data);
    let master = MasterKey::for_fuzzing().unwrap();
    assert!(open_trailer(&master, "p", data).is_err());
    if let Ok(text) = std::str::from_utf8(data) {
        assert!(open_entries(&master, "p", text).is_err());
    }
});
