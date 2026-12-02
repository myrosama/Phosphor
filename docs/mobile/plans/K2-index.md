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

## As built (2026-11-30 – 2026-12-01)

Branch `core/k2-index` (on `core/k1-foundations`).

- **The index** (`index.rs`):
  - one SQLite file per account, `library-<digest>.sqlite`, named by a
    SHA-256 of the worker address and user id;
  - per-asset rows, as planned; an advisor check confirmed the choice, so
    Android reuses the Rust parsing instead of re-implementing Swift's;
  - months with `loaded`, a meta table, manifests with `fetched_at`;
  - writes in IMMEDIATE transactions (a restarted core waits instead of
    "database is locked": the sweep found it);
  - a newer schema is refused and the file rebuilt.
- **The parser** (`timeline.rs`):
  - a port of the app's `BucketColumns`/`Millis`, identical to the app's
    own decoding on 1,312 real test-account rows;
  - that comparison ran locally, and the real data was deleted, never
    committed;
  - it found serde_json one bit off on some numbers, so `float_roundtrip`
    is on.
- **Sync:** the app's month rule moved into the core:
  - a month is fetched when it was never loaded, its count changed, its
    shown rows don't match its count, it is one of the two newest, or once
    a day;
  - six at a time, newest first.
- **Manifests:**
  - read from the index (30 days; 10 minutes while the thumbnail is
    missing); dropped when the storage refuses a file id;
  - fetched in bulk after every sync, through Linux's R8 route (500 a call,
    each entry capped, only ids asked for), for every asset without a fresh
    one, so a sync cut short heals next time;
  - an old worker falls back to one call per tile.
- **Accounts:**
  - signing in keeps only its own index;
  - signing out removes every index (security review);
  - two accounts never share a file (test).
- **UniFFI:** `sync_library`, `months`, `month`, `month_changed`, `asset_removed`.
- **iPhone (I6):**
  - `TimelineStore` reads months and photos from the index, and the core's
    sync runs behind;
  - edits mark their month for the next sync;
  - one row conversion (`Asset.timeline`) for both sources (test);
  - the worker's routes stay the fallback without a core session.
- **Tests:**
  - core 242, app 18, plus `dc-sim library_sync`: a model of the month rule
    against random changes from another device (adds, deletes, hides,
    favourites, re-dates), crashes during the first sync, old workers;
    16 fixed seeds and 1,000+ random;
  - opening a synced asset costs no worker call.
- **Measured:**
  - Simulator: all 2,122 items from the index 0.52 s after launch (the JSON
    copy took ~1.0–1.3 s); loading every month 0.2–0.4 s (1.2 s from the
    worker).
  - **The phone (Gate 2) is still to do:** launch timings and airplane mode.

## Gate 3 (2026-12-02) — two reviews; findings fixed or deferred in writing

Neither review found anything HIGH.

**Fixed (`56579b1`, with `c873044` and `5ffee91` from the commit reviews):**
- **Security:**
  - The index (dates, places, ThumbHashes, file ids) stays off iCloud and
    computer backups (`core/` excluded, like the offline store).
  - Ids the bulk route leaves out (a partner's, deleted ones) wait a day
    instead of being asked for on every sync.
  - Timeline answers are decoded straight into typed columns, so a hostile
    answer never becomes a JSON tree.
  - A stored manifest goes with its row.
  - Timeline ids are checked like the single route's (1–64 of `0-9a-f-`); a
    bad row is left out, the rest of the month shown.
  - A sync stops before its next batch after a sign-out or another sign-in.
  - A refused session restore signs the core out, so its index goes too.
  - A hidden or deleted photo leaves the index at once.
  - Bulk entries are capped one by one.
- **Spec:**
  - Video manifests are kept a day (the worker adds playable copies or
    replaces files later). They are dropped when the media server finds a
    file id refused (`layout`/`range`), not only for images.
  - Bulk manifests run behind the sync and never fail it, so the grid does
    not wait for them.
  - One sync at a time (this also prevents rows no month owns).
  - The full-sync mark is kept even when a month keeps being refused, as the
    app did.
  - The shown-row count matches the real worker: only `archive` is left out.
  - The thumbnail watcher marks its months due, so they are fetched, not only
    the newest two.
  - A launch no longer counts every month as looked at.
  - A sync cut short re-reads every month from the index.

**Deferred, in writing:**
- **Not built from the plan:** `asset(id)` (the grid needs none yet), sync
  progress, and a "month changed" callback. The app re-reads the months a
  sync reports, which is enough.
- **The simulation:**
  - it has no network faults, 429s or timeouts on the timeline routes;
  - it has no Trash or Live Photo companions, and no `remove_asset` or
    `month_changed` rounds;
  - its model restates the month rule, so it proves the index's mechanics,
    not the rule itself (the rule is the app's, kept on purpose);
  - these come with K3/K5 and the v2 change feed.
- **First launch:** "No photos yet" can show while `/users/me` answers.
  That is unchanged from before K2, and the JSON copy is no longer read.
  It goes with I8's launch work.
