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

### K4.3 — v2 reads (2026-12-02)

- **The manifest's v2 fields** (`encryptionVersion`, `keySource`, `objectKey`,
  `previewSize`, `moovOffset`, `moovLength`) and **`GET /api/v2/library`**
  (`kdf`, `masterKeyWrap`) are read as Linux will serve them. The names are
  proposed in the "Asks".
- **The master key** is opened on the first v2 read, never on launch, and
  never created by a read: a v2 photo in a library without a master is
  damage (test).
- **Photo keys** are opened once and kept per account (at most 4,096; past
  that one arbitrary key is dropped and reopened when read).
- **The scheduler's v2 reads** (`V2Read` job keys):
  - a whole part is one download, opened at once;
  - a range is its header (kept per file) and its blocks, in two requests
    at once;
  - only verified plaintext leaves.
- **Previews** are read through the scheduler and kept on disk in their own
  namespace. Until packs exist (K5), a v2 thumbnail is its preview.
- **Originals and videos** are read in fixed 1 MiB chunks (16 blocks):
  - the next chunk is read while one is sent;
  - chunks are kept in the account's memory cache, so a player's
    overlapping ranges share them.
  - Tested across a block, a chunk, the parts, the end and the whole file,
    against a file server that answers ranges as Telegram does.
- **Delete (D36):** `asset_removed` also forgets the photo's key and its
  pictures on disk, for v1 and v2.
- **The master in the Keychain** (moved here from K5, the operator's heat
  concern):
  - the app gives the core a key store (`SecretStore`, backed by the
    Keychain helper: this device only, never in backups);
  - the opened master is kept in one slot, tagged with its account, so the
    KDF runs once per device.
  - **Two automated security reviews of the commits:**
    - every sign-out erases the slot, whether an account is loaded or not;
    - restoring another account erases it, and a key tagged for another
      account is never used;
    - a master stored while a sign-out ran is erased again;
    - a photo key naming another master drops the kept copy.
    - The first version's per-account slot names were never on any device:
      that build ran only in unit tests, so no old entry exists.

### K4.4 — v2 video (2026-12-02)

