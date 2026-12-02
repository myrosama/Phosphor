//! The v2 fixtures (K3 plan K3.4): byte-exact vectors every release must read
//! forever, and the ones the website's reader (K7) is checked against.
//! `compat/v2-vectors.json` is written once by the ignored test below and then
//! only appended to, like every fixture (K1.1).

#![allow(clippy::cast_possible_truncation)] // fixture sizes are small

use base64::Engine as _;
use serde_json::{Value, json};
use sha2::Digest;

use crate::format::Features;
use crate::keys::{Kdf, MASTER_KEY_ID, MasterKey, ObjectKey, Purpose, wrap_with};
use crate::v2::{Context, Role, open_part, seal_with};

const PASSWORD: &str = "correct horse battery staple";
const OBJECT_ID: &str = "photo-1";
const LENGTHS: [usize; 6] = [0, 1, 65_535, 65_536, 65_537, 131_077];

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn plaintext(len: usize) -> Vec<u8> {
    (0..len).map(|i| ((i * 31 + 7) % 251) as u8).collect()
}

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn context(len_index: usize) -> Context<'static> {
    // vary the place too, so a reader that ignores it fails
    Context {
        object_id: OBJECT_ID,
        role: [Role::Original, Role::Preview, Role::Thumbnail, Role::Micro][len_index % 4],
        tier: (len_index % 3) as u8,
        part: (len_index % 2) as u32,
        parts: 2,
    }
}

fn vectors() -> Value {
    let object_key = [0x11u8; 32];
    let salt = [0x22u8; 32];
    let prefix = [0x33u8; 7];
    let parts: Vec<Value> = LENGTHS
        .iter()
        .enumerate()
        .map(|(n, &len)| {
            let c = context(n);
            let sealed = seal_with(
                &ObjectKey::from_raw(object_key),
                &c,
                &plaintext(len),
                Features::default(),
                &salt,
                &prefix,
            )
            .unwrap();
            json!({
                "objectId": c.object_id, "role": c.role as u8, "tier": c.tier,
                "part": c.part, "parts": c.parts, "length": len,
                "sealedSha256": hex(&sha2::Sha256::digest(&sealed)), "sealedB64": b64(&sealed),
            })
        })
        .collect();

    let kdf = Kdf::with(crate::keys::KDF_ITERATIONS, &[0x44; 32]);
    let kek = kdf.derive(PASSWORD).unwrap();
    let master = [0x55u8; 32];
    let legacy = [0x66u8; 32];
    let nonce = [0x77u8; 12];
    let master_wrap = wrap_with(
        kek.bytes(),
        Purpose::MasterByKek,
        MASTER_KEY_ID,
        "",
        &master,
        &nonce,
    )
    .unwrap();
    let object_wrap = wrap_with(
        &master,
        Purpose::ObjectByMaster,
        MASTER_KEY_ID,
        OBJECT_ID,
        &object_key,
        &nonce,
    )
    .unwrap();
    let legacy_wrap =
        wrap_with(&master, Purpose::LegacyByMaster, "v1", "", &legacy, &nonce).unwrap();
    json!({
        "format": "DC2 container v1 and key wraps v1 (docs/mobile/plans/K3-keys-v2.md)",
        "plaintext": "byte i = (i * 31 + 7) % 251",
        "objectKeyHex": hex(&object_key), "saltHex": hex(&salt), "noncePrefixHex": hex(&prefix),
        "parts": parts,
        "keys": {
            "password": PASSWORD, "kdf": serde_json::to_value(&kdf).unwrap(), "kekHex": hex(kek.bytes()),
            "masterKeyHex": hex(&master), "legacyKeyHex": hex(&legacy), "wrapNonceHex": hex(&nonce),
            "masterWrap": master_wrap, "objectId": OBJECT_ID, "objectWrap": object_wrap, "legacyWrap": legacy_wrap,
        },
    })
}

fn path() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../compat/v2-vectors.json")
}

#[test]
#[ignore = "writes compat/v2-vectors.json once; fixtures are never rewritten"]
fn write_v2_vectors() {
    assert!(
        !path().exists(),
        "v2-vectors.json exists: fixtures are append-only"
    );
    std::fs::write(
        path(),
        serde_json::to_string_pretty(&vectors()).unwrap() + "\n",
    )
    .unwrap();
}

#[test]
fn the_committed_v2_vectors_are_read_and_reproduced() {
    let committed: Value = serde_json::from_str(&std::fs::read_to_string(path()).unwrap()).unwrap();
    assert_eq!(
        committed,
        vectors(),
        "this build seals or wraps differently from the frozen format"
    );
    // and read back from the committed bytes themselves
    let key = ObjectKey::from_raw([0x11; 32]);
    for (n, part) in committed["parts"].as_array().unwrap().iter().enumerate() {
        let sealed = base64::engine::general_purpose::STANDARD
            .decode(part["sealedB64"].as_str().unwrap())
            .unwrap();
        let len = part["length"].as_u64().unwrap();
        assert_eq!(
            open_part(&key, &context(n), sealed, len).unwrap(),
            plaintext(len as usize)
        );
    }
    let keys = &committed["keys"];
    let master = MasterKey::from_raw([0x55; 32]);
    let opened = crate::keys::open_object_key(
        &master,
        OBJECT_ID,
        crate::keys::KEY_SOURCE_WRAPPED,
        &json!([{ "keyId": "master", "wrap": keys["objectWrap"] }]).to_string(),
    )
    .unwrap();
    assert_eq!(hex(opened.bytes()), committed["objectKeyHex"]);
    let blob =
        json!({ "v": 1, "master": keys["masterWrap"], "legacy": keys["legacyWrap"] }).to_string();
    let (master, legacy) =
        crate::keys::open_master(PASSWORD, &keys["kdf"].to_string(), &blob).unwrap();
    assert_eq!(hex(master.bytes()), keys["masterKeyHex"]);
    assert_eq!(hex(legacy.unwrap().raw()), keys["legacyKeyHex"]);
}
