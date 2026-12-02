// Contract v2's writes (WORKER_V2 §3b, agreed with the MacBook 2026-12-03):
// the library row that holds the wrapped master key, and bulk create for
// photos the core uploads in the v2 format, with their thumbnail pack.
//
// Everything here is opaque to the worker: it never opens a key, a pack's
// entry list or a photo. It checks shapes and sizes, keeps the books, and
// never stores two rows for one photo.
import { json } from './helpers';
import { D1Adapter } from './d1-adapter';
import { EXIF_PARSE_VERSION } from './assets';

const MAX_ITEMS = 10;           // one Telegram album
const MAX_KEY_FIELD = 16 * 1024; // kdf, masterKeyWrap, objectKey, ext
const MAX_PACK_ENTRIES = 1024 * 1024; // D1's documented row limit is 2 MB
const MAX_BODY = 2 * 1024 * 1024;

/** The core's asset id rule (K2's valid_asset_id): lowercase hex and dashes. */
const ID = /^[0-9a-f-]{1,64}$/;
const VISIBILITY = new Set(['timeline', 'hidden', 'archive', 'locked']);

const isStr = (x: unknown, max: number): x is string => typeof x === 'string' && x.length <= max;
const optStr = (x: unknown, max: number) => x === undefined || x === null || isStr(x, max);
const isInt = (x: unknown, min = 0, max = Number.MAX_SAFE_INTEGER): x is number =>
  Number.isSafeInteger(x) && (x as number) >= min && (x as number) <= max;
const optInt = (x: unknown, min = 0, max = Number.MAX_SAFE_INTEGER) => x === undefined || x === null || isInt(x, min, max);
const optNum = (x: unknown, min: number, max: number) =>
  x === undefined || x === null || (typeof x === 'number' && Number.isFinite(x) && x >= min && x <= max);
const orNull = <T>(x: T | undefined) => (x === undefined ? null : x);

async function readBody(request: Request): Promise<any> {
  const text = await request.text();
  if (text.length > MAX_BODY) return undefined;
  try { return JSON.parse(text); } catch { return undefined; }
}

// ── The library row ─────────────────────────────────────────────────────────

async function libraryRow(db: any) {
  const row = await db.prepare('SELECT kdf, masterKeyWrap, version FROM library WHERE id = 1').first();
  return { kdf: row?.kdf ?? null, masterKeyWrap: row?.masterKeyWrap ?? null, version: row?.version ?? 0 };
}

export async function getLibrary(db: any): Promise<Response> {
  return json(await libraryRow(db));
}

/** Set-if-empty, or a compare-and-swap on `version` when `ifVersion` is given
 *  (a password change rewraps the same master, D41). Always answers with what
 *  is stored, so a phone that lost a race opens the winner's master. */
export async function putLibrary(request: Request, db: any): Promise<Response> {
  const body = await readBody(request);
  const { kdf, masterKeyWrap, ifVersion } = body ?? {};
  if (!isStr(kdf, MAX_KEY_FIELD) || !isStr(masterKeyWrap, MAX_KEY_FIELD) || !kdf || !masterKeyWrap
    || (ifVersion !== undefined && !isInt(ifVersion))) {
    return json({ message: 'kdf and masterKeyWrap: non-empty strings up to 16 KB; ifVersion: a whole number' }, 400);
  }
  const now = new Date().toISOString();
  if (ifVersion === undefined) {
    await db.prepare(`INSERT INTO library (id, kdf, masterKeyWrap, version, updatedAt) VALUES (1, ?, ?, 1, ?)
      ON CONFLICT(id) DO UPDATE SET kdf = excluded.kdf, masterKeyWrap = excluded.masterKeyWrap,
        version = library.version + 1, updatedAt = excluded.updatedAt
      WHERE library.kdf IS NULL AND library.masterKeyWrap IS NULL`).bind(kdf, masterKeyWrap, now).run();
    const stored = await libraryRow(db);
    return json({ ...stored, created: stored.kdf === kdf && stored.masterKeyWrap === masterKeyWrap });
  }
  await db.prepare('UPDATE library SET kdf = ?, masterKeyWrap = ?, version = version + 1, updatedAt = ? WHERE id = 1 AND version = ?')
    .bind(kdf, masterKeyWrap, now, ifVersion).run();
  const stored = await libraryRow(db);
  const swapped = stored.version === ifVersion + 1 && stored.kdf === kdf && stored.masterKeyWrap === masterKeyWrap;
  return json(stored, swapped ? 200 : 409);
}