- **Opening a v2 video** (the player's first `layout`) fetches its first
  chunk and the chunks holding `moov` at once, at the opened class, into
  the memory cache (test: both are then read with no further download).
- **The core decides where a video plays** (`video_from_core`, from the
  phone's stored manifest only):
  - a v2 video plays from the core's media server;
  - every v1 video plays from the worker, for good (D38).

  The iPhone's `videoURL` asks it.

### K4.5 (2026-12-02)

- `INCOMPAT_V2_OBJECTS` is in `Features::KNOWN`, and `READER_VERSION` is 2.

## Gate 2 — v2 video on the Mac (2026-12-02)

**Tool:** `examples/v2_video.rs`.
- It takes a real video from the test account: 54 MB in 3 parts,
  QuickTime, `moov` (26 KB) at the very end.
- It seals the video as v2 under a master that exists only for that run,
  and sends it to the test chat.
- A second core plays it through a loopback fake worker, which serves only
  that object's manifest, the library row and the account's Telegram
  settings (relayed, never printed).
- AVPlayer opens it (`avplayer_check.swift`), and the bytes the core serves
  are hashed against the original.
- The messages are always deleted, even if the timing panics.

**Results**, on a slow network that afternoon (~0.5 MB/s; the same 54 MB took
77–172 s to read):

| | AVFoundation opened | a frame from the middle |
|---|---|---|
| **v2 through the core** | **4.46 s** | 8.14 s |
| v1 through the core | timed out after 84 s (it needs a whole 19 MB part before its first byte) | — |

- **The served v2 bytes were identical to the original** (SHA-256 of all
  54,233,584).
- **Not yet measured on a normal network.** At ~1.4 MB/s (the same morning)
  the two 1 MiB chunks would take about 1.5–2 s. To re-measure.
  - If the first frame must come sooner, a smaller first chunk is the lever
    (chunk boundaries are fixed, so it is a format-free change).
- **Mishaps, recorded:**
  - **One run panicked before its clean-up:** the tool's own HTTP client had
    no TLS provider. Three fresh test messages were left behind.
    - They were found by sending one probe message: the three ids before
      it existed and the ones before those were already gone. The library
      count was unchanged at 2,123, so no other upload was in between.
    - They were deleted and the deletion checked.
    - The tool now installs the provider and runs its timing as its own
      task, so a panic cannot skip the clean-up.
  - **One run's v2 open failed with "Cannot Decode"** while the network
    failed. The next run's byte check showed the served bytes are exact.
- **Not done:**
  - v2 on the phone: there is no v2 data in the live library until K5;
  - sealing and opening speed on the iPhone;
  - the phone's cold-screen check for K4.2.

## Gate 3 (2026-12-02) — two reviews, nothing HIGH

Both reviews checked these as sound:
- nothing unverified reaches a player;
- hostile sizes, offsets and ids do not panic or overflow;
- a v1 library never calls `/api/v2/library` or runs the KDF;
- the chunk, part and pending-slice arithmetic never skips or repeats bytes;
- reads are shared as intended;
- a header is cached only after it verifies;
- the Keychain item is this device only and never synced.

**Fixed (`50bef91`):**
- **(A) The paths fetched ahead had no bound.** Every visible tile, cached
  or not, ran up to 300 manifest reads.
  - Now there is one pass per account: it follows the latest centre, skips
    when nothing moved, and makes no worker call after a sign-out.
  - v2 previews already on disk are skipped.
- **(A) A v2 video could go to the worker** once its stored manifest aged.
  - A v2 manifest has no thumbnail file until K5, so it was kept as
    "thumbless" (10 minutes).
  - Now it is kept like any photo's, and the routing check ignores
    freshness: a v2 asset never becomes v1.
  - The app never gives the worker's URL for a v2 video.
- **(A and B) The KDF could run again and again:**
  - one damaged photo key erased a good kept master;
  - a failed open was retried by every waiting tile.

  Now the master is opened one at a time, and a failed attempt is
  remembered for the same password, settings and wrap. The kept copy is
  reset only when the library row names another master (one request, no
  KDF).
- **(A) A video's start and `moov` were fetched again** on every player
  request. Now it happens once per open.
- **(B) A reinstall left the master in the Keychain**, which outlives a
  deleted app. The earlier-install path now signs the core out too.
- **(B) A deleted photo's preview could be written back** by a read still
  running. The disk cache now refuses a key removed for a delete.
- **LOW, fixed:**
  - v2 cache names carry the photo id;
  - a delete drops the photo's chunks and headers from memory;
  - only unused photo keys are evicted;
  - key copies are wiped;
  - the "asked" set is capped where it grows;
  - the Gate 2 tool deletes what it sent when a send fails, and its fake
    worker answers only the core's token.

**Deferred, in writing:**
- **iOS phase:** video poster frames (`RemoteImage.videoFrame`) of a deleted
  video stay on disk until sign-out. This is an existing app gap, now also
  for v2.
- **Measure before changing:**
  - read-ahead keeps one 1 MiB chunk in flight, which is enough at ~1 MB/s
    but untested at 4K bitrates;
  - a smaller first chunk would cut the time to the first frame.
- **Keychain:** `AfterFirstUnlockThisDeviceOnly` stays, because K5's
  background uploads need the key while the phone is locked.
  `WhenUnlocked` would be stricter.
- **Accepted:** a read queued before its photo key was evicted fails once,
  then reopens the key.

## Incident (2026-12-02): the live account's D1 read quota

- **What happened:** the Mac's test runs used the operator's Cloudflare
  account's whole free D1 quota for the day: 5.12M rows read, in bursts at
  09h, 11h and 14h UTC.
  - The runs: ~12 K2 phone launches, 13 `screens.rs` runs and 6
    `v2_video.rs` runs.
  - Every D1 query on the account then failed until 00:00 UTC (05:00
    Tashkent), including the operator's own library and another project.
  - Linux found it in Cloudflare's analytics.
- **Why so many rows:** the worker's v1 routes read far more than they
  return.
  - A `timeline/bucket` call reads the whole library twice: ~5,200 rows at
    2,123 items.
  - A bulk-manifest slice scanned ~2,600 rows. That is the `+ownerId` index
    trap, which Linux is fixing in R9.
  - So one sync plus bulk manifests is ~100–150k rows.
- **From now on** (memory `feedback_live_account_read_budget`):
  - loops and benchmarks go against `dc-sim` or a local workerd;
  - a live check runs once, with its rows estimated first;
  - K5's Gate 2 and the 10k-photo library (D42) wait for R9's `/changes`,
    and are budgeted against 5M reads a day.
- **For the product:** until `/changes` ships, K2's month rule costs ~100k
  rows per bucket call at 50,000 items. A few launches a day could use up a
  user's free account, which makes R9 urgent.
