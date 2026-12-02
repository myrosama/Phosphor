# K4 — Reads on v2, and video in the core

**Phase K4 of [CORE_PLAN.md](../../plan/CORE_PLAN.md) §13** (approved, SPEC
D40). This plan is written before the code (GATES.md, Gate 1).

**Branch:** `core/k4-reads` (on `core/k3-keys`).

**Why:**
- A photo or video in the v2 format (K3) must open in the app.
- A video must start in about a second, not after a whole 19 MB part
  (v1 through the core took 10.9 s to its first frame, I5).
- Every cold read waits ~0.45 s for Telegram's `getFile`; paths fetched ahead
  remove that wait from the screen.

**What can be proven where.** No v2 photo exists in the live library until K5
writes one, and Linux's v2 routes are not built yet. So:
- **Proven on the phone with real data:** the parts that help today's v1
  library (K4.2).
- **Proven on the Mac against the test chat:** the v2 reads and v2 video,
  through a loopback fake worker.

The plan says which is which, and the records will too.

## K4.1 — Ranged reads from Telegram (`telegram.rs`)

`download_range(file_id, start, end_inclusive, stored_len)`:
- **The answer must be `206`.** Its `Content-Range` start, end and total
  must match what was asked and the stored length the index gives
  (`v2::sealed_len`), never a length Telegram reports.
- **The body length is checked.**
- **A `200` with the whole file** is accepted only when it is exactly the
  stored length; the range is then cut from it.
- A stale path is asked for again once, as `download` does.
- Tested first against `dc-sim`'s fake, which already answers `206` and `416`.

## K4.2 — File paths fetched ahead (helps v1 now)

- **What:** `getFile` paths are fetched ahead for the next screen of the grid
  and the opened photo's neighbours. The index already holds their file ids
  (K2).
- **Bounds:**
  - a lower class than anything visible;
  - at most a screen's worth in flight;
  - inside the existing 55-minute path cache.
- **Measured on the operator's iPhone:** time to a cold screen, before and
  after.

## K4.3 — The v2 reader in the scheduler and the media server

- **Which reader:** a manifest with `encryptionVersion: 2` is read as v2;
  everything else as v1, unchanged.
- **The scheduler's job key** carries only ids, the place (object, role,
  tier, part, parts), the stored length and the block range.
- **Opened object keys** live in a per-account map. The map is emptied on
  sign-out, and an entry is dropped when its photo is purged.
- **Each part's 89-byte header** is fetched with its first blocks, and kept
  while the part is in use.
- **Decrypted blocks** go into a bounded cache, the v2 counterpart of
  `PartCache`, so a player's overlapping ranges are not downloaded twice.
- **The disk cache** will hold decrypted v2 previews for the first time.
  - Its file names must let a purge remove everything for one asset id
    (D36, CORE_PLAN §9 step 2).

**Keys on the read path:**
- **Reads never create a master.** They call `open_master` on the stored
  library row, never `ensure_master`. A v2 photo with no stored master is a
  corruption error; creating one is K5's first write.
- **The master is opened lazily,** on the first v2 read. A library with only
  v1 photos never runs PBKDF2.
