# K5 — The change feed, then uploads in v2

**Phase K5 of [CORE_PLAN.md](../../plan/CORE_PLAN.md) §13** (approved, SPEC
D40). This plan is written before the code (GATES.md, Gate 1).

**Branch:** `core/k5-uploads`, on `core/k4-reads`, with Linux's `main` (R9 and
R10, released 2026-12-03) merged in.

It ships as **two pull requests: K5a first, then K5b.**

**The worker side is live:**
- `GET /api/v2/capabilities`;
- `GET /api/v2/changes` (a log filled by triggers);
- `GET`/`PUT /api/v2/library`;
- `POST /api/v2/assets` (bulk create with a pack);
- packs in the feed.

Shapes are in `docs/API.md` and WORKER_V2 §3b; agreements are in CONTRACT_V2
§9.
- **A worker before R9 answers `capabilities` with `{}` and status 200.** The
  core checks for the capability names, never the status.
- **The fleet rolls out one worker per 10 minutes.** Before any live check,
  `/api/health` is read once to see the worker's version.

**No loops against the live account** (memory
`feedback_live_account_read_budget`, the 2026-12-02 incident).
- Loops run against `dc-sim` and Linux's local workerd.
- A live check runs once, with its D1 rows estimated first.

## K5a — the change feed into the index (helps today's v1 library)

**Why first:**
- It replaces K2's month syncing, which reads the whole library on every
  month call and drained the D1 quota.
- Packs and the library row only arrive through it.

**Gate:** with `changes` in capabilities, the index is fed by `/changes`.
Without it, K2's months and bulk manifests stay, unchanged.

**What gets built:**
- **Index schema 2:**
  - `assets` from AssetRow;
  - `albums`;
  - `album_assets` with no foreign keys (a membership can arrive before
    its album, or name a photo sent as deleted; it is resolved when read);
  - `packs`;
  - the `library` row;
  - the cursor in `meta`.
  - **A schema bump rebuilds the index** from the worker. It is derived data;
    a first sync costs about one D1 read per photo.
- **The sync:** pages until `hasMore` is false.
  - The opaque cursor is stored as it comes.
  - Items are applied by id (one can come twice).
  - `reset: true` empties the index and starts again.
- **`deleted`** goes through the D36 path already built in K4: the index row,
  the photo key, its cached pictures and its in-memory chunks all go.
- **A `library` change** (another master, a rewrap) resets the master state,
  with the kept-copy rule from K4's Gate 3.
- **Dates:** `localDateTime` (no zone) and `timeZone` feed the grid; when
  both are null, `takenAt` is used. *(As built: `takenAt` (UTC) and the
  offset from `timeZone`, as K2's rows carry them; `localDateTime` is not
  read.)*
- **Storage fields:**
  - the feed's `thumb` and `preview` file ids go into the stored manifest;
  - the rest (parts, `objectKey`, sizes, `moov`) still come from bulk
    dc-manifests (~2 rows per id since R9's `+ownerId` fix).
  - Linux has been asked to put them in AssetRow. When present, they are
    used and the bulk step retires.
- **The app:** `TimelineStore` already reads the index. Only the sync
  underneath changes: the app's month rule stays the fallback.

**Tests first:**
- **dc-sim runs Linux's real SQL in rusqlite,** not a reimplementation, so
  any drift breaks a test:
  - the `changes` trigger DDL;
  - phase A and phase B;
  - the `+ownerId` and `+isTrashed` forms.
- **It counts SQLite steps per call,** so read cost is checked offline.
- **Property:** after any sequence of uploads, edits, deletes, album changes
  and resets on another device, a sync makes the index equal to the worker's
  rows. That includes a sync interrupted at any page.

**Gate 2:**
- the operator's iPhone on the test account, once the test account's worker
  reports R9+;
- one first sync, its D1 rows estimated first (~2,600 for 2,600 photos);
- then an idle launch, which should cost a handful of rows.

## K5b — uploads in v2

**Formats are frozen first,** with append-only vectors (K1.1), before any
pipeline code.
- **The pack** (CORE_PLAN §5.3): its records in timeline order, then an
  encrypted trailer, then 4 bytes giving the trailer's length.
  - **A record** is a v2 object sealed under its photo's key (role
    Thumbnail or Micro).
  - Records may be **more than one block:** a 360 px thumbnail can pass
    64 KiB.
  - **The trailer and the `entries` value** list per record: object id,
    role, tier, offset, length, plaintext length and plaintext hash, never
    keys.
  - They are sealed with a key derived from the master and the pack id
    (HKDF), so any device of the library reads them. A photo stays
    shreddable on its own, because its records need its own key.
- **Role and tier codes** for thumbnail and micro, and the D44 preview size.

**K5b.1 — the pack format, byte for byte** (written 2026-12-04, before the
code; frozen by `core/compat/pack-vectors.json`, append-only):
- **A pack** is `records ‖ trailer ‖ trailer length` (u32, big-endian), at
  most 19 MiB in all (one Telegram document, read in ranges).
- **A record** is one whole v2 object: one photo's micro or thumbnail,
  sealed with `seal_part` under **that photo's own key**, with context
  `{object id: the photo's id, role: Micro (4) or Thumbnail (3), tier: 0,
  part 0 of 1}`. It may be any number of blocks. Records sit back to back
  from byte 0: the micros first, then the thumbnails, each in the order the
  writer gives (capture time, newest first). Shredding a photo's key makes
  its records unreadable; the other records are untouched.
- **The index** (plaintext): `"DCP1"` ‖ count (u32) ‖ for each record:
  id length (u16) ‖ id (1–64 bytes, `[0-9a-f-]`) ‖ role (u8) ‖ tier (u8) ‖
  offset (u32) ‖ sealed length (u32) ‖ plaintext length (u32) ‖ SHA-256 of
  the record's **sealed** bytes (32 bytes). No keys, and nothing about the
  picture. *(Gate 3, 2026-12-05: it was the plaintext's SHA-256, which the
  master's key would have kept readable after a photo was shredded (D36);
  changed before the format ever shipped, and the vectors written again.)*
  - Read strictly: records in offset order and contiguous from 0; each sealed
    length is exactly `sealed_len(plaintext length)`; the records end where
    the trailer starts; no id and role twice; at most 4,096 records; nothing
    after the last entry.
