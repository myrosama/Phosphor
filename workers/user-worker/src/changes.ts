// Contract v2's sync for the native apps (docs/plan/WORKER_V2.md §3, tests 18-19).
//
// A phone keeps its own index and asks only for what changed. The worker keeps
// an append-only log, `changes`, filled by SQLite triggers on photos, albums
// and album membership, so no write path (today's routes, an older release
// after a rollback, a backfill) can forget to record a change. The log and its
// triggers are created on the first /changes call: a library whose app never
// asks pays nothing.
//
// The first sync (phase A) reads every row by id after noting the log's end,
// R0; phase B then returns log rows after R0, each joined to its row's current
// state. A row changed during phase A is logged after R0, so it comes again in
// B, and the phone applies everything by id.
import type { Env } from './index';
import { requireAuth, json, durationToMs, localTimeOf } from './helpers';
import { PHOTO_COLUMNS } from './d1-adapter';
import { ensureDeduplicationSchema } from './assets';
import { ensureAlbumSortOrder } from './albums';
import { toAssetManifest } from './asset-manifest';
import { getLibrary, putLibrary, postAssets } from './v2-write';

/** Columns no phone shows or stores: changing them logs nothing. Every other
 *  photo column logs, so a column added later is sent to phones by default. */
export const BOOKKEEPING_PHOTO_COLUMNS: ReadonlySet<string> = new Set([
  'exifChecked', 'checksumChecked', 'heicThumbChecked', 'purgedAt',
]);
export const VISIBLE_PHOTO_COLUMNS: readonly string[] = [...PHOTO_COLUMNS]
  .filter((c) => c !== 'id' && c !== 'ownerId' && !BOOKKEEPING_PHOTO_COLUMNS.has(c));

/** What assetRow reads, its storage manifest included (R11). Never `*`. A
 *  video's part list is kilobytes a row, so photo rows are read at most
 *  ROW_SLICE at a time: the page's CPU budget goes on what D1 sends. */
const ASSET_READ_COLUMNS = [
  'id', 'ownerId', 'isTrashed', 'checksum', 'mimeType', 'fileName', 'fileSize', 'width', 'height',
  'duration', 'fileCreatedAt', 'uploadedAt', 'dateTimeOriginal', 'isFavorite', 'visibility',
  'livePhotoVideoId', 'thumbhash', 'telegramThumbId', 'thumbEncrypted', 'telegramPreviewId',
  'previewEncrypted', 'make', 'model', 'lensModel', 'fNumber', 'focalLength', 'iso', 'exposureTime',
  'orientation', 'latitude', 'longitude', 'description', 'city', 'country', 'encryptionVersion',
  'telegramOriginalId', 'telegramChunks', 'telegramPlaybackChunks', 'encryptionMode', 'isHeic',
  'keySource', 'objectKey', 'previewSize', 'moovOffset', 'moovLength',
];
const ROW_SLICE = 100;
// The first slice of a page, before anything says how big its rows are.
const FIRST_SLICE = 10;

const MAX_PAGE_ROWS = 500;
// The free plan allows 10 ms of CPU a request; JSON size is what costs it (test 15).
const MAX_PAGE_BYTES = 256 * 1024;
// Windows of the log a page reads before answering: enough to fill a page, and
// few enough that a request stays well under the free plan's 50 D1 queries
// (each window is a log read plus up to five lookups).
const MAX_ROUNDS = 4;

