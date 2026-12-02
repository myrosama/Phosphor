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

/** Columns no phone shows or stores: changing them logs nothing. Every other
 *  photo column logs, so a column added later is sent to phones by default. */
export const BOOKKEEPING_PHOTO_COLUMNS: ReadonlySet<string> = new Set([
  'exifChecked', 'checksumChecked', 'heicThumbChecked', 'purgedAt',
]);
export const VISIBLE_PHOTO_COLUMNS: readonly string[] = [...PHOTO_COLUMNS]
  .filter((c) => c !== 'id' && c !== 'ownerId' && !BOOKKEEPING_PHOTO_COLUMNS.has(c));

/** What assetRow reads. Never `*`: a video's part lists are kilobytes a row,
 *  and the page's CPU budget goes on parsing what D1 sends, not on what we keep. */
const ASSET_READ_COLUMNS = [
  'id', 'ownerId', 'isTrashed', 'checksum', 'mimeType', 'fileName', 'fileSize', 'width', 'height',
  'duration', 'fileCreatedAt', 'uploadedAt', 'dateTimeOriginal', 'isFavorite', 'visibility',
  'livePhotoVideoId', 'thumbhash', 'telegramThumbId', 'thumbEncrypted', 'telegramPreviewId',
  'previewEncrypted', 'make', 'model', 'lensModel', 'fNumber', 'focalLength', 'iso', 'exposureTime',
  'orientation', 'latitude', 'longitude', 'description', 'city', 'country',
];

const MAX_PAGE_ROWS = 500;
// The free plan allows 10 ms of CPU a request; JSON size is what costs it (test 15).
const MAX_PAGE_BYTES = 256 * 1024;
// A page of only rows it can't send (another owner's) moves on this many times
// before answering; such rows don't exist in a library with one owner.
const MAX_ROUNDS = 8;

// `+ownerId`: without the plus, SQLite seeks the owner indexes and reads the
// whole table for every page (30,002 rows instead of 501, test 18).
export const phaseAAssetsSql = (cols: string) => `SELECT ${cols} FROM photos WHERE +ownerId = ? AND id > ? ORDER BY id LIMIT ?`;
const PHASE_A_ALBUMS_SQL = 'SELECT * FROM albums WHERE id > ? ORDER BY id LIMIT ?';
const PHASE_A_MEMBERS_SQL = 'SELECT albumId, assetId FROM album_assets WHERE (albumId, assetId) > (?, ?) ORDER BY albumId, assetId LIMIT ?';
// Kinds this release knows; a later release's kinds are skipped, not stalled on.
const LOG_SQL = "SELECT rev, kind, id, id2, tag FROM changes WHERE rev > ? AND kind IN ('asset', 'album', 'member') ORDER BY rev LIMIT ?";
// Each row once however often it was logged in the window, looked up by its primary key.
const logAssetsSql = (cols: string) => `SELECT ${cols} FROM photos
  WHERE id IN (SELECT id FROM changes WHERE kind = 'asset' AND rev > ? AND rev <= ?)`;
const LOG_ALBUMS_SQL = `SELECT * FROM albums
  WHERE id IN (SELECT id FROM changes WHERE kind = 'album' AND rev > ? AND rev <= ?)`;
const LOG_MEMBERS_SQL = `SELECT DISTINCT c.id AS albumId, c.id2 AS assetId FROM changes c
  JOIN album_assets m ON m.albumId = c.id AND m.assetId = c.id2
  WHERE c.kind = 'member' AND c.rev > ? AND c.rev <= ?`;

// Every log row gets a random tag: a database restored to an earlier point
// reuses rev numbers, and the tag is what tells the new row at a rev from the old.
const log = (kind: string, id: string, id2 = "''") =>
  `BEGIN INSERT INTO changes (kind, id, id2, tag) VALUES ('${kind}', ${id}, ${id2}, abs(random() % 1000000007)); END`;