- **The trailer** is the index sealed as a v2 object under the **pack key**,
  context `{object id: the pack id, role: PackIndex (5, new), tier 0, part 0
  of 1}`.
  - Pack key = `HKDF-Expand(HKDF-Extract("dc pack v1", master), "pack" ‖
    pack id)`. Any device of the library opens it; the worker cannot.
- **The pack row's `entries`** (R10, printable ASCII up to 1 MB) is the
  trailer's bytes in URL-safe base64 without padding: the same sealed bytes
  in two places. A phone reads the index from its feed row; the trailer in
  the file is for a phone rebuilding its index from Telegram alone.
- **Reading one record:** a range of the pack file (offset, sealed length),
  its SHA-256 checked, then opened with the photo's key and its context.
  The plaintext length always comes from the index.
- **A retry** sends the same bytes (they are kept in the journal); a repack
  (K6) seals every record again with fresh salts.
- **Not in K5b:** reading packs on the grid (the reader's side lands with
  the iOS phase's thumbnail work; K5b writes packs and tests reading them
  back).

**The master key over the real route:**
- a `MasterStore` over `GET`/`PUT /api/v2/library` (set-if-empty);
- `read_json` keeps a 409's body;
- the master id is pinned on the phone after the first open;
- once v2 rows exist, a different master is refused (K3's deferred item).

**Before the journal is designed:** live test 6 on the test chat, once.
- Is a failing album all or nothing?
- Does a send retried after a timeout make a duplicate?
- It costs no D1.

**The pipeline** (CORE_PLAN §6b):
1. **The app hands each item over:** the original, a 2,048 px preview (D44,
   measured first), a 360 px thumbnail, a 64 px micro and the ThumbHash.
2. **The core:**
   - draws the photo's key;
   - seals the original's parts and the preview;
   - seals the thumbnail and micro as records of the batch's pack;
   - scans a video for `moov`.
3. **One album per batch:** up to 10 documents, ~45 MB, the pack riding along.
4. **The journal:** the wrapped `objectKey`, file ids and message ids are
   saved **before** bulk create. A retry then commits exactly what was sent,
   and gets `duplicateOf` its own id.
5. **Bulk create**, handling each of R10's answers:
   - `deleted`;
   - Live Photo links;
   - a pack stored only with a stored photo;
   - a pack id's 409;
   - printable-ASCII fields;
   - the 2 MB body limit.
6. **What is abandoned** (a send no row recorded) goes to deletion within 48
   h, in batches of fresh ids only (test 1c).

**K5b.3 — the batch pipeline, as designed after test 6** (2026-12-04,
before the code):
- **A batch is at most 10 photos:** one bulk create (R10 takes at most 10
  items and one pack). The app hands over each item's original file, preview,
  thumbnail, micro, ThumbHash and metadata; a Live Photo's video comes first
  in the batch and the still names it.
- **Ids and keys first:** each photo gets a fresh object id (UUID v4,
  lowercase) and a fresh object key, wrapped by the master
  (`master_for_upload`, K5b.2) into `objectKey`. The pack gets an id too.
- **Sealing:** the original in parts (role Original, part i of n, ≤ 19 MiB
  each), the preview (role Preview, one part), the micros and thumbnails as
  one pack (K5b.1). The SHA-1 of the original's plaintext is taken while
  sealing (R10's `checksum`).
- **Albums, first fit:** the pack first, then each photo's parts and its
  preview in capture order; an album takes documents until the next would
  pass 10 documents or 45 MB; a lone last document is sent alone.
- **Every document goes by a random name** (as v1, C3), and the journal keeps
  each attempt's names.
- **The journal** (one file per batch under the account's `uploads/`, written
  atomically before each step; no secrets — the wrapped keys only):
  1. planned: ids, wrapped keys, the sealed files' paths and sizes, albums;
  2. per album attempt: its random names and the chat's last known message
     id, **written before the send**;
  3. sent: each document's message id and file id;
  4. creating: written before bulk create, so a retry sends the same request
     and gets `duplicateOf` its own ids;
  5. done: what the worker answered.
- **A lost answer** (timeout, reset after the request left) is "sent, ids
  unknown" (test 6): the attempt is marked lost and the album is sent again
  under new names. **The sweep** finds a lost attempt's messages above its
  recorded message id by their names (as test 6's clean-up) and deletes them
  within 48 hours (test 1c). A refused album (a 400) sent nothing (test 6a):
  it is fixed or dropped, never swept.
- **Bulk create** after the batch's albums are all sent:
  - `created`, or `duplicateOf` its own id: done;
  - `duplicateOf` another id (the library already had the photo): the copy
    sent goes to the sweep (known ids, deleted at once);
  - `error` or `deleted`: that photo's documents go too, and the item is
    reported;
  - the pack goes in only with a stored photo; a pack id taken refuses the
    request (a fresh pack id, sealed again, and the request again).
- **When Cloudflare refuses** (a 5xx from bulk create): the journal stays at
  "creating" and the batch waits; at the daily write limit the wait runs to
  00:00 UTC (D45). *Asked of Linux:* answer a D1 daily-limit failure in a way
  the core can tell apart (`503` with a code), so the engine can say why it
  waits.
- **The optional daily cap (D46):** photos created per UTC day counted in the
  index; at the cap, backups stop and say why. The estimate bar's numbers
  come from one function: ~9 writes a photo against 100,000 a day, green to
  ~8,000 photos, yellow to ~11,000, red above.
- **Sending:** the core writes each album's multipart body to a file; in the
  foreground the core sends it itself, and in the background the app's
  `URLSession` sends the same file and hands the reply back (below).
- **Tests first, on dc-sim:** the fake Telegram's albums (limits, 429s,
  answers lost after the send, refused documents) and the fake worker's bulk
  create (R10's answers), with a property test: whatever fails, every photo
  ends created exactly once or reported, and no message is left that no row
  or sweep accounts for.

**K5b.4 — the iPhone's side, as designed** (2026-12-05, before the code):
- **The core** gains `thumbhash(width, height, rgba)`: the ThumbHash
  algorithm (Evan Wallace's, MIT) in Rust, from at most 100×100 pixels, so
  Android gets the same hash from the same pixels. Under v2 the worker never
  sees a picture, so the phone makes it.
- **The app's image engine** (`ImageEngine.swift`), per asset, with ImageIO
  (photos) and `AVAssetImageGenerator` (videos, the frame at 1 s), oriented:
  - the **preview**: longest side `P` px, JPEG quality 0.8, `P` = 2,048 until
    the D44 measurement on the phone decides between 2,048 and 2,560;
  - the **thumbnail**: 360 px, quality 0.7; the **micro**: 64 px, 0.6;
  - the pixels for the ThumbHash (≤ 100 px), handed to the core.
- **The backup engine:** when the core's capabilities list `assets`, new
  photos go in v2 batches of up to 10 (a Live Photo's video first, then its
  still); the outcome maps each local photo to its id (created or the
  library's copy), as the v1 path's state does. Otherwise v1, unchanged.
- **Measuring D44:** a debug action encodes the newest 50 photos' previews at
  2,048 and 2,560 px and writes their sizes and times to the log, run once on
  the operator's iPhone.
- **Sending** stays in the core (foreground, with the engine's existing
  keep-awake); the background `URLSession` hand-off follows once the
  foreground path has passed Gate 2.

**The app's background sends:**
- **The core** writes each album's multipart body to a file;
- **the app's background `URLSession`** sends it;
- **the core** parses the reply.

No in-process send that only works in the foreground.

**No daily write budget by default (D45); an optional cap (D46):** the core counts photos uploaded per UTC day, stops at the user's cap if one is set, and gives the app the estimate (writes per photo, the free limit, the colour band) so the bar's numbers live in one place. A write Cloudflare refuses makes the engine wait for 00:00 UTC and say so. *(Superseded proposal below.)*
- About 9 D1 rows are written per photo; the free plan allows 100,000 a day
  per account, and passing it fails every query on every database.
- **Proposed:** backups stop at a daily number (default ~8,000 photos) and
  say why. D42's 10,000 photos run under the same cap, over two days.

**Gate 2:**
- loops on dc-sim and the local workerd;
- sends on the test chat;
- then D42: the operator's ~10,000 photos into the emptied test account,
  over two days, **confirmed with the operator before the wipe**.

## Not in K5

- Repacking, compaction and the overnight engine: K6.
- The Trash and restore (R10's next step on the worker).
- The website's v2 reader: K7.

## K5a as built (2026-12-04)

- **The worker client:**
  - `capabilities()` reads the names (an old worker's `{}` is none);
  - `changes(cursor)` decodes straight into typed rows (`ChangesPage`,
    `ChangedAsset`, albums, memberships, packs, the library row).
- **The index, schema 2, then 3 after Gate 3:** added in place; K2's rows
  are kept, and the first feed sync tags them.
  - albums, `album_assets` (no foreign keys), packs, the library row in
    `meta`, the cursor in `meta`, a sync generation on rows.
  - Each page and its cursor are applied in one transaction.
  - A first sync, or one after `reset`, removes at its end every row it did
    not send. Its generation is a counter, never the clock (see below).
  - **Months are rebuilt from the rows,** by the UTC capture month as
    `timeline.ts` groups them. Live Photo motion videos are left out, and
    only `timeline` rows are counted (Gate 3: `hidden` and `locked` were
    counted too). Each month's positions are rebuilt with it.
  - A stored manifest is forgotten only when the feed shows other pictures
    (the thumb or preview id, or the format), so a first sync does not
    refetch them all.
- **The core:**
  - with `changes` in the capabilities (asked at most hourly), the feed;
    otherwise K2's months, unchanged;
  - photos the feed deletes are purged from what the phone keeps (key,
    chunks, headers, pictures on disk; D36), through a queue in the index
    written with each removal (Gate 3);
  - a library row naming another master resets the kept one.
  - The bulk manifest step stays behind the sync: AssetRow carries no
    storage fields yet (asked of Linux).
- **The app:** unchanged. It already re-reads the months after every sync
  and drops those gone.
- **Tests:**
  - `dc-sim` runs Linux's real SQL in SQLite: the trigger DDL and the phase A
    and B queries are copied from `changes.ts`; only the page loop is ported.
  - `changes_sync` (12 seeds, 30 rounds each, with failing pages injected)
    changes the worker's library by SQL as another device would, then checks
    the phone's months and rows after every sync, through cut syncs and
    resets. An idle sync is one page.
  - **It found a bug:** a full sync took its generation from the clock, so a
    reset in the same second kept deleted photos. It is now a counter.

## K5a Gate 2 (2026-12-04): the Simulator on the real test account

- The test account's worker reports `491f24e42d94` (R9 + R10) and all four
  capabilities.
- **First launch** on the existing K2 index (schema 1, 2,122 rows):
  - the upgrade to schema 2 and the first feed sync both finished;
  - **2,122 shown, exactly as before;**
  - the index holds 2,395 rows. The extra 273 are archived photos and Live
    Photo motion videos, which the feed sends and the grid hides.
  - **1 album and 686 memberships arrived** (K2 never synced albums);
  - only those 273 needed a manifest.
  - **About 3,600 D1 rows read in all,** under the 7,000 estimated first.
- **Relaunch:** one page; the cursor was unchanged; no full sync.
  - **About 2 rows**, where K2's month rule read at least two whole months
    on every launch (~5,200 rows).
- **Not yet:** the operator's iPhone, and a change made on the website
  arriving through the feed (to do once, by hand).

## K5a Gate 3 (2026-12-04): two reviews, then fixes (5c8e0de)

Two separate agents reviewed faf93f3 and 7e4856f: one for correctness, one
for security. Both ran the tests (290 passed) and made no network calls.

**Fixed:**
- **Purges lost when a sync was cut short** (HIGH from the security review,
  MEDIUM from the other). A page committed its removals, but the list of
  photos to purge lived only in memory: a later failed page, an error at the
  end, or a killed app lost it, and the feed never sends that photo again.
  - Now a `purges` table is written in the same transaction as each removal
    and drained after every sync, finished or not. A row goes only after its
    purge.
  - A deleted id the phone never stored is queued too (its key may be held
    from search); a stored manifest whose pictures changed queues the old
    pictures.
  - The library row is read back from the index after every sync, so a
    changed master is never missed either.
- **One page could take 1.3 GB of memory** (HIGH, measured by the reviewer:
  31 MiB of `{"id":""}`). The page cap was the timeline's 32 MiB.
  - Now 2 MiB (a page is under 256 KB, or one row alone; a pack's entries are
    at most 1 MB on the worker), and every list is read one item at a time:
    past 2,000 items the page is refused before more is decoded.
- **A `{}` page emptied the library** (an old worker's catch-all, a broken
  proxy): it cleared the cursor, and the next full sync removed every row.
  Now a page with no cursor and no `reset` is refused, and a page without a
  cursor never erases the stored one.
- **A failed capabilities read was kept for an hour as "none".** One offline
  launch sent every sync for an hour down the months route (~5,200 D1 rows
  each), which also dropped the archived rows the feed had stored.
  - Now a failure is never kept. A phone with a feed cursor stays on the
    feed when the capabilities cannot be read.
  - A real "none", or a `/changes` answering 404 or 501 (no D1 behind the
    worker), goes to the months route and clears the cursor, so the feed
    starts over when it returns.
- **K4.2's fetch-ahead was blind for feed rows:** every feed row had
  position 0, and its filter let `locked` photos and Live Photo videos in.
  Positions are now rebuilt per month, and the filter is the app's.
- **Months counted `hidden` and `locked` photos.** A month of only locked
  photos then showed nothing and sent the app to the worker on every load.
  Only `timeline` is counted now. `Index::month` still returns every row, as
  K2's columns did: the app hides anything but `timeline` (`isHidden`).
- **A reset left stale albums, memberships and packs.** They carry the sync
  generation too (schema 3).
- **One badly typed field stopped the feed for good.** Every field is now
  read leniently: a value of the wrong type is absent, a row without a
  string id is skipped. Fields never read (`mimeType`, `fileSize`,
  `localDateTime`, `encrypted`) were dropped.
- **Nothing was bounded.** Ids (album, pack, membership, deleted, Live
  Photo) must look like asset ids; a pack's file id must be URL-safe
  base64 of at most 256 characters; album text, library fields, city,
  country and thumbhash are capped; the cursor is at most 4,096 characters.
- **A slow worker could hang the sync:** each page now has a 60 s limit end
  to end.
- **A worker repeating the same cursor with `hasMore`** cost 1,000 calls a
  sync. It is now an error. Empty `hasMore` pages with a moved cursor are
  sent on purpose by `changes.ts` and are accepted (CONTRACT_V2 §9.8
  amended).
- **LOW items fixed:** `UTC+-inf` and similar zones (digits only now); an
  infinite ratio (clamped to 0.01–100); a photo with no `takenAt` was
  skipped and then purged by a full sync (now the current month, as
  `timeline.ts`); a purge or library check acting on an account signed in
  meanwhile (each step checks the captured `alive` flag); the bulk manifest
  step writing back the manifest, and wrapped key, of a photo removed
  meanwhile (checked inside its write now).

**Not changed, on purpose:**
- The manifest-forget rule looks only at the thumb and preview ids and the
  format, not changed chunks, the playback copy or a shredded `objectKey`.
  A video's manifest expires after a day and a photo's after 30, and a read
  that fails refetches it.
- A future `trashed` list would be ignored silently. Trash will arrive with
  a capability bump, which the core checks.

**Tests added:**
- `dc-sim`: after every sync attempt, finished or failed, no purge is left
  in the phone's index (read from its SQLite file). Turned back to the old
  code, it fails: 65 purges left at seed 3 round 20.
- `dc-sim`: a relaunch whose capabilities read fails stays on the feed (no
  months-route call); a `501` feed falls back, clears the cursor, and the
  feed's return syncs the phone back to the worker. Turned back to the old
  code, it fails.
- The simulation's expectation is now written from K2's rule (timeline rows
  only), not copied from the core's, and its library includes `locked`
  photos.
- Unit tests: purges queued with removals, with new pictures and for ids
  never stored; a reset clearing albums, memberships and packs; months and
  positions; lenient pages and the list cap; zones, dates and ratios; bulk
  manifests never bringing back a removed photo.
- `cargo test --workspace` and `cargo clippy --workspace --all-targets` pass.

**Gate 2 of the Gate 3 fixes (2026-12-04), the Simulator on the real test
account,** the same index as the K5a Gate 2 run, relaunched once on the new
core (estimated ~2 D1 rows: one feed page and the capabilities):
- schema 2 → 3 in place; 2,395 rows kept; **2,122 shown, as before** (1,862
  photos and 260 videos in the footer);
- positions rebuilt per month (9 months, 2,386 rows positioned, the first of
  each month at 0); the purge queue empty; the cursor kept, no full sync;
- the album and its 686 memberships kept.
- The grid's newest row looked like the app's logo: it is the only photo of
  October 2026, a screenshot of an Android splash screen (its cached
  thumbnail checked). Not a bug.

## K5b as built so far (2026-12-05, branch `core/k5b-uploads`)

- **K5b.1, packs** (`pack.rs`): as specified above; `compat/pack-vectors.json`
  pinned; a fuzz target for the index parser (818,000 runs clean); unit tests
  for wrong masters, pack ids, keys, moved records, broken indexes and
  trailers.
- **K5b.2, the master** (`core.rs`): `master_for_upload` creates the master
  only through set-if-empty (`PUT /api/v2/library`) and opens what the worker
  answers, ours or another device's. The opened master's id is pinned in the
  index (`meta master_id`). An upload refuses a row naming another master
  while the phone holds photos; reads still open it and never move the pin.
- **K5b.3, the batch pipeline** (`batch.rs`):
  - `backup_batch(items, daily_cap)` takes 1–10 items, each with its preview,
    thumbnail and micro (the app makes them); a Live Photo's still names an
    earlier video of the batch.
  - Planning seals everything to files in the batch's folder (one folder per
    set of device ids, so the same items resume the same journal); the
    journal is written last, so a crash while sealing starts over cleanly.
  - Albums by first fit; a lone document is sent alone. Every send writes its
    random names to the journal before it leaves. A refusal or a 429 sent
    nothing; any other failure marks the send lost, and it is sent again under
    new names (backoff 1, 2, 4 s, then the call fails and a later call
    resumes).
  - Bulk create is written as "creating" first; its answers decide: created
    (or `duplicateOf` its own id), a copy of a photo the library has (its
    documents deleted), refused (its documents deleted, reported).
  - **The sweep** looks through at most 64 message ids below the highest the
    batch saw (and a few above, for a slow lost send that landed after its
    retry), skipping the batch's own documents: a message that is there and
    carries a lost send's name is deleted.
  - The D46 cap counts photos created per UTC day in the index; `estimate()`
    gives the bar's numbers (9 writes a photo, 100,000 a day; green to 8,000,
    yellow to 11,000, red above).
  - `moov` is found for videos by walking the top-level MP4 boxes.
- **dc-sim:** the fake keeps file names, answers the probe and forwards,
  serves R10's library row and bulk create (retries, copies by device id or
  checksum, packs) and v2 manifest fields, and can fail every Nth bulk
  create.
  - `every_photo_is_created_once_and_nothing_is_left_in_the_chat`: 6 seeds,
    3 batches each, with lost send answers (up to 35 %), lost create answers
    and refused creates. Every photo is created once, every stored photo's
    files are in the chat, and the chat holds nothing else. With the sweep
    turned off it fails (10 lost sends left at seed 1). Backing the same
    photos up again gives duplicates and leaves nothing behind.
  - A daily cap stops a batch before anything is sent.
  - A batch's photos read back through K4's v2 reader (manifest, key, preview).
  - **It found a bug in the fake:** its multipart reader took a file name
    across the line end, so no lost send could be matched by name.
- **Not yet:** the FFI and the iPhone app (the image engine making previews,
  thumbnails and micros; the background `URLSession` hand-off); reading
  thumbnails from packs on the grid (iOS phase); Linux's daily-limit code
  (asked).

## K5b Gate 3 (2026-12-05)

Two separate reviews of `core/k5-uploads..core/k5b-uploads`. The machine's
disk filled during them (the Rust build folder had grown to 27 GB); the
security reviewer finished by reading only, the correctness reviewer hit the
session limit and was resumed on the fixed code.

**Security review — fixed:**
- **HIGH, the master pin bypassed:** a master opened by a read, or kept from
  an earlier launch, reached the upload path without the pin check, so new
  photos could be wrapped under a swapped master. Now `master_for_upload`
  checks the pin whichever path gave the key; a test reads, then uploads,
  after the row is swapped. A journal planned under another master is
  abandoned before bulk create.
- **MEDIUM, an unclear answer deleted photos:** a bulk-create answer that
  left a photo out, or named nothing, deleted its documents. Now only a clear
  `error` (or a copy of another photo) deletes; otherwise the same request
  goes again.
- **MEDIUM, a crash mid-send:** the send under way at a crash was never swept.
  Now it counts as lost on resume.
- **MEDIUM, the sweep and clean-up failing the batch:** one message Telegram
  would not show, or a refused delete, failed the whole call after the photos
  were created, and the sweep's work grew without bound. Now a per-message
  refusal means "not ours"; only a network failure or a 429 stops a sweep; the
  sweep walks one window (never below id 1, at most 512 ids); clean-up is
  best effort, retried by later runs (`tidy`, three folders a run) and given
  up after 48 h; a batch never finished goes after a week.
- **MEDIUM, the pack index kept a plaintext hash:** the SHA-256 of each micro
  and thumbnail, readable with the master after a photo was shredded. Now the
  hash of the sealed bytes; the format had never shipped, so the vectors were
  written again.
- **LOW, fixed:** an overflow on a hostile message id; an unreadable journal
  silently discarded (now an error); worker words cleaned before they reach
  the app; a 409 on bulk create resent forever (now the batch starts over).
- **LOW, kept:** the probe (`editMessageReplyMarkup` with no change) would
  drop an inline keyboard, which no storage message has; failed master opens
  on the create path are not remembered (the KDF runs again on the next try);
  a forward whose answer is lost on the network stays in the chat (a double
  fault: a lost send, then a lost forward).
- **Asked of the operator:** the ThumbHash and the plaintext SHA-1 the worker
  still receives (QUESTIONS.md).

**Found while fixing (not by the reviews):**
- **The batch ran its network calls on the caller's executor.** The app's
  FFI calls are not polled on the core's runtime, so every send would have
  panicked on the phone ("no reactor running"); the simulation runs inside
  tokio and could not see it. Now each batch is one task on the core's
  runtime, aborted when the caller drops the call.
- **A cancelled call kept its batch locked** ("already being backed up"
  forever). Now the claim is released when the task ends, however it ends.
  Turned back to the old code, the simulation fails.
- **A cut-off sweep left a forward copy** that then took the lost name, so the
  real lost document was never found; and a forward cut off mid-request left
  an untracked copy. Now the sweep deletes every copy carrying a lost name,
  and a name is read by one task of its own (forward, read, delete).
- **The simulation now** cuts calls off at random points (odd seeds) and
  leaves bulk-create answers unclear, and checks the day's count exactly;
  six runs of the whole file in a row pass.

**Correctness review** (resumed on the fixed code; `60a22d0`):
- **HIGH, a sealing outlived its call:** a call dropped while sealing left
  the sealing running but released the batch, so a quick retry sealed again
  into the same folder under the same file names, and the first could
  overwrite a file sealed under another key: a photo created but unreadable.
  Now the sealing holds the batch until it ends and writes the journal
  itself; the retry waits for it and resumes. The simulation now reads back
  every created photo in every seed, calls cut off included.
- **MEDIUM, test 1c ignored:** one message over 48 h old makes Telegram refuse
  a whole delete call, and the fake hid it. Now a refused chunk goes again id
  by id, skipping what Telegram will not delete; the fake refuses as Telegram
  does; a batch whose copies are two days old still finishes (new test).
- **MEDIUM, the sweep's window:** a lost first album (sent before any id was
  known) collapsed the window to 64 ids below the top, too few for a batch
  of videos. Now each lost send has its own lower bound; one sent before any
  lies just below the batch's own documents.
- **MEDIUM, the sweep's cost:** it never stopped early and started over after
  a cut-off. Now it stops once every lost name is found below the top (the
  ids above, where stray forward copies land, are always looked at), and what
  it found is kept in the journal, so a run cut off afterwards only deletes.
- **LOW, fixed:** `tidy` touched batches in use (now skipped), removed
  uncounted ones (now counted first) and tried deletes it could no longer make
  (a week-old batch's folder just goes); a batch whose create was asked is
  never abandoned; a photo in the library's trash keeps its documents; an
  unreadable journal is set aside (a dead end before); capture times the
  worker cannot read are dropped rather than failing the photo after it was
  sent; the day's count is one SQL statement; probes and forwards pause the
  pacer on a 429; an upload checks the kept master against the row as stored
  (one read a batch); the FFI doc comment moved back to `Core`.
- **Found while fixing:** a call cut off just as its batch finished lost the
  answer, and the next call with the same photos sent them all again. Now a
  finished batch keeps its journal, marked done, for 48 h: the same items
  asked again get the same answer and nothing is sent (the simulation checks
  it).
- **Left, recorded:** whether probing ids above the chat's last message costs
  nothing was not measured (one live check in Gate 2); the outcome still
  waits for the sweep (rare: only after a lost answer).
- `cargo test --workspace` and `clippy` pass; the batch file passed four runs
  in a row.
- **The FFI runtime trap now has a test** (2026-12-06, `4d20e64`): a batch
  called from a plain thread, outside any tokio runtime, as UniFFI calls it
  from the app. Put back to the old shape (the batch awaited on the caller),
  it panics "no reactor running", the error the phone would have hit. Noted
  while writing it: the fake advertises v2 only when it runs with a change
  feed, so `v2_uploads()` is false against the batch fake (by design there,
  not a core bug).


## K5b.4 as built (2026-12-05)

- **ThumbHash in the core** (`thumbhash.rs`), exported to the apps:
  byte-identical to the reference `thumbhash` 0.1.1 (npm) on nine generated
  images (square, portrait, landscape, 1 px, 100 px, with and without alpha).
- **The app's image engine** (`ImageEngine.swift`): preview 2,048 px (q 0.8),
  thumbnail 360 px (q 0.7), micro 64 px (q 0.6), oriented, never enlarged;
  videos from the frame at 1 s; EXIF in the worker's shape; the capture wall
  clock and zone from EXIF, or the phone's for videos and screenshots.
- **The backup engine's v2 path:** batches of up to 10 items (a Live Photo
  is its video, then its still), outcomes mapped to the local photos as the v1
  path does, hidden photos archived after creation, the D46 cap read from
  settings, the originals' temporary files deleted per batch.
- **Behind a switch, off by default** ("Back up in the new format (v2)" in the
  backup screen): installing the build changes nothing until it is switched on
  on purpose, for Gate 2 and then D42.
- **The D44 measurement:** "Measure previews (D44)" in the backup screen
  measures the newest 50 photos at 2,048 and 2,560 px and writes the result to
  the performance log, for the operator's iPhone.
- **Tests:** the app's 22 unit tests pass on the Simulator, 3 new (sizes and
  orientation, the ThumbHash through the core, zones and wall clocks).
- **Not yet:** the background `URLSession` hand-off; the cap's screen (iOS
  phase); a v2 run on the Simulator against the test account (Gate 2, after
  the correctness review's fixes).

## K5b Gate 2 (2026-12-06, Simulator → the test account, operator approved)

One run, no loops, on the iPhone 18 Pro Simulator signed in through the core
(no token path: that has no core session, so v2 would be unavailable).

**Set-up:** 4 generated JPEGs (3024×4032, unique noise, EXIF capture time
2026-12-05 at +05:00, GPS on one) and a 65 s H.264 video (a system movie
re-exported, dated 2026-12-05 16:05 +05:00), added before the app started;
import cutoff 2026-12-01, so the Simulator's six old sample photos stayed out;
the v2 switch on.

**Results:**
- **First run:** the 4 photos were created in v2 in one batch. The video
  failed: AVFoundation could not open the original's temporary file
  (`-11828`), named by UUID with no extension. ImageIO sniffs photos;
  AVFoundation needs the extension. Every video and Live Photo video would
  have failed on the phone. Fixed (`apps/ios` commit after `7d9e564`): the
  file keeps the original's extension.
- **Second run** (fixed build): only the video went (the photos were in the
  backup state), created in v2.
- **The core's index after a sync:** 5 v2 rows with the right capture times
  (11:01–14:04 and 16:05 at +05:00, `local_offset_hours` 5), ratios (0.75;
  3.24 for the 480×148 video), the video's 65.8 s, a ThumbHash each; 2 packs
  (one a batch); the day's count exactly 5; the master pinned
  (`master_id` 12f2150097507f11). The first v2 upload created the test
  account's library master.
- **Read back through the v2 reader:** the offline store fetched every new
  photo's picture as valid JPEG (1536×2048) and the video's frame (480×148,
  not enlarged).

**Found:**
- **v2 thumbnails fall back to the preview.** The core's `image()` never reads
  the pack: a v2 row has no `thumbId`, so the selector serves the 2 MB
  preview for the grid and for the offline store's "thumbnail" (1536×2048,
  ~2 MB each). The plan put pack reading with the iOS phase's thumbnail work;
  for D42's ~10k photos this would mean ~20 GB of previews to fill the grid
  or the offline store. Raised with the operator before D42.
- **The strict v2 switch** (`7d9e564`): v2 asked for and not available now
  stops the run with a visible failure instead of backing up in v1 (found by
  the advisor's pre-run check; a silent v1 run would have mixed v1 rows into
  D42's library).
- **Tooling:** `simctl spawn … defaults write <bundle id>` writes the
  Simulator's device-level preferences, not the app's container; the app
  never sees them. Write to the container's plist by path
  (`defaults write <container>/Library/Preferences/<bundle id>`).
- `CVPixelBufferCreate returned err -6680` (RGBA, 1536×2048) once per new
  photo while the grid decoded the previews it was given as thumbnails;
  not followed up (it goes with the fallback above).

**Not checked:** playing the video's original through the core (needs the
viewer); the probe above the chat's last message (a clean run has no lost
sends, so the sweep never probed); the chat itself (a clean run leaves
nothing to delete).