- **Once opened, the master is kept in the iPhone's Keychain** (this device
  only, after first unlock), so PBKDF2 runs once per device, not per launch
  (the operator's heat concern, K3 plan "Heat and battery").
  - This moved here from K5, because K4 is the first phase that opens the
    master on the phone.

**Every byte reaches the player only after its block verifies.** A range
checks only the blocks it touches; "the whole file is verified" means
reading the last block too (K3 Gate 3).

## K4.4 — Video in the core, for v2

**Opening:**
- The player opens a video.
- The head blocks and the `moov` blocks (`moovOffset`/`moovLength`, D37) are
  fetched in parallel.

**Playing:** blocks are read ahead of the playhead within a fixed memory
budget.

**v1 video stays on the worker for good (D38).** The worker route for v1 is a
permanent fallback, not a leftover to remove.

**Core or worker:** the core decides which one serves a video, and the app
only asks. Android then gets the same rule without new work.

## K4.5 — The reader version

- `INCOMPAT_V2_OBJECTS` joins `Features::KNOWN`, and `READER_VERSION` becomes
  2.
- This happens only after K4.3 and K4.4 work end to end.

## Bounds (every queue has one, CORE_PLAN §4.1)

- read-ahead per video;
- the decrypted-block cache;
- paths fetched ahead;
- headers kept.

## Asks for Linux, settled before K5 writes anything

1. **v2 fields in `dc-manifest` and the bulk route:**
   - `encryptionVersion`, `keySource`, `objectKey`;
   - `moovOffset` and `moovLength`;
   - part file ids;
   - the plaintext size of every stored file, **the preview's included**.

   The v2 reader needs that size from the index; today's manifest has none
   for previews.
2. **`GET /api/v2/library`:** `kdf`, `masterKeyWrap`, the feature bits and
   `minReader` (WORKER_V2 §5).
3. **The context's object id** is exactly the asset row's id, the one K5
   writes.
4. **A v2 playback copy:** either a new role code for it, or no playback
   copies in v2 at all. This is format-level, so it is decided before any v2
   write.
   - **The Mac proposes:** none. D37 keeps original bytes, the core streams
     them, and a codec the phone cannot play is the app's problem to
     convert on upload.

## Gate 2

- **Phone, real data (v1):** a cold screen with paths fetched ahead, against
  today's.
- **Mac, test chat only:**
  - a multi-part video with `moov` at its end is sealed as v2 and sent;
  - the real media server and scheduler read it through a loopback fake
    worker, which serves only that object's v2 manifest and the library
    row;
  - the first frame is timed with `avplayer_check.swift`, against v1's
    10.9 s;
  - then only those fresh messages are deleted.
- **v2 speed on the iPhone** (deferred twice): sealing and opening a 19 MiB
  part, timed by a small check in the app's test target on the device. If
  that cannot be done cleanly, the record says it is still unmeasured.

## Not in K4

- Packs and their thumbnails, micro records: K5.
- Writing v2 (uploads, the first master): K5.
- The website's v2 reader: K7 (Linux), against `core/compat/v2-vectors.json`.

## As built

### K4.1 — ranged reads (2026-12-02)

- **`Telegram::download_range`**, as planned:
  - the answer must be a `206` with exactly the asked range and the index's
    total, and the body length is checked;
  - a `200` is cut only when it is exactly the recorded length;
  - a `416` means damage;
  - a stale path is retried once.
- **Tests:** 7 answer shapes against a mock file server.
- **Live, test chat:** the v2 round trip now asks Telegram for real ranges.
  - The part's header and its blocks are fetched together.
  - Times: 0.44 s at the end of the file; 1.3 s across a block boundary;
    2.4 s across a part boundary (4 requests over 2 parts).
  - Telegram's `Content-Range` always matched exactly; every byte was
    identical.

### K4.2 — file paths fetched ahead (2026-12-02)

- **What it does:** when a thumbnail is on screen (or a photo is opened),
  the core asks Telegram for the file paths of up to 150 shown photos on
  each side of it (3 for the viewer), in timeline order, nearest first.
  - It uses only the index and stored manifests, never a worker call.
  - It skips pictures already on disk and the screen's own tiles: a read
    marks its own picture, and the fetch-ahead waits 200 ms for the screen's
    reads to mark theirs.
  - 16 lookups at a time.
- **Found while measuring:** the first version warmed nothing during the
  first screen. Every read of that screen started before the Telegram client
  existed, and the fetch-ahead waited for one. Now whichever comes first
  makes the client (`telegram_maker`).
- **Measured (Mac, the real test account, an empty cache each run):**
  `examples/screens.rs` shows 60 thumbnails, waits 3 s as a person would,
  then times the next 60. It ran on this build and on the one before
  (`ae4515b`, a separate worktree), 6 pairs in alternating order on fresh
  parts of the library.

  | next screen | before | after |
  |---|---|---|
  | range | 1.18–2.50 s | 0.78–1.08 s |
  | median | ~1.67 s | **~0.88 s** (about 47 % less) |

  - The first screens were also lower after (2.3–2.9 s against 2.4–4.9 s),
    but that is not explained, so it is not claimed.
- **Not yet measured on the phone.** The phone's thumbnails are mostly on
  disk already; a cold-cache run comes with K4's phone check.
