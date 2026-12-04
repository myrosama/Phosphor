//! Contract v2's change feed (K5a), on Linux's real SQL: the trigger DDL, the
//! phase A and phase B queries and their `+ownerId` forms are copied verbatim
//! from `workers/user-worker/src/changes.ts`, so a drift there breaks the
//! simulation. Only the page loop around them is ported. Its cursor is this
//! fake's own: the core treats every cursor as opaque.

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};

/// `ASSET_READ_COLUMNS` (changes.ts) plus the columns the fake's photos need.
const ASSET_READ_COLUMNS: &str = "id, ownerId, isTrashed, checksum, mimeType, fileName, fileSize, width, height, \
     duration, fileCreatedAt, uploadedAt, dateTimeOriginal, isFavorite, visibility, livePhotoVideoId, thumbhash, \
     telegramThumbId, thumbEncrypted, telegramPreviewId, previewEncrypted, make, model, lensModel, fNumber, \
     focalLength, iso, exposureTime, orientation, latitude, longitude, description, city, country, encryptionVersion";
/// Every photo column but `id`, `ownerId` and the bookkeeping ones logs (changes.ts).
const LOGGED: &str = "isTrashed, checksum, mimeType, fileName, fileSize, width, height, duration, fileCreatedAt, \
     uploadedAt, dateTimeOriginal, isFavorite, visibility, livePhotoVideoId, thumbhash, telegramThumbId, \
     thumbEncrypted, telegramPreviewId, previewEncrypted, make, model, lensModel, fNumber, focalLength, iso, \
     exposureTime, orientation, latitude, longitude, description, city, country, encryptionVersion";
const PACK_COLUMNS: &str = "id, fileId, messageId, size, entries, state, version";

// changes.ts, verbatim
fn phase_a_assets_sql() -> String {
    format!(
        "SELECT {ASSET_READ_COLUMNS} FROM photos WHERE +ownerId = ? AND id > ? ORDER BY id LIMIT ?"
    )
}
const PHASE_A_ALBUMS_SQL: &str = "SELECT * FROM albums WHERE id > ? ORDER BY id LIMIT ?";
const PHASE_A_MEMBERS_SQL: &str = "SELECT albumId, assetId FROM album_assets WHERE (albumId, assetId) > (?, ?) ORDER BY albumId, assetId LIMIT ?";
fn phase_a_packs_sql() -> String {
    format!("SELECT {PACK_COLUMNS} FROM packs WHERE id > ? ORDER BY id LIMIT ?")
}
const LOG_SQL: &str = "SELECT rev, kind, id, id2, tag FROM changes WHERE rev > ? AND kind IN ('asset', 'album', 'member', 'pack', 'library') ORDER BY rev LIMIT ?";
fn log_assets_sql() -> String {
    format!(
        "SELECT {ASSET_READ_COLUMNS} FROM photos
  WHERE id IN (SELECT id FROM changes WHERE kind = 'asset' AND rev > ? AND rev <= ?)"
    )
}
const LOG_ALBUMS_SQL: &str = "SELECT * FROM albums
  WHERE id IN (SELECT id FROM changes WHERE kind = 'album' AND rev > ? AND rev <= ?)";
fn log_packs_sql() -> String {
    format!(
        "SELECT {PACK_COLUMNS} FROM packs
  WHERE id IN (SELECT id FROM changes WHERE kind = 'pack' AND rev > ? AND rev <= ?)"
    )
}
const LOG_MEMBERS_SQL: &str = "SELECT DISTINCT c.id AS albumId, c.id2 AS assetId FROM changes c
  JOIN album_assets m ON m.albumId = c.id AND m.assetId = c.id2
  WHERE c.kind = 'member' AND c.rev > ? AND c.rev <= ?";

fn log(kind: &str, id: &str, id2: &str) -> String {
    format!(
        "BEGIN INSERT INTO changes (kind, id, id2, tag) VALUES ('{kind}', {id}, {id2}, abs(random() % 1000000007)); END"
    )
}

