//! The library index (K2, `docs/mobile/plans/K2-index.md`): one SQLite file per account, so the grid opens
//! from the phone and never waits for the network, and a picture's storage fields are fetched from the worker
//! at most once per device.
//!
//! Until contract v2's change feed exists it is filled from today's routes: the worker's month list, then each
//! month's columns; a month's answer replaces that month. Columns the sync does not set (`extension`, the stored
//! manifests) are never touched by it, so fields a newer core wrote survive an older core's sync.

use std::path::Path;
use std::sync::Mutex;

use rusqlite::{Connection, OptionalExtension, params};

use crate::CoreError;
use crate::worker::AssetManifest;

/// A stored manifest is asked for again after this long (a "Fix Videos" rendition, say).
pub const MANIFEST_KEEP_SECS: u64 = 30 * 24 * 3600;
/// A manifest without its thumbnail is asked for again this soon: the worker makes some thumbnails later.
pub const THUMBLESS_KEEP_SECS: u64 = 10 * 60;
/// A video's manifest is asked for again after a day: the worker adds a playable copy or replaces the file later.
pub const VIDEO_KEEP_SECS: u64 = 24 * 3600;
/// An id the bulk route did not return (a partner's, deleted) is asked for again after a day.
pub const MISSING_KEEP_SECS: u64 = 24 * 3600;

/// The schema this core writes; `PRAGMA user_version`. Forward-only migrations.
const SCHEMA: i64 = 2;

/// One asset as the grid needs it: the worker's `timeline/bucket` columns, one row.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Row {
    pub id: String,
    pub is_image: bool,
    pub is_favorite: bool,
    /// UTC as the worker sends it.
    pub file_created_at: String,
    pub local_offset_hours: Option<f64>,
    pub ratio: Option<f64>,
    pub duration_ms: Option<i64>,
    pub live_photo_video_id: Option<String>,
    pub city: Option<String>,
    pub country: Option<String>,
    pub thumbhash: Option<String>,
    pub created_at: Option<String>,
    pub owner_id: Option<String>,
    /// "timeline", "archive" (hidden), …
    pub visibility: Option<String>,
}

/// A month as the worker lists it: its bucket id and how many items it holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Month {
    pub bucket: String,
    pub count: u32,
}

pub struct Index {
    conn: Mutex<Connection>,
}

fn failed(e: rusqlite::Error) -> CoreError {
    CoreError::Internal(format!("library index: {e}"))
}