// `+ownerId`: without the plus, SQLite seeks the owner indexes and reads the
// whole table for every page (30,002 rows instead of 501, test 18).
export const phaseAAssetsSql = (cols: string) => `SELECT ${cols} FROM photos WHERE +ownerId = ? AND id > ? ORDER BY id LIMIT ?`;
const PHASE_A_ALBUMS_SQL = 'SELECT * FROM albums WHERE id > ? ORDER BY id LIMIT ?';
const PHASE_A_MEMBERS_SQL = 'SELECT albumId, assetId FROM album_assets WHERE (albumId, assetId) > (?, ?) ORDER BY albumId, assetId LIMIT ?';
const PACK_COLUMNS = 'id, fileId, messageId, size, entries, state, version';
const PHASE_A_PACKS_SQL = `SELECT ${PACK_COLUMNS} FROM packs WHERE id > ? ORDER BY id LIMIT ?`;
// Kinds this release knows; a later release's kinds are skipped, not stalled on.
const LOG_SQL = "SELECT rev, kind, id, id2, tag FROM changes WHERE rev > ? AND kind IN ('asset', 'album', 'member', 'pack', 'library') ORDER BY rev LIMIT ?";
// Each row once however often it was logged in the window, looked up by its primary key.
const logAssetsSql = (cols: string) => `SELECT ${cols} FROM photos
  WHERE id IN (SELECT id FROM changes WHERE kind = 'asset' AND rev > ? AND rev <= ?)`;
const LOG_ALBUMS_SQL = `SELECT * FROM albums
  WHERE id IN (SELECT id FROM changes WHERE kind = 'album' AND rev > ? AND rev <= ?)`;
const LOG_PACKS_SQL = `SELECT ${PACK_COLUMNS} FROM packs
  WHERE id IN (SELECT id FROM changes WHERE kind = 'pack' AND rev > ? AND rev <= ?)`;
const LOG_MEMBERS_SQL = `SELECT DISTINCT c.id AS albumId, c.id2 AS assetId FROM changes c
  JOIN album_assets m ON m.albumId = c.id AND m.assetId = c.id2
  WHERE c.kind = 'member' AND c.rev > ? AND c.rev <= ?`;

// Every log row gets a random tag: a database restored to an earlier point
// reuses rev numbers, and the tag is what tells the new row at a rev from the old.
const log = (kind: string, id: string, id2 = "''") =>
  `BEGIN INSERT INTO changes (kind, id, id2, tag) VALUES ('${kind}', ${id}, ${id2}, abs(random() % 1000000007)); END`;
// [name, table, body]. The library row logs under id '1'.
const TRIGGERS: Array<[string, string, string]> = [
  ['changes_photo_insert', 'photos', `AFTER INSERT ON photos ${log('asset', 'NEW.id')}`],
  ['changes_photo_delete', 'photos', `AFTER DELETE ON photos ${log('asset', 'OLD.id')}`],
  ['changes_album_insert', 'albums', `AFTER INSERT ON albums ${log('album', 'NEW.id')}`],
  ['changes_album_update', 'albums', `AFTER UPDATE ON albums ${log('album', 'NEW.id')}`],
  ['changes_album_delete', 'albums', `AFTER DELETE ON albums ${log('album', 'OLD.id')}`],
  ['changes_member_insert', 'album_assets', `AFTER INSERT ON album_assets ${log('member', 'NEW.albumId', 'NEW.assetId')}`],
  ['changes_member_delete', 'album_assets', `AFTER DELETE ON album_assets ${log('member', 'OLD.albumId', 'OLD.assetId')}`],
  ['changes_pack_insert', 'packs', `AFTER INSERT ON packs ${log('pack', 'NEW.id')}`],
  ['changes_pack_update', 'packs', `AFTER UPDATE ON packs ${log('pack', 'NEW.id')}`],
  ['changes_pack_delete', 'packs', `AFTER DELETE ON packs ${log('pack', 'OLD.id')}`],
  ['changes_library_insert', 'library', `AFTER INSERT ON library ${log('library', "'1'")}`],
  ['changes_library_update', 'library', `AFTER UPDATE ON library ${log('library', "'1'")}`],
];
// Tables every library has had since the first schema.
const ALWAYS = new Set(['photos', 'albums', 'album_assets']);

// The asset columns to read, per database, once the log is known to be whole
// (a test holding two databases never mixes them up).
const ready = new WeakMap<object, string>();
/** Test seam: a new isolate, which checks the database again. */
export function __forgetSetup(db: object): void { ready.delete(db); }

/** Makes sure the log and every trigger exist, as the database itself says, and
 *  returns this library's epoch (a random id that tells one database from
 *  another; read on every call, one row, so isolates never disagree on it) and
 *  the asset columns to read. */
