// POST /api/assets/dc-manifests: many manifests in one call, same shape as
// GET /api/assets/{id}/dc-manifest.
import { describe, it, expect, vi } from 'vitest';

vi.mock('./cached-config', () => ({
  getCachedConfig: async () => ({ botToken: 'TESTBOT', channelId: '-100123' }),
}));

import { handleAssets } from './assets';
import { sqliteD1 } from './test-d1';
import { testSessionToken, testAuthEnv } from './test-session';
// Another package, so the type check (rootDir = this package) skips this import.
// @ts-ignore TS6059: outside rootDir on purpose; vitest resolves it fine.
import { MIGRATION_SQL } from '../../../packages/schema/schema.mjs';

async function library() {
  const DB = sqliteD1(MIGRATION_SQL);
  await DB.prepare('ALTER TABLE photos ADD COLUMN telegramPlaybackChunks TEXT').run();
  await DB.prepare('ALTER TABLE photos ADD COLUMN purgedAt TEXT').run();
  const rows = [
    { id: 'a', ownerId: 'u1', isTrashed: 0 },
    { id: 'b', ownerId: 'u1', isTrashed: 0, mode: 'client', mime: 'video/mp4', playback: JSON.stringify({ size: 9, chunks: [{ index: 0, message_id: 2, file_id: 'p-b' }] }) },
    { id: 'gone', ownerId: 'u1', isTrashed: 1 },
    { id: 'theirs', ownerId: 'someone-else', isTrashed: 0 },
  ];
  for (const r of rows) {
    const x = r as any;
    await DB.prepare(`INSERT INTO photos (id, ownerId, fileName, fileSize, mimeType, fileCreatedAt, uploadedAt, isTrashed, telegramChunks, telegramThumbId, encryptionMode, telegramPlaybackChunks)
      VALUES (?, ?, 'x.jpg', 10, ?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', ?, ?, ?, ?, ?)`)
      .bind(r.id, r.ownerId, x.mime || 'image/jpeg', r.isTrashed, JSON.stringify([{ index: 0, message_id: 1, file_id: `f-${r.id}` }]), `t-${r.id}`, x.mode || 'server', x.playback || null).run();
  }
  return DB;
}

async function call(DB: any, method: string, path: string, body?: unknown) {
  const req = new Request(`https://worker.test${path}`, {
    method, headers: { Authorization: `Bearer ${await testSessionToken()}`, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return handleAssets(req, testAuthEnv({ DB, waitUntil: () => {} }) as any, new URL(req.url).pathname, new URL(req.url));
}

describe('bulk manifests', () => {
  it('returns each manifest exactly as the single route does (server photo, client video with a playback copy)', async () => {
    const DB = await library();
    const bulk = (await (await call(DB, 'POST', '/api/assets/dc-manifests', { ids: ['a', 'b'] })).json()) as any;
    expect(bulk.manifests).toHaveLength(2);
    expect(bulk.missing).toEqual([]);
    for (const id of ['a', 'b']) {
      const single = (await (await call(DB, 'GET', `/api/assets/${id}/dc-manifest`)).json()) as any;
      expect(bulk.manifests.find((m: any) => m.id === id)).toEqual({ id, ...single });
    }
    expect(JSON.stringify(bulk.manifests.find((m: any) => m.id === 'b'))).toContain('p-b');
  });

  it("puts unknown, deleted and other owners' ids in missing", async () => {
    const DB = await library();
    const bulk = (await (await call(DB, 'POST', '/api/assets/dc-manifests', { ids: ['a', 'gone', 'theirs', 'nope'] })).json()) as any;
    expect(bulk.manifests.map((m: any) => m.id)).toEqual(['a']);
    expect(bulk.missing).toEqual(['gone', 'theirs', 'nope']);
  });

  it('refuses an empty, oversized or malformed list, and merges repeats', async () => {
    const DB = await library();
    for (const body of [{}, { ids: [] }, { ids: 'a' }, { ids: Array.from({ length: 501 }, (_, i) => `x${i}`) }, { ids: ['a', 5] }, { ids: ['a', 'x'.repeat(65)] }]) {
      expect((await call(DB, 'POST', '/api/assets/dc-manifests', body)).status).toBe(400);
    }
    const twice = (await (await call(DB, 'POST', '/api/assets/dc-manifests', { ids: ['a', 'a'] })).json()) as any;
    expect(twice.manifests.map((m: any) => m.id)).toEqual(['a']);
  });

  it('serves 500 at once', async () => {
    const DB = await library();
    const ids = ['a', ...Array.from({ length: 499 }, (_, i) => `x${i}`)];
    const bulk = (await (await call(DB, 'POST', '/api/assets/dc-manifests', { ids })).json()) as any;
    expect([bulk.manifests.length, bulk.missing.length]).toEqual([1, 499]);
  });
});