impl Index {
    pub fn open(path: &Path) -> Result<Self, CoreError> {
        let conn = Connection::open(path).map_err(failed)?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;",
        )
        .map_err(failed)?;
        let version: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .map_err(failed)?;
        match version {
            0 => conn
                .execute_batch(
                    "BEGIN;
                     CREATE TABLE months (bucket TEXT PRIMARY KEY, count INTEGER NOT NULL,
                         loaded INTEGER NOT NULL DEFAULT 0);
                     CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                     CREATE TABLE assets (
                         id TEXT PRIMARY KEY,
                         month TEXT NOT NULL,
                         pos INTEGER NOT NULL,
                         is_image INTEGER NOT NULL,
                         is_favorite INTEGER NOT NULL,
                         file_created_at TEXT NOT NULL,
                         local_offset_hours REAL,
                         ratio REAL,
                         duration_ms INTEGER,
                         live_photo_video_id TEXT,
                         city TEXT,
                         country TEXT,
                         thumbhash TEXT,
                         created_at TEXT,
                         owner_id TEXT,
                         visibility TEXT,
                         extension TEXT
                     );
                     CREATE INDEX assets_by_month ON assets (month, pos);
                     CREATE TABLE manifests (id TEXT PRIMARY KEY, json TEXT NOT NULL, fetched_at INTEGER NOT NULL);
                     PRAGMA user_version = 1;
                     COMMIT;",
                )
                .map_err(failed)?,
            1 | SCHEMA => {}
            // Derived data: a newer app's index is refused, never rewritten; the caller rebuilds it from the worker.
            newer => {
                return Err(CoreError::Internal(format!(
                    "the library index was written by a newer app (schema {newer}); it will be rebuilt"
                )));
            }
        }
        if version < 2 {
            // K5a: the change feed's tables. Memberships have no foreign keys: one can come before its album.
            conn.execute_batch(
                "BEGIN;
                 ALTER TABLE assets ADD COLUMN sync_gen INTEGER;
                 CREATE INDEX assets_by_live ON assets (live_photo_video_id);
                 CREATE TABLE albums (id TEXT PRIMARY KEY, json TEXT NOT NULL);
                 CREATE TABLE album_assets (album_id TEXT NOT NULL, asset_id TEXT NOT NULL,
                     PRIMARY KEY (album_id, asset_id));
                 CREATE TABLE packs (id TEXT PRIMARY KEY, json TEXT NOT NULL);
                 PRAGMA user_version = 2;
                 COMMIT;",
            )
            .map_err(failed)?;
        }
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    fn conn(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn set_months(&self, months: &[Month]) -> Result<(), CoreError> {
        let mut conn = self.conn();
        // IMMEDIATE: the write lock is taken at BEGIN, so another connection (a core still finishing after a restart)
        // makes this wait out busy_timeout; a read that upgrades to a write is refused at once instead
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        let keep: std::collections::HashSet<&str> =
            months.iter().map(|m| m.bucket.as_str()).collect();
        let stored: Vec<String> = {
            let mut q = tx.prepare("SELECT bucket FROM months").map_err(failed)?;
            q.query_map([], |r| r.get(0))
                .map_err(failed)?
                .collect::<Result<_, _>>()
                .map_err(failed)?
        };
        for gone in stored.iter().filter(|b| !keep.contains(b.as_str())) {
            // an asset's stored manifest goes with its row: a deleted asset never opens from old file ids
            tx.execute(
                "DELETE FROM manifests WHERE id IN (SELECT id FROM assets WHERE month = ?1)",
                [gone],
            )
            .map_err(failed)?;
            tx.execute("DELETE FROM assets WHERE month = ?1", [gone])
                .map_err(failed)?;
            tx.execute("DELETE FROM months WHERE bucket = ?1", [gone])
                .map_err(failed)?;
        }
        for m in months {
            tx.execute(
                "INSERT INTO months (bucket, count) VALUES (?1, ?2) ON CONFLICT(bucket) DO UPDATE SET count = excluded.count",
                params![m.bucket, m.count],
            )
            .map_err(failed)?;
        }
        tx.commit().map_err(failed)
    }

    pub fn months(&self) -> Result<Vec<Month>, CoreError> {
        let conn = self.conn();
        let mut q = conn
            .prepare("SELECT bucket, count FROM months ORDER BY bucket DESC")
            .map_err(failed)?;
        q.query_map([], |r| {
            Ok(Month {
                bucket: r.get(0)?,
                count: r.get(1)?,
            })
        })
        .map_err(failed)?
        .collect::<Result<_, _>>()
        .map_err(failed)
    }

    pub fn replace_month(&self, bucket: &str, rows: &[Row]) -> Result<(), CoreError> {
        let mut conn = self.conn();
        // IMMEDIATE: the write lock is taken at BEGIN, so another connection (a core still finishing after a restart)
        // makes this wait out busy_timeout; a read that upgrades to a write is refused at once instead
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        let listed: std::collections::HashSet<&str> = rows.iter().map(|r| r.id.as_str()).collect();
        let stored: Vec<String> = {
            let mut q = tx
                .prepare("SELECT id FROM assets WHERE month = ?1")
                .map_err(failed)?;
            q.query_map([bucket], |r| r.get(0))
                .map_err(failed)?
                .collect::<Result<_, _>>()
                .map_err(failed)?
        };
        for gone in stored.iter().filter(|id| !listed.contains(id.as_str())) {
            tx.execute("DELETE FROM manifests WHERE id = ?1", [gone])
                .map_err(failed)?;
            tx.execute("DELETE FROM assets WHERE id = ?1", [gone])
                .map_err(failed)?;
        }
        tx.execute("UPDATE months SET loaded = 1 WHERE bucket = ?1", [bucket])
            .map_err(failed)?;
        for (pos, r) in rows.iter().enumerate() {
            let pos = i64::try_from(pos)
                .map_err(|_| CoreError::Internal("a month too large".to_owned()))?;
            // only the grid's columns: `extension` and the stored manifests are never touched by a sync
            tx.execute(
                "INSERT INTO assets (id, month, pos, is_image, is_favorite, file_created_at, local_offset_hours, ratio,
                     duration_ms, live_photo_video_id, city, country, thumbhash, created_at, owner_id, visibility)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)
                 ON CONFLICT(id) DO UPDATE SET month = excluded.month, pos = excluded.pos, is_image = excluded.is_image,
                     is_favorite = excluded.is_favorite, file_created_at = excluded.file_created_at,
                     local_offset_hours = excluded.local_offset_hours, ratio = excluded.ratio,
                     duration_ms = excluded.duration_ms, live_photo_video_id = excluded.live_photo_video_id,
                     city = excluded.city, country = excluded.country, thumbhash = excluded.thumbhash,
                     created_at = excluded.created_at, owner_id = excluded.owner_id, visibility = excluded.visibility",
                params![
                    r.id, bucket, pos, r.is_image, r.is_favorite, r.file_created_at, r.local_offset_hours, r.ratio,
                    r.duration_ms, r.live_photo_video_id, r.city, r.country, r.thumbhash, r.created_at, r.owner_id,
                    r.visibility
                ],
            )
            .map_err(failed)?;
        }
        tx.commit().map_err(failed)
    }

    /// Up to `n` shown assets on each side of `id` in the timeline's order
    /// (newest month first, then the worker's position), nearest first,
    /// alternating sides: what the grid shows next whichever way it moves (K4.2).
    pub fn neighbours(&self, id: &str, n: usize) -> Result<Vec<String>, CoreError> {
        let conn = self.conn();
        let Some((month, pos)) = conn
            .query_row("SELECT month, pos FROM assets WHERE id = ?1", [id], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
            })
            .optional()
            .map_err(failed)?
        else {
            return Ok(Vec::new());
        };
        let n = i64::try_from(n).unwrap_or(i64::MAX);
        let shown = "(visibility IS NULL OR visibility != 'archive')";
        let ids = |sql: &str, p: &[&dyn rusqlite::ToSql]| -> Result<Vec<String>, CoreError> {
            let mut q = conn.prepare(sql).map_err(failed)?;
            q.query_map(p, |r| r.get(0))
                .map_err(failed)?
                .collect::<Result<_, _>>()
                .map_err(failed)
        };
        // (condition, order) within the month, then beyond it
        let side = |same: [&str; 2], beyond: [&str; 2]| -> Result<Vec<String>, CoreError> {
            let [same_where, same_order] = same;
            let [beyond_where, beyond_order] = beyond;
            let mut out = ids(
                &format!(
                    "SELECT id FROM assets WHERE month = ?1 AND {same_where} AND {shown} ORDER BY {same_order} LIMIT ?3"
                ),
                &[&month, &pos, &n],
            )?;
            out.extend(ids(
                &format!("SELECT id FROM assets WHERE {beyond_where} AND {shown} ORDER BY {beyond_order} LIMIT ?2"),
                &[&month, &n],
            )?);
            out.truncate(usize::try_from(n).unwrap_or(usize::MAX));
            Ok(out)
        };
        let after = side(["pos > ?2", "pos"], ["month < ?1", "month DESC, pos"])?;
        let before = side(["pos < ?2", "pos DESC"], ["month > ?1", "month, pos DESC"])?;
        let mut out = Vec::with_capacity(after.len() + before.len());
        let (mut a, mut b) = (after.into_iter(), before.into_iter());
        loop {
            match (a.next(), b.next()) {
                (None, None) => return Ok(out),
                (x, y) => out.extend(x.into_iter().chain(y)),
            }
        }
    }

    pub fn month(&self, bucket: &str) -> Result<Vec<Row>, CoreError> {
        let conn = self.conn();
        let mut q = conn
            .prepare(
                "SELECT id, is_image, is_favorite, file_created_at, local_offset_hours, ratio, duration_ms,
                        live_photo_video_id, city, country, thumbhash, created_at, owner_id, visibility
                 FROM assets WHERE month = ?1 AND id NOT IN (SELECT live_photo_video_id FROM assets
                     WHERE live_photo_video_id IS NOT NULL)
                 ORDER BY pos, file_created_at DESC, id",
            )
            .map_err(failed)?;
        q.query_map([bucket], |r| {
            Ok(Row {
                id: r.get(0)?,
                is_image: r.get(1)?,
                is_favorite: r.get(2)?,
                file_created_at: r.get(3)?,
                local_offset_hours: r.get(4)?,
                ratio: r.get(5)?,
                duration_ms: r.get(6)?,
                live_photo_video_id: r.get(7)?,
                city: r.get(8)?,
                country: r.get(9)?,
                thumbhash: r.get(10)?,
                created_at: r.get(11)?,
                owner_id: r.get(12)?,
                visibility: r.get(13)?,
            })
        })
        .map_err(failed)?
        .collect::<Result<_, _>>()
        .map_err(failed)
    }

    /// Whether the month's rows were ever stored, and how many of them the timeline shows (the app's check that a
    /// month matches its count: hidden items are in the worker's month answer but not in its count).
    pub fn month_state(&self, bucket: &str) -> Result<(bool, u32), CoreError> {
        let conn = self.conn();
        let loaded: bool = conn
            .query_row(
                "SELECT loaded FROM months WHERE bucket = ?1",
                [bucket],
                |r| r.get(0),
            )
            .optional()
            .map_err(failed)?
            .unwrap_or(false);
        let shown: u32 = conn
            .query_row(
                "SELECT COUNT(*) FROM assets WHERE month = ?1 AND (visibility IS NULL OR visibility != 'archive')",
                [bucket],
                |r| r.get(0),
            )
            .map_err(failed)?;
        Ok((loaded, shown))
    }

    /// The app changed something in this month (a favourite, a delete): the next sync fetches it again.
    pub fn month_changed(&self, bucket: &str) -> Result<(), CoreError> {
        self.conn()
            .execute("UPDATE months SET loaded = 0 WHERE bucket = ?1", [bucket])
            .map(|_| ())
            .map_err(failed)
    }

    /// The app took an asset out of the timeline (hidden, deleted): gone from the index at once, and its month
    /// fetched again by the next sync, so a launch before that sync never shows it again.
    pub fn remove_asset(&self, id: &str) -> Result<(), CoreError> {
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        tx.execute(
            "UPDATE months SET loaded = 0 WHERE bucket = (SELECT month FROM assets WHERE id = ?1)",
            [id],
        )
        .map_err(failed)?;
        tx.execute("DELETE FROM manifests WHERE id = ?1", [id])
            .map_err(failed)?;
        tx.execute("DELETE FROM assets WHERE id = ?1", [id])
            .map_err(failed)?;
        tx.commit().map_err(failed)
    }

    pub fn meta(&self, key: &str) -> Result<Option<String>, CoreError> {
        self.conn()
            .query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
            .optional()
            .map_err(failed)
    }

    pub fn set_meta(&self, key: &str, value: &str) -> Result<(), CoreError> {
        self.conn()
            .execute(
                "INSERT INTO meta (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![key, value],
            )
            .map(|_| ())
            .map_err(failed)
    }

    /// The stored manifest if it was fetched at or after `fresh_since` (UTC seconds).
    pub fn manifest(&self, id: &str, fresh_since: u64) -> Result<Option<String>, CoreError> {
        self.conn()
            .query_row(
                "SELECT json FROM manifests WHERE id = ?1 AND fetched_at >= ?2",
                params![id, i64::try_from(fresh_since).unwrap_or(i64::MAX)],
                |r| r.get(0),
            )
            .optional()
            .map_err(failed)
    }

    /// Keeps an asset's manifest for `MANIFEST_KEEP_SECS` (a video's for `VIDEO_KEEP_SECS`), or only `THUMBLESS_KEEP_SECS` while it has no
    /// thumbnail (stored as if fetched earlier, so it falls out of date sooner).
    pub fn keep_manifest(
        &self,
        id: &str,
        manifest: &AssetManifest,
        now_unix: u64,
    ) -> Result<(), CoreError> {
        self.keep_manifests(&[(id, manifest)], &[], now_unix)
    }

    /// The bulk route did not return this id: an empty mark for `MISSING_KEEP_SECS`, so it is not asked for on every
    /// sync (opening it still asks the single route: an empty mark is no manifest).
    pub fn keep_missing(&self, id: &str, now_unix: u64) -> Result<(), CoreError> {
        self.keep_manifests(&[], &[id], now_unix)
    }

    /// `keep_manifest` and `keep_missing` for one answer of the bulk route, in one transaction: a commit per asset
    /// held the index through a whole first sync, and the launch's reads waited behind it (K2 Gate 2, 50,000 items).
    pub fn keep_manifests(
        &self,
        found: &[(&str, &AssetManifest)],
        missing: &[&str],
        now_unix: u64,
    ) -> Result<(), CoreError> {
        let missing_at = now_unix.saturating_sub(MANIFEST_KEEP_SECS - MISSING_KEEP_SECS);
        // serialised before the lock, so the UI's reads wait only for the inserts
        let mut rows = Vec::with_capacity(found.len() + missing.len());
        for (id, manifest) in found {
            let json = serde_json::to_string(manifest)
                .map_err(|e| CoreError::Internal(format!("manifest: {e}")))?;
            if json.len() > crate::worker::MANIFEST_CAP {
                // never kept (opening it asks the single route), but marked so the bulk step waits a day for it
                rows.push((*id, String::new(), missing_at));
                continue;
            }
            // a v2 photo has no thumbnail file until packs (K5): its preview stands in, so it is not "thumbless"
            let life = if manifest.thumb_id.is_empty() && !manifest.is_v2() {
                THUMBLESS_KEEP_SECS
            } else if manifest.mime_type.starts_with("video/") {
                VIDEO_KEEP_SECS
            } else {
                MANIFEST_KEEP_SECS
            };
            rows.push((
                *id,
                json,
                now_unix.saturating_sub(MANIFEST_KEEP_SECS - life),
            ));
        }
        rows.extend(missing.iter().map(|id| (*id, String::new(), missing_at)));
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        for (id, json, at) in &rows {
            put_manifest(&tx, id, json, *at)?;
        }
        tx.commit().map_err(failed)
    }

    /// The assets with no manifest fetched at or after `fresh_since`, newest month first.
    pub fn without_manifest(&self, fresh_since: u64) -> Result<Vec<String>, CoreError> {
        let conn = self.conn();
        let mut q = conn
            .prepare(
                "SELECT a.id FROM assets a LEFT JOIN manifests m ON m.id = a.id AND m.fetched_at >= ?1
                 WHERE m.id IS NULL ORDER BY a.month DESC, a.pos",
            )
            .map_err(failed)?;
        q.query_map([i64::try_from(fresh_since).unwrap_or(i64::MAX)], |r| {
            r.get(0)
        })
        .map_err(failed)?
        .collect::<Result<_, _>>()
        .map_err(failed)
    }

    /// Forgets a stored manifest the storage no longer agrees with (the asset's files changed).
    pub fn forget_manifest(&self, id: &str) -> Result<(), CoreError> {
        self.conn()
            .execute("DELETE FROM manifests WHERE id = ?1", [id])
            .map(|_| ())
            .map_err(failed)
    }

    /// The change feed's cursor (K5a), `None` before a first sync or after a reset.
    pub fn changes_cursor(&self) -> Result<Option<String>, CoreError> {
        self.meta("changes_cursor")
    }

    /// A first sync (or one after `reset`) starts: rows it does not send by
    /// its end are gone (`finish_full_sync`).
    pub fn begin_full_sync(&self) -> Result<(), CoreError> {
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        // a counter, never the clock: two full syncs within one second must not share a generation
        let generation: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(CAST(value AS INTEGER)), 0) + 1 FROM meta WHERE key = 'changes_gen_seq'",
                [],
                |r| r.get(0),
            )
            .map_err(failed)?;
        let generation = generation.to_string();
        put_meta(&tx, "changes_gen_seq", &generation)?;
        tx.execute("DELETE FROM meta WHERE key = 'changes_cursor'", [])
            .map_err(failed)?;
        tx.execute(
            "INSERT INTO meta (key, value) VALUES ('changes_gen', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [&generation],
        )
        .map_err(failed)?;
        tx.commit().map_err(failed)
    }

    /// One page of the feed, and its cursor, in one transaction: an
    /// interrupted sync resumes after the last page applied. Returns the
    /// months touched, the photos gone (with their stored manifests, so the
    /// caller can purge what the phone kept of them) and a library row.
    pub fn apply_changes(
        &self,
        page: &crate::worker::ChangesPage,
    ) -> Result<FeedApplied, CoreError> {
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        let generation: Option<i64> = tx
            .query_row(
                "SELECT value FROM meta WHERE key = 'changes_gen'",
                [],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(failed)?
            .and_then(|g| g.parse().ok());
        let mut out = FeedApplied::default();
        for a in &page.assets {
            if !crate::worker::valid_asset_id(&a.id) {
                continue; // as the timeline's rows: a bad id is left out, the rest kept
            }
            let Some(row) = feed_row(a) else { continue };
            let month = month_of(&row.file_created_at);
            if let Some(old) = tx
                .query_row("SELECT month FROM assets WHERE id = ?1", [&a.id], |r| {
                    r.get::<_, String>(0)
                })
                .optional()
                .map_err(failed)?
            {
                out.months.insert(old);
            }
            out.months.insert(month.clone());
            // a stored manifest naming other pictures (a heal job made new ones) goes; the bulk step fetches it again
            let stored: Option<String> = tx
                .query_row("SELECT json FROM manifests WHERE id = ?1", [&a.id], |r| {
                    r.get(0)
                })
                .optional()
                .map_err(failed)?;
            if let Some(json) = stored
                && let Ok(m) = serde_json::from_str::<crate::worker::AssetManifest>(&json)
                && (m.thumb_id
                    != a.thumb
                        .as_ref()
                        .map(|t| t.file_id.clone())
                        .unwrap_or_default()
                    || m.preview_id
                        != a.preview
                            .as_ref()
                            .map(|p| p.file_id.clone())
                            .unwrap_or_default()
                    || m.is_v2() != (a.encryption_version == Some(2)))
            {
                tx.execute("DELETE FROM manifests WHERE id = ?1", [&a.id])
                    .map_err(failed)?;
            }
            tx.execute(
                "INSERT INTO assets (id, month, pos, is_image, is_favorite, file_created_at, local_offset_hours, ratio,
                     duration_ms, live_photo_video_id, city, country, thumbhash, created_at, owner_id, visibility, sync_gen)
                 VALUES (?1, ?2, 0, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, NULL, NULL, ?13, ?14)
                 ON CONFLICT(id) DO UPDATE SET month = excluded.month, pos = 0, is_image = excluded.is_image,
                     is_favorite = excluded.is_favorite, file_created_at = excluded.file_created_at,
                     local_offset_hours = excluded.local_offset_hours, ratio = excluded.ratio,
                     duration_ms = excluded.duration_ms, live_photo_video_id = excluded.live_photo_video_id,
                     city = excluded.city, country = excluded.country, thumbhash = excluded.thumbhash,
                     visibility = excluded.visibility, sync_gen = COALESCE(excluded.sync_gen, sync_gen)",
                params![
                    row.id, month, row.is_image, row.is_favorite, row.file_created_at, row.local_offset_hours,
                    row.ratio, row.duration_ms, row.live_photo_video_id, row.city, row.country, row.thumbhash,
                    row.visibility, generation
                ],
            )
            .map_err(failed)?;
        }
        for id in &page.deleted {
            if let Some(gone) = take_asset(&tx, id)? {
                out.months.insert(gone.1);
                out.deleted.push((id.clone(), gone.0));
            }
        }
        for album in &page.albums {
            let json =
                serde_json::to_string(album).map_err(|e| CoreError::Internal(e.to_string()))?;
            tx.execute(
                "INSERT INTO albums (id, json) VALUES (?1, ?2) ON CONFLICT(id) DO UPDATE SET json = excluded.json",
                params![album.id, json],
            )
            .map_err(failed)?;
        }
        for id in &page.albums_deleted {
            tx.execute("DELETE FROM albums WHERE id = ?1", [id])
                .map_err(failed)?;
            tx.execute("DELETE FROM album_assets WHERE album_id = ?1", [id])
                .map_err(failed)?;
        }
        for (album, asset) in &page.album_assets.added {
            tx.execute(
                "INSERT OR IGNORE INTO album_assets (album_id, asset_id) VALUES (?1, ?2)",
                params![album, asset],
            )
            .map_err(failed)?;
        }
        for (album, asset) in &page.album_assets.removed {
            tx.execute(
                "DELETE FROM album_assets WHERE album_id = ?1 AND asset_id = ?2",
                params![album, asset],
            )
            .map_err(failed)?;
        }
        for pack in &page.packs {
            let json =
                serde_json::to_string(pack).map_err(|e| CoreError::Internal(e.to_string()))?;
            tx.execute(
                "INSERT INTO packs (id, json) VALUES (?1, ?2) ON CONFLICT(id) DO UPDATE SET json = excluded.json",
                params![pack.id, json],
            )
            .map_err(failed)?;
        }
        for id in &page.packs_deleted {
            tx.execute("DELETE FROM packs WHERE id = ?1", [id])
                .map_err(failed)?;
        }
        if let Some(library) = &page.library {
            let json =
                serde_json::to_string(library).map_err(|e| CoreError::Internal(e.to_string()))?;
            put_meta(&tx, "library", &json)?;
            out.library = Some(library.clone());
        }
        match &page.cursor {
            Some(cursor) => put_meta(&tx, "changes_cursor", cursor)?,
            None => {
                tx.execute("DELETE FROM meta WHERE key = 'changes_cursor'", [])
                    .map_err(failed)?;
            }
        }
        tx.commit().map_err(failed)?;
        Ok(out)
    }

    /// The end of a first sync (or one after a reset): every row it did not
    /// send is gone, with its stored manifest returned for the purge.
    pub fn finish_full_sync(&self) -> Result<Vec<(String, Option<String>)>, CoreError> {
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        let Some(generation) = tx
            .query_row(
                "SELECT value FROM meta WHERE key = 'changes_gen'",
                [],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(failed)?
            .and_then(|g| g.parse::<i64>().ok())
        else {
            return Ok(Vec::new());
        };
        let stale: Vec<String> = {
            let mut q = tx
                .prepare("SELECT id FROM assets WHERE sync_gen IS NULL OR sync_gen != ?1")
                .map_err(failed)?;
            q.query_map([generation], |r| r.get(0))
                .map_err(failed)?
                .collect::<Result<_, _>>()
                .map_err(failed)?
        };
        let mut gone = Vec::new();
        for id in stale {
            if let Some((manifest, _)) = take_asset(&tx, &id)? {
                gone.push((id, manifest));
            }
        }
        tx.execute("DELETE FROM meta WHERE key = 'changes_gen'", [])
            .map_err(failed)?;
        tx.commit().map_err(failed)?;
        Ok(gone)
    }

    /// The months and their counts from the rows themselves (the feed sends no
    /// months): what the grid shows, Live Photo motion videos left out as the
    /// worker does.
    pub fn rebuild_months(&self) -> Result<(), CoreError> {
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        tx.execute_batch(
            "DELETE FROM months;
             INSERT INTO months (bucket, count, loaded)
                 SELECT month, COUNT(*), 1 FROM assets
                 WHERE (visibility IS NULL OR visibility != 'archive')
                   AND id NOT IN (SELECT live_photo_video_id FROM assets WHERE live_photo_video_id IS NOT NULL)
                 GROUP BY month;",
        )
        .map_err(failed)?;
        tx.commit().map_err(failed)
    }

    /// The thumbnail packs' directory rows (K5).
    pub fn packs(&self) -> Result<Vec<crate::worker::ChangedPack>, CoreError> {
        let conn = self.conn();
        let mut q = conn.prepare("SELECT json FROM packs").map_err(failed)?;
        let rows: Vec<String> = q
            .query_map([], |r| r.get(0))
            .map_err(failed)?
            .collect::<Result<_, _>>()
            .map_err(failed)?;
        Ok(rows
            .iter()
            .filter_map(|j| serde_json::from_str(j).ok())
            .collect())
    }

    pub fn set_manifest(&self, id: &str, json: &str, fetched_at: u64) -> Result<(), CoreError> {
        put_manifest(&self.conn(), id, json, fetched_at)
    }
}

