// GET /api/v2/changes: the native apps' sync (contract v2, WORKER_V2 §3).
// A phone keeps its own index and asks only for what changed. Everything here
// is what a phone would notice: a photo that never arrives, one that arrives
// twice in a way it can't apply, a change it misses, or a sync that never ends.
import { describe, it, expect } from 'vitest';
import { handleV2, VISIBLE_PHOTO_COLUMNS, BOOKKEEPING_PHOTO_COLUMNS, phaseAAssetsSql, __forgetSetup } from './changes';
import { D1Adapter, PHOTO_COLUMNS } from './d1-adapter';
import { sqliteD1 } from './test-d1';
import { testSessionToken, testAuthEnv } from './test-session';
// @ts-ignore TS6059: outside rootDir on purpose; vitest resolves it fine.
import { MIGRATION_SQL } from '../../../packages/schema/schema.mjs';

const T = '2026-01-01T00:00:00.000Z';

async function library(n = 3) {
  const DB = sqliteD1(MIGRATION_SQL);
  const a = new D1Adapter(DB);
  for (let i = 1; i <= n; i++) {
    await a.savePhoto({ id: `p${i}`, ownerId: 'u1', fileName: `IMG_${i}.HEIC`, fileSize: 10, mimeType: 'image/heic', fileCreatedAt: T, uploadedAt: T });
  }
  return { DB, a };
}

async function get(DB: any, query = '') {
  const req = new Request(`https://worker.test/api/v2/changes${query}`, {
    headers: { Authorization: `Bearer ${await testSessionToken()}` },
  });
  const res = await handleV2(req, testAuthEnv({ DB }) as any, '/api/v2/changes', new URL(req.url));
  return { status: res.status, body: (await res.json()) as any };
}

/** Pages until hasMore is false; every page is checked for the "no rows but more" bug. */
async function drain(DB: any, cursor?: string, limit = 500) {
  const all = { assets: [] as any[], deleted: [] as string[], albums: [] as any[], albumsDeleted: [] as string[], added: [] as string[][], removed: [] as string[][], pages: 0 };
  for (let guard = 0; guard < 200; guard++) {
    const q = `?limit=${limit}` + (cursor ? `&cursor=${encodeURIComponent(cursor)}` : '');
    const { status, body } = await get(DB, q);
    expect(status).toBe(200);
    expect(body.reset).toBe(false);
    const items = body.assets.length + body.deleted.length + body.albums.length + body.albumsDeleted.length
      + body.albumAssets.added.length + body.albumAssets.removed.length
      + (body.packs?.length ?? 0) + (body.packsDeleted?.length ?? 0) + (body.library ? 1 : 0);
    if (body.hasMore) expect(items, 'a page that says more must carry rows').toBeGreaterThan(0);
    all.assets.push(...body.assets); all.deleted.push(...body.deleted);
    all.albums.push(...body.albums); all.albumsDeleted.push(...body.albumsDeleted);
    all.added.push(...body.albumAssets.added); all.removed.push(...body.albumAssets.removed);
    all.pages++;
    cursor = body.cursor;
    expect(typeof cursor).toBe('string');
    if (!body.hasMore) return { ...all, cursor: cursor! };
  }
  throw new Error('the sync never finished');
}

describe('first sync', () => {
  it('delivers every photo, album and album membership once, across small pages', async () => {
    const { DB, a } = await library(5);
    await a.saveAlbum({ id: 'A1', albumName: 'Trip', createdAt: T, updatedAt: T });
    await a.addAssetToAlbum('A1', 'p2');
    await a.addAssetToAlbum('A1', 'p4');
    const s = await drain(DB, undefined, 2);
    expect(s.assets.map((x) => x.id).sort()).toEqual(['p1', 'p2', 'p3', 'p4', 'p5']);
    expect(s.albums.map((x) => x.id)).toEqual(['A1']);
    expect(s.added.sort()).toEqual([['A1', 'p2'], ['A1', 'p4']]);
    expect(s.pages).toBeGreaterThan(3);
  });

  it('an empty library finishes in one page', async () => {
    const s = await drain(sqliteD1(MIGRATION_SQL));
    expect(s.pages).toBe(1);
    expect(s.assets).toEqual([]);
  });

  it('leaves out another owner\'s rows and reports trashed ones as deleted', async () => {
    const { DB, a } = await library(2);
    await a.savePhoto({ id: 'theirs', ownerId: 'u2', fileName: 'x', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T });
    await a.updatePhoto('p2', { isTrashed: 1 });
    const s = await drain(DB);
    expect(s.assets.map((x) => x.id)).toEqual(['p1']);
    expect(s.deleted).toEqual(['p2']);
  });

  it('a change made while the first sync is under way is not lost', async () => {
    const { DB, a } = await library(4);
    // First page of one row, then an edit to a row already read and a new upload.
    const first = await get(DB, '?limit=1');
    expect(first.body.hasMore).toBe(true);
    await a.updatePhoto('p1', { isFavorite: 1 });
    await a.savePhoto({ id: 'p0', ownerId: 'u1', fileName: 'new', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T });
    const rest = await drain(DB, first.body.cursor);
    const seen = new Map([...first.body.assets, ...rest.assets].map((x: any) => [x.id, x]));
    expect([...seen.keys()].sort()).toEqual(['p0', 'p1', 'p2', 'p3', 'p4']);
    expect(seen.get('p1').isFavorite).toBe(true);
  });
});

