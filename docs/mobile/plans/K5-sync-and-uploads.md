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
  both are null, `takenAt` is used.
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

**The app's background sends:**
- **The core** writes each album's multipart body to a file;
- **the app's background `URLSession`** sends it;
- **the core** parses the reply.

No in-process send that only works in the foreground.

**A daily write budget in the backup engine (to decide).**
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