fn put_manifest(conn: &Connection, id: &str, json: &str, fetched_at: u64) -> Result<(), CoreError> {
    conn.execute(
        "INSERT INTO manifests (id, json, fetched_at) VALUES (?1, ?2, ?3)
         ON CONFLICT(id) DO UPDATE SET json = excluded.json, fetched_at = excluded.fetched_at",
        params![id, json, i64::try_from(fetched_at).unwrap_or(i64::MAX)],
    )
    .map(|_| ())
    .map_err(failed)
}

/// What one page of the feed changed (K5a).
#[derive(Debug, Default)]
pub struct FeedApplied {
    pub months: std::collections::BTreeSet<String>,
    /// Photos gone, each with its stored manifest (for the purge of what the phone kept).
    pub deleted: Vec<(String, Option<String>)>,
    pub library: Option<crate::worker::LibraryKeys>,
}

/// The worker's month: the UTC capture date's (`timeline.ts`), so a feed row
/// lands where the months route put it.
fn month_of(taken_at: &str) -> String {
    let ym = taken_at
        .get(..7)
        .filter(|s| s.len() == 7)
        .unwrap_or("1970-01");
    format!("{ym}-01T00:00:00.000Z")
}

/// `UTC`, `UTC+5`, `UTC-3:30` as hours.
fn offset_hours(zone: &str) -> Option<f64> {
    let rest = zone.strip_prefix("UTC")?;
    if rest.is_empty() {
        return Some(0.0);
    }
    let (sign, rest) = match rest.split_at_checked(1)? {
        ("+", r) => (1.0, r),
        ("-", r) => (-1.0, r),
        _ => return None,
    };
    let (h, m) = rest.split_once(':').unwrap_or((rest, "0"));
    let (h, m): (f64, f64) = (h.parse().ok()?, m.parse().ok()?);
    (h <= 14.0 && m < 60.0).then_some(sign * (h + m / 60.0))
}