pub const OWNER: &str = "sim-user";
const MAX_PAGE_BYTES: usize = 256 * 1024;

pub struct Feed {
    pub db: Connection,
    /// Calls to `page`, and log-table rows read by them (the D1 cost, offline).
    pub calls: u64,
}

#[derive(Clone, Debug, PartialEq)]
struct Cursor {
    e: String,
    r: i64,
    k: String,
    i: String,
    j: String,
    t: i64,
    /// Phase A's position: table (0 assets, 1 albums, 2 members, 3 packs) and keys.
    a: Option<(i64, String, String)>,
}

impl Feed {
    pub fn new() -> Self {
        let db = Connection::open_in_memory().unwrap();
        // the tables the triggers name (the fake's photos hold the columns the feed reads)
        db.execute_batch(
            "CREATE TABLE photos (id TEXT PRIMARY KEY, ownerId TEXT NOT NULL, isTrashed INTEGER NOT NULL DEFAULT 0,
                 checksum TEXT, mimeType TEXT, fileName TEXT, fileSize INTEGER, width INTEGER, height INTEGER,
                 duration TEXT, fileCreatedAt TEXT, uploadedAt TEXT, dateTimeOriginal TEXT, isFavorite INTEGER DEFAULT 0,
                 visibility TEXT, livePhotoVideoId TEXT, thumbhash TEXT, telegramThumbId TEXT, thumbEncrypted INTEGER,
                 telegramPreviewId TEXT, previewEncrypted INTEGER, make TEXT, model TEXT, lensModel TEXT, fNumber REAL,
                 focalLength REAL, iso INTEGER, exposureTime TEXT, orientation TEXT, latitude REAL, longitude REAL,
                 description TEXT, city TEXT, country TEXT, encryptionVersion INTEGER,
                 exifChecked INTEGER, checksumChecked INTEGER, heicThumbChecked INTEGER, purgedAt TEXT);
             CREATE INDEX photos_owner ON photos (ownerId, id);
             CREATE TABLE albums (id TEXT PRIMARY KEY, albumName TEXT, description TEXT, createdAt TEXT,
                 updatedAt TEXT, albumThumbnailAssetId TEXT, sortOrder TEXT);
             CREATE TABLE album_assets (albumId TEXT NOT NULL, assetId TEXT NOT NULL, PRIMARY KEY (albumId, assetId));
             CREATE TABLE config (key TEXT PRIMARY KEY, value TEXT NOT NULL);",
        )
        .unwrap();
        // ensureChangeLog's DDL
        let mut ddl = vec![
            "CREATE TABLE IF NOT EXISTS changes (rev INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL, id2 TEXT NOT NULL DEFAULT '', tag INTEGER NOT NULL DEFAULT 0)".to_owned(),
            "CREATE TABLE IF NOT EXISTS library (id INTEGER PRIMARY KEY CHECK (id = 1), kdf TEXT, masterKeyWrap TEXT, version INTEGER NOT NULL DEFAULT 0, updatedAt TEXT)".to_owned(),
            "CREATE TABLE IF NOT EXISTS packs (id TEXT PRIMARY KEY, fileId TEXT NOT NULL, messageId INTEGER NOT NULL, size INTEGER NOT NULL, entries TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'live', version INTEGER NOT NULL DEFAULT 0, createdAt TEXT NOT NULL, retiredAt TEXT)".to_owned(),
        ];
        let triggers: [(&str, String); 12] = [
            (
                "changes_photo_insert",
                format!("AFTER INSERT ON photos {}", log("asset", "NEW.id", "''")),
            ),
            (
                "changes_photo_delete",
                format!("AFTER DELETE ON photos {}", log("asset", "OLD.id", "''")),
            ),
            (
                "changes_album_insert",
                format!("AFTER INSERT ON albums {}", log("album", "NEW.id", "''")),
            ),
            (
                "changes_album_update",
                format!("AFTER UPDATE ON albums {}", log("album", "NEW.id", "''")),
            ),
            (
                "changes_album_delete",
                format!("AFTER DELETE ON albums {}", log("album", "OLD.id", "''")),
            ),
            (
                "changes_member_insert",
                format!(
                    "AFTER INSERT ON album_assets {}",
                    log("member", "NEW.albumId", "NEW.assetId")
                ),
            ),
            (
                "changes_member_delete",
                format!(
                    "AFTER DELETE ON album_assets {}",
                    log("member", "OLD.albumId", "OLD.assetId")
                ),
            ),
            (
                "changes_pack_insert",
                format!("AFTER INSERT ON packs {}", log("pack", "NEW.id", "''")),
            ),
            (
                "changes_pack_update",
                format!("AFTER UPDATE ON packs {}", log("pack", "NEW.id", "''")),
            ),
            (
                "changes_pack_delete",
                format!("AFTER DELETE ON packs {}", log("pack", "OLD.id", "''")),
            ),
            (
                "changes_library_insert",
                format!("AFTER INSERT ON library {}", log("library", "'1'", "''")),
            ),
            (
                "changes_library_update",
                format!("AFTER UPDATE ON library {}", log("library", "'1'", "''")),
            ),
        ];
        for (name, body) in triggers {
            ddl.push(format!("CREATE TRIGGER IF NOT EXISTS {name} {body}"));
        }
        ddl.push(format!(
            "CREATE TRIGGER changes_photo_update AFTER UPDATE OF {LOGGED} ON photos {}",
            log("asset", "NEW.id", "''")
        ));
        for statement in ddl {
            db.execute(&statement, []).unwrap();
        }
        db.execute(
            "INSERT OR IGNORE INTO config (key, value) VALUES ('changeLogEpoch', 'epoch-1')",
            [],
        )
        .unwrap();
        Self { db, calls: 0 }
    }

    /// A broken log repaired: a new epoch, so every phone starts again.
    pub fn new_epoch(&self, epoch: &str) {
        self.db
            .execute(
                "UPDATE config SET value = ?1 WHERE key = 'changeLogEpoch'",
                [epoch],
            )
            .unwrap();
    }

    fn epoch(&self) -> String {
        self.db
            .query_row(
                "SELECT value FROM config WHERE key = 'changeLogEpoch'",
                [],
                |r| r.get(0),
            )
            .unwrap()
    }

    fn log_end(&self) -> (i64, String, String, String, i64) {
        self.db
            .query_row(
                "SELECT rev, kind, id, id2, tag FROM changes ORDER BY rev DESC LIMIT 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()
            .unwrap()
            .unwrap_or((0, String::new(), String::new(), String::new(), 0))
    }

    /// One page, as `changes()` in changes.ts builds it.
    pub fn page(&mut self, raw: Option<&str>, limit: usize) -> Value {
        self.calls += 1;
        let epoch = self.epoch();
        let reset = json!({"cursor": null, "hasMore": false, "reset": true, "assets": [], "deleted": [],
            "albums": [], "albumsDeleted": [], "albumAssets": {"added": [], "removed": []},
            "packs": [], "packsDeleted": [], "library": null});
        let mut c = match raw {
            Some(raw) => {
                let Some(d) = decode(raw).filter(|d| d.e == epoch) else {
                    return reset;
                };
                if d.r > 0 {
                    let at: Option<(String, String, String, i64)> = self
                        .db
                        .query_row(
                            "SELECT kind, id, id2, tag FROM changes WHERE rev = ?",
                            [d.r],
                            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                        )
                        .optional()
                        .unwrap();
                    if at != Some((d.k.clone(), d.i.clone(), d.j.clone(), d.t)) {
                        return reset;
                    }
                }
                d
            }
            None => {
                let (r, k, i, j, t) = self.log_end();
                Cursor {
                    e: epoch,
                    r,
                    k,
                    i,
                    j,
                    t,
                    a: Some((0, String::new(), String::new())),
                }
            }
        };
        let mut page = Page::default();
        if let Some((mut table, mut k1, mut k2)) = c.a.clone() {
            let mut budget = limit;
            while table < 4 {
                let rows = self.phase_a(table, &k1, &k2, budget + 1);
                let mut taken = 0;
                for row in rows.iter().take(budget) {
                    let ok = match table {
                        0 if row["isTrashed"].as_i64().unwrap_or(0) != 0 => {
                            page.add("deleted", row["id"].clone())
                        }
                        0 => page.add("assets", asset_row(row)),
                        1 => page.add("albums", album_row(row)),
                        2 => page.add_member(true, row["albumId"].clone(), row["assetId"].clone()),
                        _ => page.add("packs", pack_row(row)),
                    };
                    if !ok {
                        break;
                    }
                    taken += 1;
                    (k1, k2) = if table == 2 {
                        (str_of(&row["albumId"]), str_of(&row["assetId"]))
                    } else {
                        (str_of(&row["id"]), String::new())
                    };
                }
                if taken < rows.len() {
                    c.a = Some((table, k1, k2));
                    return page.body(&c, true);
                }
                table += 1;
                k1.clear();
                k2.clear();
                budget -= taken;
                if budget == 0 && table < 4 {
                    c.a = Some((table, String::new(), String::new()));
                    return page.body(&c, true);
                }
            }
            if let Some(lib) = self.library() {
                page.library = Some(lib);
            }
            c.a = None;
            if page.count > 0 {
                let more = self.log_end().0 > c.r;
                return page.body(&c, more);
            }
        }
        for _round in 0..8 {
            let window = self.log_rows(c.r, limit + 1);
            let more_rows = window.len() > limit;
            let window = &window[..window.len().min(limit)];
            if window.is_empty() {
                return page.body(&c, false);
            }
            let (lo, hi) = (c.r, window[window.len() - 1].0);
            let assets = self.by_id(&log_assets_sql(), lo, hi, "id");
            let albums = self.by_id(LOG_ALBUMS_SQL, lo, hi, "id");
            let packs = self.by_id(&log_packs_sql(), lo, hi, "id");
            let members: std::collections::HashSet<(String, String)> = self
                .rows(LOG_MEMBERS_SQL, params![lo, hi])
                .iter()
                .map(|m| (str_of(&m["albumId"]), str_of(&m["assetId"])))
                .collect();
            let library = self.library();
            let mut sent = std::collections::HashSet::new();
            let mut full = false;
            for (rev, kind, id, id2, tag) in window {
                let key = format!("{kind}\n{id}\n{id2}");
                if !sent.contains(&key) {
                    let ok = match kind.as_str() {
                        "asset" => match assets.get(id) {
                            Some(p) if str_of(&p["ownerId"]) != OWNER => true,
                            Some(p) if p["isTrashed"].as_i64().unwrap_or(0) == 0 => {
                                page.add("assets", asset_row(p))
                            }
                            _ => page.add("deleted", json!(id)),
                        },
                        "album" => match albums.get(id) {
                            Some(a) => page.add("albums", album_row(a)),
                            None => page.add("albumsDeleted", json!(id)),
                        },
                        "member" => page.add_member(
                            members.contains(&(id.clone(), id2.clone())),
                            json!(id),
                            json!(id2),
                        ),
                        "pack" => match packs.get(id) {
                            Some(p) => page.add("packs", pack_row(p)),
                            None => page.add("packsDeleted", json!(id)),
                        },
                        _ => {
                            if let Some(lib) = &library {
                                page.library = Some(lib.clone());
                            }
                            true
                        }
                    };
                    if !ok {
                        full = true;
                        break;
                    }
                    sent.insert(key);
                }
                (c.r, c.k, c.i, c.j, c.t) = (*rev, kind.clone(), id.clone(), id2.clone(), *tag);
            }
            let more = full || more_rows;
            if page.count > 0 || !more {
                return page.body(&c, more);
            }
        }
        page.body(&c, true)
    }

    fn phase_a(&self, table: i64, k1: &str, k2: &str, n: usize) -> Vec<Value> {
        let n = n as i64;
        match table {
            0 => self.rows(&phase_a_assets_sql(), params![OWNER, k1, n]),
            1 => self.rows(PHASE_A_ALBUMS_SQL, params![k1, n]),
            2 => self.rows(PHASE_A_MEMBERS_SQL, params![k1, k2, n]),
            _ => self.rows(&phase_a_packs_sql(), params![k1, n]),
        }
    }

    fn log_rows(&self, after: i64, n: usize) -> Vec<(i64, String, String, String, i64)> {
        let mut q = self.db.prepare(LOG_SQL).unwrap();
        q.query_map(params![after, n as i64], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
        })
        .unwrap()
        .map(Result::unwrap)
        .collect()
    }

    fn library(&self) -> Option<Value> {
        self.db
            .query_row("SELECT kdf, masterKeyWrap, version FROM library WHERE id = 1", [], |r| {
                Ok(json!({"kdf": r.get::<_, Option<String>>(0)?, "masterKeyWrap": r.get::<_, Option<String>>(1)?,
                    "version": r.get::<_, i64>(2)?}))
            })
            .optional()
            .unwrap()
            .filter(|l| !l["kdf"].is_null() || !l["masterKeyWrap"].is_null())
    }

    fn by_id(
        &self,
        sql: &str,
        lo: i64,
        hi: i64,
        key: &str,
    ) -> std::collections::HashMap<String, Value> {
        self.rows(sql, params![lo, hi])
            .into_iter()
            .map(|r| (str_of(&r[key]), r))
            .collect()
    }

    /// Rows as JSON objects by column name (as D1 answers).
    pub fn rows(&self, sql: &str, p: impl rusqlite::Params) -> Vec<Value> {
        let mut q = self.db.prepare(sql).unwrap();
        let names: Vec<String> = q.column_names().map(str::to_owned).collect();
        q.query_map(p, |r| {
            let mut o = serde_json::Map::new();
            for (i, n) in names.iter().enumerate() {
                let v = match r.get_ref(i)? {
                    rusqlite::types::ValueRef::Null => Value::Null,
                    rusqlite::types::ValueRef::Integer(x) => json!(x),
                    rusqlite::types::ValueRef::Real(x) => json!(x),
                    rusqlite::types::ValueRef::Text(t) => json!(String::from_utf8_lossy(t)),
                    rusqlite::types::ValueRef::Blob(_) => Value::Null,
                };
                o.insert(n.clone(), v);
            }
            Ok(Value::Object(o))
        })
        .unwrap()
        .map(Result::unwrap)
        .collect()
    }
}