## Pack reading, moved before D42 (operator, 2026-12-06)

Gate 2 showed every v2 grid tile was the 2 MB preview; the operator chose to
read packs before D42 rather than in the iOS phase.

**As built** (`a107867`):
- `image(Thumbnail)` on a v2 photo looks up where its thumbnail sits in an
  account-level map. The map is filled from the index's pack rows; each
  `live` pack's `entries` is opened with the master once a session, under
  one lock so a screen of tiles opens each pack once. A pack whose index does
  not open, or has no usable size, is set aside (logged); a failure to reach
  the master or the index is returned and nothing is set aside.
- The record is one ranged read of the pack file through the scheduler (a
  `pack:` job: its priority classes and limits), then `open_record` with the
  photo's key off the async threads. It is kept on disk under one name per
  photo, which a photo's removal clears (D36).
- No record, or a pack gone or damaged: the preview stands in, as before,
  with a warning in the log; network failures and pauses pass through.
- Not done: the micro tier (64 px) and reading neighbouring records in one
  range (the CORE_PLAN's 64 KiB reads) stay with the iOS phase.
- Tests: the v2 preview test now also seals a pack, applies its row to the
  index, and gets the record's bytes (not the preview's) with one download,
  then from disk; removal clears it. The `pack:` job key round-trips.