/// A feed row as the grid's row.
fn feed_row(a: &crate::worker::ChangedAsset) -> Option<Row> {
    let taken = a.taken_at.clone()?;
    let ratio = match (a.width, a.height) {
        (Some(w), Some(h)) if w > 0.0 && h > 0.0 => Some(w / h),
        _ => None,
    };
    Some(Row {
        id: a.id.clone(),
        is_image: a.kind != "VIDEO",
        is_favorite: a.is_favorite,
        file_created_at: taken,
        local_offset_hours: a.time_zone.as_deref().and_then(offset_hours),
        ratio,
        #[allow(clippy::cast_possible_truncation)] // milliseconds of a video
        duration_ms: a.duration_ms.filter(|d| d.is_finite() && *d >= 0.0).map(|d| d as i64),
        live_photo_video_id: a.live_photo_video_id.clone(),
        city: a.city.clone(),
        country: a.country.clone(),
        thumbhash: a.thumbhash.clone(),
        created_at: None,
        owner_id: None,
        visibility: a.visibility.clone(),
    })
}

/// Removes a photo's row and stored manifest; returns the manifest and the
/// row's month when there was a row.
fn take_asset(
    tx: &rusqlite::Transaction<'_>,
    id: &str,
) -> Result<Option<(Option<String>, String)>, CoreError> {
    let month: Option<String> = tx
        .query_row("SELECT month FROM assets WHERE id = ?1", [id], |r| r.get(0))
        .optional()
        .map_err(failed)?;
    let Some(month) = month else { return Ok(None) };
    let manifest: Option<String> = tx
        .query_row("SELECT json FROM manifests WHERE id = ?1", [id], |r| {
            r.get(0)
        })
        .optional()
        .map_err(failed)?;
    tx.execute("DELETE FROM manifests WHERE id = ?1", [id])
        .map_err(failed)?;
    tx.execute("DELETE FROM assets WHERE id = ?1", [id])
        .map_err(failed)?;
    Ok(Some((manifest, month)))
}