// ── Bulk create ─────────────────────────────────────────────────────────────

/** "UTC", "UTC+5", "UTC-3:30" → "+05:00", "-03:30"; null for anything else. */
export function offsetOf(timeZone: unknown): string | null {
  if (timeZone === 'UTC') return '+00:00';
  const m = typeof timeZone === 'string' ? /^UTC([+-])(\d{1,2})(?::(\d{2}))?$/.exec(timeZone) : null;
  if (!m || Number(m[2]) > 14 || (m[3] !== undefined && !['00', '15', '30', '45'].includes(m[3]))) return null;
  return `${m[1]}${m[2].padStart(2, '0')}:${m[3] ?? '00'}`;
}

/** The capture time as the photo's own wall clock with its offset, which is how
 *  v1 edits store it, so /changes reports the phone's localDateTime and timeZone. */
function takenWith(dateTimeOriginal: unknown, timeZone: unknown): string | null {
  if (!isStr(dateTimeOriginal, 64) || !dateTimeOriginal) return null;
  const wall = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?)(Z|[+-]\d{2}:?\d{2})?$/.exec(dateTimeOriginal);
  if (!wall) return null;
  if (wall[2]) return dateTimeOriginal; // already carries its offset
  const offset = offsetOf(timeZone);
  return offset ? `${wall[1]}${offset}` : `${wall[1]}Z`;
}

interface Chunk { index: number; message_id: number; file_id: string }

/** The reason an item is refused, or null when it can be stored. */
function problem(it: any): string | null {
  if (!it || typeof it !== 'object' || Array.isArray(it)) return 'not an object';
  if (!isStr(it.id, 64) || !ID.test(it.id)) return 'id: 1 to 64 of 0-9, a-f and -';
  if (!optStr(it.deviceAssetId, 256) || !optStr(it.deviceId, 256) || !optStr(it.checksum, 64)) return 'device ids or checksum';
  if (!isStr(it.fileName, 512) || !it.fileName) return 'fileName';
  if (!isInt(it.fileSize)) return 'fileSize';
  if (!isStr(it.mimeType, 128) || !/^[a-z]+\/[A-Za-z0-9.+-]+$/.test(it.mimeType)) return 'mimeType';
  if (!isStr(it.fileCreatedAt, 64) || Number.isNaN(Date.parse(it.fileCreatedAt))) return 'fileCreatedAt';
  if (!optInt(it.width, 0, 1_000_000) || !optInt(it.height, 0, 1_000_000) || !optInt(it.durationMs)) return 'width, height or durationMs';
  if (!(it.livePhotoVideoId === undefined || it.livePhotoVideoId === null || (isStr(it.livePhotoVideoId, 64) && ID.test(it.livePhotoVideoId)))) return 'livePhotoVideoId';
  if (!(it.isFavorite === undefined || typeof it.isFavorite === 'boolean')) return 'isFavorite';
  if (!(it.visibility === undefined || VISIBILITY.has(it.visibility))) return 'visibility';
  if (!optStr(it.thumbhash, 256) || !optStr(it.dateTimeOriginal, 64) || !optStr(it.timeZone, 16)) return 'thumbhash, dateTimeOriginal or timeZone';
  if (it.timeZone != null && offsetOf(it.timeZone) === null) return 'timeZone: "UTC", "UTC+5" or "UTC-3:30"';
  if (!optNum(it.latitude, -90, 90) || !optNum(it.longitude, -180, 180)) return 'latitude or longitude';
  const e = it.exif ?? {};
  if (typeof e !== 'object' || Array.isArray(e)) return 'exif';
  for (const k of ['make', 'model', 'lensModel', 'exposureTime', 'orientation']) if (!optStr(e[k], 128)) return `exif.${k}`;
  for (const k of ['fNumber', 'focalLength', 'iso']) if (!optNum(e[k], 0, 1e9)) return `exif.${k}`;
  if (it.encryptionVersion !== 2) return 'encryptionVersion: 2';
  if (!(it.keySource === 'wrapped' || it.keySource === 'derived')) return 'keySource';
  if (!isStr(it.objectKey, MAX_KEY_FIELD) || !it.objectKey) return 'objectKey';
  if (!optStr(it.ext, MAX_KEY_FIELD)) return 'ext';
  const chunks = it.telegramChunks;
  if (!Array.isArray(chunks) || chunks.length === 0 || chunks.length > 4096
    || !chunks.every((c: any) => c && isInt(c.index, 0, 1_000_000) && isInt(c.message_id, 1, 2147483647) && isStr(c.file_id, 256) && c.file_id)) {
    return 'telegramChunks: 1 or more {index, message_id, file_id}';
  }
  if (!optStr(it.telegramPreviewId, 256) || !optInt(it.previewSize) || !optInt(it.moovOffset) || !optInt(it.moovLength)) return 'preview or moov';
  return null;
}