**Checked on the Simulator** against the Gate 2 photos (stale 2 MB files
removed from the offline store first): the offline store fetched the four
photos' thumbnails at 270×360, about 18 KB each, and the video's at 360×111,
4.8 KB, against 1536×2048 and ~2 MB before. No fallback was logged.

## Opening speed, v1 against v2 (2026-12-06, Simulator on the Mac's connection)

Measured with the debug probe `FOTOS_TEST_OPEN_TIMINGS` (`apps/ios/App/Core/OpenTimings.swift`):
each item through the addresses the grid and viewer use, the core's picture
cache emptied first, so the first read of each is from Telegram ("cold") and
the second from the phone ("warm"). One connection, a few runs; spread shown.

| | v1 | v2 |
|---|---|---|
| Thumbnail, cold | 12–13 KB, 142–154 ms | 17 KB, 128–158 ms; the first of a launch 700–1,800 ms (opening the master's pack indexes and the pack file's path) |
| Thumbnail, warm | 1–2 ms | 1–3 ms |
| Preview, cold | 96 KB–2.3 MB, 295–1,106 ms | 1.97 MB (generated noise), 201–1,017 ms |
| Preview, warm | **151–730 ms** (a v1 photo without its own preview serves the original, which is never kept) | **1–6 ms** (always kept) |
| Video start, 38 s phone video (v1, from the worker) vs 40 s 1080p 131 MB (v2, from the core) | ready 2.0–3.9 s, playing **3.0–5.1 s** | ready 0.02–3.4 s, playing **0.13–3.5 s** (the first open of a launch 3.5 s, then 0.13 s) |
| Seek to the middle, then playing | **1.0–1.4 s** | **0.11 s** |
| Short videos (v1, 2–3 s long) | playing 3.2–5.5 s | — |

