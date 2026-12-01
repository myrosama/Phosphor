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
| `ext` | the client-encrypted extension field (opaque) |
| `rev` | change number; **NULL** on old rows until something changes them, with a partial index `ON photos(rev, id) WHERE rev IS NOT NULL` (§3) |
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

## 3. One change sequence

My 2026-11-20 answer used `MAX(rev)+1` on `photos`. Packs, the library and
devices feed `/changes` too, so **the counter is `library.rev`** **[agreed]**:

- each write batch starts with `UPDATE library SET rev = rev + 1`, and every
  row it writes takes `rev = (SELECT rev FROM library)`;
- cost: one extra row write per **batch**, not per row (a 10-item bulk create
  is one batch, one rev);
- a batch is one transaction, so two batches never share a rev; rows written
  together share one, and the cursor stays `(rev, id)`;
- **the cursor must be a row value:** `WHERE rev IS NOT NULL AND (rev, id) > (?, ?)
  ORDER BY rev, id LIMIT ?` over the partial index above, **with exactly that
  wording** (test 17: without `rev IS NOT NULL` the index isn't used, and with
  `rev > 0` in its place SQLite may seek on that and read the whole index). The form in my 2026-11-20 answer,
  `rev > ? OR (rev = ? AND id > ?)`, cannot seek the index: measured on 50,000
  rows it reads 25,500 rows a page and 1,275,000 for one first sync (a quarter
  of the free day), growing with the square of the library; the row value reads
  1,000 a page, 50,049 in all (live test 15, below);
- every v1 write path (uploads, favourites, edits, deletes) bumps it the same
  way, so `/changes` sees the website's changes too.

**The first sync** (proposed to the MacBook 2026-12-01, after test 17), in two
phases:

1. **A, every row once by id:** the first page reads `R0 = library.rev`; then
   `WHERE id > ? ORDER BY id LIMIT ?` over the primary key, **with no filter on
   `rev`**.
2. **B, changes from `R0`:** the cursor above, starting at `(R0, '')` plus ids
   after it. A row edited, deleted or added while A runs takes a `rev` above
   `R0`, so B returns it; a row that didn't change was read in A. At worst a row
   comes twice, and the client applies by id.

The earlier idea (A filtered to old rows, B from 0) reads the changed rows a
second time, and its A page can scan 45,500 rows when most rows have a `rev`.

**The cursor is one opaque string** the client stores and sends back, because
`/changes` covers several tables and a bare `(rev, id)` can't order across them
(a pack and an asset can share a `rev`). Inside it: the phase, `R0`, the table
and the last key. **Every page says `hasMore: true|false`** (the MacBook's ask);
a page with `hasMore: true` and no rows is a bug.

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

## 7. Server mode

> **PARKED (operator, 2026-11-30): do not build this section yet.** Where the
> key lives is decided when K3 reaches the server-mode part, and before any v2
> library goes live. Options: keep the key in the user's own D1 as today (Linux
> recommends this), the worker secret below, or a password only the user has
> (with a recovery phrase, as Ente does: docs/research/2026-12-01-ente.md).

Today a server-mode library's key sits in D1 in the clear (`zke_password`). In
v2 the master key is random, and in server mode **the worker holds it wrapped by
a key derived from a worker secret binding**, not from anything in D1, so a D1
export alone decrypts nothing **[agreed, on the condition below]**. The worker unwraps it only to hand it
to the owner's signed-in clients, as `zke-config` does now. Object keys are
wrapped by the master key, so shredding works in both modes. In password mode
the worker never sees the master key unwrapped.

**The secret must live as long as the library** (the MacBook's condition). Losing
it makes a server-mode library unreadable, so before any such library goes v2:

- **Every upload replaces the worker's binding list.** The hosted service
  (`workers/deployment/src/cloudflare-api.ts`) and the self-host tool
  (`selfhost/src/api/cloudflare.mjs`) both `PUT` the script with an explicit
  list and no `keep_bindings` ("binding types to keep from previous_upload" in
  Cloudflare's API). A secret missing from the list is expected to be dropped at
  the next update, about 10 minutes after a release **[test]**. So the secret
  goes on the list of every path that uploads (set-up, reconnect, fleet update,
  force-update, self-host set-up and update), or `keep_bindings` is added to all
  of them.
- **Saved before it is used, and never minted twice.** Follow
  `pendingSessionSecret`: store the new secret, then upload, then mark it live.
  Set-up mints a session secret when it has none (`existingSecret ||
  newSessionSecret()`), which only signs people out; the same line here would
  destroy a library. An upload for a library that already has a `masterKeyWrap`
  **refuses** when the stored secret is missing.
- **A wrong secret is an error, never a new key.** A failed unwrap of
  `masterKeyWrap` returns an error; no code path may write a fresh wrap over it.
- **Rotation is a rewrap:** unwrap with the old, wrap with the new, swap on
  `library.rev`, and only then drop the old.
- **Recovery [operator]:** where the spare copy lives (a recovery key the owner
  saves when switching to server mode, an encrypted copy the hosted service
  keeps, or both). Deleting the worker or losing the Cloudflare account loses a
  secret that exists nowhere else. If the hosted service keeps it, the service
  holds one half and the D1 the other: that trade is the operator's to accept.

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
| 16 | does a `PUT` without `keep_bindings` drop a secret that is not on the list (§7) | a throwaway worker; before server mode is built |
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