describe('after the first sync', () => {
  async function synced() {
    const lib = await library(3);
    await lib.a.saveAlbum({ id: 'A1', albumName: 'Trip', createdAt: T, updatedAt: T });
    await lib.a.addAssetToAlbum('A1', 'p1');
    const s = await drain(lib.DB);
    return { ...lib, cursor: s.cursor };
  }

  it('nothing changed: one short page, nothing in it', async () => {
    const { DB, cursor } = await synced();
    const { body } = await get(DB, `?cursor=${encodeURIComponent(cursor)}`);
    expect(body.hasMore).toBe(false);
    expect(body.assets).toEqual([]);
    expect(body.deleted).toEqual([]);
  });

  it('returns what today\'s website and app routes change: upload, favourite, trash, purge, albums', async () => {
    const { DB, a, cursor } = await synced();
    await a.savePhoto({ id: 'p9', ownerId: 'u1', fileName: 'new.jpg', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T });
    await a.updatePhoto('p2', { isFavorite: 1 });
    await a.updatePhoto('p3', { isTrashed: 1 });
    await DB.prepare('DELETE FROM photos WHERE id = ?').bind('p1').run(); // the tombstone purge
    await a.saveAlbum({ id: 'A2', albumName: 'New', createdAt: T, updatedAt: T });
    await a.addAssetToAlbum('A2', 'p2');
    await a.deleteAlbum('A1');
    const s = await drain(DB, cursor);
    expect(s.assets.map((x) => x.id).sort()).toEqual(['p2', 'p9']);
    expect(s.assets.find((x) => x.id === 'p2').isFavorite).toBe(true);
    expect(s.deleted.sort()).toEqual(['p1', 'p3']);
    expect(s.albums.map((x) => x.id)).toEqual(['A2']);
    expect(s.albumsDeleted).toEqual(['A1']);
    expect(s.added).toEqual([['A2', 'p2']]);
    expect(s.removed).toEqual([['A1', 'p1']]);
  });

  it('bookkeeping the phone never sees does not wake every phone', async () => {
    const { DB, a, cursor } = await synced();
    await a.updatePhoto('p2', { exifChecked: 1, checksumChecked: 1 });
    const { body } = await get(DB, `?cursor=${encodeURIComponent(cursor)}`);
    expect(body.assets).toEqual([]);
  });

  it('a library that changes many times pages to the end and reports each photo\'s latest state', async () => {
    const { DB, a, cursor } = await synced();
    for (let i = 0; i < 7; i++) await a.updatePhoto('p2', { description: `v${i}` });
    const s = await drain(DB, cursor, 2);
    const last = s.assets.filter((x) => x.id === 'p2').at(-1);
    expect(last.description).toBe('v6');
  });

  it('a page stops near 256 KB however large the rows are', async () => {
    const { DB, a, cursor } = await synced();
    const big = 'x'.repeat(20_000);
    for (let i = 0; i < 30; i++) {
      await a.savePhoto({ id: `big${i}`, ownerId: 'u1', fileName: 'b', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T, description: big });
    }
    const { body } = await get(DB, `?cursor=${encodeURIComponent(cursor)}`);
    expect(body.hasMore).toBe(true);
    expect(JSON.stringify(body).length).toBeLessThan(300_000);
    const s = await drain(DB, cursor);
    expect(s.assets.length).toBe(30);
  });
});