const TRIGGERS: Array<[string, string]> = [
  ['changes_photo_insert', `AFTER INSERT ON photos ${log('asset', 'NEW.id')}`],
  ['changes_photo_delete', `AFTER DELETE ON photos ${log('asset', 'OLD.id')}`],
  ['changes_album_insert', `AFTER INSERT ON albums ${log('album', 'NEW.id')}`],
  ['changes_album_update', `AFTER UPDATE ON albums ${log('album', 'NEW.id')}`],
  ['changes_album_delete', `AFTER DELETE ON albums ${log('album', 'OLD.id')}`],
  ['changes_member_insert', `AFTER INSERT ON album_assets ${log('member', 'NEW.albumId', 'NEW.assetId')}`],
  ['changes_member_delete', `AFTER DELETE ON album_assets ${log('member', 'OLD.albumId', 'OLD.assetId')}`],
];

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
    db.prepare("SELECT type, name, sql FROM sqlite_master WHERE name = 'changes' OR (type = 'trigger' AND name LIKE 'changes_%')"),
    db.prepare("SELECT key, value FROM config WHERE key IN ('changeLogEpoch', 'changeLogColumns')"),
  ])).map((r: any) => r.results || []);
  const present = new Set<string>(cols.map((r: any) => r.name));
  const cfg = new Map<string, string>(config.map((r: any) => [r.key, r.value]));
  const sql = new Map<string, string>(triggers.filter((r: any) => r.type === 'trigger').map((r: any) => [r.name, String(r.sql)]));
  const logExisted = triggers.some((r: any) => r.type === 'table');
  // The list only grows: a column a later release logs keeps logging after a rollback.
  const stored = (cfg.get('changeLogColumns') || '').split(', ').filter(Boolean);
  const logged = [...new Set([...VISIBLE_PHOTO_COLUMNS, ...stored])].filter((c) => present.has(c)).join(', ');
  const update = `AFTER UPDATE OF ${logged} ON photos ${log('asset', 'NEW.id')}`;
  // Broken: a trigger or the epoch is gone, so changes may have been missed.
  // Only stale: a release added columns, so the update trigger is rebuilt.
  const broken = !TRIGGERS.every(([name]) => sql.has(name)) || !sql.has('changes_photo_update') || !cfg.get('changeLogEpoch');
  const stale = !(sql.get('changes_photo_update') || '').includes(`AFTER UPDATE OF ${logged} ON photos`);
  if (broken || stale) {
    ready.delete(db);
    // One transaction. A log that existed but was broken may have missed
    // changes, so it gets a new epoch: every phone starts again rather than
    // carrying the gap. A first setup, or a rebuild for new columns, keeps the
    // epoch (and keeps any another isolate just made).
    const epochSql = logExisted && broken
      ? "INSERT INTO config (key, value) VALUES ('changeLogEpoch', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
      : "INSERT OR IGNORE INTO config (key, value) VALUES ('changeLogEpoch', ?)";
    await db.batch([
      db.prepare("CREATE TABLE IF NOT EXISTS changes (rev INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL, id2 TEXT NOT NULL DEFAULT '', tag INTEGER NOT NULL DEFAULT 0)"),
      ...TRIGGERS.map(([name, body]) => db.prepare(`CREATE TRIGGER IF NOT EXISTS ${name} ${body}`)),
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
// 1 albums, 2 members.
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
      if (!(Array.isArray(c.a) && c.a.length === 3 && [0, 1, 2].includes(c.a[0]) && str(c.a[1]) && str(c.a[2]))) return null;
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
  };
}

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
    };
  }
}

const RESET = {
  cursor: null, hasMore: false, reset: true, assets: [], deleted: [], albums: [], albumsDeleted: [],
  albumAssets: { added: [], removed: [] },
};

type Anchor = Pick<Cursor, 'r' | 'k' | 'i' | 'j' | 't'>;
const anchorOf = (row: any): Anchor => ({ r: row.rev, k: row.kind, i: row.id, j: row.id2, t: row.tag });

async function logEnd(db: any): Promise<Anchor> {
  const top = await db.prepare('SELECT rev, kind, id, id2, tag FROM changes ORDER BY rev DESC LIMIT 1').first();
  return top ? anchorOf(top) : { r: 0 };
}

