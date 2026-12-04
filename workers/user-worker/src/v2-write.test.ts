// R10: the library row and bulk create (WORKER_V2 §3b, agreed with the MacBook
// 2026-12-03). What a phone backing up in the v2 format would notice going wrong.
import { describe, it, expect } from 'vitest';
import { handleV2, __forgetSetup } from './changes';
import { handleAssets } from './assets';
import { D1Adapter } from './d1-adapter';
import { sqliteD1 } from './test-d1';
import { testSessionToken, testAuthEnv } from './test-session';
// @ts-ignore TS6059: outside rootDir on purpose; vitest resolves it fine.
import { MIGRATION_SQL } from '../../../packages/schema/schema.mjs';

const T = '2026-01-01T00:00:00.000Z';
const V2_COLS = ['encryptionVersion INTEGER', 'keySource TEXT', 'objectKey TEXT', 'previewSize INTEGER', 'moovOffset INTEGER', 'moovLength INTEGER', 'ext TEXT',
  'telegramPlaybackChunks TEXT', 'purgedAt TEXT'];

function library() {
  const DB = sqliteD1(MIGRATION_SQL);
  // The self-healing ALTERs run once per isolate; a fresh test database adds them here.
  for (const c of V2_COLS) DB.rows(`ALTER TABLE photos ADD COLUMN ${c}`);
  return DB;
}

