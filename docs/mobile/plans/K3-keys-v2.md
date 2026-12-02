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

**Branch** `core/k3-keys` (on `core/k2-index`). `crypto.rs` (v1) and its
fixtures are frozen and not touched: v1 stays readable forever.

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

**A range map:** a plaintext byte range of an object → its parts → their
blocks → the ciphertext byte ranges to fetch. It sits next to
`chunk_plan.rs`; K4 uses it for seeking.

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
- **Vectors for Linux:** `emit_vectors.rs` also writes byte-exact v2
  vectors, so the website's reader (K7) is checked against the same bytes.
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
- **HKDF** is RustCrypto's `hkdf` (0.13.0, the same family as the `hmac` and
  `sha2` already pinned), checked against RFC 5869's vectors.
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
