# The core plan — one core the whole ecosystem is built around

**Status: APPROVED and started by the operator on 2026-11-30 (SPEC D40).**
**After the core:** the iPhone app → the Android Photos app → the Photos
website → the Drive app → the Drive website. **Every update shipped goes
through the gates** (GATES.md).
Progress is tracked in §16. Written from the
deep research of 2026-11-30 (six research tracks plus a combined report), from
STORAGE_V2.md, and from RESEARCH §12–16. Nothing in it is built yet, except
where §2 says what exists today. Decisions marked **[decide]** are the
operator's. Parts that touch the worker or the websites are agreed with the
Linux machine before they are built.

> The operator (2026-11-30): *"We need one big and the most perfect core that
> we will build our whole ecosystem around. We cannot afford to change it with
> every feature update."* — *"Blazing fast opening; play any part of a video
> blazing fast; big thumbnails; 50k+ photos without hitting any limit; the
> core as fast and as intelligent as possible."* — *"Let's do a big research,
> then a big plan, and build around that plan."*

Read with: [STORAGE_V2.md](STORAGE_V2.md) (the goal, §0), the research in
`docs/research/2026-11-30-self-optimizing-storage/` (three tracks), and the
held-back material (the operator has it).

---

## 1. The idea in one paragraph

Telegram is storage that only grows and never really forgets:
- a bot cannot delete a message older than 48 hours (Bot API docs; TDLib's
  code), still to be confirmed on our test chat;
- a deleted message's file has been seen to still download by its `file_id`
  (RESEARCH §14).

So the core keeps **everything that must change in its own index**: where
things are, their keys, the layout. Telegram only ever receives new,
encrypted, immutable bytes.
- **Deleting** a photo means **destroying its key**.
- **Tidying** storage means **writing better-ordered copies** for fast
  reads, never "freeing space".
- **Speed** comes from three things:
  1. the phone's own index, so opening needs no network;
  2. a whole-library micro tier plus packed thumbnails, so any screen is one
     round of parallel range reads;
  3. checked 64 KiB blocks, so any part of a video plays after one round of
     reads.
- **The real ceiling at 50,000 items is Cloudflare's free D1 write budget**
  (100,000 rows a day), not Telegram. So maintenance writes one row per pack,
  never per photo.
- **The core stays stable** because what is frozen is its nouns, formats,
  invariants and key hierarchy, not its API. It changes only through version
  bits and fixed rules, and it is proven by deterministic simulation.

## 2. What exists today (2026-11-30)

`core/` — about 10,000 lines of Rust, 183 tests, bridged to the iPhone app
through UniFFI (`dc-ffi`):

| Part | File(s) | State |
|---|---|---|
| Sign-in, sessions | `session.rs`, `secret.rs` | done (I4) |
| Worker client | `worker.rs` | metadata routes, manifests, Telegram config, ZKE config |
| Telegram client | `telegram.rs` | sends (paced 1 per 3.5 s, albums), downloads, file paths |
| Crypto v1 | `crypto.rs` | AES-256-GCM per ≤19 MiB part, PBKDF2 key (frozen, SPEC §4.2) |
| Parts and ranges | `chunk_plan.rs`, `reader.rs` | v1 ranges over parts |
| Local media server | `media_server.rs` | two listeners, ranges, no-store, Next class; pictures in the app since I5 |
| Scheduler | `sched/` | Nuke-style priorities, cancel, token bucket (24 at once, 60/s) |
| Disk cache | `disk_cache.rs` | 500 MB, per account |
| Uploads | `upload.rs` | the upload engine (P1 1.7–1.9) |
| Logs | `logging.rs` | scrubbed, sink to the app |

**Missing:**
- the phone's own index and its sync;
- the v2 format;
- object keys;
- packs and tiers;
- the overnight engine;
- multi-device coordination;
- format version bits;
- the simulation test harness;
- extension points (derived data, search).

## 3. Targets (from STORAGE_V2 §0) and how each is met

| Target | How | Expected (arithmetic on measured numbers) |
|---|---|---|
| Opening at once | the grid lays out from the local SQLite index (per month: count, aspect ratios, ThumbHash, dates); delta sync runs behind it | well under 1 s, local only |
| A screen of thumbnails ~1 s cold, instant warm, every zoom | ThumbHash at once → micro tier (whole library, kept on the device) → packed thumbnails in timeline order, read as parallel 64 KiB ranges; file paths fetched ahead | 23 columns: 1–2.3 MB in parallel ≈ 1.0 s (40 ranges measured at 1.0 s) |
| Any part of a video ~1 s | v2 checked blocks; `moov` location recorded at upload; head + `moov` read in parallel; file paths fetched when the cell appears; 2–4 ranges ahead for high bitrates | open ≈ 1.0 s (+ getFile if not fetched ahead); seek 0.7–1.0 s; any size |
| 50,000+ items, no limits | ~35 thumbnail packs instead of 50,000 files; one pack-directory row per pack; no worker call per tile; the worker never decrypts v2; `retry_after` obeyed; maintenance writes per pack | whole thumbnail tier ≈ 2 min; a full repack ≈ 70 D1 writes |
| Self-optimizing | journaled overnight engine in small resumable units, one device at a time under a fenced lease | minutes a night on iOS, more on Android while charging |
| One stable core | §4's charter | — |

## 3b. Legacy vs new — expected speed-ups (asked by the operator, 2026-11-30)

Estimates computed from measured numbers (RESEARCH §15–16; the app's logs on
the operator's iPhone). "Legacy" is today's app: bytes through the worker,
v1 parts. To be confirmed by live tests 4, 11, 12.

| Situation | Legacy (today) | New core | Roughly |
|---|---|---|---|
| A 3-column screen of thumbnails, first time | ~20 requests through the worker, 8 at a time, ~0.8 s each → **~2–2.5 s** | one range request → **~0.8 s**; tiles appear as they arrive | **~3× faster** |
| The same screen again | URL cache / offline store: fast | local cache | the same (instant) |
| Zoomed out (23 columns, ~1,100 tiles), first time | ~1,100 requests: **~2 min** through the worker (8 at a time), ~25 s through the core | the micro tier is **already on the phone: instant** | **from minutes to instant** |
| A video's first frame | several worker requests at 1.3–2.1 s each → **~4–10 s** (seen stuck at 0:00 in the operator's recordings); through the core with v1 parts **10.9 s** | head + `moov` in parallel → **~1 s** | **~5–10× faster** |
| A seek in a video | another worker request that downloads and decrypts a whole 19 MB part → **~2–5 s** | one range for the blocks at that spot → **~0.7–1 s** | **~3–5× faster** |
| Opening a photo (preview) | through the worker **~1–2 s** | **~1 s**, checked block by block | **up to ~2×** |
| A 10 MB original at full resolution | worker download + decrypt + transfer → **~4–5 s** | parallel checked ranges, bound by the phone's link → **~3–4 s** | **small gain** (plus resume and less memory); the photo is visible from the preview long before |
| Opening the app | cached months, then the worker's timeline (1.2 s for 2,123 items; grows with the library) | the phone's own index → **instant, no network**, sync behind | instant, and it stays instant at 50,000 |
| Every thumbnail of 50,000 photos (a new device) | 50,000 worker requests → **~1.5 h** | ~70 packs (360 px) + the micro tier → **~4–5 min** | **~20× faster** |
| Hitting limits at 50,000 | the worker's 100,000 requests a day; Cloudflare CPU errors under load (seen June 2026) | no worker request per tile; the worker never decrypts | **limits no longer in the way** |