async function call(DB: any, method: string, path: string, body?: unknown, uid = 'u1') {
  const req = new Request(`https://worker.test${path}`, {
    method, headers: { Authorization: `Bearer ${await testSessionToken(uid)}`, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : typeof body === 'string' ? body : JSON.stringify(body),
  });
  const url = new URL(req.url);
  const env = testAuthEnv({ DB, waitUntil: () => {} }) as any;
  const res = path.startsWith('/api/v2/') ? await handleV2(req, env, url.pathname, url) : await handleAssets(req, env, url.pathname, url);
  const text = await res.text();
  return { status: res.status, body: text ? JSON.parse(text) : null };
}

let n = 0;
const hex = () => (++n).toString(16).padStart(8, '0') + '-0000-4000-8000-000000000000';
function item(over: Record<string, unknown> = {}) {
  const id = hex();
  return {
    id, deviceAssetId: `local-${id}`, deviceId: 'iphone', checksum: `sha1-${id}`,
    fileName: 'IMG_1.HEIC', fileSize: 2_400_000, mimeType: 'image/heic', fileCreatedAt: T,
    width: 4032, height: 3024, durationMs: null, isFavorite: false, visibility: 'timeline', thumbhash: 'h',
    encryptionVersion: 2, keySource: 'wrapped', objectKey: `[{"keyId":"k-${id}"}]`,
    telegramChunks: [{ index: 0, message_id: 10, file_id: `f-${id}` }], telegramPreviewId: `pv-${id}`, previewSize: 120_000,
    ...over,
  };
}
const pack = (over: Record<string, unknown> = {}) => ({ id: hex(), fileId: 'pack-file', messageId: 99, size: 300_000, entries: 'ZW5jcnlwdGVk', ...over });

describe('the library row (the wrapped master key)', () => {
  it('starts empty', async () => {
    expect((await call(library(), 'GET', '/api/v2/library')).body).toEqual({ kdf: null, masterKeyWrap: null, version: 0 });
  });

  it('two phones creating a master at once both end up with the one that was stored first', async () => {
    const DB = library();
    const first = await call(DB, 'PUT', '/api/v2/library', { kdf: 'kdf-A', masterKeyWrap: 'wrap-A' });
    const second = await call(DB, 'PUT', '/api/v2/library', { kdf: 'kdf-B', masterKeyWrap: 'wrap-B' });
    expect(first.body).toMatchObject({ kdf: 'kdf-A', masterKeyWrap: 'wrap-A', version: 1, created: true });
    expect(second.status).toBe(200);
    expect(second.body).toMatchObject({ kdf: 'kdf-A', masterKeyWrap: 'wrap-A', created: false });
  });

  it('a password change rewraps only from the version it read; a stale one gets 409 and the stored row', async () => {
    const DB = library();
    await call(DB, 'PUT', '/api/v2/library', { kdf: 'k1', masterKeyWrap: 'w1' });
    const ok = await call(DB, 'PUT', '/api/v2/library', { kdf: 'k2', masterKeyWrap: 'w2', ifVersion: 1 });
    expect(ok.status).toBe(200);
    expect(ok.body).toMatchObject({ kdf: 'k2', masterKeyWrap: 'w2', version: 2 });
    const stale = await call(DB, 'PUT', '/api/v2/library', { kdf: 'k3', masterKeyWrap: 'w3', ifVersion: 1 });
    expect(stale.status).toBe(409);
    expect(stale.body).toMatchObject({ kdf: 'k2', masterKeyWrap: 'w2', version: 2 });
  });

  it.each([
    ['no body', undefined], ['not JSON', 'nope'], ['empty kdf', { kdf: '', masterKeyWrap: 'w' }],
    ['a number', { kdf: 1, masterKeyWrap: 'w' }], ['too long', { kdf: 'k', masterKeyWrap: 'w'.repeat(16 * 1024 + 1) }],
    ['a negative version', { kdf: 'k', masterKeyWrap: 'w', ifVersion: -1 }],
  ])('refuses %s with 400 and stores nothing', async (_n, body) => {
    const DB = library();
    expect((await call(DB, 'PUT', '/api/v2/library', body as any)).status).toBe(400);
    expect((await call(DB, 'GET', '/api/v2/library')).body.kdf).toBeNull();
  });

  it('a rewrap on one phone reaches the others through /changes', async () => {
    const DB = library();
    const first = (await call(DB, 'GET', '/api/v2/changes')).body;
    await call(DB, 'PUT', '/api/v2/library', { kdf: 'k1', masterKeyWrap: 'w1' });
    const next = (await call(DB, 'GET', `/api/v2/changes?cursor=${encodeURIComponent(first.cursor)}`)).body;
    expect(next.library).toEqual({ kdf: 'k1', masterKeyWrap: 'w1', version: 1 });
  });
});

describe('bulk create', () => {
  it('stores an album of v2 photos and its pack in one call, readable by every route the core uses', async () => {
    const DB = library();
    const a = item(), b = item({ mimeType: 'video/quicktime', fileName: 'IMG_2.MOV', durationMs: 12_500, moovOffset: 100, moovLength: 2000 });
    const p = pack();
    const { status, body } = await call(DB, 'POST', '/api/v2/assets', { items: [a, b], pack: p });
    expect(status).toBe(200);
    expect(body.results).toEqual([{ id: a.id, created: true }, { id: b.id, created: true }]);
    expect(body.pack).toEqual({ id: p.id, created: true });
    const row = DB.rows('SELECT * FROM photos WHERE id = ?', b.id)[0];
    expect(row).toMatchObject({ encryptionMode: 'client', encryptionVersion: 2, duration: '00:00:12.500000', exifChecked: 2, checksumChecked: 1, telegramThumbId: null });
    const manifest = (await call(DB, 'GET', `/api/assets/${b.id}/dc-manifest`)).body;
    expect(manifest).toMatchObject({ encryptionVersion: 2, keySource: 'wrapped', objectKey: b.objectKey, previewSize: 120_000, moovOffset: 100, moovLength: 2000 });
    const sync = (await call(DB, 'GET', '/api/v2/changes')).body;
    expect(sync.assets.map((x: any) => x.id).sort()).toEqual([a.id, b.id].sort());
    expect(sync.assets.find((x: any) => x.id === b.id).durationMs).toBe(12_500);
    expect(sync.packs).toEqual([{ id: p.id, fileId: 'pack-file', messageId: 99, size: 300_000, entries: 'ZW5jcnlwdGVk', state: 'live', version: 0 }]);
  });

  it('a retried request never doubles: each item answers with its own id', async () => {
    const DB = library();
    const req = { items: [item(), item()], pack: pack() };
    await call(DB, 'POST', '/api/v2/assets', req);
    const again = (await call(DB, 'POST', '/api/v2/assets', req)).body;
    expect(again.results).toEqual(req.items.map((x) => ({ id: x.id, duplicateOf: x.id })));
    expect(again.pack).toEqual({ id: req.pack.id, created: true });
    expect(DB.rows('SELECT COUNT(*) AS n FROM photos')[0].n).toBe(2);
    expect(DB.rows('SELECT COUNT(*) AS n FROM packs')[0].n).toBe(1);
  });

  it('a photo the library already has, by device asset or by checksum, answers duplicateOf that photo and stores nothing', async () => {
    const DB = library();
    const adapter = new D1Adapter(DB);
    await adapter.savePhoto({ id: 'v1-photo', ownerId: 'u1', fileName: 'x', fileSize: 1, mimeType: 'image/heic', fileCreatedAt: T, uploadedAt: T, deviceAssetId: 'local-same', deviceId: 'iphone', checksum: 'c-v1', isTrashed: 0 } as any);
    const byDevice = item({ deviceAssetId: 'local-same' });
    const byChecksum = item({ checksum: 'c-v1' });
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items: [byDevice, byChecksum] });
    expect(body.results).toEqual([{ id: byDevice.id, duplicateOf: 'v1-photo' }, { id: byChecksum.id, duplicateOf: 'v1-photo' }]);
    expect(DB.rows('SELECT COUNT(*) AS n FROM photos')[0].n).toBe(1);
  });

  it('a Live Photo: the still links to its video, or to the row its video turned out to duplicate', async () => {
    const DB = library();
    const video = item({ mimeType: 'video/quicktime', deviceAssetId: 'live-1' });
    const still = item({ deviceAssetId: 'live-1', livePhotoVideoId: video.id });
    await call(DB, 'POST', '/api/v2/assets', { items: [video, still] });
    expect(DB.rows('SELECT livePhotoVideoId FROM photos WHERE id = ?', still.id)[0].livePhotoVideoId).toBe(video.id);

    const video2 = item({ mimeType: 'video/quicktime', checksum: video.checksum });
    const still2 = item({ livePhotoVideoId: video2.id });
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items: [video2, still2] });
    expect(body.results[0]).toEqual({ id: video2.id, duplicateOf: video.id });
    expect(DB.rows('SELECT livePhotoVideoId FROM photos WHERE id = ?', still2.id)[0].livePhotoVideoId).toBe(video.id);
  });

  it('a bad item is refused with its reason, and the rest of the album still goes in', async () => {
    const DB = library();
    const good = item();
    const { body } = await call(DB, 'POST', '/api/v2/assets', {
      items: [item({ id: 'ABC-UPPER' }), good, item({ encryptionVersion: 1 }), item({ telegramChunks: [] }), item({ timeZone: 'Europe/Tashkent' })],
    });
    expect(body.results[0].error).toMatch(/^id/);
    expect(body.results[1]).toEqual({ id: good.id, created: true });
    expect(body.results[2].error).toMatch(/encryptionVersion/);
    expect(body.results[3].error).toMatch(/telegramChunks/);
    expect(body.results[4].error).toMatch(/timeZone/);
    expect(DB.rows('SELECT id FROM photos')).toEqual([{ id: good.id }]);
  });

  it('an id another library holds is refused, never overwritten', async () => {
    const DB = library();
    const theirs = item();
    // Only the owner can call the worker, so another owner's row comes from elsewhere (an old shared database).
    await new D1Adapter(DB).savePhoto({ id: theirs.id, ownerId: 'u2', fileName: 'x', fileSize: 1, mimeType: 'image/heic', fileCreatedAt: T, uploadedAt: T } as any);
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items: [{ ...theirs, deviceAssetId: 'other' }] });
    expect(body.results[0]).toEqual({ id: theirs.id, error: 'id taken' });
    expect(DB.rows('SELECT ownerId FROM photos WHERE id = ?', theirs.id)[0].ownerId).toBe('u2');
  });

  it.each([
    ['no items', {}], ['eleven items', { items: Array.from({ length: 11 }, () => item()) }],
    ['a pack without entries', { items: [item()], pack: pack({ entries: '' }) }],
    ['a pack over 1 MB', { items: [item()], pack: pack({ entries: 'x'.repeat(1024 * 1024 + 1) }) }],
  ])('refuses %s with 400 and stores nothing', async (_n, body) => {
    const DB = library();
    expect((await call(DB, 'POST', '/api/v2/assets', body)).status).toBe(400);
    expect(DB.rows('SELECT COUNT(*) AS n FROM photos')[0].n).toBe(0);
  });

  it('the capture time zone the phone sent is what /changes reports', async () => {
    const DB = library();
    // The wall clock and the UTC time disagree (a camera set to the wrong zone):
    // only the phone's EXIF offset says which zone the picture was taken in.
    const it5 = item({ fileCreatedAt: '2026-01-01T00:00:00.000Z', dateTimeOriginal: '2026-01-01T09:00:00', timeZone: 'UTC+5' });
    await call(DB, 'POST', '/api/v2/assets', { items: [it5] });
    const row = (await call(DB, 'GET', '/api/v2/changes')).body.assets[0];
    expect(row).toMatchObject({ localDateTime: '2026-01-01T09:00:00.000', timeZone: 'UTC+5' });
  });

  it('capabilities name every R10 route', async () => {
    expect((await call(library(), 'GET', '/api/v2/capabilities')).body).toEqual({ changes: 1, library: 1, assets: 1, packs: 1 });
  });
});