function packProblem(p: any): string | null {
  if (!p || typeof p !== 'object' || Array.isArray(p)) return 'not an object';
  if (!isStr(p.id, 64) || !ID.test(p.id)) return 'id';
  if (!isStr(p.fileId, 256) || !p.fileId || !isInt(p.messageId, 1, 2147483647) || !isInt(p.size)) return 'fileId, messageId or size';
  if (!isStr(p.entries, MAX_PACK_ENTRIES) || !p.entries) return 'entries: up to 1 MB';
  return null;
}

const isVideo = (mime: string) => mime.startsWith('video/');

function photoRow(it: any, uid: string, now: string, livePhotoVideoId: string | null): Record<string, unknown> {
  const chunks: Chunk[] = it.telegramChunks.map((c: any) => ({ index: c.index, message_id: c.message_id, file_id: c.file_id }));
  const e = it.exif ?? {};
  return {
    id: it.id, ownerId: uid, fileName: it.fileName, fileSize: it.fileSize, mimeType: it.mimeType,
    width: it.width ?? 0, height: it.height ?? 0,
    // Bare digits are milliseconds to every reader (durationToMs).
    duration: it.durationMs != null ? String(it.durationMs) : null,
    fileCreatedAt: it.fileCreatedAt, uploadedAt: now,
    telegramOriginalId: chunks[0].file_id, telegramThumbId: null, telegramChunks: JSON.stringify(chunks),
    encryptionMode: 'client', thumbEncrypted: 0,
    checksum: orNull(it.checksum), isHeic: /hei[cf]/i.test(it.mimeType) ? 1 : 0,
    livePhotoVideoId, isFavorite: it.isFavorite ? 1 : 0, isTrashed: 0,
    visibility: it.visibility ?? 'timeline', thumbhash: orNull(it.thumbhash),
    telegramPreviewId: orNull(it.telegramPreviewId), previewEncrypted: it.telegramPreviewId ? 1 : 0,
    latitude: orNull(it.latitude), longitude: orNull(it.longitude),
    deviceAssetId: orNull(it.deviceAssetId), deviceId: orNull(it.deviceId),
    make: orNull(e.make), model: orNull(e.model), lensModel: orNull(e.lensModel),
    fNumber: orNull(e.fNumber), focalLength: orNull(e.focalLength), iso: orNull(e.iso),
    exposureTime: orNull(e.exposureTime), orientation: e.orientation != null ? String(e.orientation) : null,
    dateTimeOriginal: takenWith(it.dateTimeOriginal, it.timeZone),
    // The phone read the EXIF and the checksum; the worker's backfills, which
    // download and parse bytes, must never touch a photo it can't read.
    exifChecked: EXIF_PARSE_VERSION, checksumChecked: 1, heicThumbChecked: 1,
    encryptionVersion: 2, keySource: it.keySource, objectKey: it.objectKey,
    previewSize: orNull(it.previewSize), moovOffset: orNull(it.moovOffset), moovLength: orNull(it.moovLength),
    ext: orNull(it.ext),
  };
}