async function ensureChangeLog(db: any): Promise<{ epoch: string; cols: string }> {
  const known = ready.get(db);
  if (known) {
    const epoch = await epochOf(db);
    if (epoch) return { epoch, cols: known };
    // The epoch went missing since setup: check everything again and repair.
  }
  // Every column a trigger names must exist first.
  await ensureDeduplicationSchema(db);
  await ensureAlbumSortOrder(db);
  const [cols, triggers, config] = (await db.batch([
    db.prepare("SELECT name FROM pragma_table_info('photos')"),
    db.prepare("SELECT type, name, sql FROM sqlite_master WHERE (type = 'table' AND name IN ('changes', 'library', 'packs')) OR (type = 'trigger' AND name LIKE 'changes_%')"),
    db.prepare("SELECT key, value FROM config WHERE key IN ('changeLogEpoch', 'changeLogColumns')"),
  ])).map((r: any) => r.results || []);
  const present = new Set<string>(cols.map((r: any) => r.name));
  const cfg = new Map<string, string>(config.map((r: any) => [r.key, r.value]));
  const sql = new Map<string, string>(triggers.filter((r: any) => r.type === 'trigger').map((r: any) => [r.name, String(r.sql)]));
  const tables = new Set<string>(triggers.filter((r: any) => r.type === 'table').map((r: any) => r.name));
  const logExisted = tables.has('changes');
  // The list only grows: a column a later release logs keeps logging after a rollback.
  const stored = (cfg.get('changeLogColumns') || '').split(', ').filter(Boolean);
  const logged = [...new Set([...VISIBLE_PHOTO_COLUMNS, ...stored])].filter((c) => present.has(c)).join(', ');
  const update = `AFTER UPDATE OF ${logged} ON photos ${log('asset', 'NEW.id')}`;
  // Broken: a trigger on a table that existed, or the epoch, is gone, so
  // changes may have been missed. Not broken: a release added columns (the
  // update trigger is rebuilt) or tables (their triggers are new).
  const missing = TRIGGERS.filter(([name]) => !sql.has(name));
  const broken = !logExisted ? false
    : missing.some(([, table]) => ALWAYS.has(table) || tables.has(table)) || !sql.has('changes_photo_update') || !cfg.get('changeLogEpoch');
  const stale = !(sql.get('changes_photo_update') || '').includes(`AFTER UPDATE OF ${logged} ON photos`);
  if (broken || stale || missing.length > 0) {
    ready.delete(db);
    // One transaction. A log that existed but was broken may have missed
    // changes, so it gets a new epoch: every phone starts again rather than
    // carrying the gap. A first setup, or a rebuild for new columns, keeps the
    // epoch (and keeps any another isolate just made).
    const epochSql = broken
      ? "INSERT INTO config (key, value) VALUES ('changeLogEpoch', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
      : "INSERT OR IGNORE INTO config (key, value) VALUES ('changeLogEpoch', ?)";
    await db.batch([
      db.prepare("CREATE TABLE IF NOT EXISTS changes (rev INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL, id2 TEXT NOT NULL DEFAULT '', tag INTEGER NOT NULL DEFAULT 0)"),
      // Contract v2 (WORKER_V2 §3b): the wrapped master key, and the thumbnail packs.
      db.prepare('CREATE TABLE IF NOT EXISTS library (id INTEGER PRIMARY KEY CHECK (id = 1), kdf TEXT, masterKeyWrap TEXT, version INTEGER NOT NULL DEFAULT 0, updatedAt TEXT)'),
      db.prepare("CREATE TABLE IF NOT EXISTS packs (id TEXT PRIMARY KEY, fileId TEXT NOT NULL, messageId INTEGER NOT NULL, size INTEGER NOT NULL, entries TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'live', version INTEGER NOT NULL DEFAULT 0, createdAt TEXT NOT NULL, retiredAt TEXT)"),
      ...TRIGGERS.map(([name, , body]) => db.prepare(`CREATE TRIGGER IF NOT EXISTS ${name} ${body}`)),
      db.prepare('DROP TRIGGER IF EXISTS changes_photo_update'),
      db.prepare(`CREATE TRIGGER changes_photo_update ${update}`),
      db.prepare(epochSql).bind(crypto.randomUUID()),
      db.prepare("INSERT INTO config (key, value) VALUES ('changeLogColumns', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value").bind(logged),
    ]);
  }
  const epoch = await epochOf(db);
  if (!epoch) throw new Error('change log epoch missing after setup');
  const readCols = ASSET_READ_COLUMNS.filter((c) => present.has(c)).join(', ');
  ready.set(db, readCols);
  return { epoch, cols: readCols };
}

