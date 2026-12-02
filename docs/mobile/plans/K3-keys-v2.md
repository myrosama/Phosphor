# K3 — Keys and the v2 container

**Phase K3 of [CORE_PLAN.md](../../plan/CORE_PLAN.md) §13** (approved, SPEC
D40; decisions 1 and 7 in §14). This plan is written before the code
(GATES.md, Gate 1). Each sub-task goes through the four gates and is
recorded the same sitting.

**Why:**
- Delete becomes final (D36): every new photo gets its own random key, kept
  only wrapped. Destroying the wraps destroys the photo, whatever Telegram
  keeps.
- Every byte is checked before a viewer gets it, in 64 KiB blocks, so a
  range read (video seeking, a slice of a pack) is decrypted and verified
  on its own.
- A wrong pointer, or a part swapped between files, fails at once instead
  of decrypting to garbage.

**Branch** `core/k3-keys` (on `core/k2-index`). The v1 format and its
fixtures are frozen: v1 stays readable forever (`crypto.rs` only gains two
crate-internal accessors for the legacy wrap).

## What K3 does not change

- **Nothing new reaches the live library.** No v2 bytes, wraps or
  `masterKeyWrap` are written to the live worker during K3. Writing v2 is
  K5, behind Linux's v2 routes and the server-mode decision below.
- **No app change.** The iPhone app keeps reading v1; K4 moves reads to v2.

## K3.1 — The v2 container (`dc-core/src/v2.rs`, pure)

