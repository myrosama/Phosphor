// R11, the MacBook's two asks from K5 (docs/mobile/plans/K5-sync-and-uploads.md):
// 1. D1's free daily limit answered so the app can tell it apart: 503 with a
//    code, and when it resets (midnight UTC), not a generic 500.
// 2. /changes rows carry the storage manifest, so the phone needs no separate
//    dc-manifests call per photo.
import { describe, it, expect } from 'vitest';
import worker from './index';
import { handleV2 } from './changes';
import { handleAssets } from './assets';
import { D1Adapter } from './d1-adapter';
import { sqliteD1 } from './test-d1';
import { testSessionToken, testAuthEnv } from './test-session';
// @ts-ignore TS6059: outside rootDir on purpose; vitest resolves it fine.
import { MIGRATION_SQL } from '../../../packages/schema/schema.mjs';

const T = '2026-01-01T00:00:00.000Z';
const LIMIT = (kind: string) =>
  `D1_ERROR: Your account has exceeded D1's free tier daily row ${kind} limit. Upgrade to a paid plan or wait until tomorrow (midnight UTC) to continue. See https://developers.cloudflare.com/d1/platform/limits/ for more details.`;

/** A database that refuses every query as D1 does past the daily limit. */
function exhausted(kind: 'read' | 'write') {
  const fail = async () => { throw new Error(LIMIT(kind)); };
  const stmt: any = { bind: () => stmt, first: fail, all: fail, run: fail, raw: fail };
  return { prepare: () => stmt, batch: fail, exec: fail };
}

