//! Arbitrary bytes as a stored part, with any length the index might claim.
#![no_main]
use dc_core::keys::ObjectKey;
use dc_core::v2::{Context, Opened, Role, block_span, open_part};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let key = ObjectKey::random().unwrap();
    let ctx = Context { object_id: "f", role: Role::Preview, tier: 1, part: 0, parts: 1 };
    let claimed = data.iter().take(8).fold(0u64, |n, b| n << 8 | u64::from(*b));
    for len in [claimed, data.len() as u64, (data.len() as u64).saturating_sub(105)] {
        assert!(open_part(&key, &ctx, data.to_vec(), len).is_err());
        let _ = Opened::open(data, &key, &ctx, len);
    }
    let _ = block_span(claimed, claimed / 3, claimed / 2);
    let _ = block_span(u64::MAX, u64::MAX - 1, u64::MAX - 1);
});
