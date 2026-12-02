//! A real part, then the fuzzer's damage: bytes flipped, cut or added, and a
//! length from the index that may be wrong. Opening never panics, and never
//! returns anything but the original bytes.
#![no_main]
use dc_core::keys::ObjectKey;
use dc_core::v2::{Context, Opened, Role, open_part, seal_part};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let [a, b, c, lie, rest @ ..] = data else { return };
    let len = (u32::from_be_bytes([0, *a, *b, *c]) % (3 * 65_536 + 100)) as usize;
    let plain = vec![0xA5; len];
    let key = ObjectKey::random().unwrap();
    let ctx = Context { object_id: "f", role: Role::Original, tier: 0, part: 0, parts: 1 };
    let mut sealed = seal_part(&key, &ctx, &plain).unwrap();
    let mut changed = false;
    for op in rest.chunks_exact(3) {
        let at = usize::from(u16::from_be_bytes([op[0], op[1]]));
        match op[2] % 3 {
            0 if !sealed.is_empty() => {
                let i = at % sealed.len();
                sealed[i] ^= op[2] | 1;
                changed = true;
            }
            1 if at < sealed.len() => {
                sealed.truncate(at);
                changed = true;
            }
            2 => {
                sealed.push(op[2]);
                changed = true;
            }
            _ => {}
        }
    }
    let claimed = match lie % 3 {
        0 => len as u64,
        1 => len as u64 + 1,
        _ => (len as u64).saturating_sub(1),
    };
    let honest = !changed && claimed == len as u64;
    if let Ok(opened) = Opened::open(&sealed, &key, &ctx, claimed) {
        for i in 0..opened.blocks() {
            let r = opened.block_range(i);
            if let Some(stored) = sealed.get(r.start as usize..r.end as usize) {
                let _ = opened.block(i, &mut stored.to_vec());
            }
        }
    }
    match open_part(&key, &ctx, sealed, claimed) {
        Ok(got) => assert!(got == plain && claimed == len as u64, "wrong bytes accepted"),
        Err(e) => assert!(!honest, "an honest part was refused: {e}"),
    }
});