describe('upgrading a library that R9 set up', () => {
  it('adding the library and pack triggers keeps every phone\'s cursor', async () => {
    const DB = library();
    const s = (await call(DB, 'GET', '/api/v2/changes')).body;
    // As R9 left it: no library or packs table, no triggers for them.
    for (const t of ['changes_pack_insert', 'changes_pack_update', 'changes_pack_delete', 'changes_library_insert', 'changes_library_update']) DB.rows(`DROP TRIGGER ${t}`);
    DB.rows('DROP TABLE packs'); DB.rows('DROP TABLE library');
    __forgetSetup(DB);
    const next = (await call(DB, 'GET', `/api/v2/changes?cursor=${encodeURIComponent(s.cursor)}`)).body;
    expect(next.reset).toBe(false);
    // and the v2 tables really came back: the library route answers
    expect((await call(DB, 'GET', '/api/v2/library')).status).toBe(200);
  });

  it('a pack trigger lost while its table exists is a gap: phones start again', async () => {
    const DB = library();
    const s = (await call(DB, 'GET', '/api/v2/changes')).body;
    DB.rows('DROP TRIGGER changes_pack_insert');
    __forgetSetup(DB);
    expect((await call(DB, 'GET', `/api/v2/changes?cursor=${encodeURIComponent(s.cursor)}`)).body.reset).toBe(true);
  });
});

