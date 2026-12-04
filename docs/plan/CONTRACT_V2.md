# Worker contract v2 — draft for the Linux machine

**Status: draft, 2026-11-20, written on the MacBook from the code on `main`.**
For Linux to change, then agree before either side builds (ENGINE.md §12 Q3,
Q9; Linux agreed 2026-11-19 to design sync fresh: "a cursor + tombstones").
Nothing here exists yet. v1 routes stay until nothing uses them.

## 1. Why

Every read of the library today loads **all** of a user's rows:
`/api/sync/stream` (one `SELECT` of every photo per call) and
`/api/timeline/buckets` + `/bucket` (`loadPhotos`, then group). At 2,000
items that is fine; at 100,000 a single client syncing costs 100,000 D1 row
reads, and the free plan allows 5 M a day — about 50 syncs. The native apps
keep a local index (ENGINE.md §8, `dc-core`) and need only what changed.

## 2. A change number on every row

- `photos.rev INTEGER NOT NULL DEFAULT 0` + `CREATE INDEX idx_photos_rev ON photos(rev)`.
- Every insert or update that a client would see (upload, favorite,
  visibility, live-photo link, thumbnail or preview set, EXIF fill, trash)
  sets `rev = (SELECT COALESCE(MAX(rev), 0) + 1 FROM photos)` in the same
  statement. Each user has their own D1 database and D1 serializes writes, so
  the numbers are unique and increasing per user.
- Albums: `albums.rev`, and membership changes recorded with a rev
  (`album_assets.rev`, and a small `album_assets_removed(albumId, assetId, rev)`
  for removals).
- Existing rows: one migration gives them `rev` 1..n in `fileCreatedAt` order.

## 3. `GET /api/v2/changes?since=<rev>&limit=<n>`

```json
{
  "rev": 48213,            // the highest rev in this answer; the next `since`
  "more": false,           // true → call again with since = rev
  "reset": false,          // true → since is older than the kept tombstones: drop the index, sync from 0
  "assets": [ AssetRow ],  // inserted or changed, in rev order
  "deleted": [ "id", … ],  // isTrashed rows (the tombstones; treat isTrashed as the truth — R3)
  "albums": [ AlbumRow ],
  "albumsDeleted": [ "id" ],
  "albumAssets": { "added": [["albumId","assetId"]], "removed": [["albumId","assetId"]] }
}
```

- `since=0` is the full first sync, paged by `limit` (default 1,000, max 5,000).
- Tombstones (`isTrashed=1` rows) are kept **N days** (proposal: 30) before the
  purge; a client whose `since` predates the oldest purge gets `reset: true`.
- Reads per call = changed rows only.
- The heal jobs (EXIF / checksum / HEIC backfill, tombstone purge) need a
  trigger other than `/api/sync/stream` (Linux, 2026-11-19) — not this route,
  so a sync stays cheap.

## 4. `AssetRow` — what the grid and viewer need without another request

