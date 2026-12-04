// Looking up a few photos by id must read those rows, not the whole library.
//
// 2026-12-02: the operator's account hit D1's free daily limit of 5M rows read.
// `SELECT * FROM photos WHERE ownerId = ? AND id IN (…)` read 2,599 rows (the
// whole library) per call, 1,092 times: SQLite seeks an index that starts with
// ownerId instead of the primary key. `+ownerId` keeps the owner check and
// leaves the primary key as the only way in.
import { describe, it, expect } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';
import { sqliteD1 } from './test-d1';
import { D1Adapter } from './d1-adapter';
// @ts-ignore TS6059: outside rootDir on purpose; vitest resolves it fine.
import { MIGRATION_SQL } from '../../../packages/schema/schema.mjs';

const here = path.dirname(new URL(import.meta.url).pathname);

describe('lookups by id use the primary key', () => {
  it('no query filters on ownerId beside an id list without the +', () => {
    const offenders: string[] = [];
    for (const f of fs.readdirSync(here).filter((n) => n.endsWith('.ts') && !n.endsWith('.test.ts'))) {
      const src = fs.readFileSync(path.join(here, f), 'utf8');
      for (const m of src.matchAll(/(?<!\+)\bownerId = \? AND id IN \(/g)) offenders.push(`${f}@${m.index}`);
    }
    expect(offenders).toEqual([]);
  });

  it('with the +, the plan is the primary key even with the owner indexes present', () => {
    const DB = sqliteD1(MIGRATION_SQL);
    DB.rows('SELECT 1'); // the helper's exec path
    for (const sql of [
      'CREATE INDEX idx_photos_dedup ON photos(ownerId, deviceAssetId, deviceId)',
      'CREATE INDEX idx_photos_checksum ON photos(ownerId, checksum)',
    ]) DB.rows(sql);
    const plan = (sql: string) => DB.rows(`EXPLAIN QUERY PLAN ${sql}`, 'u1', 'a', 'b').map((r: any) => r.detail).join(' | ');
    expect(plan('SELECT * FROM photos WHERE +ownerId = ? AND id IN (?, ?)')).toMatch(/sqlite_autoindex_photos_1 \(id=\?\)/);
    expect(plan('UPDATE photos SET isTrashed = 1 WHERE +ownerId = ? AND id IN (?, ?)')).toMatch(/sqlite_autoindex_photos_1 \(id=\?\)/);
  });

  it('a checksum lookup uses the checksum index however many checksums it has (bulk create, bulk-upload-check)', async () => {
    const DB = sqliteD1(MIGRATION_SQL);
    DB.rows('CREATE INDEX idx_photos_checksum ON photos(ownerId, checksum)');
    let seen = '';
    const spy = { prepare: (sql: string) => { seen = sql; return DB.prepare(sql); } };
    const ten = Array.from({ length: 10 }, (_, i) => `c${i}`);
    await new D1Adapter(spy as any).getPhotosByChecksums('u1', ten);
    const plan = DB.rows(`EXPLAIN QUERY PLAN ${seen}`, 'u1', ...ten).map((r: any) => r.detail).join(' | ');
    expect(plan).toMatch(/idx_photos_checksum/);
    expect(plan).not.toMatch(/idx_photos_trashed/);
  });

  it('the timeline listing reads the library once, in date order, without a sort', async () => {
    const DB = sqliteD1(MIGRATION_SQL);
    DB.rows('CREATE INDEX idx_photos_dedup ON photos(ownerId, deviceAssetId, deviceId)');
    let seen = '';
    const spy = { prepare: (sql: string) => { seen = sql; return DB.prepare(sql); } };
    await new D1Adapter(spy as any).queryPhotos({ ownerId: 'u1', orderBy: 'fileCreatedAt DESC' });
    const plan = DB.rows(`EXPLAIN QUERY PLAN ${seen}`, 'u1').map((r: any) => r.detail).join(' | ');
    expect(plan).toMatch(/idx_photos_fileCreatedAt/);
    expect(plan).not.toMatch(/TEMP B-TREE|idx_photos_dedup/);
  });
});
