/// <reference types="node" />
// Test-only: a D1Database over node:sqlite, so tests run the real SQL
// (recursive queries, ALTER TABLE, RETURNING) instead of a string-matching mock.
import { DatabaseSync } from 'node:sqlite';

export function sqliteD1(setupSql = ''): any {
  const db = new DatabaseSync(':memory:');
  if (setupSql) db.exec(setupSql);
  const plain = (r: any) => (r == null ? r : { ...r });
  const total = () => Number((db.prepare('SELECT total_changes() AS n').get() as any).n);
  const stmt = (sql: string, args: any[] = []): any => ({
    bind: (...a: any[]) => stmt(sql, a),
    first: async (col?: string) => {
      const r = plain(db.prepare(sql).get(...args));
      if (r === undefined) return null;
      return col ? r[col] : r;
    },
    all: async () => ({ results: db.prepare(sql).all(...args).map(plain), success: true }),
    run: async () => {
      const before = total();
      db.prepare(sql).run(...args);
      // D1's meta.changes counts rows written by triggers too; node:sqlite's doesn't.
      return { success: true, meta: { changes: total() - before } };
    },
    exec: async () => {
      const before = total();
      const results = db.prepare(sql).all(...args).map(plain);
      return { results, success: true, meta: { changes: total() - before } };
    },
  });
  return {
    prepare: (sql: string) => stmt(sql),
    // Like D1: one transaction (a failing statement undoes the batch), and each
    // statement's rows come back.
    batch: async (stmts: any[]) => {
      db.exec('BEGIN');
      try {
        const out = [];
        for (const s of stmts) out.push(await s.exec());
        db.exec('COMMIT');
        return out;
      } catch (e) {
        db.exec('ROLLBACK');
        throw e;
      }
    },
    // For assertions.
    rows: (sql: string, ...args: any[]) => db.prepare(sql).all(...args).map(plain),
  };
}

/** The `files` table as it was before release W1 (no Trash or thumbnail columns). */
export const PRE_W1_FILES_SQL = `CREATE TABLE files (
  id TEXT PRIMARY KEY, ownerId TEXT NOT NULL, parentId TEXT NOT NULL DEFAULT 'root',
  type TEXT NOT NULL DEFAULT 'file', fileName TEXT NOT NULL, fileSize INTEGER DEFAULT 0,
  fileType TEXT, messages TEXT, encrypted INTEGER DEFAULT 0,
  encryptionMode TEXT DEFAULT 'off', uploadedAt TEXT NOT NULL, updatedAt TEXT
);
CREATE TABLE config (key TEXT PRIMARY KEY, value TEXT);`;
