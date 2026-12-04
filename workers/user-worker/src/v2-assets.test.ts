// R10: what the worker stores and serves for photos uploaded in the v2 format
// (WORKER_V2 §3b). The core reads these names (K4); a v1 row must look exactly
// as it did, or every phone that cached v1 manifests would see a change.
import { describe, it, expect } from 'vitest';
import { toAssetManifest } from './asset-manifest';
import { D1Adapter } from './d1-adapter';
import { ensureDeduplicationSchema } from './assets';
import { sqliteD1 } from './test-d1';
// @ts-ignore TS6059: outside rootDir on purpose; vitest resolves it fine.
import { MIGRATION_SQL } from '../../../packages/schema/schema.mjs';

const T = '2026-01-01T00:00:00.000Z';
const V2_FIELDS = ['encryptionVersion', 'keySource', 'objectKey', 'previewSize', 'moovOffset', 'moovLength'];

describe('v2 storage fields', () => {
  it('an existing library gains the v2 columns on first use', async () => {
    const DB = sqliteD1(MIGRATION_SQL);
    await ensureDeduplicationSchema(DB);
    const cols = DB.rows("SELECT name FROM pragma_table_info('photos')").map((r: any) => r.name);
    for (const c of [...V2_FIELDS, 'ext']) expect(cols).toContain(c);
  });

  it('a v2 photo\'s manifest names what the core reads', () => {
    const m = toAssetManifest({
      id: 'a', mimeType: 'video/quicktime', fileSize: 10, encryptionMode: 'client',
      telegramChunks: JSON.stringify([{ index: 0, message_id: 1, file_id: 'f' }]),
      telegramPreviewId: 'pv', encryptionVersion: 2, keySource: 'wrapped', objectKey: '[{"keyId":"k"}]',
      previewSize: 4321, moovOffset: 100, moovLength: 2000,
    }) as any;
    expect(m).toMatchObject({ encryptionVersion: 2, keySource: 'wrapped', objectKey: '[{"keyId":"k"}]', previewSize: 4321, moovOffset: 100, moovLength: 2000 });
  });

  it('a v1 photo\'s manifest is unchanged: none of the v2 names appear', () => {
    const m = toAssetManifest({ id: 'a', mimeType: 'image/jpeg', fileSize: 10, telegramChunks: '[]', encryptionMode: 'server' }) as any;
    for (const f of V2_FIELDS) expect(m).not.toHaveProperty(f);
  });

  it('a shredded object (objectKey cleared) says so rather than looking like v1', () => {
    const m = toAssetManifest({ id: 'a', mimeType: 'image/heic', fileSize: 1, telegramChunks: '[]', encryptionVersion: 2, keySource: 'wrapped', objectKey: null }) as any;
    expect(m.encryptionVersion).toBe(2);
    expect(m.objectKey).toBeNull();
  });

  it('the v2 columns can be written through the adapter (they are real columns)', async () => {
    const DB = sqliteD1(MIGRATION_SQL);
    // ensureDeduplicationSchema runs once per isolate, so a second database adds them here.
    for (const c of ['encryptionVersion INTEGER', 'keySource TEXT', 'objectKey TEXT', 'previewSize INTEGER', 'moovOffset INTEGER', 'moovLength INTEGER', 'ext TEXT']) DB.rows(`ALTER TABLE photos ADD COLUMN ${c}`);
    const a = new D1Adapter(DB);
    await a.savePhoto({ id: 'v', ownerId: 'u1', fileName: 'x', fileSize: 1, mimeType: 'image/heic', fileCreatedAt: T, uploadedAt: T, encryptionVersion: 2, objectKey: 'k', previewSize: 5 } as any);
    expect(DB.rows('SELECT encryptionVersion, objectKey, previewSize FROM photos')).toEqual([{ encryptionVersion: 2, objectKey: 'k', previewSize: 5 }]);
  });
});