impl Default for Feed {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Default)]
struct Page {
    lists: serde_json::Map<String, Value>,
    added: Vec<Value>,
    removed: Vec<Value>,
    library: Option<Value>,
    count: usize,
    bytes: usize,
}

impl Page {
    /// Adds an item unless the page is full; the first item always fits.
    fn add(&mut self, list: &str, item: Value) -> bool {
        let size = item.to_string().len() + 1;
        if self.count > 0 && self.bytes + size > MAX_PAGE_BYTES {
            return false;
        }
        self.lists
            .entry(list.to_owned())
            .or_insert_with(|| json!([]))
            .as_array_mut()
            .unwrap()
            .push(item);
        self.count += 1;
        self.bytes += size;
        true
    }

    fn add_member(&mut self, added: bool, album: Value, asset: Value) -> bool {
        let pair = json!([album, asset]);
        if self.count > 0 && self.bytes + pair.to_string().len() > MAX_PAGE_BYTES {
            return false;
        }
        if added {
            self.added.push(pair)
        } else {
            self.removed.push(pair)
        }
        self.count += 1;
        true
    }

    fn body(self, c: &Cursor, has_more: bool) -> Value {
        let list = |name: &str| self.lists.get(name).cloned().unwrap_or_else(|| json!([]));
        json!({"cursor": encode(c), "hasMore": has_more, "reset": false,
            "assets": list("assets"), "deleted": list("deleted"), "albums": list("albums"),
            "albumsDeleted": list("albumsDeleted"), "albumAssets": {"added": self.added, "removed": self.removed},
            "packs": list("packs"), "packsDeleted": list("packsDeleted"), "library": self.library})
    }
}