async function viaWorker(DB: any, path: string, method = 'GET', body?: unknown) {
  const req = new Request(`https://worker.test${path}`, {
    method,
    headers: { Authorization: `Bearer ${await testSessionToken()}`, 'Content-Type': 'application/json', Origin: 'https://photos.daemonclient.uz' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return worker.fetch(req, testAuthEnv({ DB, ALLOWED_ORIGINS: 'https://photos.daemonclient.uz' }) as any);
}

describe('the daily database limit', () => {
  it.each([
    ['the sync (an error thrown to the top)', '/api/v2/changes', 'GET', undefined, 'read'],
    ['bulk create, at the write limit', '/api/v2/assets', 'POST', { items: [{}] }, 'write'],
    ['the albums route (it catches the error itself and answers 500)', '/api/albums', 'GET', undefined, 'read'],
  ])('%s answers 503 with a code and the reset time', async (_n, path, method, body, kind) => {
    const res = await viaWorker(exhausted(kind as any), path, method, body);
    expect(res.status).toBe(503);
    const out = (await res.json()) as any;
    expect(out).toMatchObject({ code: 'D1_DAILY_LIMIT', limit: kind });
    const reset = Date.parse(out.retryAt);
    expect(new Date(reset).toISOString()).toMatch(/T00:00:00\.000Z$/);
    expect(reset).toBeGreaterThan(Date.now());
    expect(reset - Date.now()).toBeLessThanOrEqual(86_400_000);
    const after = Number(res.headers.get('Retry-After'));
    expect(after).toBeGreaterThan(0);
    expect(after).toBeLessThanOrEqual(86_400);
    // Still a normal answer to the website: CORS and the request id are there.
    expect(res.headers.get('Access-Control-Allow-Origin')).toBe('https://photos.daemonclient.uz');
    expect(res.headers.get('x-request-id')).toBeTruthy();
  });

  it('any other database failure is still a 500, never mistaken for the limit', async () => {
    const fail = async () => { throw new Error('D1_ERROR: no such table: photos'); };
    const stmt: any = { bind: () => stmt, first: fail, all: fail, run: fail };
    const res = await viaWorker({ prepare: () => stmt, batch: fail }, '/api/v2/changes');
    expect(res.status).toBe(500);
    expect(((await res.json()) as any).code).toBeUndefined();
  });

  it('a signed-out request is still 401, not the limit', async () => {
    const req = new Request('https://worker.test/api/v2/changes');
    const res = await worker.fetch(req, testAuthEnv({ DB: exhausted('read'), ALLOWED_ORIGINS: 'https://photos.daemonclient.uz' }) as any);
    expect(res.status).toBe(401);
  });
});

describe('storage fields in the sync', () => {
  const V2 = ['encryptionVersion INTEGER', 'keySource TEXT', 'objectKey TEXT', 'previewSize INTEGER', 'moovOffset INTEGER', 'moovLength INTEGER', 'ext TEXT', 'telegramPlaybackChunks TEXT', 'purgedAt TEXT'];
  function library() {
    const DB = sqliteD1(MIGRATION_SQL);
    for (const c of V2) DB.rows(`ALTER TABLE photos ADD COLUMN ${c}`);
    return DB;
  }
  async function v2(DB: any, path: string) {
    const req = new Request(`https://worker.test${path}`, { headers: { Authorization: `Bearer ${await testSessionToken()}` } });
    const url = new URL(req.url);
    const res = path.startsWith('/api/v2/')
      ? await handleV2(req, testAuthEnv({ DB }) as any, url.pathname, url)
      : await handleAssets(req, testAuthEnv({ DB, waitUntil: () => {} }) as any, url.pathname, url);
    return (await res.json()) as any;
  }

  it('each photo in the sync carries exactly the manifest dc-manifest serves, v1 and v2', async () => {
    const DB = library();
    const a = new D1Adapter(DB);
    await a.savePhoto({
      id: 'v1', ownerId: 'u1', fileName: 'a.jpg', fileSize: 10, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T,
      telegramChunks: JSON.stringify([{ index: 0, message_id: 1, file_id: 'F1' }]), telegramThumbId: 'TH', telegramPreviewId: 'PV', encryptionMode: 'server',
    } as any);
    await a.savePhoto({
      id: 'vid', ownerId: 'u1', fileName: 'b.mov', fileSize: 99, mimeType: 'video/quicktime', fileCreatedAt: T, uploadedAt: T, encryptionMode: 'client',
      telegramChunks: JSON.stringify([{ index: 0, message_id: 2, file_id: 'F2' }, { index: 1, message_id: 3, file_id: 'F3' }]),
      telegramPlaybackChunks: JSON.stringify({ size: 7, chunks: [{ index: 0, message_id: 4, file_id: 'P1' }] }),
      encryptionVersion: 2, keySource: 'wrapped', objectKey: '[{"keyId":"k"}]', previewSize: 55, moovOffset: 10, moovLength: 900,
    } as any);
    const sync = await v2(DB, '/api/v2/changes');
    for (const id of ['v1', 'vid']) {
      const row = sync.assets.find((x: any) => x.id === id);
      const single = await v2(DB, `/api/assets/${id}/dc-manifest`);
      expect(row.manifest).toEqual(single);
    }
    expect(sync.assets.find((x: any) => x.id === 'vid').manifest).toMatchObject({ chunks: [{ index: 0, file_id: 'F2' }, { index: 1, file_id: 'F3' }], objectKey: '[{"keyId":"k"}]', moovLength: 900, playbackSize: 7 });
  });

  it('changes after the first sync carry the manifest too', async () => {
    const DB = library();
    const first = await v2(DB, '/api/v2/changes');
    await new D1Adapter(DB).savePhoto({ id: 'n', ownerId: 'u1', fileName: 'a.jpg', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T, telegramChunks: JSON.stringify([{ index: 0, message_id: 9, file_id: 'F9' }]) } as any);
    const next = await v2(DB, `/api/v2/changes?cursor=${encodeURIComponent(first.cursor)}`);
    expect(next.assets[0].manifest.chunks).toEqual([{ index: 0, file_id: 'F9' }]);
  });

  it.each([['a first sync', false], ['catching up after one', true]])('no query hands the worker more than 101 photo rows at once, so big videos cannot blow the CPU budget (%s)', async (_n, after) => {
    const DB = library();
    const a = new D1Adapter(DB);
    let start = '';
    if (after) start = (await v2(DB, '/api/v2/changes')).cursor; // an empty library's end: everything below is new
    for (let i = 0; i < 350; i++) {
      await a.savePhoto({ id: `p${String(i).padStart(4, '0')}`, ownerId: 'u1', fileName: 'x', fileSize: 1, mimeType: 'image/jpeg', fileCreatedAt: T, uploadedAt: T, telegramChunks: '[]' } as any);
    }
    const sizes: number[] = [];
    const spy = new Proxy(DB, {
      get: (t: any, k) => (k !== 'prepare' ? t[k] : (sql: string) => {
        const wrap = (s: any): any => ({
          bind: (...p: any[]) => wrap(s.bind(...p)),
          all: async () => { const r = await s.all(); if (/FROM photos/.test(sql)) sizes.push(r.results.length); return r; },
          first: (c?: string) => s.first(c), run: () => s.run(), exec: () => s.exec(),
        });
        return wrap(t.prepare(sql));
      }),
    });
    let cursor = start;
    let total = 0;
    for (let page = 0; page < 20; page++) {
      const req = new Request(`https://worker.test/api/v2/changes${cursor ? `?cursor=${encodeURIComponent(cursor)}` : ''}`, { headers: { Authorization: `Bearer ${await testSessionToken()}` } });
      const url = new URL(req.url);
      const body = (await (await handleV2(req, testAuthEnv({ DB: spy }) as any, url.pathname, url)).json()) as any;
      total += body.assets.length;
      cursor = body.cursor;
      if (!body.hasMore) break;
    }
    expect(total).toBe(350);
    expect(Math.max(...sizes)).toBeLessThanOrEqual(101);
  });
});