Uploads (v2): 4 photos (~43 MB) and a video in under a minute; the 131 MB
1080p video in 79 s from launch to its row (launch, sync, pictures, sealing,
7 parts sent, bulk create), about 1.7 MB/s on this connection.

**Read:** v2 video starts faster and seeks about 10× faster (range reads of
1 MiB checked blocks from Telegram, no worker in the path); a v2 photo opened
again is instant; a first v2 tile of a launch pays ~1–1.5 s for opening the
packs, which warming them after the sync would hide (not built).
Not measured: the iPhone on mobile data; the micro tier and joined range
reads (not built).

## Pack reading, Gate 3 (2026-12-06)

Two separate reviews of `b248412..9dee80d` (pack reading, the strict v2
switch, the temp-file extension, the plain-thread test). No HIGH.

**Fixed** (`d73d6e1`, `9dee80d`):
- **MEDIUM (correctness): a wrong master set every pack aside for the
  session.** A kept master from before a replaced library row opened every
  pack, all failed, all were set aside: every tile the 2 MB preview again
  until a restart. Now the records remember their master; another master
  drops them and opens again.
- **MEDIUM (both): D36.** The kept thumbnail was removed only when the photo's
  manifest was known; now always (its name needs only the photo), and never
  written back by a read under way. Its record also leaves memory.