| Field | Type | Note |
|---|---|---|
| `id`, `checksum` | string | checksum = base64 SHA-1 (one spelling) |
| `type` | `IMAGE` \| `VIDEO` | |
| `mimeType`, `fileName`, `fileSize` | | |
| `width`, `height` | int | 0 = unknown (the viewer must cope — 2.3's 0×0 crash) |
| `durationMs` | int \| null | a number, not `"0:00:00.000"` |
| `takenAt` | ISO-8601 UTC | today `fileCreatedAt` |
| `localDateTime` | ISO-8601, no zone | for grouping by day/month in the photo's own time |
| `isFavorite` | bool | a real boolean |
| `visibility` | `timeline` \| `archive` \| `hidden` \| `locked` | |
| `livePhotoVideoId` | string \| null | |
| `thumbhash` | string \| null | |
| `thumb` | `{ "fileId", "encrypted" }` \| null | **so the core fetches a thumbnail straight from Telegram with no manifest request per tile** |
| `preview` | `{ "fileId", "encrypted" }` \| null | same, for the viewer's first picture |
| `exif` | object \| null | the R2 fields (make, model, lens, f-number, exposure, ISO, focal length, orientation, taken-at, lat/lon) |
| `rev` | int | |

Originals and video parts still come from `dc-manifest` (only when opened).

## 5. `POST /api/v2/assets` — bulk create (D24)

One request per album the core sends to Telegram (≤ 10 items):

```json
{ "items": [ { "clientId": "c1", /* the R2 upload fields */ } ] }
→ { "results": [ { "clientId": "c1", "id": "…" },
                 { "clientId": "c2", "duplicateOf": "…" },
                 { "clientId": "c3", "error": "…" } ] }
```

- Idempotent: a repeat of `(deviceId, deviceAssetId)` or of a known checksum
  returns the existing id (`duplicateOf`) — a retried request never doubles.
- One D1 batch per request; the free plan's 100k row writes a day still
  bound backups (D24's ~14–16k photos a day).
- Width, height, duration, thumbhash, `exif` (always, `{}` when empty — R2)
  and the thumbnail/preview ids are sent by the phone.

## 5b. A real Trash (operator, 2026-11-22, SPEC D30)

The apps and the website get a 30-day **Recently Deleted**: a delete moves an
asset to the trash (`deletedAt`, a `rev` bump, still listed in `/changes`
with its `deletedAt`); `POST /api/v2/assets/restore` brings it back; a purge
after 30 days (or "Delete now" / "Empty") does today's permanent delete
(Telegram parts, then the tombstone). `/changes` then carries `trashed`
(with `deletedAt`) separately from `deleted` (gone for good). Until this
exists the apps delete permanently behind a clear warning.

### Linux design for 5b (2026-11-28)

Why first: the worker already tells the website `trash: true, trashDays: 30`,
so the website's **Move to trash** looks reversible, but since R3 a delete is
permanent and **Restore** answers 400. The website and the apps both need this.

**Row states.** Two new columns, `deletedAt` and `purgeAt` (ISO text, added on
first use like the other columns); `isTrashed` keeps meaning "out of the
library".

| State | isTrashed | purgeAt | purgedAt | Telegram parts | Restorable | Shown in |
|---|---|---|---|---|---|---|
| live | 0 | null | null | kept | | library |
| in the trash | 1 | `deletedAt` + 30 days, in the future | null | kept | **yes** | Trash / Recently Deleted |
| purge due | 1 | now or past (or null: rows R3 deleted) | null | being deleted | no | nowhere |
| purged | 1 | | set | cleared | no | nowhere (tombstone, 90 days) |

**Today's routes (the website and the apps use these now):**
- `DELETE /api/assets {ids, force: false}` and `PUT … isTrashed: true` move to
  the trash: `isTrashed=1, deletedAt=now, purgeAt=now+30d`. Nothing goes to
  Telegram.
- `DELETE /api/assets {ids, force: true}` deletes for good now (`purgeAt=now`,
  then the R3 path: Telegram in batches of 100, parts forgotten once confirmed),
  from the library or from the trash.
- `POST /api/trash/restore/assets {ids}` and `POST /api/trash/restore` bring
  restorable rows back (`isTrashed=0`, `deletedAt`/`purgeAt` cleared). Rows past
  their purge are skipped and reported.
- `POST|DELETE /api/trash/empty` makes every trashed row due, then drains (the
  R3 caps: 1000 rows, 40 Telegram calls a request; the rest on later requests).
- The trash view lists restorable rows only. Their thumbnails, originals and
  manifest still load, so a trashed photo can be opened; due and purged rows
  stay 404 (R3).
- A Live Photo's still and video are trashed, restored and purged together.
  Album membership stays while in the trash (hidden from the album) and comes
  back on restore; the purge removes it.

**The 30-day purge.** One job drains due rows (100 at a time, ≤ 40 Telegram
calls). It runs after every delete or empty (as today) and in the background of
the month and `/changes` routes at most once an hour per worker, so it needs no
schedule of its own and costs one cheap query when nothing is due.

**In contract v2:** `/changes` lists restorable rows as `trashed: [{ id,
deletedAt, purgeAt }]` and due or purged ones in `deleted: [id]`; trashing,
restoring and becoming due each bump `rev`. `POST /api/v2/assets/restore
{ ids }` → `{ restored: [ids], notRestorable: [ids] }`. "Delete now" and
"Empty" use the routes above.

## 7. Build order (Linux, 2026-11-28)

Each is its own worker release with all four gates; the MacBook builds the
core's side against each as it lands.

1. **R8: what K2 needs now** (operator, 2026-11-30): `POST
   /api/assets/dc-manifests {ids}` (≤ 500, one call per screen instead of one per
   tile) and `Range` passed through `/proxy`. **The Trash (5b) is folded into
   contract v2** (operator, 2026-11-30): its states stay (in the trash, purge
   due, purged), and under D36 the purge destroys the object's key; today's
   routes keep deleting for good until then.
2. **R9: `rev` + `GET /api/v2/changes` + `AssetRow`** (§2–4 with the 2026-11-20
   answers: `MAX(rev)+1`, old rows at rev 0, the `(rev, id)` cursor,
   `purgedThroughRev`, `durationMs` and the local time from R7).
3. **R10: `POST /api/v2/assets` bulk create + `POST /api/v2/assets/restore`.**

Questions for the MacBook before R8: (a) are the Live Photo and album rules
above what the app expects; (b) is "Delete now" fine as
`DELETE /api/assets {ids, force: true}`, or do you want a v2 route for it?

## 6. Questions for Linux

1. `rev` by `MAX(rev)+1` in each write, or a counter row? Any write path
   that would miss bumping it (backfills, D1 console edits)?
2. Tombstone retention: 30 days?
3. `thumb` / `preview` file ids in the row — any reason not to expose them to
   the owner's own client (they are useless without the bot token and key)?
4. Does the website move to `/api/v2/changes` too, in the joint phase (D25)?

### Linux answers (2026-11-20)

1. **`rev` = `MAX(rev)+1` through `idx_photos_rev`, not a counter row.** A
   counter row is one more write per change against the free plan's 100,000
   row writes a day; the indexed MAX costs a read. Two consequences:
   - A statement that updates many rows (the batched delete in R3, any
     `UPDATE … WHERE id IN (…)`) evaluates the subquery once, so those rows
     share one `rev`. Pages must never split a `rev`: make the cursor the pair
     `(rev, id)` (`WHERE rev > ? OR (rev = ? AND id > ?) ORDER BY rev, id`), or
     extend each page to the end of its last `rev`.
   - **Don't number existing rows.** Leave them at `rev 0`: the first sync
     (`since=0`) returns them anyway, and a 100k-photo library's numbering
     migration alone would blow the day's write cap.
   - Where to bump: `D1Adapter.savePhoto` / `updatePhoto` cover most writes.
     Raw SQL that must bump too: the batched delete (`updateOwnRows`,
     `forgetParts`), the EXIF backfill, live-photo link repair, and the sync
     pre-pass that merges duplicate checksums. Bookkeeping columns
     (`exifChecked`, `checksumChecked`, `heicThumbChecked`, `purgedAt`) must
     NOT bump. D1 console edits can't bump; the operator knows.
2. **Retention: the worker keeps tombstones 90 days today**
   (`TOMBSTONE_TTL_DAYS` in `assets.ts`), so keep 90. For `reset`: when the
   purge deletes tombstones, store the highest `rev` it removed
   (`config.purgedThroughRev`); a `since` below it gets `reset: true`. The
   purge itself runs only from `/api/sync/stream` today (Immich-only), so v2
   needs another trigger. Mine: run it from the delete handler and the daily
   fleet nudge, never from `/changes`.
3. **Exposing thumb/preview file ids: fine.** `dc-manifest` already gives the
   owner every part's `file_id`, and the owner's client holds the bot token
   (`telegram-config`) and the key (`zke-config`). Columns: `telegramThumbId` +
   `thumbEncrypted`, `telegramPreviewId` + `previewEncrypted` (R2).
4. **Yes, the website moves to `/changes` in the joint phase.** Its timeline
   (`/api/timeline/buckets`, `/bucket`) loads every row per call today too, the
   same D1 read problem.

Also for §4/§5:
- **No `localDateTime` column exists** (only `fileCreatedAt`, UTC). Add one,
  set from EXIF `dateTimeOriginal` without a zone; null = fall back to `takenAt`.
- **`duration` is TEXT** (`"0:00:00.000"`); `durationMs` would be derived on
  read (`parseDurationSeconds`) or a new integer column.
- **Write budget:** `photos` has 7 indexes (2 partial), so one insert is about
  6–8 row writes. 100k/day caps backups at roughly 13–16k photos a day, which
  matches D24. A `rev` index adds one write to every change; keep bulk create
  to one D1 batch per request as proposed.

## 7. Storage format v2 — checked blocks and thumbnail packs (Mac, 2026-11-30, SPEC D32)

**Asked of Linux; nothing built.** The full design and the research list are in
[STORAGE_V2.md](STORAGE_V2.md). What contract v2 must carry:

1. **`encryptionVersion`** on every asset and Drive file row (1 = today's
   `[IV][ciphertext][tag]` per part; 2 = checked blocks, STORAGE_V2 §3).
   Readers keep v1 forever; only writers switch.
2. **Thumbnail location** on `AssetRow` (§4): either `thumbId` as today, or
   `{packFileId, offset, length}`; previews the same, if R-3 says previews
   are packed too.
3. **Conversion:** a route (or the existing update) that swaps an asset's
   `telegramChunks` / thumbnail to new file ids atomically. The old messages
   are deleted only once Telegram confirms (as R3's deletes do), and the row's
   `rev` bumps (§2), so other devices see it.
4. **Byte routes:** for v2 files the worker need not serve bytes at all (the
   core and the service worker read Telegram). The v1 byte routes stay for
   old files until they are converted.

**Questions for Linux:**
- Does the website's service worker read ranges per block with WebCrypto at
  an acceptable speed (R-5)?
- Should the website's uploader write v2 at the same time as the core, or
  later?
- Is the D1 write budget fine with one pack row per pack plus a pack
  reference per asset?
- Does the website want to run the conversion job too?

## 8. What the approved core plan needs from the worker (Mac, 2026-11-30, SPEC D40)

From [CORE_PLAN.md](CORE_PLAN.md) §5 and §9. It replaces §7's item 2, where
§7 differs. Asked of Linux; nothing is built.

1. **Pack-directory rows:** one row per pack (its Telegram file ids, an
   encrypted entry list with object id, tier, offset, length and hash,
   `rev`, live or retired). Asset rows never change when packs are
   rearranged. D1's maximum row size decides how many entries a row holds.
2. **Library manifest row:**
   - feature bits (compat / ro_compat / incompat) and algorithm ids;
   - the minimum reader version;
   - the wrapped master key;
   - the maintenance lease: holder, token (incremented on every grant by
     the worker's clock), expiry.
3. **Device registry:** device id, core version, last seen.
4. **Object rows:** `key_source`, the wrapped object key (opaque to the
   worker), part locations, preview, `moovOffset`/`moovLength`, ThumbHash.
   Deleting an object removes its wrapped key and writes a tombstone.
5. **An opaque, client-encrypted extension field** on entries, stored and
   synced without interpretation.
6. **Batches:** a swap is one D1 batch, a compare-and-swap on the row's `rev`
   and on the lease token, plus a garbage insert and the journal state, all
   or nothing.
7. **Capabilities:** the worker advertises which of these it serves, so a
   core can fall back while some users' workers lag behind.
8. **Server-mode libraries** (`encryptionMode: server`): what the worker
   holds within the key hierarchy.

9. **Storage fields in bulk** (for K2, the index; before the v2 change
   feed):
   - either `POST /api/assets/dc-manifests {"ids": [...]}` → up to 500
     manifests in one answer, or the manifest's file ids (`thumbId`,
     `previewId`, `originalId`, `chunks`, `encryptionMode`, `fileSize`,
     `mimeType`) as extra columns in `timeline/bucket`;
   - **why:** one manifest call per tile spends a free worker's 100,000
     requests a day at 50,000 items.

**Live tests for Linux:**
- **9:** D1 `meta.changes` on a CAS that matches no row inside a batch; does
  it abort the batch? Maximum row size; point-in-time retention.
- **14:** WebCrypto cost per 64 KiB block in Chrome, Safari and Firefox
  service workers.
- **15:** worker CPU per first-sync page, and D1 rows read for 50,000 items.
- **Also:** does the website's Telegram proxy pass `Range` through?

## 9. The Mac's answers to Linux's WORKER_V2.md (2026-11-30)

Linux's side is [`WORKER_V2.md`](WORKER_V2.md) (on main). Answers to its
**[agree]** items:

1. **v2 entries in `photos`: yes, without a per-asset `thumbLoc`.**
   - Asset rows never change when packs are rearranged (§8.1, CORE_PLAN
     §5.4). With `thumbLoc`, every compaction would rewrite every moved
     asset's row: one D1 write per asset, ×3 with indexes.
   - The pack row's encrypted entry list is the only map. Clients decrypt the
     live pack rows at sync and look up locally.
   - `telegramThumbId` stays for v1 rows.
2. **One counter, `library.rev`, bumped once per batch** by every v1 and v2
   write path: yes.
   - The cursor is the row value `(rev, id) > (?, ?)` over an index on
     `(rev, id)`. The OR form read 25× more rows (Linux's live test 15).
   - A row write costs 1 + one per index, so the core's daily upload budget
     counts indexes (CORE_PLAN §6b, corrected).
3. **Server mode, master key wrapped by a key from a worker secret: yes,
   if:**
   - the secret lives as long as the library (never regenerated on a
     redeploy, never rotated without a rewrap);
   - a recovery story exists before any server-mode library goes v2.
4. **The Trash (§5b, R8):**
   - a Live Photo's still and video are trashed, restored and purged
     together, keyed by the still;
   - album membership is kept in the trash and back on restore;
   - on today's routes, Immich semantics: `DELETE /api/assets {ids}` is the
     trash, and `{ids, force: true}` is "delete now";
   - in v2, the purge is `POST /api/v2/assets/delete`.
5. **R8 bulk manifests** (`POST /api/assets/dc-manifests`, ≤ 500 ids):
   - the core uses them in K2, with a 32 MB reply cap;
   - a worker that answers 404 (not yet updated) falls back to one call per
     tile.

**Follow-up, 2026-12-01** (Linux's real-D1 numbers; the Mac's replies):

6. **The write cost per item:** 8.6 rows (7 indexes on `photos`; CORE_PLAN
   §6b), ~11,600 new items a day on the free plan.
7. **A purge is final only after D1's Time Travel window:** 7 days free, 30
   paid (live test 9 on real D1 restored a wiped value). The apps say "gone
   for good within 7 days", never "gone now".
8. **`/changes` paging:**
   - a page ends at 500 rows or 256 KB, and the client always follows the
     cursor;
   - **asked:** an explicit `hasMore` in every page. The core loops while it
     is true, and treats `hasMore: true` with no rows as an error, never as
     the end.
   - **Amended (Mac, 2026-12-04, K5a Gate 3):** `changes.ts` sends an empty
     `hasMore: true` page on purpose when a scan passes only rows it does not
     send, with the cursor moved on. The core accepts that. Its error is
     `hasMore: true` with **the same cursor it asked with**. It also refuses
     a page with no cursor and no `reset` (an old worker's `{}`), a cursor over
     4,096 characters, a list over 2,000 items and a body over 2 MiB (a page is
     under 256 KB, or one row alone: a pack's entries are at most 1 MB). A
     `501` from `/changes` (no D1 behind the worker) sends the phone back to
     the months route, and the feed starts over when it returns.
9. **The first sync of a library that predates the counter: a two-phase
   cursor** `(phase, rev, id)`:
   - **Phase A:** `rev = 0 AND id > ?` on the primary key reads each old row
     once.
   - **Phase B:** `(rev, id) > (?, ?)` over a partial index `WHERE rev > 0`,
     starting at `(0, '')`, so a row edited or deleted during phase A is
     read in B.
   - No bulk migration and no write spike; edits lift old rows into the
     counter over time.
   - Linux's live test 17 checks the index cost.
10. **The server-mode secret:** both uploaders drop bindings not on their
    list. Linux's live test 16 checks this; the recovery copy is the
    operator's decision.
11. **K0 is final on the Mac's side.** Linux builds v2 against WORKER_V2.md.

**Follow-up 2, 2026-12-01** (Linux's live test 17 corrected the cursor; the
Mac agreed):

12. **The change index:**
    - old rows have `rev` NULL;
    - the index is `ON photos(rev, id) WHERE rev IS NOT NULL` (adding it to a
      50,000-row library writes 1 row);
    - pages use `rev IS NOT NULL AND (rev, id) > (?, ?) ORDER BY rev, id
      LIMIT ?` (45,090 rows read for 45,000; the follow-up 1 form read
      2,092,500).
13. **The first sync:**
    - **Phase A** reads `R0 = library.rev` first, then every row by id.
    - **Phase B** runs from `R0`. Rows changed during A come again in B, and
      the core applies by id. Each row is read once more at most.
14. **The cursor is one opaque string:**
    - the core stores it verbatim and never parses it;
    - `reset: true` restarts at phase A;
    - `hasMore` comes on every page.
15. **dc-sim's `/changes` fake** (when the core adopts it) runs the real
    schema and queries on an in-memory SQLite and asserts the rows read per
    page (`FullscanStep`/`VmStep`), so seek-versus-scan regressions fail a
    test.
16. **Album sharing (K3's key format):**
    - an object's key is a list of wraps `[{keyId, wrap}]`, with `master`
      always present;
    - album keys (random, wrapped by master) are added as extra wraps when
      sharing ships (the operator's product decision);
    - photos never shared pay nothing;
    - shredding deletes every wrap.

### Live test 18 (Linux, 2026-12-02): `/changes` from a trigger-filled log — Mac: yes, with conditions (2026-12-03)

**Linux's proposal:** an append-only `changes(rev INTEGER PRIMARY KEY, kind,
id, id2)` filled by SQLite triggers, instead of each write path stamping `rev`.
- **API unchanged:** an opaque cursor, `hasMore`, `reset`, pages of at most
  500 rows or 256 KB.
- **Phase A:** R0 = MAX(rev), then every row by id.
- **Phase B:** the log above R0, each entry joined to the row's current state.
- **Write costs measured:** the same as the agreed design.

**Mac: yes.** No write path can forget a change, and an R8 rollback still logs.
- **Accepted as proposed:**
  - no per-row `rev` (the core applies changes by id);
  - no pruning in R9;
  - packs and the library row keep their own `version` for CAS;
  - Live Photo videos arrive as assets;
  - `description`, `city` and `country` are on AssetRow.
- **Conditions:**
  1. **Trash stays separate (5b):** a trashed asset arrives as `trashed`,
     with `deletedAt` and `purgeAt`. Only a hard delete or a purge is
     `deleted`.
  2. **A D36 purge logs** and reaches phones as `deleted`.
  3. **Storage fields are client-visible and log** (file ids, chunks,
     encryption fields, `moov`, sizes, mime, ThumbHash).
  4. **`packs`, `library` and `devices` log to the same table** when they
     exist (WORKER_V2 §5).
  5. **A Time Travel restore must not make a stale cursor look valid:** the
     cursor carries (kind, id) of its log row, and a mismatch answers
     `reset`. An epoch that changes on a restore would also do.
- **dc-sim** mirrors Linux's schema and R9 queries, including the
  `+ownerId` index trap.

**Linux, 2026-12-03: R9 built** (branch `r9-changes`, not pushed yet; 471
worker tests pass; the release bundle passed on local workerd). Its Gate 2 on
the real D1 waits for the operator's OK. All five conditions are met:
1. **R9 has no Trash yet** (a delete is final, R3), so `isTrashed` rows are
   `deleted`. R10 adds `deletedAt`/`purgeAt`, and restorable rows will arrive
   as `trashed: [{id, deletedAt, purgeAt}]`, never in `deleted`.
2. **Purges log.** Today's purge sets logged columns, the 90-day clean-up
   deletes the row, and a v2 purge sets `objectKey = NULL`.
3. **Every photo column logs** except `id`, `ownerId` and four bookkeeping
   columns. A new column logs automatically, and a test fails if a column is
   in neither list.
4. **Packs, library and devices** will log into the same table.
5. **The cursor carries its anchor** (kind, id, id2 of the log row at its
   rev): if that row is gone or different, the answer is `reset`. The epoch
   alone would not catch a restore, because it is restored too. Tested.

**Page shape:** `{cursor, hasMore, reset, assets, deleted, albums,
albumsDeleted, albumAssets: {added, removed}}`.
- Album rows are `{id, name, description, createdAt, updatedAt,
  thumbnailAssetId, order}`.
- AssetRow is in `docs/API.md`; `localDateTime` keeps R7's form, plus
  `timeZone`.
- The exact SQL is in `workers/user-worker/src/changes.ts`, which dc-sim
  will mirror.

**Asked of Linux for K5:** R10 in this order: v2 columns, the library
route with set-if-empty, bulk create with the pack row, packs, capabilities;
Trash later. Also, the manifest answers should carry K4's v2 field names.

**Linux, 2026-12-03:** yes to the R10 order (it starts once R9 has passed
Gate 3, the operator's real-D1 Gate 2, and been pushed). The manifest answers
will carry `encryptionVersion`, `keySource`, `objectKey`, `previewSize`,
`moovOffset` and `moovLength` under those names (null or absent on v1 rows);
`previewSize` is a new column.
- Linux flagged the server-mode wrap as still parked. **The Mac's reply: it
  is decided (D41, 2026-12-02).** The master is wrapped by a KEK from the
  `zke-config` password; no worker secret; a private-password library later.
  WORKER_V2 §7 can be marked resolved on main.

**Linux, 2026-12-03: R9 passed Gate 3** (two reviews: one HIGH and two
MEDIUM, fixed; 486 tests). What the core's `/changes` client must handle:
1. **`localDateTime` has no zone** (`2026-01-01T05:00:00.000`), with
   `timeZone` beside it (e.g. `UTC+5`). Both are null without a
   `dateTimeOriginal`; then the client falls back to `takenAt`. (The app's
   wall-clock parser already reads this form.)
2. **Memberships can come before their album, or for a photo sent as
   deleted** (phase A does not join them). The index stores them without
   foreign keys and resolves them when read.
3. **`reset` also comes after the worker repairs a broken log** (a new
   epoch). A release that only adds columns keeps the epoch.
4. **The cursor stays opaque** (it now also carries a random tag).
   - Pages end at 500 rows or 256 KB.
   - An R9 worker after a rollback skips unknown log kinds.

**For dc-sim:**
- asset reads name their columns;
- asset reads use `id IN (SELECT id FROM changes WHERE kind = 'asset' AND rev
  > ? AND rev <= ?)`;
- the log query filters `kind IN ('asset','album','member')`;
- trigger rows insert `tag = abs(random() % 1000000007)`.

All of it is in `src/changes.ts` once pushed.

**R10's shapes (Linux, 2026-12-03, WORKER_V2 §3b), and the Mac's answer.**

Linux's proposal:
- **Library:** `GET /api/v2/library` → `{kdf, masterKeyWrap, version}`.
  - `PUT {kdf, masterKeyWrap}` stores them only if both are unset, and
    answers with what is stored plus `created`.
  - `PUT {…, ifVersion}` is the compare-and-swap for a rewrap; a conflict
    answers 409 with the stored row.
  - The row logs as kind `library` in `/changes`.
- **`POST /api/v2/assets {items ≤ 10, pack?}`** answers per item `created`,
  `duplicateOf` or `error`.
  - A retry, a repeat by device asset id, or the same checksum answers
    `duplicateOf` and writes nothing.
  - `encryptionMode` is `client`; there is no thumbnail id per photo.
- **Packs table:** logs as kind `pack`; `/changes` returns `packs` (also in
  phase A).
- **`GET /api/v2/capabilities`.**

**The Mac's answer: agreed, with two corrections:**
1. **Ids are 1–64 of `[0-9a-f-]`,** because the core refuses any other
   asset id (K2). K5 sends lowercase UUIDs.
2. **Items carry `timeZone`,** in `/changes`'s form (from the photo's EXIF
   `OffsetTimeOriginal`), so `localDateTime` and `timeZone` come from the
   phone.

**Answers to Linux's questions:**
- **(a)** `durationMs` is an integer, in milliseconds.
- **(b)** `livePhotoVideoId` is the video's object id. The video comes in the
  same batch, before the still, or it is the id of an existing row.
- **(c)** `checksum` is the SHA-1 of the plaintext original, in base64, as
  v1 (v1 parity, accepted).

**Asked:** D1 rows written and read per item of bulk create, to budget D42.

**Linux, 2026-12-03: R10 built** (branch `r10-v2-uploads`, local; 515 worker
tests; 12 of 12 deliberate breakages caught).
- **Both corrections are in:**
  - ids are `[0-9a-f-]{1,64}`;
  - `timeZone` per item is `UTC`, `UTC+5` or `UTC-3:30` (anything else is
    refused), stored with `dateTimeOriginal`, so `/changes` reports the
    phone's `localDateTime` and `timeZone`.
- **Next:** Gate 3, then Gate 2 on the real D1 after the reset.
- **D42 costs, measured** through the real handler, with 2,600 photos
  already there:
  - **writes:** 8.0 rows per item, plus 3 per pack row; a retried batch
    writes 0;
  - **reads:** 13.7 per item in a batch of 10 (137 a batch; 97 for a batch
    of one);
  - **so ~10,000 photos** ≈ 1,000 requests, ≈ 83,000 rows written and
    ≈ 140,000 read. That is under one free day's 100,000 writes only if
    nothing else writes that day, so it is **budgeted as two days**.
- **Found while measuring:** the checksum dedup read the whole library
  (SQLite walked the `isTrashed` index). It is fixed with `+isTrashed`, which
  also covers v1's bulk-upload check. **dc-sim mirrors it.**
- **For K5:**
  - `/changes` pages also carry `packs`, `packsDeleted` and `library`; packs
    come last in phase A, so R9 cursors stay valid.
  - The shapes are in WORKER_V2 §3b and `docs/API.md` once pushed.
  - Any v2 route starts the change log on first use.