export async function postAssets(request: Request, db: any, uid: string): Promise<Response> {
  const body = await readBody(request);
  const items = body?.items;
  if (!Array.isArray(items) || items.length === 0 || items.length > MAX_ITEMS) {
    return json({ message: `items: 1 to ${MAX_ITEMS}` }, 400);
  }
  const pack = body.pack ?? null;
  const packWhy = pack === null ? null : packProblem(pack);
  if (packWhy) return json({ message: `pack: ${packWhy}` }, 400);

  const adapter = new D1Adapter(db);
  const now = new Date().toISOString();
  const results: Array<Record<string, unknown>> = new Array(items.length);
  // A sent id that turned out to be a copy of an existing photo, mapped to that
  // photo, so a Live Photo still in the same batch links to the row that stays.
  const resolved = new Map<string, string>();
  const rows: Array<{ index: number; row: Record<string, unknown> }> = [];
  const seenDevice = new Map<string, string>();
  const seenChecksum = new Map<string, string>();

  const valid = items.map((it: any) => problem(it));
  const ids = items.filter((_: any, i: number) => !valid[i]).map((it: any) => it.id as string);
  const existing = new Map<string, any>();
  for (let i = 0; i < ids.length; i += 80) {
    const part = ids.slice(i, i + 80);
    const found = await db.prepare(`SELECT id, ownerId FROM photos WHERE id IN (${part.map(() => '?').join(', ')})`).bind(...part).all();
    for (const r of found.results || []) existing.set(r.id, r);
  }
  const checksums = [...new Set(items.filter((it: any, i: number) => !valid[i] && it.checksum).map((it: any) => it.checksum as string))];
  const byChecksum = new Map<string, string>();
  for (const r of await adapter.getPhotosByChecksums(uid, checksums)) if (r.checksum) byChecksum.set(r.checksum, r.id);

  for (let i = 0; i < items.length; i++) {
    const it = items[i];
    if (valid[i]) { results[i] = { id: typeof it?.id === 'string' ? it.id.slice(0, 64) : null, error: valid[i] }; continue; }
    const own = existing.get(it.id);
    if (own) {
      // A retry finds its own row; an id another library holds is refused.
      results[i] = own.ownerId === uid ? { id: it.id, duplicateOf: it.id } : { id: it.id, error: 'id taken' };
      if (own.ownerId === uid) resolved.set(it.id, it.id);
      continue;
    }
    const deviceKey = it.deviceAssetId && it.deviceId ? `${it.deviceId}\n${it.deviceAssetId}\n${isVideo(it.mimeType)}` : null;
    let copyOf: string | null = (deviceKey && seenDevice.get(deviceKey)) || (it.checksum && seenChecksum.get(it.checksum)) || null;
    if (!copyOf && deviceKey) copyOf = (await adapter.getPhotoByDeviceAsset(uid, it.deviceAssetId, it.deviceId, isVideo(it.mimeType)))?.id ?? null;
    if (!copyOf && it.checksum) copyOf = byChecksum.get(it.checksum) ?? null;
    if (copyOf) {
      results[i] = { id: it.id, duplicateOf: copyOf };
      resolved.set(it.id, copyOf);
      continue;
    }
    const video = it.livePhotoVideoId ? (resolved.get(it.livePhotoVideoId) ?? it.livePhotoVideoId) : null;
    rows.push({ index: i, row: photoRow(it, uid, now, video) });
    resolved.set(it.id, it.id);
    if (deviceKey) seenDevice.set(deviceKey, it.id);
    if (it.checksum) seenChecksum.set(it.checksum, it.id);
  }

  // One batch: the rows and the pack go in together or not at all.
  const statements = rows.map(({ row }) => {
    const keys = Object.keys(row);
    return db.prepare(`INSERT INTO photos (${keys.join(', ')}) VALUES (${keys.map(() => '?').join(', ')}) ON CONFLICT(id) DO NOTHING`)
      .bind(...keys.map((k) => row[k]));
  });
  if (pack) {
    statements.push(db.prepare(`INSERT INTO packs (id, fileId, messageId, size, entries, createdAt) VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO NOTHING`).bind(pack.id, pack.fileId, pack.messageId, pack.size, pack.entries, now));
  }
  if (statements.length > 0) await db.batch(statements);

  // Read back what is there, so a request racing an identical one still answers truly.
  const written = new Set<string>();
  const want = rows.map(({ row }) => row.id as string);
  for (let i = 0; i < want.length; i += 80) {
    const part = want.slice(i, i + 80);
    const found = await db.prepare(`SELECT id FROM photos WHERE +ownerId = ? AND id IN (${part.map(() => '?').join(', ')})`).bind(uid, ...part).all();
    for (const r of found.results || []) written.add(r.id);
  }
  for (const { index, row } of rows) {
    results[index] = written.has(row.id as string) ? { id: row.id, created: true } : { id: row.id, error: 'not stored' };
  }
  let packResult: Record<string, unknown> | null = null;
  if (pack) {
    const stored = await db.prepare('SELECT fileId FROM packs WHERE id = ?').bind(pack.id).first();
    packResult = stored?.fileId === pack.fileId ? { id: pack.id, created: true } : { id: pack.id, error: 'id taken' };
  }
  return json({ results, pack: packResult });
}