Every new stored file is one or more **parts** (each ≤ 19 MiB of plaintext,
under Telegram's 20 MB download cap). Each part is one container.

**Header, 89 bytes, fixed:**

| Offset | Bytes | Field |
|---|---|---|
| 0 | 3 | magic `DC2` |
| 3 | 1 | header version, `1` |
| 4 | 4 / 4 / 4 | feature bits: compat, ro_compat, incompat (u32, big-endian; one numbering with the library manifest's) |
| 16 | 1 | algorithm id: `1` = AES-256-GCM blocks, keys by HKDF-SHA256 |
| 17 | 1 | block size code: log2 of the size; `16` = 64 KiB |
| 18 | 32 | salt (random) |
| 50 | 7 | nonce prefix (random) |
| 57 | 32 | key commitment |

- **Unknown bits** go through K1's `access()`:
  - an unknown incompat bit refuses;
  - an unknown ro_compat bit reads;
  - an unknown compat bit is ignored.
- **An unknown algorithm or block size refuses.**

**Keys:**
- `PRK = HKDF-Extract(salt, object_key)`.
- `file_key = HKDF-Expand(PRK, "dc2 key" ‖ header[0..57] ‖ context, 32)`.
- `commit = HKDF-Expand(PRK, "dc2 commit" ‖ header[0..57] ‖ context, 32)`.
- **Context**, fixed-width and length-prefixed:
  - object id length (u16), then the id's bytes;
  - role (u8: original, preview, thumbnail, micro);
  - tier (u8);
  - part index (u32);
  - part count (u32).
- **The commitment is compared in constant time** (`subtle`) before any
  block is decrypted. A wrong key, object, role, part index or part count
  fails there.

**Blocks:**
- The plaintext is cut into 64 KiB blocks; there are `max(1, ⌈len / 64 KiB⌉)`
  of them.
- Block `i` is `AES-256-GCM(file_key, nonce, block)` with nonce = prefix
  (7) ‖ `i` (u32, big-endian) ‖ last flag (1 byte, `1` only on the last
  block). Each block is 64 KiB + a 16-byte tag; the last may be shorter.

**End-of-file rules:**
- An exact multiple of 64 KiB ends on a full block flagged last.
- An empty part is one empty block, flagged last.
- **The reader takes the plaintext length from the index, never from
  Telegram.** From it the reader computes the block count and the exact
  ciphertext length, and refuses anything else:
  - trailing bytes;
  - a short file;
  - a last flag missing, or set on an earlier block.

**A range map:** a plaintext byte range of an object → its parts
(`chunk_plan::plan_range`, as v1) → their blocks (`v2::block_span`) → the
ciphertext byte ranges to fetch. `examples/v2_roundtrip.rs` shows the two
composed; K4 uses them for seeking.

**API:**
- `seal_part(object_key, context, plaintext) -> Vec<u8>`: draws its salt and
  nonce prefix through `env::fill_random`, so the simulation reproduces
  them.
- `Opened::open(header, object_key, context, plaintext_len)`: checks the
  commitment.
- `Opened::block(i, bytes)`: decrypts and checks one block.
- `open_part(...)`: the whole part at once.

## K3.2 — Keys (`dc-core/src/keys.rs`)

```
password ─PBKDF2(kdf)→ KEK ─wraps→ random master key   (library.masterKeyWrap)
                                       ├─wraps→ random object key, one per photo (photos.objectKey)
                                       └─wraps→ today's v1 library key (legacy, inside masterKeyWrap)
```

- **`MasterKey`, `ObjectKey`, `Kek`:** 32 random bytes each, wiped on drop,
  Debug redacted, never logged.
- **The KEK is its own key, never the v1 key used raw.** It is
  PBKDF2-HMAC-SHA256 over the password with a fresh 32-byte salt.
  - The parameters go in the worker's `kdf` field, e.g. `{"alg":
    "pbkdf2-sha256", "iterations": 600000, "salt": …}`.
  - It is derived off the async threads.
  - Today the phone gets the password from `zke-config`, so the iteration
    count buys little yet. It is recorded so it can rise later.
  - PBKDF2, because WebCrypto has it and has no Argon2.
- **A wrap** is `1` (version) ‖ nonce (12) ‖ AES-256-GCM(wrapping key, the
  key) = 61 bytes, in base64. Its AAD binds what the wrap is for:
  - `"dc wrap v1"`;
  - the purpose (u8: master by KEK, object by master, legacy by master);
  - `keyId` (length-prefixed);
  - the subject: the object id for object keys, empty for the master.

  So a wrap copied onto another photo, or used for another purpose, fails.
- **`objectKey`** (opaque to the worker) is a JSON list `[{keyId, wrap}]`.
  - The `master` wrap is always there (agreed with Linux 2026-12-01).
  - Album keys are extra wraps later.
- **`keySource`:** `wrapped`. It is the only value written, and an unknown
  one is refused.
- **`masterKeyWrap`** (opaque to the worker) is a versioned JSON blob: the
  master wrapped by the KEK, plus the v1 library key wrapped by the master
  when the library has one.
  - The legacy wrap is what keeps old files readable after a password
    change.

**The data-loss trap: creating the master key.** These are invariants, with
simulation tests:
1. **Created only by compare-and-swap** on `masterKeyWrap` being empty,
   then read back. If another device won the race, its master is used and
   this one is wiped.
2. **Nothing is wrapped with a master until it is confirmed stored.**
3. **A failed unwrap is an error, never a new master.** No code path writes
   a wrap over an existing one, except a deliberate rewrap (a password
   change) that unwrapped the old one first.

Simulation tests cover:
- two devices racing the first creation;
- a device with a stale password;
- a crash between creating and storing.

## K3.3 — The minimum-reader gate

- **Bits and version:** a named incompat bit for v2 objects in the library;
  `READER_VERSION` becomes 2 when the core reads v2.
- **The gate:** the bit is switched on only when K1's `can_enable_incompat`
  passes over the device registry, i.e. every device seen within 30 days
  reads v2 (D40 working default).
- **Until Linux's `library` and `devices` tables are live,** this runs against
  the `dc-sim` fake only, as K2 did.

## K3.4 — Fixtures, vectors, tests

- **Fixtures:** v2 containers and wraps from fixed keys, salts and nonces
  are appended to `core/compat/` and `FIXTURES.sha256` (append-only, K1.1).
- **Vectors for Linux:** `core/compat/v2-vectors.json` itself is the byte-exact
  set for the website's reader (K7). *(Changed while building:
  `emit_vectors.rs` stays v1-only.)* Its wraps share one fixed nonce, which is
  fine for public test keys only; K7 must not copy that.
- **Named tests, one per rule:**
  - exact multiple of the block size; empty part; one byte; one byte over a
    block;
  - trailing bytes; truncated; the last flag missing or early;
  - a block dropped, swapped, duplicated, or taken from another part or
    object;
  - a flipped header byte; a wrong key (fails at the commitment);
  - a size in the index that is too big or too small;
  - wraps moved to another object or purpose;
  - unknown incompat, ro_compat and compat bits.
- **Property loops (CI, seeded):**
  - round trips at lengths around every block boundary, up to a full part;
  - one flipped bit anywhere fails;
  - every range read equals the same slice of a whole-part decrypt.
- **HKDF** is written over the `hmac` crate already pinned (one 32-byte
  output is two HMAC calls; no new dependency), checked against RFC 5869's
  vectors. *(Changed while building: the plan first named the `hkdf` crate.)*
- **Fuzzing** (Gate 2, on the Mac): a `cargo-fuzz` target on the header and
  block parser, and one on the wrap and `objectKey` parsers. It runs on a
  nightly toolchain installed for the user only. CI keeps the seeded loops.

## Gate 2 (natural conditions)

- **A live round trip on the test chat:**
  - about 40 MB is sealed into v2 parts and sent as documents;
  - range reads across a part boundary and a block boundary are decrypted;
  - every byte is compared by hash.

  Test chat only; nothing goes into the live library.
- **Safari** (the Mac's share of live test 14):
  - the vectors decrypt with WebCrypto in Safari on the Mac and in iOS
    Safari on the Simulator (HKDF and AES-GCM per block);
  - the time per 64 KiB block is measured, as Linux did for Chrome
    (68 µs) and Firefox (199 µs). **This decides whether 64 KiB holds**
    before the size is frozen.
- **Speed on the operator's iPhone:** seal and open of a 19 MiB part (the
  v1 code decrypts at 2.9 GB/s).

## Asks

- **Linux:**
  - A set-if-empty write for `masterKeyWrap` + `kdf` that returns the
    stored value when it loses.
  - Whatever changes the `zke-config` password must rewrap `masterKeyWrap`
    in the same write. Otherwise every phone sees "wrong password" with no
    way out.
  - Confirm `objectKey` and `masterKeyWrap` are stored as opaque text, as
    agreed.
- **The operator:** what wraps the master key for libraries whose password
  the worker holds (WORKER_V2 §7, parked). It does not block K3: the codec
  and the object keys are the same either way, and only the master's wrap
  changes. It blocks v2 going live (K5). The choices are in
  `docs/plan/QUESTIONS.md`.

## Not in K3

- Packs and their trailers, and uploads in v2: K5.
- Reads on v2 in the media server, and video in the core: K4.
- Shredding a photo end to end (with the worker's purge): K5/K6.
- Unencrypted libraries keep today's plain uploads.

## As built (2026-12-02)

- **`v2.rs`:** the container as planned.
  - The 89-byte header and HKDF keys bound to the object, role, tier and
    part.
  - The commitment is compared in constant time before any block.
  - 64 KiB blocks with the last-block flag.
  - The plaintext length always comes from the caller.
  - `block_span` maps a byte range to the blocks to fetch.
  - HKDF is two HMAC calls over the `hmac` crate already pinned, so no new
    dependency; it is checked against RFC 5869's cases 1 and 3.
- **`keys.rs`:**
  - `ObjectKey`, `MasterKey` and `Kek` (wiped, never printed).
  - `Kdf`: PBKDF2-SHA256, 600,000 rounds. Parsing refuses other
    algorithms, fewer than 100,000 or more than 10,000,000 rounds, and salts
    outside 16–64 bytes.
  - Wraps bound to their photo and purpose.
  - `objectKey` lists: album wraps and unknown fields are tolerated; the
    master's wrap is required.
  - `masterKeyWrap`: versioned, with unknown fields kept on a rewrap.
  - `ensure_master` over a `MasterStore`: set-if-empty, then read back.
- **`format.rs`:**
  - `INCOMPAT_V2_OBJECTS` (bit 0) and the 30-day window are named.
  - The bit joins `KNOWN`, and `READER_VERSION` becomes 2, only when K4
    reads v2. Until then a v2 library would claim a reader that cannot show
    it.
- **`crypto.rs`:** two crate-internal accessors for the legacy wrap. The v1
  format and its fixtures are unchanged.
- **Fixtures:** `core/compat/v2-vectors.json` (440 KB), pinned in
  `FIXTURES.sha256`. It holds 6 parts (0 B to 128 KiB + 5) and every wrap.
  The test re-seals them and also reads the committed bytes back.
- **Tests:** v2 16, keys 11, and the gate.
  - The master-key race, the stale password and the failed store are unit
    tests over an in-memory store. The worker's real route is K5, with Linux.
- **Fuzzing (`core/fuzz`, nightly, outside the workspace):**
  - `v2_mutate`: a real part, damaged; it must never open to anything but
    the original;
  - `v2_parse`: arbitrary bytes as a part;
  - `keys_parse`: arbitrary `kdf` and `objectKey` text.

## Gate 2 (2026-12-02)

- **Live round trip, test chat:**
  - 40,000,000 random bytes were sealed into 3 parts in 27 ms on the Mac;
    a full part is 19,927,897 bytes, under the 20 MB cap;
  - sent as documents (14.4 s and 13.0 s for the full parts), read back
    (5.2 s and 3.8 s), opened in 28 ms, and every byte identical;
  - ranges across the part boundary, a block boundary and the last 70,000
    bytes, opened block by block, all identical;
  - the 3 messages were deleted (fresh).
  - The ranges were cut from whole downloads: the Telegram client gets
    ranged reads in K4. Telegram's `206` answers were measured in K0
    (test 7).
- **Safari (the Mac's share of live test 14):** a local page and its service
  worker read `v2-vectors.json` with WebCrypto only.
  - **Every part opened byte for byte, a damaged block was refused, and
    the KEK, master, photo and v1 keys all unwrapped,** in Safari 27 on the
    Mac and iOS Safari on the Simulator.
  - PBKDF2 with 600,000 rounds took 88–101 ms.
  - **Per 64 KiB block, in the service worker:** Mac Safari 25–29 µs
    (2.1–2.5 GB/s), iOS Safari on the Simulator 23 µs. With 8 in flight:
    4.0–4.6 GB/s. Linux measured Chrome at 68 µs and Firefox at 199 µs.
  - **64 KiB holds on every browser.** The real iPhone's Safari needs HTTPS
    to run WebCrypto, so it was not measured; its WebKit is the
    Simulator's, on a slower chip.
- **Not measured:** sealing and opening on the operator's iPhone. That comes
  with K4, when the app reads v2 through the media server.

## Gate 3 (2026-12-02) — two reviews and the fuzzers

**Fuzzing (10 minutes a target):**
- `v2_mutate` (1.19 million runs) and `keys_parse` (4.35 million) found
  nothing.
- `v2_parse` found an overflow: a size past a part made `block_range` wrap
  (a panic in debug builds, a silent wrong answer in release). Both reviews
  found the same bug. Fixed below.
- **Run again on the fixed code:** 1.24 million, 4.25 million and 4.06
  million runs, all clean.

**Reviews:** reviewer A (cryptography and format) and B (robustness and the
plan).
- **Checked and sound:**
  - no nonce is ever reused (each seal's key comes from a fresh 256-bit
    salt);
  - the commitment binds the key and the context, and is compared in
    constant time before any block;
  - truncation, extension, reordering and swaps all fail;
  - HKDF matches WebCrypto (reviewer A wrote an independent WebCrypto
    reader from this plan alone, and it read every vector);
  - a wrap moved to another photo fails;
  - no unauthenticated byte leaves;
  - the v1 path is unchanged.

**Fixed:**
- **HIGH (B) / MEDIUM (A): a password change could lose the library.**
  `rewrap_master` trusted the master and v1 key its caller passed in. It now
  takes the old password, opens the old wrap first, and keeps the v1 key's
  wrap exactly as stored. A wrong old password changes nothing (test).
- **MEDIUM (A): nothing named the master.**
  - `MasterKey::id()` (HKDF of the master, 8 bytes in hex) is in
    `masterKeyWrap` and in every photo's `objectKey` entry.
  - A photo whose key belongs to another master is reported as such
    (`OtherMaster`), not as damage.
  - A blob whose id does not match its master is refused.
  - Pinning the id on the phone, and refusing a new master once v2 photos
    exist, come with K5's real writes.
- **MEDIUM (B): overflow.** `Opened::block` checks the index first;
  `block_span` and `sealed_len` refuse sizes over a part; `block_range`
  saturates.
- **MEDIUM (B): PBKDF2 ran on the async threads.** `ensure_master` runs it
  on the blocking pool.
- **MEDIUM (B): invariant 2 held only by convention.**
  - A `MasterKey` can now only come from a stored blob: there is no public
    constructor, apart from a fuzzing-only one.
  - `create_master` is private and returns only what to store.
- **LOW:**
  - HMAC and SHA-256 state is wiped (`zeroize` features); HKDF makes one
    32-byte output, wiped.
  - A refused block's buffer is zeroed.
  - Feature bits are checked after the commitment, so a damaged header reads
    as damaged, not "needs a newer app".
  - `Kdf`'s fields are private, so only `new` and `parse` make one.
  - `objectKey` is read loosely, so a future kind of entry never breaks an
    older core.
  - Fixture line endings are pinned (`.gitattributes`).
  - **New tests:** the specific "newer app" errors; sizes over a part; a size
    too big that reaches the block check; random-length round trips;
    exactly 30 days; a master stored with its answer lost.

**Left for K4 and K5, in writing:**
- **K4:** a range read checks only the blocks it touches. "The whole file is
  verified" needs the last block too.
- **K4:** an older seal of the same object, role and part would read
  without complaint. If a part can ever be sealed again, the index pins its
  commitment.
- **K5:**
  - pin the master id on the phone;
  - refuse a different master once v2 photos exist;
  - Linux's set-if-empty route;
  - the worker's rewrap follows the same rule: open the old wrap first and
    keep the v1 key's wrap.
- **K5 wording:** "wrong password" and "needs an update" currently reach the
  app as `Corrupt` and `Internal`. The app's messages come with K5.

## Heat and battery (operator's question, 2026-12-02)

*"Won't all this computation heat up the phone in normal use, like
decrypting? On the iOS phase we have to really work on optimizations."*

**Decrypting is not what heats a phone.**
- AES-GCM runs on the chip's AES instructions, at about 2.5–3 GB/s on one
  core.
- A screen of thumbnails (~1.5 MB) costs under 1 ms.
- The whole test library's thumbnails cost ~20 ms.
- A video streaming at 1 MB/s is under 0.1 % of one core.
- Telegram delivers about 1 MB a second, so the radio costs far more energy
  than the decryption of what it brings.

**What does cost energy, and what the iOS phase does about each:**

| Cost | Plan |
|---|---|
| The radio (cellular above all) | fetch only what is on screen and just ahead (the scheduler, CORE_PLAN §6d); packs make a screen one request instead of 60; nothing re-downloaded that the disk cache holds |
| Decoding pictures (full-size HEIC/JPEG) | decode at display size (ImageIO thumbnails); the micro tier for dense grids; previews, not originals, in the viewer |
| Scrolling and zoom (GPU) | FluidTimeline's lighter grid (DESIGN_NOTES), measured with the stutter log |
| Backups: hashing, sealing, thumbnails, sending | heavy work on charger and Wi-Fi (`BGProcessingTask` with external power); paced sends |
| PBKDF2 (~0.6 s at launch) | keep the opened master key in the Keychain (this device only, after first unlock), so it runs once per device, not per launch (K5) |
| Heat itself | watch `ProcessInfo.thermalState`; at `.serious` stop prefetching and pause backups |

- **Measured, not guessed:**
  - Xcode's energy and power tools on the operator's iPhone;
  - MetricKit's CPU, disk and network reports in release builds.
- **Recorded as a goal for the iOS phase (SPEC D41).**