describe('R10 review findings (Gate 3)', () => {
  it('an id twice in one request: the second is refused, never reported stored', async () => {
    const DB = library();
    const a = item();
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items: [a, { ...a, deviceAssetId: 'another', checksum: 'another' }] });
    expect(body.results[0]).toEqual({ id: a.id, created: true });
    expect(body.results[1].error).toMatch(/repeated/);
  });

  it('a still listed before its video links to the row its video turned out to copy', async () => {
    const DB = library();
    const first = item({ mimeType: 'video/quicktime' });
    await call(DB, 'POST', '/api/v2/assets', { items: [first] });
    const video = item({ mimeType: 'video/quicktime', checksum: first.checksum });
    const still = item({ livePhotoVideoId: video.id });
    await call(DB, 'POST', '/api/v2/assets', { items: [still, video] });
    expect(DB.rows('SELECT livePhotoVideoId FROM photos WHERE id = ?', still.id)[0].livePhotoVideoId).toBe(first.id);
  });

  it.each([
    ['its video was refused', (v: any) => ({ ...v, encryptionVersion: 1 })],
    ['its video does not exist', null],
  ])('a still whose link can\'t be kept is refused (%s)', async (_n, broken: any) => {
    const DB = library();
    const video = item({ mimeType: 'video/quicktime' });
    const still = item({ livePhotoVideoId: video.id });
    const items = broken ? [broken(video), still] : [still];
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items });
    expect(body.results.at(-1).error).toMatch(/livePhotoVideoId/);
    expect(DB.rows('SELECT COUNT(*) AS n FROM photos WHERE id = ?', still.id)[0].n).toBe(0);
  });

  it.each([
    ['a link on a video', () => { const v = item({ mimeType: 'video/quicktime' }); return { ...v, livePhotoVideoId: item().id }; }],
    ['a still linked to itself', () => { const s = item(); return { ...s, livePhotoVideoId: s.id }; }],
  ])('refuses %s', async (_n, make) => {
    const { body } = await call(library(), 'POST', '/api/v2/assets', { items: [make()] });
    expect(body.results[0].error).toMatch(/livePhotoVideoId/);
  });

  it('a still linked to a still (not a video) is refused', async () => {
    const DB = library();
    const other = item();
    await call(DB, 'POST', '/api/v2/assets', { items: [other] });
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items: [item({ livePhotoVideoId: other.id })] });
    expect(body.results[0].error).toMatch(/livePhotoVideoId/);
  });

  it('a pack is stored only with a photo; a retry of the same request still answers created', async () => {
    const DB = library();
    const v1 = item();
    await call(DB, 'POST', '/api/v2/assets', { items: [v1] });
    const p = pack();
    const onlyCopies = (await call(DB, 'POST', '/api/v2/assets', { items: [{ ...item(), checksum: v1.checksum }], pack: p })).body;
    expect(onlyCopies.pack).toMatchObject({ id: p.id, created: false });
    expect(DB.rows('SELECT COUNT(*) AS n FROM packs')[0].n).toBe(0);
    const req = { items: [item()], pack: pack() };
    await call(DB, 'POST', '/api/v2/assets', req);
    expect((await call(DB, 'POST', '/api/v2/assets', req)).body.pack).toEqual({ id: req.pack.id, created: true });
  });

  it('a pack id already holding another pack refuses the whole request and writes nothing', async () => {
    const DB = library();
    const p = pack();
    await call(DB, 'POST', '/api/v2/assets', { items: [item()], pack: p });
    const fresh = item();
    const res = await call(DB, 'POST', '/api/v2/assets', { items: [fresh], pack: { ...p, fileId: 'other-file' } });
    expect(res.status).toBe(409);
    expect(DB.rows('SELECT COUNT(*) AS n FROM photos WHERE id = ?', fresh.id)[0].n).toBe(0);
  });

  it('a retry whose id is now deleted is told so, never that the photo is stored', async () => {
    const DB = library();
    const a = item();
    await call(DB, 'POST', '/api/v2/assets', { items: [a] });
    DB.rows('UPDATE photos SET isTrashed = 1 WHERE id = ?', a.id);
    expect((await call(DB, 'POST', '/api/v2/assets', { items: [a] })).body.results[0]).toEqual({ id: a.id, error: 'deleted' });
  });

  it('the phone\'s time zone wins over a Z, and with no time zone /changes reports none', async () => {
    const DB = library();
    const z = item({ fileCreatedAt: '2026-01-01T00:00:00.000Z', dateTimeOriginal: '2026-01-01T09:00:00Z', timeZone: 'UTC+5' });
    const none = item({ fileCreatedAt: '2026-01-01T00:00:00.000Z', dateTimeOriginal: '2026-01-01T09:00:00Z', timeZone: null });
    await call(DB, 'POST', '/api/v2/assets', { items: [z, none] });
    const rows = (await call(DB, 'GET', '/api/v2/changes')).body.assets;
    expect(rows.find((r: any) => r.id === z.id)).toMatchObject({ localDateTime: '2026-01-01T09:00:00.000', timeZone: 'UTC+5' });
    expect(rows.find((r: any) => r.id === none.id)).toMatchObject({ localDateTime: null, timeZone: null });
  });

  it('dates: an unreadable capture time is refused; the upload time is stored as ISO', async () => {
    const DB = library();
    const bad = item({ dateTimeOriginal: '2026:01:01 09:00:00' });
    const odd = item({ fileCreatedAt: 'Thu, 01 Jan 2026 00:00:00 GMT' });
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items: [bad, odd] });
    expect(body.results[0].error).toMatch(/dateTimeOriginal/);
    expect(DB.rows('SELECT fileCreatedAt FROM photos WHERE id = ?', odd.id)[0].fileCreatedAt).toBe('2026-01-01T00:00:00.000Z');
  });

  it('refuses an id of dashes only, and opaque fields that are not printable ASCII', async () => {
    const DB = library();
    const { body } = await call(DB, 'POST', '/api/v2/assets', { items: [item({ id: '---' }), item({ objectKey: 'é'.repeat(10) })] });
    expect(body.results[0].error).toMatch(/^id/);
    expect(body.results[1].error).toMatch(/objectKey/);
    expect((await call(DB, 'POST', '/api/v2/assets', { items: [item()], pack: pack({ entries: '€'.repeat(100) }) })).status).toBe(400);
    expect((await call(DB, 'PUT', '/api/v2/library', { kdf: 'k', masterKeyWrap: 'wrap-ü' })).status).toBe(400);
  });

  it('a body declared over 2 MB is refused before it is read', async () => {
    const req = new Request('https://worker.test/api/v2/assets', {
      method: 'POST', body: '{}',
      headers: { Authorization: `Bearer ${await testSessionToken()}`, 'Content-Type': 'application/json', 'Content-Length': String(3 * 1024 * 1024) },
    });
    const url = new URL(req.url);
    const res = await handleV2(req, testAuthEnv({ DB: library() }) as any, url.pathname, url);
    expect(res.status).toBe(413);
  });

  it('a rewrap that names another master is refused and changes nothing', async () => {
    const DB = library();
    await call(DB, 'PUT', '/api/v2/library', { kdf: 'k', masterKeyWrap: '{"v":1,"id":"master-A","master":"x"}' });
    const res = await call(DB, 'PUT', '/api/v2/library', { kdf: 'k2', masterKeyWrap: '{"v":1,"id":"master-B","master":"y"}', ifVersion: 1 });
    expect(res.status).toBe(409);
    expect((await call(DB, 'GET', '/api/v2/library')).body).toMatchObject({ masterKeyWrap: '{"v":1,"id":"master-A","master":"x"}', version: 1 });
    const same = await call(DB, 'PUT', '/api/v2/library', { kdf: 'k2', masterKeyWrap: '{"v":1,"id":"master-A","master":"z"}', ifVersion: 1 });
    expect(same.status).toBe(200);
  });

  it('a first sync carries the library row', async () => {
    const DB = library();
    await call(DB, 'PUT', '/api/v2/library', { kdf: 'k', masterKeyWrap: 'w' });
    expect((await call(DB, 'GET', '/api/v2/changes')).body.library).toEqual({ kdf: 'k', masterKeyWrap: 'w', version: 1 });
  });

  it('packs come through phase B, and a removed pack as packsDeleted', async () => {
    const DB = library();
    const s = (await call(DB, 'GET', '/api/v2/changes')).body;
    const p = pack();
    await call(DB, 'POST', '/api/v2/assets', { items: [item()], pack: p });
    const next = (await call(DB, 'GET', `/api/v2/changes?cursor=${encodeURIComponent(s.cursor)}`)).body;
    expect(next.packs.map((x: any) => x.id)).toEqual([p.id]);
    DB.rows('DELETE FROM packs WHERE id = ?', p.id);
    const gone = (await call(DB, 'GET', `/api/v2/changes?cursor=${encodeURIComponent(next.cursor)}`)).body;
    expect(gone.packsDeleted).toEqual([p.id]);
  });

  it('AssetRow says which format a photo is in', async () => {
    const DB = library();
    await new D1Adapter(DB).savePhoto({ id: 'old', ownerId: 'u1', fileName: 'x', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T } as any);
    const v2 = item();
    await call(DB, 'POST', '/api/v2/assets', { items: [v2] });
    const rows = (await call(DB, 'GET', '/api/v2/changes')).body.assets;
    expect(rows.find((r: any) => r.id === 'old').encryptionVersion).toBeNull();
    expect(rows.find((r: any) => r.id === v2.id).encryptionVersion).toBe(2);
  });

  it('the website\'s fixers never touch a v2 photo: not listed, not counted, refused if named', async () => {
    const DB = library();
    const video = item({ mimeType: 'video/quicktime' });
    await call(DB, 'POST', '/api/v2/assets', { items: [video] });
    expect((await call(DB, 'GET', '/api/assets/pending-thumbnail-fix?type=video')).body.ids).toEqual([]);
    const form = new FormData();
    form.append('thumbData_base64', 'aGVsbG8=');
    const req = new Request(`https://worker.test/api/assets/${video.id}/thumbnail`, { method: 'POST', body: form, headers: { Authorization: `Bearer ${await testSessionToken()}` } });
    const url = new URL(req.url);
    const res = await handleAssets(req, testAuthEnv({ DB, waitUntil: () => {} }) as any, url.pathname, url);
    expect(res.status).toBe(409);
  });
});