fn put_meta(tx: &rusqlite::Transaction<'_>, key: &str, value: &str) -> Result<(), CoreError> {
    tx.execute(
        "INSERT INTO meta (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![key, value],
    )
    .map(|_| ())
    .map_err(failed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: &str, created: &str) -> Row {
        Row {
            id: id.to_owned(),
            is_image: true,
            file_created_at: created.to_owned(),
            ..Row::default()
        }
    }

    fn open(dir: &tempfile::TempDir) -> Index {
        Index::open(&dir.path().join("index.sqlite")).unwrap()
    }

    const AUG: &str = "2026-08-01T00:00:00.000Z";
    const JUL: &str = "2026-07-01T00:00:00.000Z";

    #[test]
    fn a_new_index_is_empty_and_at_the_current_schema() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        assert!(index.months().unwrap().is_empty());
        let version: i64 = index
            .conn
            .lock()
            .unwrap()
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, SCHEMA);
    }

    #[test]
    fn months_come_back_newest_first_with_their_counts() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[
                Month {
                    bucket: JUL.into(),
                    count: 3,
                },
                Month {
                    bucket: AUG.into(),
                    count: 5,
                },
            ])
            .unwrap();
        assert_eq!(
            index.months().unwrap(),
            vec![
                Month {
                    bucket: AUG.into(),
                    count: 5
                },
                Month {
                    bucket: JUL.into(),
                    count: 3
                }
            ]
        );
    }

    #[test]
    fn a_month_stores_every_column_as_sent() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        let full = Row {
            id: "a".into(),
            is_image: false,
            is_favorite: true,
            file_created_at: "2026-08-02T10:00:00.000".into(),
            local_offset_hours: Some(5.0),
            ratio: Some(0.75),
            duration_ms: Some(12_345),
            live_photo_video_id: Some("v".into()),
            city: Some("Tashkent".into()),
            country: Some("Uzbekistan".into()),
            thumbhash: Some("1QcSHQ".into()),
            created_at: Some("2026-08-03T00:00:00.000Z".into()),
            owner_id: Some("u1".into()),
            visibility: Some("archive".into()),
        };
        let bare = row("b", "2026-08-01T09:00:00.000");
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 2,
            }])
            .unwrap();
        index
            .replace_month(AUG, &[bare.clone(), full.clone()])
            .unwrap();
        assert_eq!(index.month(AUG).unwrap(), vec![bare, full]);
    }

    #[test]
    fn replacing_a_month_removes_what_the_worker_no_longer_lists() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 2,
            }])
            .unwrap();
        index
            .replace_month(AUG, &[row("a", "1"), row("b", "2")])
            .unwrap();
        index.replace_month(AUG, &[row("b", "2")]).unwrap();
        assert_eq!(index.month(AUG).unwrap(), vec![row("b", "2")]);
    }

    #[test]
    fn a_month_the_worker_no_longer_lists_goes_with_its_rows() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[
                Month {
                    bucket: AUG.into(),
                    count: 1,
                },
                Month {
                    bucket: JUL.into(),
                    count: 1,
                },
            ])
            .unwrap();
        index.replace_month(JUL, &[row("j", "1")]).unwrap();
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 1,
            }])
            .unwrap();
        assert!(index.month(JUL).unwrap().is_empty());
        assert_eq!(index.months().unwrap().len(), 1);
    }

    #[test]
    fn a_redated_asset_moves_to_its_new_month() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[
                Month {
                    bucket: AUG.into(),
                    count: 1,
                },
                Month {
                    bucket: JUL.into(),
                    count: 1,
                },
            ])
            .unwrap();
        index.replace_month(AUG, &[row("a", "aug")]).unwrap();
        index.replace_month(JUL, &[row("a", "jul")]).unwrap();
        assert_eq!(index.month(JUL).unwrap(), vec![row("a", "jul")]);
        assert!(index.month(AUG).unwrap().is_empty());
    }

    #[test]
    fn a_sync_never_touches_columns_it_does_not_set() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 1,
            }])
            .unwrap();
        index.replace_month(AUG, &[row("a", "1")]).unwrap();
        index
            .conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE assets SET extension = '{\"future\":1}' WHERE id = 'a'",
                [],
            )
            .unwrap();
        index.set_manifest("a", r#"{"thumbId":"t"}"#, 1).unwrap();
        index
            .replace_month(
                AUG,
                &[Row {
                    is_favorite: true,
                    ..row("a", "1")
                }],
            )
            .unwrap();
        let ext: String = index
            .conn
            .lock()
            .unwrap()
            .query_row("SELECT extension FROM assets WHERE id = 'a'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(ext, r#"{"future":1}"#);
        assert_eq!(
            index.manifest("a", 0).unwrap().as_deref(),
            Some(r#"{"thumbId":"t"}"#)
        );
        assert!(index.month(AUG).unwrap()[0].is_favorite);
    }

    #[test]
    fn a_month_is_loaded_once_its_rows_are_stored_and_counts_what_the_timeline_shows() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 1,
            }])
            .unwrap();
        assert_eq!(index.month_state(AUG).unwrap(), (false, 0));
        let hidden = Row {
            visibility: Some("archive".into()),
            ..row("h", "2")
        };
        let shown = Row {
            visibility: Some("timeline".into()),
            ..row("s", "3")
        };
        index
            .replace_month(AUG, &[row("a", "1"), hidden, shown])
            .unwrap();
        assert_eq!(index.month_state(AUG).unwrap(), (true, 2));
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 5,
            }])
            .unwrap();
        assert!(
            index.month_state(AUG).unwrap().0,
            "a new count keeps it loaded"
        );
        index.replace_month(AUG, &[]).unwrap();
        assert_eq!(
            index.month_state(AUG).unwrap(),
            (true, 0),
            "an empty month is still loaded"
        );
    }

    #[test]
    fn a_month_the_app_changed_is_due_again_but_keeps_its_rows() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 1,
            }])
            .unwrap();
        index.replace_month(AUG, &[row("a", "1")]).unwrap();
        index.month_changed(AUG).unwrap();
        assert_eq!(index.month_state(AUG).unwrap(), (false, 1));
        assert_eq!(
            index.month(AUG).unwrap().len(),
            1,
            "still shown until the sync"
        );
    }

    #[test]
    fn an_asset_the_app_removed_is_gone_at_once_and_its_month_due() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 2,
            }])
            .unwrap();
        index
            .replace_month(AUG, &[row("a", "1"), row("b", "2")])
            .unwrap();
        index.remove_asset("a").unwrap();
        drop(index);
        let index = open(&dir); // the next launch, before any sync
        assert_eq!(index.month(AUG).unwrap(), vec![row("b", "2")]);
        assert!(
            !index.month_state(AUG).unwrap().0,
            "fetched again by the next sync"
        );
        index.remove_asset("unknown").unwrap();
    }

    #[test]
    fn meta_values_are_kept() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        assert_eq!(index.meta("k").unwrap(), None);
        index.set_meta("k", "1").unwrap();
        index.set_meta("k", "2").unwrap();
        assert_eq!(open(&dir).meta("k").unwrap().as_deref(), Some("2"));
    }

    #[test]
    fn a_forgotten_manifest_is_fetched_again() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index.set_manifest("x", "{}", 1).unwrap();
        index.forget_manifest("x").unwrap();
        assert_eq!(index.manifest("x", 0).unwrap(), None);
    }

    #[test]
    fn a_manifest_without_its_thumbnail_is_kept_only_briefly() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        let now = 2_000_000_000;
        let bare: AssetManifest = serde_json::from_str("{}").unwrap();
        let full: AssetManifest = serde_json::from_str(r#"{"thumbId":"t"}"#).unwrap();
        index.keep_manifest("bare", &bare, now).unwrap();
        index.keep_manifest("full", &full, now).unwrap();
        let fresh_at = |t: u64| t.saturating_sub(MANIFEST_KEEP_SECS);
        assert!(
            index
                .manifest("bare", fresh_at(now + THUMBLESS_KEEP_SECS - 1))
                .unwrap()
                .is_some()
        );
        assert!(
            index
                .manifest("bare", fresh_at(now + THUMBLESS_KEEP_SECS + 1))
                .unwrap()
                .is_none()
        );
        assert!(
            index
                .manifest("full", fresh_at(now + 29 * 24 * 3600))
                .unwrap()
                .is_some()
        );
    }

    #[test]
    fn videos_and_ids_the_worker_left_out_are_kept_a_day() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        let now = 2_000_000_000;
        let video: AssetManifest =
            serde_json::from_str(r#"{"thumbId":"t","mimeType":"video/quicktime"}"#).unwrap();
        // under the bulk route's cap as sent, over it once the defaults are written back
        let big = AssetManifest {
            thumb_id: "x".repeat(crate::worker::MANIFEST_CAP),
            ..serde_json::from_str("{}").unwrap()
        };
        let photo: AssetManifest = serde_json::from_str(r#"{"thumbId":"t"}"#).unwrap();
        // one bulk answer: every rule in one transaction
        index
            .keep_manifests(&[("big", &big), ("v", &video), ("p", &photo)], &["m"], now)
            .unwrap();
        let fresh_at = |t: u64| t.saturating_sub(MANIFEST_KEEP_SECS);
        assert!(
            index
                .manifest("p", fresh_at(now + 29 * 24 * 3600))
                .unwrap()
                .is_some()
        );
        for id in ["v", "m", "big"] {
            assert!(
                index
                    .manifest(id, fresh_at(now + 23 * 3600))
                    .unwrap()
                    .is_some(),
                "{id}"
            );
            assert!(
                index
                    .manifest(id, fresh_at(now + 25 * 3600))
                    .unwrap()
                    .is_none(),
                "{id}"
            );
        }
        for id in ["m", "big"] {
            assert_eq!(
                index.manifest(id, 0).unwrap().as_deref(),
                Some(""),
                "an empty mark, never a manifest"
            );
        }
    }

    #[test]
    fn neighbours_come_nearest_first_on_both_sides_across_months() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        let sep = "2026-09-01T00:00:00.000Z";
        index
            .set_months(&[
                Month {
                    bucket: sep.into(),
                    count: 2,
                },
                Month {
                    bucket: AUG.into(),
                    count: 4,
                },
                Month {
                    bucket: JUL.into(),
                    count: 2,
                },
            ])
            .unwrap();
        index
            .replace_month(sep, &[row("s0", "x"), row("s1", "x")])
            .unwrap();
        let hidden = Row {
            visibility: Some("archive".into()),
            ..row("hide", "x")
        };
        index
            .replace_month(
                AUG,
                &[row("a0", "x"), row("a1", "x"), hidden, row("a3", "x")],
            )
            .unwrap();
        index
            .replace_month(JUL, &[row("j0", "x"), row("j1", "x")])
            .unwrap();
        // the timeline shows s0 s1 | a0 a1 (hide) a3 | j0 j1
        assert_eq!(
            index.neighbours("a1", 3).unwrap(),
            ["a3", "a0", "j0", "s1", "j1", "s0"]
        );
        assert_eq!(index.neighbours("s0", 2).unwrap(), ["s1", "a0"]);
        assert!(index.neighbours("unknown", 3).unwrap().is_empty());
    }

    #[test]
    fn a_stored_manifest_goes_with_its_row() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[
                Month {
                    bucket: AUG.into(),
                    count: 3,
                },
                Month {
                    bucket: JUL.into(),
                    count: 1,
                },
            ])
            .unwrap();
        index
            .replace_month(AUG, &[row("a", "1"), row("b", "2"), row("c", "3")])
            .unwrap();
        index.replace_month(JUL, &[row("j", "1")]).unwrap();
        for id in ["a", "b", "c", "j"] {
            index.set_manifest(id, "{}", 1).unwrap();
        }
        index
            .replace_month(AUG, &[row("b", "2"), row("c", "3")])
            .unwrap(); // a: deleted elsewhere
        index.remove_asset("b").unwrap(); // b: hidden here
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 1,
            }])
            .unwrap(); // July gone
        assert_eq!(index.manifest("a", 0).unwrap(), None);
        assert_eq!(index.manifest("b", 0).unwrap(), None);
        assert_eq!(index.manifest("j", 0).unwrap(), None);
        assert_eq!(index.manifest("c", 0).unwrap().as_deref(), Some("{}"));
    }

    #[test]
    fn assets_without_a_fresh_manifest_are_listed_newest_month_first() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[
                Month {
                    bucket: AUG.into(),
                    count: 2,
                },
                Month {
                    bucket: JUL.into(),
                    count: 1,
                },
            ])
            .unwrap();
        index.replace_month(JUL, &[row("j", "1")]).unwrap();
        index
            .replace_month(AUG, &[row("a", "1"), row("b", "2")])
            .unwrap();
        index.set_manifest("a", "{}", 100).unwrap();
        index.set_manifest("j", "{}", 10).unwrap();
        assert_eq!(index.without_manifest(50).unwrap(), vec!["b", "j"]);
    }

    #[test]
    fn a_manifest_older_than_asked_is_not_returned() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index.set_manifest("x", "{}", 100).unwrap();
        assert_eq!(index.manifest("x", 100).unwrap().as_deref(), Some("{}"));
        assert_eq!(index.manifest("x", 101).unwrap(), None);
    }

    #[test]
    fn manifests_are_kept_and_survive_a_restart() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(open(&dir).manifest("x", 0).unwrap(), None);
        open(&dir).set_manifest("x", "{}", 1).unwrap();
        open(&dir).set_manifest("x", r#"{"v":2}"#, 1).unwrap();
        assert_eq!(
            open(&dir).manifest("x", 0).unwrap().as_deref(),
            Some(r#"{"v":2}"#)
        );
    }

    #[test]
    fn data_survives_a_restart() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .set_months(&[Month {
                bucket: AUG.into(),
                count: 1,
            }])
            .unwrap();
        index.replace_month(AUG, &[row("a", "1")]).unwrap();
        drop(index);
        assert_eq!(open(&dir).month(AUG).unwrap(), vec![row("a", "1")]);
    }

    #[test]
    fn a_newer_schema_is_refused_not_rewritten() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        drop(Index::open(&path).unwrap());
        Connection::open(&path)
            .unwrap()
            .execute_batch(&format!("PRAGMA user_version = {}", SCHEMA + 1))
            .unwrap();
        assert!(Index::open(&path).is_err());
    }
}
