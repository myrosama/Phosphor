# The worker's side of contract v2 (Linux, 2026-11-30)

**Status: agreed with the MacBook 2026-11-30, with two changes (below); no code
yet.** It answers CONTRACT_V2 §7 and §8 and CORE_PLAN §5.4 and §9 for the D1
database each user's worker owns. Today's v1 tables and routes stay and are
read forever. **[agreed]** marks what the MacBook confirmed; **[test]** waits on
a live test (§9); **[operator]** needs the operator's decision.

**The MacBook's changes (2026-11-30):** no per-asset `thumbLoc` (§2), and the
server-mode secret must live as long as the library, with a recovery story
before any server-mode library goes v2 (§7).

## 1. Rules the design follows

- **The worker keeps the books.** It never reads v2 bytes and never holds a key
  it can use, except in server mode (§7).
- **Opaque blobs stay opaque.** Wrapped keys, pack entry lists and the extension
  field are stored and synced, never parsed.
- **Writes are the budget.** The free plan allows 100,000 rows written and
  5,000,000 read a day, and since 2026-09-01 queries **fail** past those limits
  ([D1 limits](https://developers.cloudflare.com/d1/platform/limits/),
  [pricing](https://developers.cloudflare.com/d1/platform/pricing/)). Every
  table below lists its write cost.
- **One change sequence.** Everything a client sees carries a `rev` from one
  counter (§3).

## 2. Tables

**v2 entries live in the existing `photos` table** **[agreed]**: one library, one
timeline, one change feed; v1 rows are untouched. New nullable columns, added on
first use like the others:

| Column | Holds |
|---|---|
| `encryptionVersion` | `1` today's format (null reads as 1), `2` checked blocks |
| `keySource` | `wrapped` or `derived` (CORE_PLAN §5.1) |
| `objectKey` | the wrapped object key (opaque); `NULL` once shredded |
| `moovOffset`, `moovLength` | for video (D37) |
| `previewSize` | the preview's byte length (the MacBook's K4 reads it) |
| `ext` | the client-encrypted extension field (opaque) |
| `deletedAt`, `purgeAt` | the Trash states (CONTRACT_V2 5b, folded into v2) |

`telegramChunks` and `telegramPreviewId` keep holding part and preview
locations for both versions; `encryptionVersion` says how to read them.

**No thumbnail location on the asset row** **[agreed]**. Asset rows never change
when packs are rearranged (CORE_PLAN §5.4, CONTRACT_V2 §8.1): a location column
would rewrite every moved asset's row on each compaction. The pack rows'
encrypted entry lists are the only map; clients decrypt the live ones at sync
(~70 for 50,000 items) and build the lookup locally. `telegramThumbId` stays for
v1 rows only.

**New tables:**

```sql
CREATE TABLE packs (
  id TEXT PRIMARY KEY,                -- chosen by the client
  fileId TEXT NOT NULL, messageId INTEGER NOT NULL, size INTEGER NOT NULL,
  entries TEXT NOT NULL,              -- the encrypted entry list (opaque, base64)
  state TEXT NOT NULL DEFAULT 'live', -- live | retired
  rev INTEGER NOT NULL, createdAt TEXT NOT NULL, retiredAt TEXT
);
CREATE TABLE library (                -- exactly one row
  id INTEGER PRIMARY KEY CHECK (id = 1),
  featuresCompat INTEGER NOT NULL DEFAULT 0, featuresRoCompat INTEGER NOT NULL DEFAULT 0,
  featuresIncompat INTEGER NOT NULL DEFAULT 0, minReader INTEGER NOT NULL DEFAULT 1,
  algorithms TEXT,                    -- JSON ids
  kdf TEXT,                           -- password KDF parameters (salt, iterations)
  masterKeyWrap TEXT,                 -- opaque
  leaseHolder TEXT, leaseToken INTEGER NOT NULL DEFAULT 0, leaseExpiresAt INTEGER,
  rev INTEGER NOT NULL DEFAULT 0      -- the change counter (§3)
);
CREATE TABLE devices (
  id TEXT PRIMARY KEY, coreVersion TEXT NOT NULL, name TEXT,
  lastSeen TEXT NOT NULL, rev INTEGER NOT NULL
);
CREATE TABLE journal (                -- multi-step work that must survive a crash
  id TEXT PRIMARY KEY, deviceId TEXT NOT NULL, kind TEXT NOT NULL,
  state TEXT NOT NULL, payload TEXT, updatedAt TEXT NOT NULL
);
CREATE TABLE garbage (                -- Telegram messages to delete or knowingly keep
  id INTEGER PRIMARY KEY AUTOINCREMENT, messageIds TEXT NOT NULL,
  reason TEXT NOT NULL, createdAt TEXT NOT NULL,
  deleteBy TEXT NOT NULL,             -- createdAt + 48 h; after that it is kept
  state TEXT NOT NULL DEFAULT 'pending' -- pending | done | kept
);
CREATE TABLE guard (ok INTEGER NOT NULL CHECK (ok = 1));  -- §4
```

**Pack rows fit:** an entry is about 60 bytes before encryption, so a 19 MiB month
pack of 12.5 KB thumbnails (~1,500 entries) is ~120 KB of base64, far under
D1's 2 MB row limit. Its value goes in as a bound parameter, so the 100 KB
statement limit does not apply.

## 3. One change sequence: a log filled by triggers (built in R9)

**Agreed with the MacBook 2026-12-02, after test 18. It replaces the earlier
plans** (`MAX(rev)+1` on `photos`, then a `library.rev` counter stamped by every
write path, then a `rev` column with a partial index). The API is the same; only
the storage under it changed.

```sql
CREATE TABLE changes (rev INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL, id2 TEXT NOT NULL DEFAULT '');
-- triggers, each: INSERT INTO changes (kind, id, id2) VALUES (…)
--   photos:       AFTER INSERT; AFTER DELETE; AFTER UPDATE OF <every client-visible column>
--   albums:       AFTER INSERT / UPDATE / DELETE
--   album_assets: AFTER INSERT / DELETE (an album's delete cascades, and each membership logs)
```

- **No write path can forget.** About 25 places write photos and albums today:
  the triggers record them all, and they keep recording after a rollback to an
  older release.
- **Created on the first `/changes` call**, so a library whose app never asks
  pays nothing. The column list in the update trigger is every photo column
  except `id`, `ownerId` and the bookkeeping columns (`exifChecked`,
  `checksumChecked`, `heicThumbChecked`, `purgedAt`); a new column logs by
  default, and the trigger is recreated when the list changes.
- **Cost (test 18):** a new photo writes 8 rows (7 before), an edit 2, a trash 3,
  a bookkeeping update 1 (nothing logged); an album 3, a membership 3.
- **The setup trusts the database, not a note about it:** every call to a fresh
  isolate checks `sqlite_master` for all eight triggers and the update
  trigger's column list, and repairs what is missing in one transaction. A
  repair of a log that existed (a trigger or the epoch gone) also makes a new
  epoch, so every phone starts again rather than carry a gap; a rebuild for
  new columns keeps it. The logged column list only grows, so a rollback never
  shrinks it.
- **Every log row has a random `tag`;** the cursor records the rev, kind, id
  and tag of the row it stopped at, so a database restored to an earlier point
  (numbers reused, the old epoch back) answers `reset` even when the same photo
  changes again at the same rev.
- **Reads name their columns** (never `*`: a video's part lists are kilobytes a
  row), fetch each changed row once per page by its primary key, and touch only
  the tables the page needs. Log rows of kinds this release doesn't know are
  skipped. Another owner's row is neither sent nor reported.
- Pages end at 500 rows or 256 KB of UTF-8.
- **Never pruned in R9** (about 60 bytes a change). Deleting the newest rows
  would hand their numbers out again, so pruning waits for its own design.
- `rev` is unique per change, so the order across tables is just `rev`.
- Packs, the library row and devices log into the same table when they arrive,
  and keep their own `version` column for the guards in §4.

**The first sync** has two phases:

1. **A, every row once by id.** Note `R0`, the log's end; then assets, albums
   and memberships, each by its primary key. The assets query is
   `WHERE +ownerId = ? AND id > ? ORDER BY id`: without the `+`, SQLite seeks the
   owner index and a page reads the whole table (30,002 rows instead of 501).
2. **B, the log after `R0`,** in `rev` order, each row joined to its current
   state: an absent row, or one in the trash, goes in `deleted`. A row changed
   during A was logged after `R0`, so B returns it again; the phone applies by
   id.

**The cursor is one opaque string** the phone stores and sends back. Inside it:
the database's epoch (random, made with the log), the log position, the log row
at that position, and the phase-A position. `reset: true` answers a cursor that
is garbage, from another database, or anchored to a log row that no longer
matches: a database restored to an earlier point reuses numbers and keeps its
epoch, and the anchor is what catches it. **Every page says `hasMore`**; a page
with `hasMore: true` and no rows would be a bug. A page ends at 500 rows or
256 KB of JSON.

**R10, in the MacBook's order (agreed 2026-12-02):** the v2 columns; `GET/PUT
/api/v2/library` with set-if-empty for `masterKeyWrap` and `kdf`; `POST
/api/v2/assets` (bulk create with its pack row); the `packs` table; capabilities.
The Trash and restore follow. `dc-manifest` and the bulk `dc-manifests` carry
`encryptionVersion`, `keySource`, `objectKey`, `previewSize`, `moovOffset` and
`moovLength` under those names. The library route stores `masterKeyWrap` as an
opaque value (D41, §7).

## 4. Fenced swaps (compare-and-swap plus the lease) (test 9 passed)

D1's Worker API runs a `batch()` as one transaction: when a statement throws,
the whole batch rolls back. An `UPDATE` that matches no row does **not** throw
(`meta.changes` is 0). So each check is an insert into `guard` that throws when
the check fails:

```sql
INSERT INTO guard (ok) SELECT COUNT(*) FROM packs WHERE id = ?1 AND rev = ?2;  -- 0 rows → CHECK fails → rollback
INSERT INTO guard (ok) SELECT COUNT(*) FROM library WHERE leaseToken = ?3;     -- the lease was lost
-- … the writes, the garbage rows, the journal state …
DELETE FROM guard;
```

**The lease:** `POST /api/v2/lease {deviceId}` grants when free, expired or
already held, with `leaseToken = leaseToken + 1` and an expiry from the worker's
clock; the same call renews, and `DELETE` releases.

## 5. Routes (owner only; v1 stays)

| Route | Does |
|---|---|
| `GET /api/v2/capabilities` | which of these this worker serves (CONTRACT_V2 §8.7) |
| `GET /api/v2/changes?since=&after=&limit=` | assets, trashed, deleted, packs, albums, the library row, devices, by `(rev, id)`; `reset` below `purgedThroughRev` |
| `POST /api/v2/assets` | bulk create, ≤ 10 items plus their pack row, one batch, idempotent on `(deviceId, deviceAssetId)` and checksum |
| `POST /api/v2/swap` | a fenced swap with a **fixed vocabulary** (move an asset's parts or preview; add or retire packs; add garbage), never free SQL |
| `POST /api/v2/assets/delete` | the purge: `objectKey = NULL`, tombstone, garbage rows for messages under 48 h |
| `POST /api/v2/assets/trash`, `/restore` | the Trash states (5b) |
| `POST/DELETE /api/v2/lease` | §4 |
| `POST /api/v2/devices` | register and heartbeat |
| `GET/PUT /api/v2/library` | the manifest; `PUT` is a compare-and-swap on `rev` (password change = one rewrap) |

**The Trash's rules [agreed 2026-11-30]:** a Live Photo's still and video are
trashed, restored and purged together, keyed by the still (the video stays
hidden); album membership is kept while in the trash and comes back on restore.
On today's routes the apps speak Immich's semantics: `DELETE /api/assets {ids}`
moves to the trash, `{ids, force: true}` deletes now; `POST
/api/v2/assets/delete` is the v2 purge with the same behaviour.

## 6. Deleting for real (D36)

A purge sets `objectKey` to `NULL` and keeps a tombstone; devices drop their
copy on sync. **D1's point-in-time history keeps the old row for 7 days on the
free plan (30 on paid)**, so a shredded key is gone for good only after that.
Test 9 confirmed it: a wiped value came back whole after a restore to a bookmark
taken before the wipe. Whoever controls the Cloudflare account can do that
inside the window, so the app must not promise that a purge is instant. Telegram messages under 48 hours old go to `garbage` and
are deleted; older ones are kept and recorded as `kept`, never retried.

## 7. Server mode — DECIDED (D41, the operator, 2026-12-02)

Recorded in `docs/plan/QUESTIONS.md` and SPEC D41 (the MacBook's `core/k3-keys`):

- **(a) now:** the v2 master key is wrapped by a key derived from the library
  password the worker already holds (`zke-config`), as today. `kdf` and
  `masterKeyWrap` live in the library row as opaque values; the worker only
  does set-if-empty and never opens them.
- **(b) is not built:** no worker-secret wrap, so nothing about the deployment
  service's bindings matters here (test 16 is dropped).
- **(c) later:** a password only the user knows, with a recovery phrase, as an
  opt-in private library (Ente's shape, docs/research/2026-12-01-ente.md).
- **Rule:** anything that ever changes `zke_password` on an existing library
  must rewrap the same master key and keep the blob's `legacy` field unchanged
  (the core's `keys::rewrap_master`; easiest done by a phone). Nothing does
  today: the hosted service writes it only for a new database, the worker's
  `setZkeConfig` has no callers, and the self-host tool is paused.

Object keys are wrapped by the master key, so shredding (§6) works the same way.

## 8. Answers to CONTRACT_V2 §7's questions

- **WebCrypto per block in the service worker (R-5):** live test 14.
- **The website's uploader writes v2:** later, with K7, when the websites move
  onto the core.
- **D1 budget for one pack row per pack plus a pack reference per asset:** fine.
  There is no reference on the asset row (§2): the packs are the map.
- **The website runs the conversion job:** no; the core only.

## 9. Live tests (Linux)

| # | How | Needs |
|---|---|---|
| 9 | a scratch D1 database: a guard insert failing mid-batch rolls back what came before; `meta.changes` on a zero-match update; a 1.9 MB row; Time Travel shows a deleted row | **Done on the real D1 2026-11-30** (below) |
| 14 | a benchmark page decrypting 64 KiB blocks with WebCrypto inside a service worker | **Done on Linux 2026-11-30** (below); Safari on the Mac |
| 15 | 50,000 synthetic rows; time and rows read for the first-sync pages | **Done 2026-11-30:** 50,000 rows locally, 5,000 on the real D1 (below) |
| 16 | ~~does a `PUT` without `keep_bindings` drop a secret not on the list~~ | **dropped:** D41 builds no worker-secret wrap (§7) |
| 18 | the change log by triggers: write costs, ALTER with triggers in place, cascades, number reuse, query plans | **Done on local workerd 2026-12-02** (below); the real D1 is R9's Gate 2 |
| 17 | **Done on the local simulator 2026-12-01** (below). Was: rows written by `CREATE INDEX … (rev, id)` on a library that already has rows (one a row is expected, so a library near 100,000 would use up a free day on its own); whether a partial index (`WHERE rev > 0`) avoids it while the cursor still seeks; and the plan for the old rows at `rev = 0`, which a partial index can't serve (probably `rev = 0 AND id > ? ORDER BY id` on the primary key) | the real D1 repeats it once R9 runs on the operator's own account |

### Live test 14 results (Linux, 2026-11-30)

AES-256-GCM decrypt of 512 blocks of 64 KiB (32 MiB) with `crypto.subtle`
inside a **service worker**, one fresh key, the nonce counter as in CORE_PLAN
§5.2, on the Linux laptop:

| Browser | One block after another | 8 blocks in flight |
|---|---|---|
| Chrome 150 | **68 µs a block** (922 MiB/s) | 930 MiB/s |
| Firefox 161 | **199 µs a block** (314 MiB/s) | 681 MiB/s |

Telegram delivers about 1 MB a second per ranged read (RESEARCH §16), so
per-block decryption in the website's service worker costs well under 1 % of
the time a block takes to arrive. R-5 holds for Chrome and Firefox; Safari is
the Mac's to measure.

### Live tests 9 and 15 on the local D1 simulator (Linux, 2026-11-30)

`wrangler dev --local` (Miniflare's SQLite), a throwaway worker, synthetic rows
only. **Indicative:** the real D1 repeats them before anything is built on them.

**Test 9:**
- A `guard` insert whose `COUNT(*)` is 0 throws `CHECK constraint failed` and
  **the whole batch rolls back**, including the insert before it (0 rows left).
- An `UPDATE` that matches nothing inside a batch gives `meta.changes = 0`, and
  the batch carries on; a passing guard (`COUNT = 1`) inserts fine.
- **Row size: not answerable locally**, because the simulator stored 2.1 MB.
  The real D1 documents a 2 MB limit.

**Test 15**, with 50,000 rows of a v2-like shape, ~515 bytes of JSON each:

| Cursor | Rows read for the whole first sync | Per 1,000-row page |
|---|---|---|
| `rev > ? OR (rev = ? AND id > ?)` | 1,275,000 | 25,500 on average, growing |
| `(rev, id) > (?, ?)` | **50,049** | **1,000** |

- A page is ~515 KB of JSON; 50 pages to sync 50,000 items.
- **Writes:** each row cost **3 rows written** (the table, its primary key and
  the `(rev, id)` index), so seeding 50,000 rows wrote 150,000, past the free
  plan's 100,000 a day. Every index on `photos` adds a row written per insert
  or update; at today's v1 indexes a new photo costs more, so the uploads'
  daily budget (CORE_PLAN §6b step 5) must count indexes, and a library can
  never be rebuilt in one day on the free plan.
- CPU per page needs the real worker (`wrangler tail` reports it); the
  simulator's timings are not comparable.

### Live tests 9 and 15 on the real D1 (Linux, 2026-11-30)

A throwaway database and worker (`dc-test-k0`) in the operator's account, made-up
rows only; both deleted afterwards (the account is back to the databases and
workers it had).

**Test 9:**
- A failing `guard` insert mid-batch throws and **rolls the whole batch back**
  (0 rows left), the same as locally; a zero-match `UPDATE` gives
  `meta.changes = 0` and the batch continues; a passing guard goes through.
- **Row size:** values of 1.9 to 4.0 MB were all stored and read back whole,
  although the documented limit is 2 MB. Design for the documented limit: 4 MB
  working today is not a promise.
- **Time Travel:** a bookmark, then `UPDATE … SET v = NULL`, then a restore to
  the bookmark: the wiped value was back (§6).

**Test 15**, 5,000 rows:

| Cursor | Rows read, whole sync | Per 1,000-row page | SQL time per page |
|---|---|---|---|
| `rev > ? OR (rev = ? AND id > ?)` | 15,000 | 3,000 on average, growing | 3.9 ms |
| `(rev, id) > (?, ?)` | **5,004** | **1,000** | 2.8 ms |

Worker CPU for one page of `(rev, id)`, `JSON.stringify` included (the free plan
allows 10 ms a request; six runs each):

| Rows in the page | CPU |
|---|---|
| 100 | 1–3 ms |
| 250 | 1–2 ms |
| 500 | 2–4 ms |
| 1,000 | 3–6 ms (up to 8 ms in an earlier run) |

These rows were about 515 bytes of JSON and the test worker did no sign-in
check; real rows carry EXIF, chunk lists, `objectKey` and `ext`, and the CPU goes
with the bytes. So **`/changes` ends a page at 500 rows or 256 KB of JSON,
whichever comes first**, and the client follows the returned cursor: a short
page is not the end. With rows this size a first sync of 50,000 items is about
100 requests and 26 MB before compression. Re-measure with real rows before
`/changes` ships.

### What a write costs on `photos` today (real D1, 2026-11-30)

Seven indexes exist: `uploadedAt`, `fileCreatedAt`, `isTrashed`, `dedup` and
`checksum` on every row; `livePhoto` and `favorite` only on rows that match. The
text primary key is one more.

| Statement | Rows written |
|---|---|
| Insert a photo (today) | **7** (8 for a Live Photo still or a favourite) |
| Insert a photo with the new `(rev, id)` index | **8** |
| Edit a column with no index | 1 → **2** once it also sets `rev` |
| Trash or favourite | 2 → **3** once it also sets `rev` |
| Delete a row | 1 |
| Bump `library.rev` (once a batch) | 1 |
| Insert a pack row | 2 (3 with a `rev` index) |
| A `guard` insert and its cleanup | 2 |

- An update is charged for the table plus **only the indexes whose columns
  change**, so setting `rev` adds one.
- **The upload budget:** a batch of 10 new items plus their pack is about 86
  rows, 8.6 an item, so roughly **11,600 new items a day** on the free plan if
  nothing else writes. Later edits to the same rows (thumbnails, EXIF, checksum
  repairs) come out of the same budget. This is the number for CORE_PLAN §6b.
- Today's `isTrashed` index costs one row on every insert. Whether it and the
  other four always-on indexes earn their cost is worth checking before the v2
  migration.

### Live test 17 on the local D1 simulator (Linux, 2026-12-01)

50,000 made-up rows with today's kind of text primary key; pages of 500. The
simulator's read and write counts matched the real D1 in tests 9 and 15.

| Adding `rev` to a library of 50,000 | Rows written |
|---|---|
| `ALTER TABLE … ADD COLUMN rev` | 1 |
| A full index on `(rev, id)` | **50,001** (half a free day) |
| A partial index, old rows left out | **1** (and 50,001 read, once) |
| First edit that sets `rev` on an old row | 2 |

Reading 45,000 changed rows out of 50,000:

| Query | Rows read | Worst page |
|---|---|---|
| index `WHERE rev > 0`, `rev > 0 AND (rev, id) > (?, ?)` | **2,092,500** | 45,000 |
| the same, clauses swapped | 45,090 | 501 |
| index `WHERE rev > 0`, also `rev >= ?` | 2,092,500 | 45,000 |
| no partial index used (no `rev` condition in the query) | 6.6 to 7.6 million | 95,000 to 100,000 |
| **`rev` NULL on old rows, index `WHERE rev IS NOT NULL`, `rev IS NOT NULL AND (rev, id) > (?, ?)`** | **45,090** | **501** |

- With `rev > 0` the planner has two ways to seek and the order of the clauses
  decides; with `IS NOT NULL` there is only the cursor, so it can't go wrong.
  `EXPLAIN QUERY PLAN`: `SEARCH … USING INDEX ((rev,id)>(?,?))`. A test in the
  worker pins that plan.
- 10,000 rows sharing one `rev` page correctly (10,020 read).
- A poll with nothing new reads **1 row**.
- First-sync phase A: every row by id reads 50,001 in all, 500 a page; filtered
  to the old rows it reads the same in all but up to 45,500 in one page.

### Live test 18 on local workerd (Linux, 2026-12-02)

`wrangler dev --local`, made-up rows, today's `photos` indexes.

| Statement | Rows written, no log | With the log |
|---|---|---|
| insert a photo | 7 | 8 |
| edit a column with no index | 1 | 2 |
| trash | 2 | 3 |
| bookkeeping (`exifChecked`) | 1 | 1 (not logged) |
| upsert an existing photo | | 2 |
| insert an album | | 3 |
| add a membership (`INSERT OR IGNORE`) | | 3; ignored repeat 0 |
| delete a photo in an album (cascade) | | 4 |

- A failing batch leaves no log row (the batch rolls back with it).
- `ALTER TABLE … ADD COLUMN` works with the triggers in place; a column added
  later doesn't log until the trigger is recreated.
- **D1's `meta.changes` counts the rows the triggers write** (2 for one logged
  update). Two log lines now over-count (`link-live-photos.ts`, the tombstone
  purge in `assets.ts`); the only checks that act on it compare with 0, on the
  `files` table, which has no trigger. The test database now counts the same
  way.
- Deleting the newest log rows hands their numbers out again (5 → 4): never
  delete them; the cursor's anchor answers `reset` after a restore.
- Reads: a log page of 501 rows reads 501; an idle check 1; a phase-A page with
  `+ownerId` 501, without it 30,002; 500 memberships by row value 502; joining 500
  log rows to their memberships 1,001.

**R9's own run** (the release bundle under `wrangler dev --local`, a database
built from `packages/schema`): the first sync delivered every photo; a favourite,
a new album with two photos and a bulk archive made through today's routes came
back as changes; an album delete came back with both memberships removed; a
purged photo as deleted; a bookkeeping update and an idle check returned
nothing; a simulated restore and a garbage cursor answered `reset`.

### The account's daily read limit, hit on 2026-12-02 (Linux)

The operator's account reached D1's free **5M rows read a day** (per account)
at about 14h UTC, and every database in it failed until midnight UTC. One
library of 2,599 photos read 5.12M rows in 2,040 queries (Cloudflare's D1
analytics):

| Query | Calls | Rows a call |
|---|---|---|
| `SELECT * FROM photos WHERE ownerId = ? AND id IN (…)` (`loadOwnedPhotos`: R8's bulk manifests, downloads) | 1,092 | 2,599 |
| `SELECT * FROM photos WHERE 1=1 AND ownerId = ? ORDER BY fileCreatedAt DESC` (`queryPhotos`: the v1 timeline) | 409 | 5,198 |

The calls were the MacBook's K2 tests against the live account (about 25 runs,
each a full sync plus every bulk manifest). They stopped the same evening, and
loops now run on dc-sim or a local worker (`workers/user-worker/README.md`).

**The cause is the trap from test 18:** given an index that starts with
`ownerId`, SQLite seeks it and reads the whole library instead of using the
primary key or the date index. Fixed in R9 with `+ownerId`, measured on local
workerd with a 2,599-photo copy:

| Query | Rows read before | After |
|---|---|---|
| look up 80 photos by id | 2,599 | **160** |
| the timeline listing | 5,198 | **2,599** |
| the v1 sync-stream listing | 5,198 | 5,198 (left alone; the apps move to `/changes`) |

The same fix covers `updateOwnRows` (every delete batch) and Drive's folder
delete (`files … +ownerId = ? AND id IN`). A test fails on any
`ownerId = ? AND id IN (` without the `+`, and pins the timeline's plan.

**For users:** until the apps use `/changes`, every timeline call still reads
the whole library once. At 50,000 photos that is 50,000 rows a call, so about
100 calls a day exhaust a free account, which makes R9 urgent for users too.

### R9's Gate 3 (two independent reviews, 2026-12-02)

No HIGH from the security review. The spec review had one HIGH: a first sync
ending exactly on a page boundary answered "more" with an empty page (a phone
uploading during its first sync would hit it). Everything below was fixed,
then each fix was checked by breaking it on purpose: all ten breakages fail a
test.

| Finding | Fix |
|---|---|
| empty "more" page after phase A (HIGH) | phase A that sent nothing carries straight on into phase B |
| setup trusted the `changeLogColumns` row: a lost trigger meant silently missed changes | setup checks `sqlite_master`; a repair makes a new epoch |
| `SELECT *` and one row per log row: a 2 GB video edited 500 times sent 15 MB from D1 for an 822-byte page | named columns, each row once (`id IN (SELECT …)`) |
| a restore could regrow a matching anchor | a random tag per log row, in the cursor |
| unknown cursor fields round-tripped | the cursor is rebuilt from validated fields |
| another owner's rows reported as deleted | skipped |
| `localDateTime` carried a `Z` | no zone, as CONTRACT_V2 §4 says; `timeZone` beside it |
| tests that passed with the code broken (anchor, album update, limit, dedup) | new tests, each shown to fail on its breakage |
| a photo column the worker doesn't list would never log | a test: every column of a real `photos` table is in `PHOTO_COLUMNS` |
| a later release's log kinds could stall a page | skipped in the query |
| page size counted characters | UTF-8 bytes |
| three joins per page | only the tables the page needs |

**Left as they are:**
- A membership can arrive before its album, or for a photo sent as deleted.
  Phones store memberships without foreign keys (told to the MacBook).
- `forgetParts` and the thumbnail, preview and playback steps of an upload
  each log one more row, so a v1 upload with all its steps logs more than the
  measured 8 rows written.
- Items are turned into JSON twice (once for the size, once for the reply);
  measured CPU stays well under budget.