async function changes(env: Env, uid: string, url: URL): Promise<Response> {
  const db: any = env.DB!; // as elsewhere: rows are read by column name
  const { epoch, cols } = await ensureChangeLog(db);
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
  if (c.a) {
    let [table, key1, key2] = c.a;
    let budget = limit;
    while (table < 3) {
      const rows = (table === 0
        ? await db.prepare(phaseAAssetsSql(cols)).bind(uid, key1, budget + 1).all()
        : table === 1
          ? await db.prepare(PHASE_A_ALBUMS_SQL).bind(key1, budget + 1).all()
          : await db.prepare(PHASE_A_MEMBERS_SQL).bind(key1, key2, budget + 1).all()).results || [];
      let taken = 0;
      for (const row of rows.slice(0, budget)) {
        const ok = table === 0
          ? (row.isTrashed ? page.add(page.deleted, row.id) : page.add(page.assets, assetRow(row)))
          : table === 1 ? page.add(page.albums, albumRow(row)) : page.add(page.added, [row.albumId, row.assetId]);
        if (!ok) break;
        taken++;
        [key1, key2] = table === 2 ? [row.albumId, row.assetId] : [row.id, ''];
      }
      if (taken < rows.length) {
        // This table has more: stop here and carry on from the last row sent.
        return json(page.body({ ...c, a: [table, key1, key2] }, true));
      }
      table++; key1 = ''; key2 = '';
      budget -= taken;
      if (budget === 0 && table < 3) return json(page.body({ ...c, a: [table, '', ''] }, true));
    }
    // Phase A is done; phase B starts after R0.
    const { a: _done, ...b } = c;
    c = b;
    if (page.count > 0) return json(page.body(c, (await logEnd(db)).r > c.r));
    // Nothing sent yet: go straight on, so no page says "more" with nothing in it.
  }

  for (let round = 0; round < MAX_ROUNDS; round++) {
    const rows = (await db.prepare(LOG_SQL).bind(c.r, limit + 1).all()).results || [];
    const window = rows.slice(0, limit);
    if (window.length === 0) return json(page.body(c, false));
    const lo = c.r, hi = window[window.length - 1].rev;
    const kinds = new Set(window.map((r: any) => r.kind));
    // Only the tables this window touches.
    const [assets, albums, members] = await Promise.all([
      kinds.has('asset') ? db.prepare(logAssetsSql(cols)).bind(lo, hi).all() : { results: [] },
      kinds.has('album') ? db.prepare(LOG_ALBUMS_SQL).bind(lo, hi).all() : { results: [] },
      kinds.has('member') ? db.prepare(LOG_MEMBERS_SQL).bind(lo, hi).all() : { results: [] },
    ]);
    const assetById = new Map<string, any>((assets.results || []).map((p: any) => [p.id, p]));
    const albumById = new Map<string, any>((albums.results || []).map((a: any) => [a.id, a]));
    const memberSet = new Set((members.results || []).map((m: any) => `${m.albumId}\n${m.assetId}`));

    // Each entity once per page, in its current state, in log order.
    const sent = new Set<string>();
    let full = false;
    for (const row of window) {
      const key = `${row.kind}\n${row.id}\n${row.id2}`;
      if (!sent.has(key)) {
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
        } else {
          ok = page.add(memberSet.has(`${row.id}\n${row.id2}`) ? page.added : page.removed, [row.id, row.id2]);
        }
        if (!ok) { full = true; break; }
        sent.add(key);
      }
      c = { ...c, ...anchorOf(row) };
    }
    const more = full || rows.length > limit;
    if (page.count > 0 || !more) return json(page.body(c, more));
  }
  return json(page.body(c, true));
}

export async function handleV2(request: Request, env: Env, path: string, url: URL): Promise<Response> {
  const session = await requireAuth(request, env);
  if (request.method !== 'GET') return json({ message: 'Not found' }, 404);
  if (path === '/api/v2/capabilities') return json({ changes: 1 });
  if (path === '/api/v2/changes') {
    if (!env.DB) return json({ message: 'Needs the worker database' }, 501);
    return changes(env, session.uid, url);
  }
  return json({ message: 'Not found' }, 404);
}