## 4. The core charter — what is frozen, what extends, what is free

### 4.1 Frozen (changes only through version bits, §4.4)

- **Nouns:**
  - **Library**;
  - **Object**: stored content with its own random key and a client-made id;
  - **Entry**: the photo or Drive file the user sees, pointing at objects;
  - **Location**: `file_id`, `file_unique_id`, message id, part;
  - **Pack**, **Job**, **Device**.
  - What a thing *is* never depends on where it is stored, so repacking never
    changes identity.
- **Formats:** v1 (read forever), the v2 container, the pack and its trailer,
  the library manifest.
- **Invariants:**
  1. The last verified copy of anything is never removed or overwritten.
  2. New data is written, verified, swapped in, and only then the old is
     retired.
  3. Every byte is checked before a viewer or player gets it.
  4. Telegram deletes come only from a fenced garbage table.
  5. Every loop and queue has a bound.
- **Key hierarchy** (§5.1).

### 4.2 Extends by rule

- **New entry metadata** goes into an opaque, client-encrypted extension
  field the worker stores without reading.
- **New roles or tiers** get new codes; **new features** get new feature
  bits.
- **Unknown fields are kept:** records are updated by merging, never rebuilt
  from a typed struct, so an older core never drops what a newer one wrote.
  Ids, numbers and bits are never reused.

### 4.3 Free to change (normal releases)

- **Policy values**, passed in as validated data: thresholds, tier pixel
  sizes, schedules, cache sizes.
- **The UniFFI bindings**: they ship inside each app, and mismatches fail
  loudly.
- **The apps' UI.**

### 4.4 How several core versions share one library

- **Every container and the library manifest carry** feature bits in three
  classes (as ext4 does), plus algorithm ids:
  - unknown **compat**: ignore;
  - unknown **ro_compat**: read only, never rewrite or maintain;
  - unknown **incompat**: stop and ask for an update.
- **Minimum-reader gate:** the manifest records the features in use and the
  minimum reader version. A device registry records each device's core
  version and when it was last seen. A new incompat feature is switched on
  only when every device seen within a window can read it, raised in stages
  as Git does. **[decide: the window, e.g. 30 days]**
- **Each user's worker may lag behind**, so the worker advertises what it can
  do and the core adapts.

### 4.5 The API: small handles, effects behind traits

- **The apps call five handles:** `Session`, `Library`, `MediaServer`,
  `UploadQueue`, `Maintenance`.
- **The apps implement traits** for what the platform does: Telegram
  transport, worker HTTP, storage, keychain, clock, randomness, scheduling
  hints, photo library access.
- **New API ships behind an `unstable` Cargo feature** until an app has used
  it for real.