describe('cursors the worker cannot continue from', () => {
  it.each([
    ['garbage', 'not-a-cursor'],
    ['another library', Buffer.from(JSON.stringify({ v: 1, e: 'someone-else', r: 0 })).toString('base64url')],
    ['ahead of the library', null],
  ])('%s: answers reset, never an error', async (_name, raw) => {
    const { DB } = await library(1);
    const { body: first } = await get(DB);
    const own = JSON.parse(Buffer.from(first.cursor, 'base64url').toString());
    const cursor = raw ?? Buffer.from(JSON.stringify({ ...own, r: 999_999 })).toString('base64url');
    const { status, body } = await get(DB, `?cursor=${encodeURIComponent(cursor)}`);
    expect(status).toBe(200);
    expect(body.reset).toBe(true);
    expect(body.hasMore).toBe(false);
  });
});

describe('AssetRow', () => {
  it('carries what the grid and viewer need without another request', async () => {
    const DB = sqliteD1(MIGRATION_SQL);
    const a = new D1Adapter(DB);
    await a.savePhoto({
      id: 'v', ownerId: 'u1', fileName: 'clip.mov', fileSize: 99, mimeType: 'video/quicktime', fileCreatedAt: T, uploadedAt: T,
      duration: '0:00:12.500000', telegramThumbId: 'TH', thumbEncrypted: 1, isFavorite: 1, checksum: 'c1', thumbhash: 'h',
    } as any);
    await a.savePhoto({
      id: 's', ownerId: 'u1', fileName: 'live.heic', fileSize: 9, mimeType: 'image/heic', fileCreatedAt: T, uploadedAt: T,
      livePhotoVideoId: 'v', duration: '0:00:02.000000', make: 'Apple', dateTimeOriginal: '2026-01-01T05:00:00+05:00',
    } as any);
    const { body } = await get(DB);
    const v = body.assets.find((x: any) => x.id === 'v');
    const s = body.assets.find((x: any) => x.id === 's');
    expect(v).toMatchObject({ type: 'VIDEO', durationMs: 12500, isFavorite: true, width: 0, height: 0, checksum: 'c1', thumbhash: 'h', thumb: { fileId: 'TH', encrypted: true }, preview: null, takenAt: T });
    expect(s).toMatchObject({ type: 'IMAGE', durationMs: null, livePhotoVideoId: 'v', isFavorite: false, visibility: 'timeline', thumb: null });
    expect(s.exif.make).toBe('Apple');
    expect(s.localDateTime).toBe('2026-01-01T05:00:00.000'); // no zone (CONTRACT_V2 §4)
    expect(s.timeZone).toBe('UTC+5');
    // Telegram parts stay behind dc-manifest.
    expect(JSON.stringify(body)).not.toContain('telegramChunks');
  });
});

describe('storage', () => {
  it('every column a photo row can have is one the worker knows, so a change to it logs', async () => {
    const { DB } = await library(1);
    await get(DB); // runs the self-healing ALTERs too
    const known = new Set([...PHOTO_COLUMNS]);
    const unknown = DB.rows("SELECT name FROM pragma_table_info('photos')").map((r: any) => r.name).filter((c: string) => !known.has(c));
    expect(unknown, 'add it to PHOTO_COLUMNS (d1-adapter.ts)').toEqual([]);
    for (const c of BOOKKEEPING_PHOTO_COLUMNS) expect(VISIBLE_PHOTO_COLUMNS).not.toContain(c);
  });

  it('a first-sync page reads by the primary key, not the owner index (30,000 rows read instead of 500)', async () => {
    const { DB } = await library(1);
    await get(DB); // creates the log and the runtime indexes
    await DB.prepare('CREATE INDEX IF NOT EXISTS idx_photos_dedup ON photos(ownerId, deviceAssetId, deviceId)').run();
    await DB.prepare('CREATE INDEX IF NOT EXISTS idx_photos_checksum ON photos(ownerId, checksum)').run();
    const plan = DB.rows(`EXPLAIN QUERY PLAN ${phaseAAssetsSql('id, fileName')}`, 'u1', '', 10).map((r: any) => r.detail).join(' | ');
    expect(plan).not.toMatch(/idx_photos_(dedup|checksum)/);
    expect(plan).not.toMatch(/TEMP B-TREE/);
  });

  it('a library with no worker database says so', async () => {
    const req = new Request('https://worker.test/api/v2/changes', { headers: { Authorization: `Bearer ${await testSessionToken()}` } });
    const res = await handleV2(req, testAuthEnv({}) as any, '/api/v2/changes', new URL(req.url));
    expect(res.status).toBe(501);
  });

  it('capabilities name the sync', async () => {
    const req = new Request('https://worker.test/api/v2/capabilities', { headers: { Authorization: `Bearer ${await testSessionToken()}` } });
    const res = await handleV2(req, testAuthEnv({ DB: sqliteD1(MIGRATION_SQL) }) as any, '/api/v2/capabilities', new URL(req.url));
    expect(await res.json()).toMatchObject({ changes: 1 });
  });

  it('refuses a request without a session', async () => {
    const req = new Request('https://worker.test/api/v2/changes');
    await expect(handleV2(req, testAuthEnv({ DB: sqliteD1(MIGRATION_SQL) }) as any, '/api/v2/changes', new URL(req.url)))
      .rejects.toBeTruthy();
  });
});