- **MEDIUM (security) / LOW (correctness): every miss re-read every pack
  row**, under the lock all tiles take: with ~1,000 batch packs (D42), or a
  hostile worker's thousands of large rows, megabytes to gigabytes per
  miss. Now a miss reads the ids, then only new rows; packs are opened off
  the async threads.
- **LOW:** a photo with no record now logged (once a session); a pack gone or
  damaged is not tried again for that photo; the cache name can no longer
  equal a file id; the misplaced doc comment; the test now reads a record at
  a real offset.
- **iOS LOW:** the strict switch failed with nothing to back up, and in
  English only; an original named without an extension still failed (the
  file type's extension now); copies a stopped run left in `tmp/backup-v2`
  were never cleared.

**Kept, recorded:**
- A key failure (another master) costs two attempts per tile, the pack's and
  the preview's.
- A kept v2 preview is still removed only when the manifest is known (its
  name includes the preview's file id, by design); the months route drops
  manifests without purging (older than this diff).
- A pack row replaced under the same id is not reopened this session (pack
  ids are written once; repacks make new ids, K6).
- The mock serves 200, not 206, so the ranged answer itself is tested only
  live (the Simulator runs use Telegram's 206).

**Checked:** `cargo test --workspace` and clippy pass; the app's 22 unit tests
pass; on the Simulator, cold thumbnails still come from packs (17 KB).

## The first tile of a launch (2026-12-06, operator: "do the faster first tile")

**Where the time went** (Simulator, temporary timing lines in the core, a
normal launch with an empty picture cache; the first tile ~1.1 s):
- **The Telegram client's start, 454 ms:** one worker call (`telegram_config`),
  including the first connection to the worker.
- **The encryption settings, 189 ms:** a second worker call, made after the
  first.
- **Key derivation 8 ms, the master 2 ms:** both kept on the device already.
- **The remaining ~450 ms:** the first Telegram request (path, download, and
  the connection's handshake).

It was not packs: a v1 tile opened first was just as slow; packs only added
~150 ms to the first tile of each pack (its file path). One launch right
after an install took 7.6–7.8 s (not followed up).

**Built** (`a321b87`):
- `Core::warm()`, called by the app as soon as a session is restored or
  signed in: the scheduler (both worker calls), then, for a library with
  packs, the master, the packs' indexes, and the newest pack's file path,
  which also opens the connection to Telegram.
- The scheduler's two worker calls now run at once.

**Measured after** (4 launches): a tile from the newest pack 280 → 143–156 ms;
the first tile of a launch 1.04–1.16 → 0.85–1.05 s. The grid asks almost as
soon as the warm-up starts, so it still waits for the two worker calls.

**What would remove the rest** (not built, the operator's call): keep the
Telegram settings (the bot token) and the v1 library key on the device between
launches, in the Keychain beside the kept master, and check them against the
worker in the background. The first tile would then need only Telegram, about
0.3–0.45 s.

## D44 measured on the operator's iPhone (2026-12-06)

iPhone 15 Pro Max, release build installed with `devicectl` (operator's
standing OK of 2026-11-29), launched with `-d44.measure YES`; the newest 50
photos on the phone (only those stored locally), JPEG quality 0.8, longest
side as given:

| Preview | Median | Mean | Encoding |
|---|---|---|---|
| 2,048 px | 660 KB | 727 KB | 216 ms each |
| 2,560 px | 1,008 KB | 1,111 KB | 234 ms each |

2,560 px is about 53% larger for about 8% more encoding time. For ~10k
photos: ~7.3 GB of previews at 2,048 px against ~11.1 GB at 2,560 px, and
each first open reads ~384 KB more. **Decided by the operator: 2,048 px**
(SPEC D44), the value the build already uses.

## D42 (operator: "Start now", 2026-12-07)

**The wipe, done:** the test account emptied from the Mac by a one-off
program (an ignored test, run by hand and deleted, never committed): signed
in with the test account's password from the Keychain (only into the
process's environment), refused to go on unless the worker was the test
account's, a full sync listed 2,129 items in 10 months (the 2,126 v1 items
and the v2 test items of Gate 2), and `DELETE /api/assets` took them in 24
batches of up to 90, all `200 OK`; a fresh sync then found **0** items. The
rows are in the Trash with their keys cleared; Telegram copies older than
48 h stay in the chat, unreadable without the account (D42's rule), and the
worker's later deletes keep trying them. Trashed rows never count as copies
for new uploads (checksum and device matching both skip them). The
library's master key stays (the same one D42 uses).

**Before the upload, two app fixes** (`apps/ios`, this commit):
- **"Wi-Fi only" was ignored by v2:** the v1 path sets it on every request;
  the core's own connections can't be held to it. Now a v2 batch never starts
  without Wi-Fi: the run stops with "Wartet auf WLAN".
- **Measurements:** every v2 batch logs one line to the performance log:
  items, MB, preparing time (iCloud downloads and pictures), sending time
  and speed, new / already there / failed. Never a name or a place.

**The upload:** the operator's iPhone (already on the test account, "whole
library" on), on Wi-Fi and the charger, app open (no background sending
yet): "Fotos sichern" and "Back up in the new format (v2)" on, then
"Jetzt sichern". Progress is read from the phone's performance log.


**Under way (2026-12-07 07:37, operator's iPhone):**
- The phone holds ~6,000 items, not ~10,000.
- At 07:43–07:44 the test chat received pairs of 19.0 MB documents, about ten
  parts in one minute (~3 MB/s). This is by design:
  - every file is cut into 19 MiB parts (`PART_SIZE`), since a bot cannot
    download a file over 20 MB;
  - an album is held under ~47 MB (52.4 MB was refused), so 19 MiB parts go
    two to an album and small photos ten.
- Read at ~07:50 from the phone (sizes only): the batch in flight held one
  1.4 GB video and ten small items (112 KB – 17 MB). No batch line had been
  logged since the launch at 07:37, because a batch logs only when it ends.
- **Found:**
  1. **Batches have no size limit.** Up to 10 items, oldest first. Ten long
     videos would make one batch of many GB, all copied to the phone's
     temporary folder before sending.
  2. **There is no progress inside a batch.** The screen and the log stay
     silent until the whole batch ends (the operator: *"gives 0 info about the
     status of backup"*). This is now D49, and K8 Phase C builds it.

  Neither is changed during D42 unless the operator asks, since the running
  build stays as it is.
- **Batch 1 finished at ~08:04:** 10 items, 2,494.2 MB, preparing 1 s, sending 1,270 s (2.0 MB/s), 10 new,
  0 already there, 0 failed.
- **Batch 2 was slower to prepare:** sampled at 08:08–08:09 (sizes only), the batch folder grew from 8 to 11
  files of 2–12 MB in about a minute, so roughly one photo every 20–30 s. A preview and thumbnail took
  ~0.2 s per photo in D44, so this points at iCloud downloads of originals (to confirm with the operator:
  "Optimize iPhone Storage"). Overlapping preparing with sending is proposed for K8 Phase C.
- **The Simulator, signed in to the same account,** showed the cloud items growing (12 → 49 incl. 12 of its
  own phone photos, 08:00–08:17), with thumbnails read from the packs.

**Read at 13:03 from the phone's log:**
- **43 v2 batches, 409 items:** 366 new, 1 already there, 38 counted "failed"; 5.7 GB.
- **Time:** preparing 19 min in total, sending 44 min (0.4–2.1 MB/s per batch).
- **The 38 "failed" are interrupted runs, not failed uploads.**
  - Six batch errors show "sending 0 s": the run was cancelled (the app left the screen), so the engine's
    three tries never ran.
  - Those items are not marked done, so the next run sends them again.
  - The log line counts them as failed: misleading, to fix with the engine changes (K8 Phase C).
- **Nothing since ~11:23.** This build backs up only while the app is on screen. It was reopened briefly at
  12:17 and was not running at 13:03, with eight prepared photos waiting in its batch folder.
- **For Phase C (operator's OK needed: a new build on the phone):** background sending. iOS 26's
  `BGContinuedProcessingTask` lets a task the user started keep running with a system progress indicator.