fn str_of(v: &Value) -> String {
    v.as_str().map(str::to_owned).unwrap_or_default()
}

/// changes.ts's `assetRow`, for the columns the fake fills (no capture time: its `localDateTime` is null).
fn asset_row(p: &Value) -> Value {
    let mime = p["mimeType"].as_str().unwrap_or("application/octet-stream");
    let video = p["livePhotoVideoId"].is_null() && mime.starts_with("video/");
    let thumb = p["telegramThumbId"]
        .as_str()
        .map(|f| json!({"fileId": f, "encrypted": p["thumbEncrypted"].as_i64() == Some(1)}));
    let preview = p["telegramPreviewId"]
        .as_str()
        .map(|f| json!({"fileId": f, "encrypted": p["previewEncrypted"].as_i64() == Some(1)}));
    json!({
        "id": p["id"], "type": if video { "VIDEO" } else { "IMAGE" }, "mimeType": mime,
        "fileName": p["fileName"].as_str().unwrap_or(""), "fileSize": p["fileSize"].as_i64().unwrap_or(0),
        "width": p["width"].as_i64().unwrap_or(0), "height": p["height"].as_i64().unwrap_or(0),
        "durationMs": null, "takenAt": p["fileCreatedAt"].as_str().or(p["uploadedAt"].as_str()),
        "localDateTime": null, "timeZone": null,
        "isFavorite": p["isFavorite"].as_i64().unwrap_or(0) != 0,
        "visibility": p["visibility"].as_str().unwrap_or("timeline"),
        "livePhotoVideoId": p["livePhotoVideoId"], "thumbhash": p["thumbhash"],
        "thumb": thumb, "preview": preview, "city": p["city"], "country": p["country"],
        "encryptionVersion": p["encryptionVersion"],
    })
}