describe('review findings (Gate 3)', () => {
  it('a first sync that ends exactly on a page boundary never answers "more" with nothing', async () => {
    const { DB, a } = await library(2);
    const first = await get(DB, '?limit=2');
    expect(first.body.assets).toHaveLength(2);
    await a.updatePhoto('p1', { isFavorite: 1 }); // the phone keeps using the library meanwhile
    const rest = await drain(DB, first.body.cursor, 2); // drain fails on any empty "more" page
    expect(rest.assets.map((x: any) => x.id)).toEqual(['p1']);
  });

  it('after the database is restored to an earlier point, an old cursor starts again even if the same photo changes', async () => {
    const { DB, a } = await library(2);
    const s = await drain(DB);
    await a.updatePhoto('p1', { description: 'x' });
    const after = await drain(DB, s.cursor);
    // A restore to before that edit, then the same edit again: same rev, same photo.
    DB.rows('DELETE FROM changes WHERE rev = (SELECT MAX(rev) FROM changes)');
    await a.updatePhoto('p1', { description: 'x' });
    const { body } = await get(DB, `?cursor=${encodeURIComponent(after.cursor)}`);
    expect(body.reset).toBe(true);
  });

  it('a rev taken by a different row also starts again', async () => {
    const { DB, a } = await library(2);
    const first = await drain(DB);
    await a.updatePhoto('p1', { description: 'x' });
    const s = await drain(DB, first.cursor); // anchored to p1's log row
    DB.rows('DELETE FROM changes WHERE rev = (SELECT MAX(rev) FROM changes)');
    await a.updatePhoto('p2', { description: 'y' });
    expect((await get(DB, `?cursor=${encodeURIComponent(s.cursor)}`)).body.reset).toBe(true);
  });

  it('an album renamed after the first sync comes again', async () => {
    const { DB, a } = await library(1);
    await a.saveAlbum({ id: 'A1', albumName: 'Trip', createdAt: T, updatedAt: T });
    const s = await drain(DB);
    await a.saveAlbum({ id: 'A1', albumName: 'Trip 2026', createdAt: T, updatedAt: T });
    const next = await drain(DB, s.cursor);
    expect(next.albums.map((x: any) => x.name)).toEqual(['Trip 2026']);
  });

  it('a lost trigger is put back, and phones start again rather than miss what happened meanwhile', async () => {
    const { DB, a } = await library(2);
    const s = await drain(DB);
    DB.rows('DROP TRIGGER changes_photo_update');
    await a.updatePhoto('p1', { isFavorite: 1 }); // not logged: the trigger is gone
    __forgetSetup(DB); // a new isolate
    const { body } = await get(DB, `?cursor=${encodeURIComponent(s.cursor)}`);
    expect(body.reset).toBe(true);
    const again = await drain(DB);
    expect(again.assets.find((x: any) => x.id === 'p1').isFavorite).toBe(true);
    await a.updatePhoto('p2', { isFavorite: 1 });
    expect((await drain(DB, again.cursor)).assets.map((x: any) => x.id)).toEqual(['p2']);
  });

  it('a lost epoch is replaced in the same call, never an error', async () => {
    const { DB } = await library(1);
    const s = await drain(DB);
    DB.rows("DELETE FROM config WHERE key = 'changeLogEpoch'");
    const { status, body } = await get(DB, `?cursor=${encodeURIComponent(s.cursor)}`);
    expect(status).toBe(200);
    expect(body.reset).toBe(true);
  });

  it('a release that only adds a column keeps every phone\'s cursor', async () => {
    const { DB, a } = await library(1);
    const s = await drain(DB);
    DB.rows('DROP TRIGGER changes_photo_update');
    DB.rows("CREATE TRIGGER changes_photo_update AFTER UPDATE OF fileName ON photos BEGIN INSERT INTO changes (kind, id, id2, tag) VALUES ('asset', NEW.id, '', 1); END");
    __forgetSetup(DB);
    await a.updatePhoto('p1', { fileName: 'renamed' });
    const next = await drain(DB, s.cursor);
    expect(next.assets.map((x: any) => x.id)).toEqual(['p1']);
  });

  it("another owner's row is neither sent nor reported deleted", async () => {
    const { DB, a } = await library(1);
    const s = await drain(DB);
    await a.savePhoto({ id: 'theirs', ownerId: 'u2', fileName: 'x', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T });
    await a.updatePhoto('p1', { isFavorite: 1 });
    const next = await drain(DB, s.cursor);
    expect(next.assets.map((x: any) => x.id)).toEqual(['p1']);
    expect(next.deleted).toEqual([]);
  });

  it('a limit above 500 is held to 500, and a photo changed three times comes once in a page', async () => {
    const { DB, a } = await library(3);
    await a.saveAlbum({ id: 'A1', albumName: 'Big', createdAt: T, updatedAt: T });
    // 600 small memberships in a first sync (its album lists are not read in
    // slices), so the row cap, not the 256 KB cap, ends the page.
    for (let i = 0; i < 600; i++) {
      const id = `x${String(i).padStart(4, '0')}`;
      DB.rows("INSERT INTO photos (id, ownerId, fileName, fileSize, mimeType, fileCreatedAt, uploadedAt, isTrashed) VALUES (?, 'someone-else', 'x', 1, 'image/jpeg', ?, ?, 0)", id, T, T);
      DB.rows("INSERT INTO album_assets (albumId, assetId, addedAt) VALUES ('A1', ?, 't')", id);
    }
    const { body } = await get(DB, '?limit=600');
    const items = body.assets.length + body.albums.length + body.albumAssets.added.length;
    expect(items).toBe(500);
    expect(body.hasMore).toBe(true);
    const s = await drain(DB);
    // Catching up reads at most four windows a request (the free plan's query limit):
    // never more than 500 items either.
    for (let i = 0; i < 600; i++) DB.rows("INSERT INTO changes (kind, id, id2, tag) VALUES ('member', 'A1', ?, 1)", `y${i}`);
    const { body: more } = await get(DB, `?limit=600&cursor=${encodeURIComponent(s.cursor)}`);
    expect(more.albumAssets.removed.length).toBeLessThanOrEqual(500);
    expect(more.hasMore).toBe(true);
    const s2 = await drain(DB, s.cursor);
    for (let i = 0; i < 3; i++) await a.updatePhoto('p2', { description: `v${i}` });
    const { body: next } = await get(DB, `?cursor=${encodeURIComponent(s2.cursor)}`);
    expect(next.assets.map((x: any) => x.id)).toEqual(['p2']);
  });

  it('a cursor carries nothing but its own fields', async () => {
    const { DB } = await library(1);
    const { body } = await get(DB);
    const own = JSON.parse(Buffer.from(body.cursor, 'base64url').toString());
    const padded = Buffer.from(JSON.stringify({ ...own, x: 'y'.repeat(300) })).toString('base64url');
    const { body: next } = await get(DB, `?cursor=${encodeURIComponent(padded)}`);
    expect(JSON.parse(Buffer.from(next.cursor, 'base64url').toString())).not.toHaveProperty('x');
  });

  it('log rows of a kind a later release adds are skipped, not stalled on', async () => {
    const { DB, a } = await library(1);
    const s = await drain(DB);
    for (let i = 0; i < 5; i++) DB.rows("INSERT INTO changes (kind, id, id2, tag) VALUES ('device', ?, '', 1)", `k${i}`);
    await a.updatePhoto('p1', { isFavorite: 1 });
    const next = await drain(DB, s.cursor, 2);
    expect(next.assets.map((x: any) => x.id)).toEqual(['p1']);
  });

  it('names the photo columns it reads, never `*` (the part lists it reads are bounded in r11.test.ts)', async () => {
    const { DB, a } = await library(2);
    const seen: string[] = [];
    const spy = new Proxy(DB, { get: (t: any, k) => (k === 'prepare' ? (sql: string) => { seen.push(sql); return t.prepare(sql); } : t[k]) });
    const s = await drain(spy);
    await a.updatePhoto('p1', { isFavorite: 1 });
    await drain(spy, s.cursor);
    const photoReads = seen.filter((q) => /FROM photos/.test(q) && /^\s*SELECT/.test(q));
    expect(photoReads.length).toBeGreaterThan(0);
    for (const q of photoReads) expect(q).not.toMatch(/SELECT \*|p\.\*/);
  });
});