async function epochOf(db: any): Promise<string | null> {
  const value = (await db.prepare("SELECT value FROM config WHERE key = 'changeLogEpoch'").first())?.value;
  return typeof value === 'string' && value ? value : null;
}

// ── The cursor ──────────────────────────────────────────────────────────────
// Opaque to the phone. `r` is the log position; `k/i/j/t` the log row at `r`,
// so a database restored to an earlier point (Time Travel), which reuses
// numbers and keeps the old epoch, is caught when that row no longer matches.
// `a` is the phase-A position: [table, key1, key2] with tables 0 assets,
// 1 albums, 2 members, 3 packs (last, so an R9 cursor keeps its meaning).
interface Cursor { v: 1; e: string; r: number; k?: string; i?: string; j?: string; t?: number; a?: [number, string, string] }

const encode = (c: Cursor) => btoa(JSON.stringify(c)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
const str = (x: unknown): x is string => typeof x === 'string' && x.length <= 512;

/** Only the known fields, validated, come back out: nothing else round-trips. */
function decode(raw: string): Cursor | null {
  try {
    if (raw.length > 4096) return null;
    const c = JSON.parse(atob(raw.replace(/-/g, '+').replace(/_/g, '/')));
    if (!c || typeof c !== 'object' || c.v !== 1 || !str(c.e) || !Number.isSafeInteger(c.r) || c.r < 0) return null;
    const out: Cursor = { v: 1, e: c.e, r: c.r };
    if (c.r > 0) {
      if (!(str(c.k) && str(c.i) && str(c.j) && Number.isSafeInteger(c.t))) return null;
      Object.assign(out, { k: c.k, i: c.i, j: c.j, t: c.t });
    }
    if (c.a !== undefined) {
      if (!(Array.isArray(c.a) && c.a.length === 3 && [0, 1, 2, 3].includes(c.a[0]) && str(c.a[1]) && str(c.a[2]))) return null;
      out.a = [c.a[0], c.a[1], c.a[2]];
    }
    return out;
  } catch { return null; }
}

// ── Rows as the phone gets them ─────────────────────────────────────────────
const VISIBILITY = new Set(['timeline', 'hidden', 'archive', 'locked']);
const num = (x: unknown) => (typeof x === 'number' && Number.isFinite(x) ? x : null);

export function assetRow(p: any): Record<string, unknown> {
  const mimeType = p.mimeType || 'application/octet-stream';
  const video = !p.livePhotoVideoId && mimeType.startsWith('video/');
  const local = localTimeOf(p.dateTimeOriginal, p.fileCreatedAt);
  return {
    id: p.id,
    checksum: p.checksum || null,
    type: video ? 'VIDEO' : 'IMAGE',
    mimeType,
    fileName: p.fileName || '',
    fileSize: num(p.fileSize) ?? 0,
    width: num(p.width) ?? 0,
    height: num(p.height) ?? 0,
    durationMs: video ? durationToMs(p.duration) : null,
    takenAt: p.fileCreatedAt || p.uploadedAt || null,
    // The wall-clock time with no zone (CONTRACT_V2 §4); v1 sends it with a "Z".
    localDateTime: local ? local.localDateTime.replace(/Z$/, '') : null,
    timeZone: local?.timeZone ?? null,
    isFavorite: !!p.isFavorite,
    visibility: VISIBILITY.has(p.visibility) ? p.visibility : 'timeline',
    livePhotoVideoId: p.livePhotoVideoId || null,
    thumbhash: p.thumbhash || null,
    thumb: p.telegramThumbId ? { fileId: p.telegramThumbId, encrypted: !!p.thumbEncrypted } : null,
    preview: p.telegramPreviewId ? { fileId: p.telegramPreviewId, encrypted: !!p.previewEncrypted } : null,
    exif: {
      make: p.make || null, model: p.model || null, lensModel: p.lensModel || null,
      fNumber: num(p.fNumber), focalLength: num(p.focalLength), iso: num(p.iso),
      exposureTime: p.exposureTime || null,
      orientation: p.orientation != null ? String(p.orientation) : null,
      dateTimeOriginal: p.dateTimeOriginal || null,
      latitude: num(p.latitude), longitude: num(p.longitude),
    },
    description: p.description || null,
    city: p.city || null,
    country: p.country || null,
    // 2: the v2 format; null: v1.
    encryptionVersion: p.encryptionVersion ?? null,
    // Exactly what dc-manifest serves for this photo (R11), so the phone needs
    // no call per photo to read it.
    manifest: toAssetManifest(p),
  };
}

const packRow = (p: any) => ({
  id: p.id, fileId: p.fileId, messageId: p.messageId, size: p.size, entries: p.entries, state: p.state, version: p.version,
});

const albumRow = (a: any) => ({
  id: a.id, name: a.albumName || '', description: a.description || null,
  createdAt: a.createdAt, updatedAt: a.updatedAt,
  thumbnailAssetId: a.albumThumbnailAssetId || null,
  order: a.sortOrder === 'asc' ? 'asc' : 'desc',
});

// ── One page ────────────────────────────────────────────────────────────────
const utf8 = new TextEncoder();
class Page {
  assets: unknown[] = []; deleted: string[] = []; albums: unknown[] = []; albumsDeleted: string[] = [];
  added: string[][] = []; removed: string[][] = [];
  packs: unknown[] = []; packsDeleted: string[] = []; library: unknown = null;
  count = 0; bytes = 0;
  /** Adds an item unless the page is full; the first item always fits. */
  add(list: unknown[], item: unknown): boolean {
    const size = utf8.encode(JSON.stringify(item)).length + 1;
    if (this.count > 0 && this.bytes + size > MAX_PAGE_BYTES) return false;
    list.push(item); this.count++; this.bytes += size;
    return true;
  }
  body(cursor: Cursor, hasMore: boolean) {
    return {
      cursor: encode(cursor), hasMore, reset: false, assets: this.assets, deleted: this.deleted, albums: this.albums,
      albumsDeleted: this.albumsDeleted, albumAssets: { added: this.added, removed: this.removed },
      packs: this.packs, packsDeleted: this.packsDeleted, library: this.library,
    };
  }
}

const RESET = {
  cursor: null, hasMore: false, reset: true, assets: [], deleted: [], albums: [], albumsDeleted: [],
  albumAssets: { added: [], removed: [] }, packs: [], packsDeleted: [], library: null,
};

type Anchor = Pick<Cursor, 'r' | 'k' | 'i' | 'j' | 't'>;
const anchorOf = (row: any): Anchor => ({ r: row.rev, k: row.kind, i: row.id, j: row.id2, t: row.tag });

async function logEnd(db: any): Promise<Anchor> {
  const top = await db.prepare('SELECT rev, kind, id, id2, tag FROM changes ORDER BY rev DESC LIMIT 1').first();
  return top ? anchorOf(top) : { r: 0 };
}

async function changes(env: Env, uid: string, url: URL, setup: { epoch: string; cols: string }): Promise<Response> {
  const db: any = env.DB!; // as elsewhere: rows are read by column name
  const { epoch, cols } = setup;
  const n = Number(url.searchParams.get('limit'));
  const limit = Number.isInteger(n) && n >= 1 && n <= MAX_PAGE_ROWS ? n : MAX_PAGE_ROWS;
  const raw = url.searchParams.get('cursor');

  let c: Cursor;
  if (raw) {
    const d = decode(raw);
    if (!d || d.e !== epoch) return json(RESET);
    if (d.r > 0) {
      const at = await db.prepare('SELECT kind, id, id2, tag FROM changes WHERE rev = ?').bind(d.r).first();
      if (!at || at.kind !== d.k || at.id !== d.i || at.id2 !== d.j || at.tag !== d.t) return json(RESET);
    }
    c = d;
  } else {
    c = { v: 1, e: epoch, ...(await logEnd(db)), a: [0, '', ''] };
  }

  const page = new Page();
  // Rows to read next: a few at first, then as many as the page's remaining
  // bytes hold at the size its rows have had, never more than ROW_SLICE.
  const slice = (cap: number) => {
    if (page.count === 0) return Math.min(cap, FIRST_SLICE);
    const per = Math.max(1, page.bytes / page.count);
    return Math.max(1, Math.min(cap, ROW_SLICE, Math.floor((MAX_PAGE_BYTES - page.bytes) / per) + 1));
  };
  if (c.a) {
    let [table, key1, key2] = c.a;
    let budget = limit;
    while (table < 4) {
      // Photo rows carry their part lists: read them a slice at a time.
      const n = table === 0 ? slice(budget) : budget;
      const rows = (table === 0
        ? await db.prepare(phaseAAssetsSql(cols)).bind(uid, key1, n + 1).all()
        : table === 1
          ? await db.prepare(PHASE_A_ALBUMS_SQL).bind(key1, n + 1).all()
          : table === 2
            ? await db.prepare(PHASE_A_MEMBERS_SQL).bind(key1, key2, n + 1).all()
            : await db.prepare(PHASE_A_PACKS_SQL).bind(key1, n + 1).all()).results || [];
      let taken = 0;
      let full = false;
      for (const row of rows.slice(0, n)) {
        const ok = table === 0
          ? (row.isTrashed ? page.add(page.deleted, row.id) : page.add(page.assets, assetRow(row)))
          : table === 1 ? page.add(page.albums, albumRow(row))
            : table === 2 ? page.add(page.added, [row.albumId, row.assetId]) : page.add(page.packs, packRow(row));
        if (!ok) { full = true; break; }
        taken++;
        [key1, key2] = table === 2 ? [row.albumId, row.assetId] : [row.id, ''];
      }
      budget -= taken;
      // The page is full, or this table has more and the page has no room left:
      // stop here and carry on from the last row sent.
      if (full || (rows.length > n && budget === 0)) return json(page.body({ ...c, a: [table, key1, key2] }, true));
      if (rows.length > n) continue; // the next slice of the same table
      table++; key1 = ''; key2 = '';
      if (budget === 0 && table < 4) return json(page.body({ ...c, a: [table, '', ''] }, true));
    }
    // Phase A is done: the library row rides on this page; phase B starts after R0.
    const lib = await db.prepare('SELECT kdf, masterKeyWrap, version FROM library WHERE id = 1').first();
    if (lib && (lib.kdf || lib.masterKeyWrap)) {
      const item = { kdf: lib.kdf ?? null, masterKeyWrap: lib.masterKeyWrap ?? null, version: lib.version };
      if (page.add([], item)) page.library = item;
    }
    const { a: _done, ...b } = c;
    c = b;
    if (page.count > 0) return json(page.body(c, (await logEnd(db)).r > c.r));
    // Nothing sent yet: go straight on, so no page says "more" with nothing in it.
  }

  // Each entity once per page, in its current state, in log order; the window
  // that sent it, because a later window may hold a newer change to it.
  const sentIn = new Map<string, number>();
  for (let round = 0; round < MAX_ROUNDS; round++) {
    // A window of at most ROW_SLICE log rows, so its photo rows (with their part
    // lists) come a slice at a time; more windows fill the page.
    const n = slice(limit - page.count);
    const rows = (await db.prepare(LOG_SQL).bind(c.r, n + 1).all()).results || [];
    const window = rows.slice(0, n);
    if (window.length === 0) return json(page.body(c, false));
    const lo = c.r, hi = window[window.length - 1].rev;
    const kinds = new Set(window.map((r: any) => r.kind));
    // Only the tables this window touches.
    const none = { results: [] };
    const [assets, albums, members, packs, library] = await Promise.all([
      kinds.has('asset') ? db.prepare(logAssetsSql(cols)).bind(lo, hi).all() : none,
      kinds.has('album') ? db.prepare(LOG_ALBUMS_SQL).bind(lo, hi).all() : none,
      kinds.has('member') ? db.prepare(LOG_MEMBERS_SQL).bind(lo, hi).all() : none,
      kinds.has('pack') ? db.prepare(LOG_PACKS_SQL).bind(lo, hi).all() : none,
      kinds.has('library') ? db.prepare('SELECT kdf, masterKeyWrap, version FROM library WHERE id = 1').all() : none,
    ]);
    const packById = new Map<string, any>((packs.results || []).map((p: any) => [p.id, p]));
    const libraryNow: any = (library.results || [])[0] ?? null;
    const assetById = new Map<string, any>((assets.results || []).map((p: any) => [p.id, p]));
    const albumById = new Map<string, any>((albums.results || []).map((a: any) => [a.id, a]));
    const memberSet = new Set((members.results || []).map((m: any) => `${m.albumId}\n${m.assetId}`));

    let full = false;
    for (const row of window) {
      const key = `${row.kind}\n${row.id}\n${row.id2}`;
      const earlier = sentIn.get(key);
      // Sent by an earlier window of this page, from a read made before this
      // row was logged: end the page here, so the next one sends its new state.
      // (Twice on one page would also break phones that apply each list in turn.)
      if (earlier !== undefined && earlier < round) { full = true; break; }
      if (earlier === undefined) {
        let ok = true;
        if (row.kind === 'asset') {
          const p = assetById.get(row.id);
          // Another owner's row is neither sent nor reported (one owner per library).
          if (!p || p.ownerId === uid) {
            ok = p && !p.isTrashed ? page.add(page.assets, assetRow(p)) : page.add(page.deleted, row.id);
          }
        } else if (row.kind === 'album') {
          const a = albumById.get(row.id);
          ok = a ? page.add(page.albums, albumRow(a)) : page.add(page.albumsDeleted, row.id);
        } else if (row.kind === 'member') {
          ok = page.add(memberSet.has(`${row.id}\n${row.id2}`) ? page.added : page.removed, [row.id, row.id2]);
        } else if (row.kind === 'pack') {
          const p = packById.get(row.id);
          ok = p ? page.add(page.packs, packRow(p)) : page.add(page.packsDeleted, row.id);
        } else if (libraryNow) {
          const item = { kdf: libraryNow.kdf ?? null, masterKeyWrap: libraryNow.masterKeyWrap ?? null, version: libraryNow.version };
          ok = page.add([], item);
          if (ok) page.library = item;
        }
        if (!ok) { full = true; break; }
        sentIn.set(key, round);
      }
      c = { ...c, ...anchorOf(row) };
    }
    const more = full || rows.length > n;
    if (!more) return json(page.body(c, false));
    if (full || page.count >= limit) return json(page.body(c, true));
  }
  return json(page.body(c, true));
}

export async function handleV2(request: Request, env: Env, path: string, url: URL): Promise<Response> {
  const session = await requireAuth(request, env);
  const route = `${request.method} ${path}`;
  if (route === 'GET /api/v2/capabilities') return json({ changes: 1, library: 1, assets: 1, packs: 1 });
  const known = ['GET /api/v2/changes', 'GET /api/v2/library', 'PUT /api/v2/library', 'POST /api/v2/assets'];
  if (!known.includes(route)) return json({ message: 'Not found' }, 404);
  if (!env.DB) return json({ message: 'Needs the worker database' }, 501);
  const db: any = env.DB;
  // Every v2 route needs the log, its triggers and the v2 tables first.
  const setup = await ensureChangeLog(db);
  if (route === 'GET /api/v2/changes') return changes(env, session.uid, url, setup);
  if (route === 'GET /api/v2/library') return getLibrary(db);
  if (route === 'PUT /api/v2/library') return putLibrary(request, db);
  return postAssets(request, db, session.uid);
}