- **A breaking change merges only with the matching app changes approved**
  (Mozilla's rule).
- **Enums that may grow** (error kinds) require a default branch in app code.

## 5. Formats and keys

### 5.1 Key hierarchy

**[decide]** Recommended:

```
password ─PBKDF2→ key-encryption key ─wraps→ random master key (in the library manifest)
                                                  ├─wraps→ random 256-bit object key, one per object (in the index)
                                                  └─wraps→ today's v1 library key (kept as a legacy entry)
```

- **A password change** rewraps one key.
- **Deleting a photo** deletes its wrapped object key from D1 and from every
  device's copy, and devices purge decrypted caches. Once every copy is gone
  (D1's point-in-time history included, retention to check), the photo is
  cryptographically gone, whatever Telegram keeps.
- **An upload that dies before its row commits** is unreadable from birth.
- **`key_source` per object:** `wrapped` (recommended, can be shredded) or
  `derived` (recoverable from the password alone, never final). Same file
  format either way.
- **What the worker holds** for libraries in `encryptionMode: server` is
  defined inside this hierarchy, with Linux.

| | wrapped object keys (recommended) | keys derived from the library key |
|---|---|---|
| Delete | final once every copy of the key is gone | never final (password + chat history still decrypt) |
| Recovery | needs the index (D1, or any device's full copy) | password + Telegram history |

#**Wraps, decided with Linux 2026-12-01 (CONTRACT_V2 §9.16):**
- an object key is stored as a list of wraps, `[{keyId, wrap}]`, with the
  `master` wrap always present;
- an album key for sharing, when it ships, is one more wrap per photo of
  that album, never a mandatory middle layer;
- shredding deletes every wrap.

## 5.2 v2 container (every new file: part, preview, thumbnail record, micro record)

- **Header (~80 B):** `"DC2"` ‖ version ‖ feature bits ‖ algorithm id ‖
  block-size code ‖ salt (32 B) ‖ nonce prefix (7 B) ‖ key commitment (32 B).
- **Keys:**
  - `PRK = HKDF-Extract(salt, object_key)`;
  - `file_key = Expand(PRK, "dc2 key" ‖ header-without-commit ‖ context)`;
  - `commit = Expand(PRK, "dc2 commit" ‖ same)`;
  - context = object id ‖ role ‖ tier ‖ part index ‖ part count, as
    fixed-width or length-prefixed fields.
  - A wrong pointer, or a swapped or dropped part, derives the wrong key and
    fails at once.
- **Blocks:** 64 KiB, with nonce = prefix (7) ‖ index (4, big-endian) ‖ last
  flag (1).
  - One AES-256-GCM call per block (2.9 GB/s measured).
  - The commitment is checked in constant time before the first block.
  - End-of-file rules are written down: an exact multiple of the block size
    ends on a full block flagged last; an empty object is one empty flagged
    block; trailing bytes are rejected; reaching the end before the last
    flag is an error; Telegram's `Content-Range` is checked.
- **Parts:** ≤ 19 MiB of plaintext, ≈ 19.93 MB with tags, under the 20 MB
  download cap.
- **Standards:** Tink's AES-GCM-HKDF streaming construction (STREAM) with key
  commitment (Len/Grubbs/Ristenpart 2021) and context binding.

### 5.3 Packs

- **Layout:** single-block v2 objects in timeline order ‖ encrypted trailer
  (per entry: object id, tier, offset, length, plaintext hash; never keys) ‖
  4-byte length. ≤ 19 MiB, so a pack describes itself from its end, as
  restic's packs do.
- **Fresh salts on every repack.** A retry re-sends the same bytes.
- **What gets packed:** only objects up to about 1–2 % of a pack (≤ 200–400
  KB): micros and thumbnails. Previews (1.1 MB median) and originals never.
- **Reading a pack: only what is needed.** A screen reads the slice of the
  pack holding its tiles (they are adjacent, in date order); opening one
  photo reads just its record (~25 KB).
- **Exception: a small pack (≤ ~512 KB, e.g. a batch of 10) is read
  whole.** A request costs the ~0.6 s first byte whatever its size, so the
  neighbours come free and are cached for scrolling.
- **Month packs** (up to 19 MiB) are only ever read in slices. (Asked by the
  operator 2026-11-30: "does seeing one photo load the whole batch?" No.)

### 5.4 Index (the phone's SQLite, mirrored in D1 through the worker)

- **Entry and object rows:**
  - the wrapped object key;
  - locations of original parts and the preview;
  - `moovOffset`/`moovLength` for video;
  - ThumbHash;
  - revision;
  - the extension field.
- **One pack-directory row per pack,** holding its encrypted entry list. A
  full repack then costs ~35 new rows plus 35 retirements, never 50,000 photo
  rows. **[decide with Linux, CONTRACT_V2]**
- **The library manifest row:** features, minimum reader, master-key wrap,
  the maintenance lease.
- **The device registry.**
- **Journal and garbage tables.**
- **Derived-data tables**, reserved (§10).

## 6. Image tiers

| Tier | What | Size | Packed | Kept on the device | Made |
|---|---|---|---|---|---|
| T0 | ThumbHash | 21–25 B | in the row | always | at upload (exists) |
| T1 micro | 64×64 centre-crop square, **JPEG q50** (live test 10) | **2.4 KB median** (measured) | yes: per time range + small batch packs merged geometrically | the whole tier, always (~50–100 MB at 50,000) | at upload; overnight for old items |
| T2 thumbnail | **360 px on the short side (D39)**; 250 px for v1 uploads | 12.5 KB median at 250 px | yes: one pack per upload batch, in the batch's album; merged into timeline order overnight | cache, sized by policy | at upload; old ones repacked overnight |
| T3 preview | JPEG | 1.1 MB median | no; read as parallel ranges | cache | at upload |
| T4 original | camera bytes, unchanged | any; ≤ 19 MiB parts | never | on demand | at upload |

**Reading a screen:**
1. Wait ~80 ms, so tiles that fly past start nothing (Ente does this).
2. Group the visible tiles into parallel 64 KiB-aligned ranges per pack.
3. Draw ThumbHash → micro → thumbnail, the way Apple's opportunistic mode
   delivers.
4. Resolve file paths for the visible and neighbouring packs as soon as the
   grid opens, and cache them for 55 minutes.

## 6b. The upload algorithm — what happens to every photo and video (the heart of the design)

The same code, the core's upload engine, runs everywhere: on iPhone and
Android today, and on the websites through the engine compiled to
WebAssembly (D25, K7). Until then the websites keep uploading in v1, and a
phone's overnight engine adopts their thumbnails into packs (step 6).

### Step 1 — Look at each item (on the device, before any network)

| Checked or computed | Why |
|---|---|
| SHA-1 checksum of the original bytes; then one bulk dedupe call to the worker for the batch | never send what is already stored (any device, the website) |
| type and format (HEIC, JPEG, PNG, RAW, MOV/MP4, codec), size in bytes | picks which files the item needs (below) |
| capture date and time zone, GPS, dimensions, orientation, duration, EXIF, Live Photo pairing | the index row; the grid and memories need them without downloading anything |
| **ThumbHash** (T0, 25 B) | the instant blurred placeholder |
| **micro** (T1, 64×64 centre crop) and **thumbnail** (T2, 250 or 360 px, decision 5) | made once, here, from the original (videos: from a poster frame) |
| **preview** (T3, ~1440 px JPEG), only when the original is HEIC/RAW or large | the viewer's fast picture, and the websites can show it |
| **video:** a scan of the top-level boxes → `moovOffset`, `moovLength`; poster frame | any part plays at once (D37), original bytes untouched |
| a client-made **object id** and a random **object key** for each object; the key wrapped by the master key | delete is final (D36); a crash before commit leaves unreadable bytes |
| the original split into **parts of ≤ 19 MiB**, each a v2 container | the 20 MB download cap |

### Step 2 — Form a batch

- **What a batch is:** items are taken from the upload queue **newest first**
  (D24) and grouped into a batch, sorted by capture time inside it.
- **When it closes** (policy values): at **200 items**, when the queue is
  empty, or **2 minutes** after its first item was ready, so a slow trickle
  still goes up.
- **What it decides:** a batch is the unit that gets **one pack**. A single
  photo uploaded by hand is simply a batch of one; nothing else changes.

### Step 3 — Pack the small pictures; never pack the big ones

| Object | Packed? | How it is stored |
|---|---|---|
| micros (T1) and thumbnails (T2) of the whole batch | **yes** | **one batch pack**: a section of micros, then a section of thumbnails, each in capture-time order, plus an encrypted trailer listing them (§5.3) |
| previews (T3), ~1.1 MB | no | one Telegram document each |
| photo originals (T4), 1–19 MiB | **never** | one document each, never rewritten (a pack of originals ties several photos to one message, and a delete would leave a big hole or force a rewrite) |
| videos and anything over 19 MiB | never | parts of ≤ 19 MiB, one document each |
| Live Photo motion clip | no | its own small video object |

**Sizes:** 200 photos × (≈1.5 KB micro + 12.5 KB thumbnail) ≈ 2.8 MB. A
batch of 10 is ≈ 140 KB. A pack is capped at 19 MiB (~1,300–1,600 items).

### Step 4 — Fill the albums

- **Telegram's limits:** an album is **2–10 documents, ≤ ~45 MB** (47.1 MB
  passed, 52.4 MB was refused), and it **counts as one send** (17 sends a
  minute).
- **The fill rule:** first-fit in capture order. Open an album and add
  documents until the next one would pass 10 documents or 45 MB, then start a
  new album.
- **The batch pack goes in the batch's first album**, so other devices can
  show thumbnails as soon as the first rows commit.
- **Big videos go two parts per album** (2 × 19.93 MB = 39.9 MB). A 740 MB
  video is 39 parts in 20 albums.
- **An album needs at least two documents.** A lone leftover document joins
  the next album, or is sent alone if it is the last.

**Example: someone picks 12 HEIC photos (≈3 MB + ≈1 MB preview each) and one
740 MB video.**
- One batch pack: 13 micros + 13 thumbnails ≈ 190 KB.
- Album 1: the pack + 9 originals (≈27 MB).
- Album 2: 3 originals + 7 previews (≈16 MB).
- Album 3: 5 previews (≈5 MB).
- Albums 4–23: the video's 39 parts, two at a time.
- **23 sends** ≈ 80 s of send pacing. The ≈790 MB itself takes ≈6.5 min on a
  2 MB/s uplink, so the uplink is the limit, as it is for every big upload.

### Step 5 — Send, record, commit (the journal makes every step safe)

1. **Journal "planned"** for the album.
2. **`sendMediaGroup`.** The returned message ids, `file_id`s and
   `file_unique_id`s are recorded at once ("uploaded"). A retry after a
   timeout re-sends the same encrypted bytes.
3. **Verified:** the small batch pack is downloaded back and checked; parts
   get a `getFile` check.
4. **Commit, one bulk-create call** to the worker (D24, contract v2) as soon
   as all of an item's documents are up:
   - its rows (entry, objects with wrapped keys, part locations, preview,
     `moov` location, ThumbHash);
   - for the first album, the **pack-directory row**.
   - D1 cost ≈ 6 rows per item + 1 per pack, **each multiplied by (1 + the
     table's indexes)** (Linux's live test 15: one row with one index = 3
     rows written). It is counted against a daily budget that pauses backup
     before D1's 100,000 writes a day.
   - **Measured on real D1 (Linux, 2026-12-01):** `photos` has 7 indexes,
     so an insert writes 7 rows today and 8 with `(rev, id)`, +1 for a Live
     Photo still or a favourite. A 10-item batch plus its pack ≈ 86 rows ≈
     8.6 an item, so **~11,600 new items a day on the free plan** if nothing
     else writes. A 50,000-item first backup takes ~5 days on free; the paid
     plan lifts the limit.
5. **Crash anywhere:** the journal resumes at the step it reached.
   Documents sent but never committed are unreadable (their keys never
   reached the index). They are deleted by the orphan sweep while still under
   48 hours old.

### Step 6 — Where the pictures live afterwards

- **The device that uploaded** puts its own micros, thumbnails and previews
  straight into its local caches. Its grid is instant without downloading
  anything.
- **Every other device and the websites:**
  - they learn of the new rows and the pack row through sync;
  - they read thumbnails out of the pack with range requests, one round per
    screen, and cache them;
  - they **download the micro tier whole and keep it forever** (~50–100 MB
    at 50,000 items), so the densest zoom is always local.
- **Originals and previews** are fetched only when opened.

### Step 7 — Tidying the packs (the overnight engine, §8), in three stages that bound the waste

| Stage | When | What | Old copies |
|---|---|---|---|
| batch → **day pack** | the first night (or the next launch), while the batch packs are **under 48 h old** | the day's batch packs are merged into one day pack, in capture order | **deleted**: still within Telegram's 48-hour window |
| day → **month pack** (thumbnails) and **year pack** (micros) | once a month is over (~35 days) | thumbnails of one month contiguous (several packs for a busy month); micros of one year together | stay in the chat but are never read again (Telegram cannot delete them) |
| website and v1 thumbnails | any night | old per-photo thumbnails and website uploads are copied into the month and year packs | the old single files stay |

Each thumbnail is stored about **three times in its life** (batch, deleted;
day; month), so the undeletable growth is bounded and small.
- **Holes:** a deleted photo leaves a hole in its pack. That only matters
  if a whole screen's worth sits inside one range, and a month pack is
  rebuilt only when more than half of it is holes.
- **A photo added later to an old month** (an import, a backfill): its
  thumbnail sits in today's day pack first, and the next month merge places
  it in its month.

### Why it is built this way (what the research showed)

- **Sends are cheap when grouped** (an album = one send), so thumbnails ride
  free with the photos.
- **A per-photo thumbnail file costs** a Telegram message, a getFile call and
  a ~0.6 s first byte. 50,000 of them would be ~14 min of downloads; ~35 packs
  are ~2 min, and one screen is one round of parallel ranges (~1 s).
- **Big objects are never packed:** they gain nothing (the uplink is the
  limit), and packing them would make deletes costly and failures wider.
- **Telegram cannot delete after 48 h**, so the first merge happens inside
  that window, and later merges are rare and bounded.
- **The index (one row per pack) is what keeps 50,000+ items inside D1's
  daily write budget.**

## 6c. Questions the operator asked about §6b (2026-11-30), answered in the design

**How are thumbnails read? One by one? Isn't that slow, or a rate-limit
risk?**
- They are never read one by one. A screen's thumbnails sit next to each
  other in a pack (capture order), so the core reads them as **one round of
  parallel range requests**: a 3-column screen ≈ 20 tiles ≈ 260 KB ≈ 1–5
  ranges; a 5-column screen ≈ 55 tiles ≈ 0.7 MB ≈ 2–11 ranges.
- Each thumbnail is its own sealed record (one v2 block), checked and handed
  to the grid as soon as its bytes arrive.
- Measured: Telegram did not throttle reads up to 126 a second, and 40
  ranges at once took 1.0 s. The scheduler still caps at 24 at once and
  60 a second.
- Zoomed out (15 and 23 columns), the micro tier is used, and it is already
  on the device: no network at all.

**Old thumbnails (uploaded before v2, one Telegram file per photo):**
- Until they are packed, they are read the old way: one request each,
  through the scheduler. That is ~1 s for a 3-column screen, but slow for
  dense zoom.
- The overnight engine therefore builds the micro tier and month packs for
  old photos first (D38 keeps that part of conversion).
- Re-uploading the library (the operator's option) packs everything from the
  start.

**What if the nightly job never runs? Does the library get messy?**
- No. The nightly job only **optimizes**; correctness never depends on it.
- Without it, every batch keeps its own pack: reads still work, and a screen
  may touch a few packs instead of one (still one parallel round).
- New photos' micros arrive inside their batch packs, so dense zoom stays
  local.
- The one deadline that matters, deleting orphans within 48 h, runs in the
  upload path and at every launch, not at night.
- Worst case: someone uploading one photo a day by hand, with no nightly job
  for a year, has 365 tiny packs. The micro tier is ~365 small downloads once
  (~6 s at 60 a second); a screen of 20 photos from 20 days is 20 ranges in
  parallel (~1 s).
- When the job finally runs, it merges then. Packs already over 48 h old just
  stay as small leftovers.
- Tidying can also run while the app is open and charging, and Android gives
  more time.

**What about bugs?** The plan's answer is §11:
- invariants that make data loss impossible by construction: the last
  verified copy is never removed; write → verify → swap;
- a journal that resumes after a crash at any step;
- deterministic simulation (a Telegram fake, a D1 fake, three devices on
  mixed versions, crashes at every step);
- property tests, fuzzing, golden fixtures, the live suite on the test
  account;
- two independent reviews per task (Gate 3), and telemetry from every
  maintenance run.
- A broken pack hurts only regenerable pictures: thumbnails and micros are
  remade from the preview or the original, every record is checked on its
  own, and originals are never packed.

**The browser (Photos and Drive websites):**
- **Reading (K7):** the same engine, compiled to WebAssembly, runs in the
  service worker. It reads packs and parts with range requests and decrypts
  each 64 KiB block with WebCrypto (R-5 measures it). It keeps the micro tier
  in browser storage (asking for persistent storage) and caches thumbnails.
- **Uploading (K7):** the same algorithm (batch, pack, albums, journal).
- **What a browser cannot do** is overnight work. It reads whatever layout
  exists, and phones do the tidying. A library used only from a browser stays
  in per-batch packs, which works (above).
- **Until K7:** the websites keep v1, and phones adopt their thumbnails.
- **For Linux:** whether the website's Telegram path (the user's proxy)
  passes range requests through.
- **Drive:** the same format. A big PDF opens page by page (pdf.js range
  reads, `disableAutoFetch`).

## 6d. Priorities and preloading — the Nuke-style scheduler stays (asked by the operator, 2026-11-30)

**The scheduler (`core/dc-core/src/sched/`, a port of Nuke, D19) is part of
the frozen core.** Every Telegram read goes through it, in four classes:

| Class | What | Behaviour |
|---|---|---|
| **Opened** | the photo you tapped; the video block at the playhead | goes first; while it loads, nothing else starts (D17) |
| **Next** | the photos either side of the opened one; the next video blocks | right after Opened (the app asks with `next=1`, already done in I5) |
| **Visible** | thumbnails on screen, newest request first | cancelled when the tile scrolls away |
| **Background** | the micro tier's first download, warming caches, upload parts | only when nothing above waits |

- **Limits:** 24 reads at once, 60 a second (token bucket), and a shared
  pause on a Telegram 429.
- **Coalescing:** two requests for the same bytes share one download.

**What happens when you open a photo:**
1. The tile's thumbnail is already on screen. The viewer shows it at once,
   enlarged.
2. **Preview** (~1.1 MB, its own Telegram file): Opened, read as 1–4 parallel
   ranges (~1 s). Every 64 KiB block is checked as it lands.
3. **The neighbours' previews** (left and right, then one more): Next, so a
   swipe usually finds the next photo ready.
4. **The original:** only when you zoom in (or with "always show original"),
   Opened, in parallel ranges. An image decoder needs the whole file, so it
   shows when complete; the preview stays until then.
5. **Video:** the head and the `moov` (Opened), the following blocks (Next,
   2–4 ranges ahead of the playhead), and the next part's file path fetched
   ahead.

**Big photos (10 MB+; asked by the operator, 2026-11-30): what the blocks
change, and what they don't.**
- **The full-resolution picture still needs the whole file.** iOS's image
  decoder (ImageIO) decodes HEIC and JPEG only when every byte is there, so
  1 MB of a 10 MB photo shows nothing by itself.
- **What gets faster:**
  1. **You never wait for the original to see the photo.** The thumbnail
     shows at once, then the preview (~1 MB, streamed and checked block by
     block, ~1 s); the original only replaces it when complete.
  2. **The original downloads in parallel ranges.** Each 64 KiB block is
     checked as it lands and written straight to the disk cache, so the core
     never holds a whole part in memory, and a dropped connection resumes
     from the last good block instead of from zero.
  3. **Originals over 19 MiB** (ProRAW, panoramas) stream part after part
     instead of waiting for each 19 MiB part whole.
  4. **Opened originals are cached,** so the second open is instant.
- **Whether parallel ranges beat one connection on a phone** (5G, Wi-Fi) is
  measured in live test 12. On the Mac's link, four ranges were barely faster
  than one (5.4 s vs 6.0 s for 19 MB).
- **A later idea, to research, not promised:** iPhone HEIC photos are grids
  of 512×512 tiles, and the file's `iloc` box gives each tile's byte offset.
  With random access, a deep zoom could fetch only the tiles on screen, like
  map tiles. It needs decoding single tiles, which ImageIO does not expose.

**How a pack is read** (one Telegram file, many thumbnails):
- The core asks Telegram **once per file** for its download link (`getFile`,
  cached ~55 min).
- After that it asks for **byte ranges, not the whole file**. The thumbnails
  on one screen sit next to each other (date order), so **one range request
  covers the whole screen**: a 3-column screen of 20 thumbnails at 360 px ≈
  0.5 MB, one request, ≈ 0.6 s first byte + ≈ 0.2 s of transfer.
- Each thumbnail is a separately sealed record, so the core **checks and
  shows each one the moment its own bytes have arrived**. The first tiles
  appear before the request finishes.
- A month pack (up to 19 MiB) is never downloaded whole for one screen. Only
  a small pack (≤ ~512 KB) is read whole (§5.3).
- The **micro tier** is the one part downloaded whole, once, in the
  background, and then kept on the device.

## 7. Video

- **Layout:** the original bytes stay unchanged. **[decide]** Recommended:
  record `moovOffset`/`moovLength` at upload by scanning the top-level boxes.
  Faststart remux stays an option only if an iPhone check proves it keeps all
  metadata (Live Photo, Dolby Vision, spatial video).
- **Open:** resolve the file paths of the first and last parts when the cell
  appears → head and `moov` ranges in parallel → the media server answers the
  player's `moov` request from cache.
- **Seek:** the sample table comes from the cached `moov`, then one range is
  read. Any size: offset ÷ 19 MiB gives the part, the remainder ÷ 64 KiB gives
  the block.
- **Throughput:** 2–4 ranges ahead of the playhead when the bitrate exceeds
  one connection (~3.2 MB/s measured).
- **Until v2 ships:** video stays on the worker (D32), and old videos are
  converted overnight.

## 8. The overnight engine (self-optimizing)

- **Triggers:**
  - **iOS:** `BGProcessingTask` (external power + network), resubmitted at
    every launch, with an earliest begin ≤ 7 days.
  - **Android:** unique chained WorkManager work (charging + unmetered +
    battery not low + storage not low).
  - **A user-tapped "Optimize now":** continued processing on iOS, a
    user-initiated data transfer job on Android.
  - **An optional foreground "night screen",** like Google Photos' upcoming
    Overnight backup.
  - **[decide: build the app UI for the last two now or later; the core
    supports them from day one]**
- **Unit of work:** one object or one pack, in a journal: planned → uploaded
  (message id and `file_unique_id` recorded at once) → verified (downloaded
  and decrypted) → swapped (one D1 batch) → old location marked garbage.
  - Every step is one transaction, so a kill anywhere resumes cleanly.
  - A unit lasts 30–60 s on iOS; Android runs take units for ~7–8 min, then
    re-enqueue.
- **Order within a night:**
  1. resume the journal;
  2. micro records for new items;
  3. thumbnail packs into timeline order (geometric, factor 2: each byte
     rewritten at most ~log₂ N times);
  4. a cheap scrub (getFile on a rotating 1/t of all files);
  5. a byte scrub (packs in full, originals sampled);
  6. converting v1 videos, only when the backup queue is empty;
  7. later, on-device analysis (§10).
- **Gates:** one cancel token across UniFFI (iOS's expiration handler,
  Android's `isStopped`); thermal state; Low Power Mode / battery saver;
  unmetered network; a persisted `retry_after`; maintenance never sends while
  backups are waiting.
- **Repairs:** a missing thumbnail or micro is remade from the preview. A
  missing original is re-uploaded from the phone's photo library if it is
  still there; otherwise the user is told.
- **The orphan sweep** runs in the upload path and at every launch, not only
  at night: an upload that never got a row must be deleted within 48 h.
- **Telemetry** per run: trigger, duration, units, bytes, stop reason,
  charging and thermal state. A debug screen shows recent runs. This is the
  only way to learn the real nightly budget.
- **Locked phone:** the core's database, staging files and keys need
  after-first-unlock protection, or the night job can't read anything.

## 9. Coordination and deletion

- **One maintainer at a time:** a lease row in D1 whose token increases on
  every grant (worker clock).
  - The holder renews every 1/6 of the lease and abandons its work (deletes
    first) if it cannot renew by ~3/4.
  - **[decide: any phone on charge, optionally pinned to one device]**
- **Swaps** are one D1 batch: compare-and-swap on the row's or pack's revision
  *and* the lease token, plus the garbage insert and the journal state. A
  user's edit always wins.
- **A user deletes a photo:**
  1. remove the wrapped key and write the tombstone (one row);
  2. devices drop the key and purge decrypted caches on sync;
  3. `deleteMessages` for messages under 48 h old;
  4. older messages: left as they are, or **[decide after live test 3]**
     swapped for a placeholder with `editMessageMedia`;
  5. `deleteMessages`' "True" is never taken as proof.
- **Retired copies** after a repack or conversion are left in place by
  default (stale caches stay safe), or deleted if under 48 h old.
- **Send budget:** shared per chat across all devices; `retry_after` is
  authoritative; maintenance yields to backups.
- **Unencrypted libraries:** the product text says plainly that Telegram may
  keep a deleted file.
- **Old-file conversion scope [decide]:** the earlier choice (c) was "re-encrypt
  everything". The research recommends narrowing it to **videos** (they gain
  seeking) plus **thumbnail packs and the micro tier**. Converting photo
  originals doubles their stored bytes for good and gains no privacy, because
  the old copies stay.

## 10. Second level, reserved now: faces, memories, search (after the apps)

The core reserves these so adding them never changes the core:
- **Derived-data tables:** faces and groups, embeddings, memories, tags.
  Encrypted, versioned, and synced through the worker to every device.
- **An overnight job slot** for on-device analysis.
- **A search index:** text plus similarity over embeddings.
- Research later: MobileCLIP, Apple Vision / ML Kit, a downloadable mini
  model, and "bring your own API key" as an opt-in only (it sends photos off
  the phone).

## 11. Proving it — the verification plan

- **Deterministic simulation of the whole core:** clock, randomness, I/O and
  hashing are injected. It runs against:
  - **a Telegram fake** with every rule we know: the 48-hour delete, file ids
    that survive deletion, the 20 MB cap, ranges at ~0.6 s, `retry_after`,
    albums of 2–10 up to ~45 MB as one send, a per-chat minute shared across
    devices, sends that succeed and then time out, no reading of history;
  - **a D1 fake** with atomic batches and compare-and-swap;
  - **three simulated devices on mixed core versions.**
- **What the simulation checks:** crashes at every journal step, plus these
  invariants after every step: nothing loses its last copy; every index entry
  decrypts; no delete targets a message still in use; sync converges;
  maintenance ends; uploads finish on a healthy network.
- **Other tests:**
  - **property tests:** encryption round trip, range-to-block mapping, pack
    encoding, unknown-field round trip, index merge;
  - **fuzzing** of every parser of untrusted bytes;
  - **golden fixtures** of every format version, read by every release;
    native and WASM produce byte-identical output;
  - **a live suite** on the test account (§12): every behaviour of the
    Telegram fake traces back to a live test;
  - **no bug counts as fixed** without a test that reproduces it; every
    invariant is asserted on two code paths.

## 12. Live tests (test account and test chat only)

| # | Test | Decides |
|---|---|---|
| 1 | delete message 14362 (kept since 2026-11-17) as the admin bot | the 48-hour rule for our supergroup |
| 2 | download a deleted message's file at 1 h / 1 day / 1 week | whether key destruction is the only real delete |
| 3 | `editMessageMedia` to a placeholder on a message > 48 h old: allowed? does the old file id still work? does it cost a send? | what happens to old messages |
| 4 | getFile: cold latency, calls per second before 429, paths older than 1 h | fetching file paths ahead |
| 5 | getFile on a file > 20 MB | defensive handling |
| 6 | a send retried after a client timeout (duplicate?); a failing album (all or nothing?) | journal and orphan rules |
| 7 | an album with a pack + originals near 45 MB; an album of two 19 MiB packs | packs riding in albums |
| 8 | two devices uploading at once | the shared send budget |
| 9 | D1: `meta.changes` on a CAS that matches nothing inside a batch; does it abort the batch? max row size; point-in-time retention | fencing, pack rows, shredding |
| 10 | encode 32/48/64 px micros, JPEG vs WebP, on the 2,123 items | micro tier size |
| 11 | cold/warm screens on the iPhone at 23/15/5/3 columns from prototype packs | the thumbnail target |
| 12 | AVPlayer/ExoPlayer request patterns against v2 + `moov` ahead, 1 MB–740 MB | the video target |
| 13 | BGProcessingTask runtime and nights fired on the operator's iPhone; WorkManager runs; file access while locked | the real night budget |
| 14 | WebCrypto per 64 KiB block in Chrome, Safari, Firefox (Linux, R-5) | the website's v2 path |
| 15 | worker CPU per first-sync page; D1 rows read for 50,000 items | first sync within the free plan |
| 16 | long-run growth of the chat's bytes | undeletable copies |
| 18 | **the operator's library (D42):** after K5, the test account emptied and the operator's ~10,000 iPhone photos backed up into it with v2 | uploads, packs, reads, maintenance and the iOS phase at real size |

**Added 2026-11-30 (K1 Gate 3):** `deleteMessages` with several ids, all
older than 48 h — does it answer `true` while deleting nothing? (Our
supergroup: one id gives `400 message can't be deleted`, RESEARCH §17.)
Test messages 15446 and 15447 were kept on 2026-11-30 07:51 UTC for it (due
after 2026-12-02 08:00 UTC, together with test 2's 1-week re-check).
**Run 2026-12-02 (RESEARCH §17):** `400`, nothing deleted, never a silent
`true`. One old id also sinks the fresh ids in the same batch, so K5 batches
only ids well under 48 h and splits a refused batch. Test 2's 1-week
re-check is still due (~2026-12-06).

## 13. Build order

Each step goes through the four gates (GATES.md), with records written the
same sitting.

**Evolve, don't rewrite (operator's question, 2026-11-30).** The core is built
up around what already works, not rewritten from zero:
- **Kept and extended:** the scheduler, the Telegram client, the media server,
  sign-in, logging, the disk cache.
- **Reworked to the new nouns and format:** crypto, the reader, uploads.
- **Added:** the index, keys, packs, the overnight engine, the simulation
  harness.

The apps are not rebuilt either:
- The **iPhone app** (HomeRoll's code) switches to each new core piece as it
  lands: I6–I11 follow K2–K6.
- **Android** (ReFra) is built on the finished core afterwards.
- **The websites** get the same engine as WebAssembly (Linux, K7).

| Phase | What | Needs |
|---|---|---|
| **K0 Decide and measure** | the operator's decisions (§14); live tests 1–4, 9, 10 first (cheap, decisive); CONTRACT_V2 agreed with Linux: pack rows, manifest, device registry, lease, extension field, key hierarchy | operator, Linux |
| **K1 Foundations** | determinism seams (clock, random, I/O, hasher behind traits); the simulation harness with the Telegram and D1 fakes; golden fixtures for v1; feature-bit and manifest types | — |
| **K2 The index (I6)** | the core's SQLite index; delta sync (bootstrapped from today's timeline routes until v2 sync exists); the grid served from the index; no worker call per tile | (v2 sync from Linux later) |
| **K3 Keys and the v2 codec** | master key, wrapped object keys, `key_source`; the v2 container with commitment and context binding; property tests and fuzzing; the minimum-reader gate | decision 1, 7 |
| **K4 Reads on v2** | media server over v2 blocks; file paths fetched ahead; head + `moov` in parallel; ranges ahead of the playhead; **video moves to the core** | K3 |
| **K5 Uploads on v2** | albums with the batch's thumbnail pack; micro records; `moov` scan; journal; orphan sweep in the upload path | K3, contract |
| **K6 The overnight engine** | the journal runner, the fenced lease, geometric compaction, micro backfill, scrubs, v1 video conversion, repairs; iOS and Android triggers; telemetry | K2–K5 |
| **K7 The websites and the worker** (Linux) | v2 reader in the service worker (WebCrypto per block); contract v2 fields live; the worker serves v1 bytes only | Linux |
| **K8 The apps' feel** | Imora's viewer transition (D33), the Apple-style pinch (D34), the micro-tier grid | K2, K4 |
| **K9 Second level** | faces, memories, search (§10) | its own research |

**This maps onto ENGINE.md's C tasks:**

| ENGINE task | Phase |
|---|---|
| C1 (the engine split) | K1 |
| C2 (contract v2) | K0 / K7 |
| C3 (the index and sync) | K2 |
| C4 (the upload engine) | K5 |
| C5 (reads) | K4 |
| C6 (albums etc.) | after K2, through the index |
| C7 (the harnesses) | K1 + §11 |
| C8 (`dc-cli`) | every phase |

## 14. Decisions for the operator

| # | Decision | Recommended |
|---|---|---|
| 1 | What "delete" means: wrapped random keys (final) or derived keys (recoverable from the password + chat) | **DECIDED: wrapped — delete is final (D36)** |
| 2 | Video: record the `moov` location, or remux to faststart | **DECIDED: record the location, original bytes kept (D37)** |
| 3 | Old-file conversion: everything (earlier choice c), or videos + thumbnails + the micro tier | **DECIDED: narrow and optional — v1 stays readable; the operator can re-upload (D38)** |
| 4 | Old messages after a delete or repack: leave them, or a placeholder edit | **DECIDED by live test 3 (D40 rule): leave them.** An edit works on old messages, but the old file still downloads by its id, so it buys no security (keys are destroyed, D36). A placeholder edit stays an option for tidying the chat history. |
| 5 | Thumbnail size for new uploads: 250 px or 360 px short side | **DECIDED: 360 px short side (D39)** |
| 6 | Micro tier: 64 or 48 px; format | **DECIDED by live test 10 (D40 rule): 64 px square, JPEG q50** (~2.4 KB; HEIC is smaller but browsers cannot decode it; the phone cannot encode WebP) |
| 7 | Key hierarchy: a random master key wrapped by the password key | **DECIDED with Linux 2026-12-01:** `library.masterKeyWrap` + `kdf` (WORKER_V2 §2); server mode: the master is wrapped by the password `zke-config` hands out, as today; a private-password library later, opt-in (**D41**, operator 2026-12-02); no worker secret |
| 8 | Who maintains: any phone on charge, or one pinned device | **working default (D40): any, with optional pinning** |
| 9 | Night screen and "Optimize now" UI: now or later | **working default (D40): core now, UI later** |
| 10 | Minimum-reader window | **working default (D40): 30 days** |
| 11 | One pack-directory row per pack in contract v2 | **DECIDED with Linux 2026-12-01:** the `packs` table; no per-asset pack link (CONTRACT_V2 §9.1) |

These replace STORAGE_V2 §10's proposals P1–P6 (the report's comparison is in
the held material): P1 gains object keys, 32-byte salts, commitment and context
binding; P3 becomes recording `moov`; P4 becomes pack-directory rows plus a
micro tier; P5 narrows; P2 and P6 stay, plus the minimum-reader gate.

## 14b. How sure is this? (asked by the operator, 2026-11-30)

These are the Mac's judgement, not measurements. Each says what it rests on,
and which live test raises or lowers it.

| Part | Confidence | Rests on | Moves with |
|---|---|---|---|
| The mechanism works at all: packs in albums, range reads, checked blocks | **~95 %** | every key fact measured: ranges `206`, 40 at once in 1.0 s, an album = 1 send, documents share albums, 2.9 GB/s decrypt | live tests 7 (packs in albums), 4 (getFile) |
| No data lost (correctness) | **~95 % by design, ~99 % after K1** | invariants (never remove the last verified copy; write → verify → swap), the journal, simulation with crash injection | the K1 simulation; Telegram itself losing files (outside our control; scrubs detect it) |
| A screen of thumbnails in ~1 s cold | **~80 %** | measured parallel ranges; **getFile latency not yet measured** (on every cold path) | live tests 4, 11 |
| Any part of a video in ~1 s | **~75–80 %** | blocks and `moov` placement measured; how AVPlayer/ExoPlayer request through the local server, and getFile, not yet | live tests 4, 12 |
| 50,000+ items within limits | **~85 %** | D1's write arithmetic, one row per pack | live tests 9 (D1 CAS, row size), 15 (first-sync CPU) |
| Opening instantly from the phone's index | **~97 %** | measured 2026-12-02: the operator's iPhone opens 2,122 items from the index in 0.11–0.13 s; 50,000 synthetic items on the Simulator in ~0.55 s; the core reads 50,000 rows in 28 ms | 50,000 items on the phone itself |
| Delete is final (D36) | **~90 %** | sound cryptography; full effect once every key copy is gone, **including D1's point-in-time history** (retention to check) and device backups | live test 9 |
| The nightly job actually runs every night on an iPhone | **~50–60 %** | Apple promises minutes "when idle", not every night | live test 13. **Correctness never depends on it (§6c).** |
| The whole plan meets every target on its first build | **~75 %**; **~85–90 % after K0's live tests** adjust it | the above | K0 |

**Outside our control:** Telegram changing its limits or Bot API rules
(watched by the live suite), and Cloudflare's free-plan limits (the core reads
the worker's advertised capabilities).

## 15. Risks

- **The 48-hour rule** may not apply to our supergroup (live test 1). Only
  chat tidiness depends on it; per-object keys are needed either way.
- **getFile's latency and rate** are unmeasured and sit on every cold path
  (live test 4).
- **The real overnight budget** on iOS is unknown; some nights none (live
  test 13). The engine must make progress in minutes.
- **D1:** row size for pack rows, CAS semantics in batches, and point-in-time
  retention (live test 9).
- **Undeletable growth** of the chat (live test 16); compaction is bounded
  geometrically for this reason.
- **Cross-machine work:** contract v2, the key hierarchy and the website's v2
  reader depend on the Linux machine.

## 16. Progress (updated every sitting — "record every move")

| Phase | State | Notes |
|---|---|---|
| K0 Decide and measure | **decisions final 2026-12-01** (all 11; the remaining live tests run in the phases they test) | decisions 1, 2, 3, 5 made (D36–D39); 8, 9, 10 working defaults (D40); live tests: see the K0 log below |
| K1 Foundations | **built 2026-11-30, in its gates** | K1.1–K1.4 committed on `core/k1-foundations`; Gate 2 green on the real test account; Gate 3 running (DESIGN_NOTES K1) |
| K2 The index (+ I6) | **done 2026-12-02: Gates 2 and 3** (Gate 2 found two slow paths; fixed, and their own Gate 3 found nothing above LOW) | the index, the sync, bulk manifests, the iPhone grid from the index (K2 plan, "As built") |
| K3 Keys and the v2 container | **built; Gates 2 and 3 done 2026-12-02** (live round trip on the test chat; Safari reads the vectors; 64 KiB holds; fuzzing found one overflow, fixed; two reviews, one HIGH fixed) | `v2.rs`, `keys.rs`, the v2 vectors, fuzz targets (K3 plan, "As built") |
| K4 Reads on v2 | **done 2026-12-02: Gate 2 on the Mac, Gate 3 (two reviews, nothing HIGH; MEDIUMs fixed)** (ranged reads; paths ahead: next cold screen ~1.67 → ~0.88 s; v2 reads and video: AVPlayer opened a v2 video in 4.5 s on a slow network where v1 timed out; master kept in the Keychain) | K4 plan, "As built" |
| K5a The change feed | **built 2026-12-04; Gate 2 on the Simulator done** (first sync ~3,600 D1 rows, an idle launch ~2 instead of ~5,200); Gate 3 next | K5 plan |
| K5b Uploads in v2 | planned (K5 plan) | |
| K6–K9 | not started | |

### K0 log

- **2026-11-30, first round** (RESEARCH §17):
  - **Test 1:** bots cannot delete messages older than 48 h in our
    supergroup (confirmed).
  - **Test 3:** old messages can be edited, but the old file still
    downloads.
  - **Test 2:** a deleted message's file still downloads; re-checks due at
    1 h, 1 day and 1 week.
  - **Test 4:** getFile ≈ 0.45 s cold, getFile + first byte ≈ 1.0 s, 120 at
    once with no 429; the >1 h path check is due.
  - **Test 7:** pack + 2 × 19.93 MB in one album works, and ranges read
    back.
  - **Test 10:** 64 px JPEG q50, 2.4 KB.
  - **Decisions 4 and 6 settled by these tests.**
  - Gate 3 for I5 run and fixed.
