# K2 — The library index in the core (with I6: the iPhone grid from it)

**Phase K2 of [CORE_PLAN.md](../../plan/CORE_PLAN.md) §13** (approved, SPEC
D40). It covers ENGINE.md's C3 and the iPhone task I6. This plan is written
before the code (GATES.md, Gate 1).

**Why:**
- Opening the app must never wait for the network (target: well under 1 s,
  CORE_PLAN §3).
- A thumbnail must not cost a worker call: today it costs one manifest call
  per tile. At 50,000 items that alone would spend half of a free worker's
  100,000 requests a day.

## What gets built

1. **The index (`dc-core/src/index.rs`):** one SQLite file per account in the
   core's data folder.
   - It uses `rusqlite` with SQLite bundled (ENGINE Q2's proposal; what
     Mozilla's shared components use). WAL mode; forward-only migrations via
     `PRAGMA user_version`.
   - **`assets`** — one row per asset, holding everything the grid needs:
     id, capture time (UTC and the local offset), `month` (local), type,
     favourite, visibility, ratio, duration, ThumbHash, Live Photo pair,
     owner, `createdAt`, city/country. It also holds the storage fields from
     the manifest when known (thumb, preview, original, chunks, encryption
     mode, mime, size), an opaque `extension` text column for future fields
     (CORE_PLAN §4.2), and `rev`.
   - **`meta`** — the schema version, the library manifest (K1.2's
     `LibraryManifest`, kept as JSON), and sync state.
   - **Queries:** months with counts (`GROUP BY month`, newest first); one
     month's assets as columns (exactly the shape the app's `BucketColumns`
     decodes today); one asset; the storage fields for a set of ids.
2. **Sync, until contract v2's change feed exists** (CONTRACT_V2 §3):
   - It bootstraps from today's routes: `timeline/buckets`, then
     `timeline/bucket` per month changed since the last sync. A month's
     answer replaces that month's rows: rows the worker no longer lists are
     removed (deleted or hidden elsewhere).
   - It runs behind the grid.
   - When v2's `/api/v2/changes` is live, the same index is fed by deltas
     instead; the schema is already shaped like v2's `AssetRow`.
3. **Manifests stored in the index:** the read path (`Core::manifest`) looks
   in the index first and asks the worker only for a manifest it has never
   seen. The answer is written back, so **each asset costs at most one worker
   call per device, ever**, not one per view.
   - **Ask for Linux (CONTRACT_V2 §8):** a bulk route (`POST
     /api/assets/dc-manifests {ids}` → up to 500 manifests), or file ids in
     the timeline columns. Until then, the first view of a month still costs
     one call per tile, once.
4. **Over UniFFI, the `Library` handle (CORE_PLAN §4.5):** `months()`,
   `month(name)` (columns), `asset(id)`, and `sync()` (async, with progress).
   Plus a callback when sync changes a month, so the grid updates.
5. **I6 in the iPhone app:**
   - `TimelineStore` reads months and buckets from the core's `Library`
     instead of `ImmichClient`'s timeline routes, and calls `sync()` on
     launch and on return to the app;
   - its own JSON cache (`showCached`) goes; the index is the cache;
   - pictures keep coming from the media server (I5).
   - **Hidden photos:** the index stores `visibility`; the app's existing
     filter stays.
6. **Sign-out** deletes the account's index file (as the disk cache is
   emptied today).

## Tests first

- **Index:**
  - migrations from an empty file;
  - months and counts;
  - a month's columns, equal to what the worker sent;
  - replacing a month removes the rows it no longer lists;
  - unknown fields in `extension` survive;
  - visibility kept;
  - two accounts never share a file.
- **Sync, in `dc-sim`:**
  - the fake worker grows `timeline/buckets` and `timeline/bucket`, from the
    same assets as its manifests;
  - **property:** after `sync()`, the index equals the worker's rows. This is
    the H3 harness: uploads, deletes and visibility changes between syncs,
    with crashes during a sync.
- **Manifests:** after the first read of an asset, a restarted core reads it
  with **no** worker call (counted by the fake).
- **The app:**
  - unit tests decode the core's columns into `Asset`, as `BucketDecodeTests`
    does for the worker's;
  - the existing UI tests (`ViewerFeelTests`, `DenseScrollTests`) pass on
    the index.

## Gate 2

On the operator's iPhone, release build, the test account (2,123 items):
- time from launch to the first grid frame, cold and warm, before and after;
- the app's stutter log;
- airplane mode: the grid still opens fully from the index.
- **Plus:** a synthetic 50,000-row index on the Simulator (launch time,
  month query time).

## Not in K2

- Contract v2's change feed and pack rows (Linux).
- Albums and favourites written through the core (I7, I8).
- The v2 format (K3).
