//! Format fixtures are append-only (CORE_PLAN §11, K1.1): every release must read every fixture ever committed,
//! so a fixture file is never edited. A new format adds new files and new lines to `compat/FIXTURES.sha256`.

use sha2::{Digest, Sha256};

#[test]
fn committed_fixtures_are_never_changed() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../compat");
    let list =
        std::fs::read_to_string(dir.join("FIXTURES.sha256")).expect("compat/FIXTURES.sha256");
    let mut checked = 0;
    for line in list.lines().filter(|l| !l.trim().is_empty()) {
        let (want, name) = line.split_once("  ").expect("`<sha256>  <file>` per line");
        let bytes =
            std::fs::read(dir.join(name)).unwrap_or_else(|_| panic!("fixture {name} is missing"));
        let got: String = Sha256::digest(&bytes)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        assert_eq!(
            got, want,
            "fixture {name} changed — fixtures are append-only; add a new file instead"
        );
        checked += 1;
    }
    assert!(checked > 0);
}

/// The hashes as first committed: changing a fixture and its line in the list together still fails here.
const PINNED: &[&str] = &[
    "d46d6f40ea8d2daa7bbc3bc48c81cbdbec2a40eb370a88d8c85921551baa81c7  vectors.json",
    "16d55cc705af39f8d8d5afa91cc408e9f61a1a4c28e3e60d5d87b445da9e3dbf  v2-vectors.json",
    "08b79e0bdbbb235469aa43c4a0fa1d011b49e577dcf1861dbf6c713c131d5e5b  pack-vectors.json",
];

#[test]
fn pinned_fixture_lines_never_change() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../compat");
    let list = std::fs::read_to_string(dir.join("FIXTURES.sha256")).unwrap();
    for line in PINNED {
        assert!(
            list.lines().any(|l| l == *line),
            "pinned fixture line changed or removed: {line}"
        );
    }
}

#[test]
fn every_fixture_file_is_listed() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../compat");
    let list = std::fs::read_to_string(dir.join("FIXTURES.sha256")).unwrap();
    for entry in std::fs::read_dir(&dir).unwrap() {
        let name = entry.unwrap().file_name().into_string().unwrap();
        if name.ends_with(".json") || name.ends_with(".bin") {
            assert!(
                list.contains(&format!("  {name}")),
                "fixture {name} is not in compat/FIXTURES.sha256"
            );
        }
    }
}