fn album_row(a: &Value) -> Value {
    json!({"id": a["id"], "name": a["albumName"].as_str().unwrap_or(""), "description": a["description"],
        "createdAt": a["createdAt"], "updatedAt": a["updatedAt"], "thumbnailAssetId": a["albumThumbnailAssetId"],
        "order": if a["sortOrder"].as_str() == Some("asc") { "asc" } else { "desc" }})
}

fn pack_row(p: &Value) -> Value {
    json!({"id": p["id"], "fileId": p["fileId"], "messageId": p["messageId"], "size": p["size"],
        "entries": p["entries"], "state": p["state"], "version": p["version"]})
}

/// This fake's cursor: hex of its JSON (the core never reads inside one).
fn encode(c: &Cursor) -> String {
    let a = c.a.clone().map(|(t, k1, k2)| json!([t, k1, k2]));
    let raw =
        json!({"e": c.e, "r": c.r, "k": c.k, "i": c.i, "j": c.j, "t": c.t, "a": a}).to_string();
    raw.bytes().map(|b| format!("{b:02x}")).collect()
}

fn decode(raw: &str) -> Option<Cursor> {
    if raw.len() > 8192 || !raw.len().is_multiple_of(2) {
        return None;
    }
    let bytes: Option<Vec<u8>> = (0..raw.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(raw.get(i..i + 2)?, 16).ok())
        .collect();
    let v: Value = serde_json::from_slice(&bytes?).ok()?;
    let a = match &v["a"] {
        Value::Null => None,
        a => Some((
            a[0].as_i64()?,
            a[1].as_str()?.to_owned(),
            a[2].as_str()?.to_owned(),
        )),
    };
    Some(Cursor {
        e: v["e"].as_str()?.to_owned(),
        r: v["r"].as_i64()?,
        k: v["k"].as_str()?.to_owned(),
        i: v["i"].as_str()?.to_owned(),
        j: v["j"].as_str()?.to_owned(),
        t: v["t"].as_i64()?,
        a,
    })
}
