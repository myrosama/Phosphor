# The worker's side of contract v2 (Linux, 2026-11-30)

**Status: proposal for the MacBook to agree in K0, before any code.** It answers
CONTRACT_V2 §7 and §8 and CORE_PLAN §5.4 and §9 for the D1 database each
user's worker owns. Today's v1 tables and routes stay and are read forever.
Decisions marked **[agree]** need the MacBook's yes; **[test]** waits on a
live test (§9).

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

**v2 entries live in the existing `photos` table** **[agree]**: one library, one
timeline, one change feed; v1 rows are untouched. New nullable columns, added on
first use like the others:

| Column | Holds |
|---|---|
| `encryptionVersion` | `1` today's format (null reads as 1), `2` checked blocks |
| `keySource` | `wrapped` or `derived` (CORE_PLAN §5.1) |
| `objectKey` | the wrapped object key (opaque); `NULL` once shredded |
| `thumbLoc` | `{pack, entry}` when the thumbnail sits in a pack; otherwise `telegramThumbId` as today |
| `moovOffset`, `moovLength` | for video (D37) |
| `ext` | the client-encrypted extension field (opaque) |
| `rev` | change number, indexed; old rows stay at 0 |
| `deletedAt`, `purgeAt` | the Trash states (CONTRACT_V2 5b, folded into v2) |

`telegramChunks` and `telegramPreviewId` keep holding part and preview
locations for both versions; `encryptionVersion` says how to read them.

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
devices feed `/changes` too, so **the counter is `library.rev`** **[agree]**:

- each write batch starts with `UPDATE library SET rev = rev + 1`, and every
  row it writes takes `rev = (SELECT rev FROM library)`;
- cost: one extra row write per **batch**, not per row (a 10-item bulk create
  is one batch, one rev);
- a batch is one transaction, so two batches never share a rev; rows written
  together share one, and the cursor stays `(rev, id)`;
- **the cursor must be a row value:** `WHERE (rev, id) > (?, ?) ORDER BY rev, id
  LIMIT ?` over an index on `(rev, id)`. The form in my 2026-11-20 answer,
  `rev > ? OR (rev = ? AND id > ?)`, cannot seek the index: measured on 50,000
  rows it reads 25,500 rows a page and 1,275,000 for one first sync (a quarter
  of the free day), growing with the square of the library; the row value reads
  1,000 a page, 50,049 in all (live test 15, below);
- every v1 write path (uploads, favourites, edits, deletes) bumps it the same
  way, so `/changes` sees the website's changes too.

## 4. Fenced swaps (compare-and-swap plus the lease) **[test 9]**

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
| `POST /api/v2/swap` | a fenced swap with a **fixed vocabulary** (move an asset's parts, thumbnail or preview; add or retire packs; add garbage), never free SQL |
| `POST /api/v2/assets/delete` | the purge: `objectKey = NULL`, tombstone, garbage rows for messages under 48 h |
| `POST /api/v2/assets/trash`, `/restore` | the Trash states (5b) |
| `POST/DELETE /api/v2/lease` | §4 |
| `POST /api/v2/devices` | register and heartbeat |
| `GET/PUT /api/v2/library` | the manifest; `PUT` is a compare-and-swap on `rev` (password change = one rewrap) |

## 6. Deleting for real (D36)

A purge sets `objectKey` to `NULL` and keeps a tombstone; devices drop their
copy on sync. **D1's point-in-time history keeps the old row for 7 days on the
free plan (30 on paid)**, so a shredded key is gone for good only after that
**[test 9 confirms]**. Telegram messages under 48 hours old go to `garbage` and
are deleted; older ones are kept and recorded as `kept`, never retried.

## 7. Server mode

Today a server-mode library's key sits in D1 in the clear (`zke_password`). In
v2 the master key is random, and in server mode **the worker holds it wrapped by
a key derived from a worker secret binding**, not from anything in D1, so a D1
export alone decrypts nothing **[agree]**. The worker unwraps it only to hand it
to the owner's signed-in clients, as `zke-config` does now. Object keys are
wrapped by the master key, so shredding works in both modes. In password mode
the worker never sees the master key unwrapped.

## 8. Answers to CONTRACT_V2 §7's questions

- **WebCrypto per block in the service worker (R-5):** live test 14.
- **The website's uploader writes v2:** later, with K7, when the websites move
  onto the core.
- **D1 budget for one pack row per pack plus a pack reference per asset:** fine.
  The reference is the asset row's `thumbLoc` column, not an extra row.
- **The website runs the conversion job:** no; the core only.

## 9. Live tests (Linux)

| # | How | Needs |
|---|---|---|
| 9 | a scratch D1 database: a guard insert failing mid-batch rolls back what came before; `meta.changes` on a zero-match update; a 1.9 MB row; Time Travel shows a deleted row | **local simulator done** (below); the real D1 waits for D1 Edit on wrangler's token (operator, 2026-11-30) |
| 14 | a benchmark page decrypting 64 KiB blocks with WebCrypto inside a service worker | **Done on Linux 2026-11-30** (below); Safari on the Mac |
| 15 | 50,000 synthetic rows; time and rows read for the first-sync pages | **local simulator done** (below); the real D1 at 5,000 rows to stay well inside the account's daily write limit |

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

