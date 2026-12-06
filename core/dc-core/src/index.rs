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
const SCHEMA: i64 = 3;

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
            1 | 2 | SCHEMA => {}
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
        if version < 3 {
            // K5a Gate 3: a reset clears stale albums, memberships and packs too; purges survive a crash
            conn.execute_batch(
                "BEGIN;
                 ALTER TABLE albums ADD COLUMN sync_gen INTEGER;
                 ALTER TABLE album_assets ADD COLUMN sync_gen INTEGER;
                 ALTER TABLE packs ADD COLUMN sync_gen INTEGER;
                 CREATE TABLE purges (id TEXT PRIMARY KEY, manifest TEXT);
                 PRAGMA user_version = 3;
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
        // what the app shows (`isHidden` is visibility != "timeline"), Live Photo videos left out
        let shown = "COALESCE(visibility, 'timeline') = 'timeline' AND id NOT IN (SELECT live_photo_video_id \
                     FROM assets WHERE live_photo_video_id IS NOT NULL)";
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
                 FROM assets WHERE month = ?1 AND id NOT IN (SELECT live_photo_video_id FROM assets WHERE live_photo_video_id IS NOT NULL)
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

    pub fn has_assets(&self) -> Result<bool, CoreError> {
        self.conn()
            .query_row("SELECT EXISTS (SELECT 1 FROM assets)", [], |r| r.get(0))
            .map_err(failed)
    }

    /// Adds `n` to a counter kept in meta, in one statement (two batches finishing at once both count).
    pub fn add_to_meta(&self, key: &str, n: i64) -> Result<(), CoreError> {
        self.conn()
            .execute(
                "INSERT INTO meta (key, value) VALUES (?1, CAST(?2 AS TEXT))
                 ON CONFLICT(key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + ?2 AS TEXT)",
                params![key, n],
            )
            .map(|_| ())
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
        self.keep(found, missing, now_unix, false)
    }

    /// `keep_manifests` for the bulk step: only photos still in the index, checked in the same transaction,
    /// so an answer that crossed a removal never brings back its wrapped key (D36).
    pub fn keep_listed_manifests(
        &self,
        found: &[(&str, &AssetManifest)],
        missing: &[&str],
        now_unix: u64,
    ) -> Result<(), CoreError> {
        self.keep(found, missing, now_unix, true)
    }

    fn keep(
        &self,
        found: &[(&str, &AssetManifest)],
        missing: &[&str],
        now_unix: u64,
        listed_only: bool,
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
            if listed_only
                && !tx
                    .prepare_cached("SELECT 1 FROM assets WHERE id = ?1")
                    .and_then(|mut q| q.exists([id]))
                    .map_err(failed)?
            {
                continue;
            }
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
    /// interrupted sync resumes after the last page applied. A photo removed
    /// leaves a purge in the same transaction (D36). Returns the months touched.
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
            let Some(row) = feed_row(a) else { continue };
            let month = month_of(&row.file_created_at);
            let old: Option<String> = tx
                .query_row("SELECT month FROM assets WHERE id = ?1", [&row.id], |r| {
                    r.get(0)
                })
                .optional()
                .map_err(failed)?;
            out.months.extend(old);
            out.months.insert(month.clone());
            // a stored manifest naming other pictures (a heal job made new ones) goes, and its old pictures with it
            let stored: Option<String> = tx
                .query_row("SELECT json FROM manifests WHERE id = ?1", [&row.id], |r| {
                    r.get(0)
                })
                .optional()
                .map_err(failed)?;
            if let Some(json) = stored
                && let Ok(m) = serde_json::from_str::<crate::worker::AssetManifest>(&json)
                && (Some(&m.thumb_id).filter(|t| !t.is_empty()) != a.thumb.as_ref()
                    || Some(&m.preview_id).filter(|p| !p.is_empty()) != a.preview.as_ref()
                    || m.is_v2() != a.is_v2())
            {
                tx.execute("DELETE FROM manifests WHERE id = ?1", [&row.id])
                    .map_err(failed)?;
                queue_purge(&tx, &row.id, Some(&json))?;
            }
            tx.execute(
                "INSERT INTO assets (id, month, pos, is_image, is_favorite, file_created_at, local_offset_hours, ratio,
                     duration_ms, live_photo_video_id, city, country, thumbhash, created_at, owner_id, visibility, sync_gen)
                 VALUES (?1, ?2, 0, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, NULL, NULL, ?13, ?14)
                 ON CONFLICT(id) DO UPDATE SET month = excluded.month, is_image = excluded.is_image,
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
        for id in page
            .deleted
            .iter()
            .filter(|id| crate::worker::valid_asset_id(id))
        {
            match take_asset(&tx, id)? {
                Some((_, month)) => {
                    out.months.insert(month);
                }
                // never stored here: what the phone may still hold of it (a key opened from search) goes anyway
                None => queue_purge(&tx, id, None)?,
            }
        }
        for album in page
            .albums
            .iter()
            .filter(|a| crate::worker::valid_asset_id(&a.id))
        {
            let json =
                serde_json::to_string(album).map_err(|e| CoreError::Internal(e.to_string()))?;
            if json.len() > FEED_TEXT_CAP {
                continue;
            }
            tx.execute(
                "INSERT INTO albums (id, json, sync_gen) VALUES (?1, ?2, ?3)
                 ON CONFLICT(id) DO UPDATE SET json = excluded.json, sync_gen = COALESCE(excluded.sync_gen, sync_gen)",
                params![album.id, json, generation],
            )
            .map_err(failed)?;
        }
        for id in page
            .albums_deleted
            .iter()
            .filter(|id| crate::worker::valid_asset_id(id))
        {
            tx.execute("DELETE FROM albums WHERE id = ?1", [id])
                .map_err(failed)?;
            tx.execute("DELETE FROM album_assets WHERE album_id = ?1", [id])
                .map_err(failed)?;
        }
        let pair = |p: &&(String, String)| {
            crate::worker::valid_asset_id(&p.0) && crate::worker::valid_asset_id(&p.1)
        };
        for (album, asset) in page.album_assets.added.iter().filter(pair) {
            tx.execute(
                "INSERT INTO album_assets (album_id, asset_id, sync_gen) VALUES (?1, ?2, ?3)
                 ON CONFLICT(album_id, asset_id) DO UPDATE SET sync_gen = COALESCE(excluded.sync_gen, sync_gen)",
                params![album, asset, generation],
            )
            .map_err(failed)?;
        }
        for (album, asset) in page.album_assets.removed.iter().filter(pair) {
            tx.execute(
                "DELETE FROM album_assets WHERE album_id = ?1 AND asset_id = ?2",
                params![album, asset],
            )
            .map_err(failed)?;
        }
        for pack in page.packs.iter().filter(|p| {
            crate::worker::valid_asset_id(&p.id)
                && valid_file_id(&p.file_id)
                && p.entries.len() <= PACK_ENTRIES_CAP
        }) {
            let json =
                serde_json::to_string(pack).map_err(|e| CoreError::Internal(e.to_string()))?;
            tx.execute(
                "INSERT INTO packs (id, json, sync_gen) VALUES (?1, ?2, ?3)
                 ON CONFLICT(id) DO UPDATE SET json = excluded.json, sync_gen = COALESCE(excluded.sync_gen, sync_gen)",
                params![pack.id, json, generation],
            )
            .map_err(failed)?;
        }
        for id in page
            .packs_deleted
            .iter()
            .filter(|id| crate::worker::valid_asset_id(id))
        {
            tx.execute("DELETE FROM packs WHERE id = ?1", [id])
                .map_err(failed)?;
        }
        if let Some(library) = page.library.as_ref().filter(|l| {
            l.kdf.as_ref().map_or(0, String::len) <= FEED_TEXT_CAP
                && l.master_key_wrap.as_ref().map_or(0, String::len) <= FEED_TEXT_CAP
        }) {
            let json =
                serde_json::to_string(library).map_err(|e| CoreError::Internal(e.to_string()))?;
            put_meta(&tx, "library", &json)?;
        }
        // a page without a cursor keeps the last one (the next sync goes on from there, not from the start)
        if let Some(cursor) = &page.cursor {
            put_meta(&tx, "changes_cursor", cursor)?;
        }
        tx.commit().map_err(failed)?;
        Ok(out)
    }

    /// The end of a first sync (or one after a reset): every row it did not
    /// send is gone, with a purge queued for each photo; albums, memberships
    /// and packs too. Returns how many photos went.
    pub fn finish_full_sync(&self) -> Result<usize, CoreError> {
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
            return Ok(0);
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
        let mut gone = 0;
        for id in stale {
            if take_asset(&tx, &id)?.is_some() {
                gone += 1;
            }
        }
        for table in ["albums", "album_assets", "packs"] {
            tx.execute(
                &format!("DELETE FROM {table} WHERE sync_gen IS NULL OR sync_gen != ?1"),
                [generation],
            )
            .map_err(failed)?;
        }
        tx.execute("DELETE FROM meta WHERE key = 'changes_gen'", [])
            .map_err(failed)?;
        tx.commit().map_err(failed)?;
        Ok(gone)
    }

    /// The months and their counts from the rows themselves (the feed sends no
    /// months): what the app shows (`timeline` only), Live Photo motion videos
    /// left out as the worker does; and each month's positions, newest first.
    pub fn rebuild_months(&self) -> Result<(), CoreError> {
        let mut conn = self.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(failed)?;
        tx.execute_batch(
            "DELETE FROM months;
             INSERT INTO months (bucket, count, loaded)
                 SELECT month, COUNT(*), 1 FROM assets
                 WHERE COALESCE(visibility, 'timeline') = 'timeline'
                   AND id NOT IN (SELECT live_photo_video_id FROM assets WHERE live_photo_video_id IS NOT NULL)
                 GROUP BY month;
             UPDATE assets SET pos = r.rn
                 FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY month ORDER BY file_created_at DESC, id) - 1 AS rn
                       FROM assets) AS r
                 WHERE r.id = assets.id AND assets.pos != r.rn;",
        )
        .map_err(failed)?;
        tx.commit().map_err(failed)
    }

    /// Photos removed whose kept data (key, pictures on disk) is not purged yet: written with the removal,
    /// so a failed page or a killed app never loses one (D36).
    pub fn pending_purges(&self) -> Result<Vec<(String, Option<String>)>, CoreError> {
        let conn = self.conn();
        let mut q = conn
            .prepare("SELECT id, manifest FROM purges")
            .map_err(failed)?;
        q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .map_err(failed)?
            .collect::<Result<_, _>>()
            .map_err(failed)
    }

    pub fn purged(&self, id: &str) -> Result<(), CoreError> {
        self.conn()
            .execute("DELETE FROM purges WHERE id = ?1", [id])
            .map(|_| ())
            .map_err(failed)
    }

    /// Back to the months route: the feed starts over next time (rows the
    /// months route does not keep, archived ones, would never come again).
    pub fn forget_changes_cursor(&self) -> Result<(), CoreError> {
        self.conn()
            .execute(
                "DELETE FROM meta WHERE key IN ('changes_cursor', 'changes_gen')",
                [],
            )
            .map(|_| ())
            .map_err(failed)
    }

    /// The library row the feed last sent.
    pub fn library_row(&self) -> Result<Option<crate::worker::LibraryKeys>, CoreError> {
        Ok(self
            .meta("library")?
            .and_then(|json| serde_json::from_str(&json).ok()))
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

    pub fn has_packs(&self) -> Result<bool, CoreError> {
        self.conn()
            .query_row("SELECT EXISTS(SELECT 1 FROM packs)", [], |r| r.get(0))
            .map_err(failed)
    }

    /// The pack rows whose ids are not in `known`: one scan of the ids, then
    /// only those rows' JSON, so a thumbnail with no record never re-reads every
    /// row (Gate 3). `None` for a row that does not parse.
    pub fn packs_not_in(
        &self,
        known: &std::collections::HashSet<String>,
    ) -> Result<Vec<(String, Option<crate::worker::ChangedPack>)>, CoreError> {
        let conn = self.conn();
        let mut ids = conn.prepare("SELECT id FROM packs").map_err(failed)?;
        let new: Vec<String> = ids
            .query_map([], |r| r.get(0))
            .map_err(failed)?
            .collect::<Result<Vec<String>, _>>()
            .map_err(failed)?
            .into_iter()
            .filter(|id| !known.contains(id))
            .collect();
        let mut one = conn
            .prepare("SELECT json FROM packs WHERE id = ?1")
            .map_err(failed)?;
        new.into_iter()
            .map(|id| {
                let json: String = one.query_row([&id], |r| r.get(0)).map_err(failed)?;
                Ok((id, serde_json::from_str(&json).ok()))
            })
            .collect()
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
}

/// Feed text kept per album or library field; a pack's sealed entry list (Linux caps it at 1 MB).
const FEED_TEXT_CAP: usize = 16 * 1024;
const PACK_ENTRIES_CAP: usize = 1024 * 1024;

/// A Telegram file id: its URL-safe base64 alphabet, at most 256 characters (it goes into URLs, K5b).
fn valid_file_id(id: &str) -> bool {
    (1..=256).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// The worker's month: the UTC capture date's (`timeline.ts`), so a feed row
/// lands where the months route put it.
fn month_of(taken_at: &str) -> String {
    let ym = taken_at
        .get(..7)
        .filter(|s| {
            s.bytes().enumerate().all(|(i, b)| {
                if i == 4 {
                    b == b'-'
                } else {
                    b.is_ascii_digit()
                }
            })
        })
        .unwrap_or("1970-01");
    format!("{ym}-01T00:00:00.000Z")
}

/// Midnight UTC of the day `unix` falls in, as ISO 8601.
pub(crate) fn today_iso(unix: u64) -> String {
    let days = i64::try_from(unix / 86_400).unwrap_or(0);
    // H. Hinnant's civil_from_days
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T00:00:00.000Z")
}

/// `UTC`, `UTC+5`, `UTC-3:30` as hours; digits only, at most 14 hours.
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
    let digits = |x: &str| !x.is_empty() && x.len() <= 2 && x.bytes().all(|b| b.is_ascii_digit());
    if !digits(h) || !digits(m) {
        return None;
    }
    let (h, m): (u8, u8) = (h.parse().ok()?, m.parse().ok()?);
    (h <= 14 && m < 60).then_some(sign * (f64::from(h) + f64::from(m) / 60.0))
}

/// A feed row as the grid's row; one without a usable id is left out.
fn feed_row(a: &crate::worker::ChangedAsset) -> Option<Row> {
    let id =
        a.id.clone()
            .filter(|id| crate::worker::valid_asset_id(id))?;
    // timeline.ts puts a photo with no date in the current month
    let taken = a
        .taken_at
        .clone()
        .unwrap_or_else(|| today_iso(crate::env::now_unix()));
    let ratio = match (a.width, a.height) {
        (Some(w), Some(h)) if w >= 1.0 && h >= 1.0 => Some((w / h).clamp(0.01, 100.0)),
        _ => None,
    };
    Some(Row {
        id,
        is_image: a.kind.as_deref() != Some("VIDEO"),
        is_favorite: a.is_favorite,
        file_created_at: taken,
        local_offset_hours: a.time_zone.as_deref().and_then(offset_hours),
        ratio,
        #[allow(clippy::cast_possible_truncation)] // milliseconds of a video, bounded below
        duration_ms: a
            .duration_ms
            .filter(|d| (0.0..1e12).contains(d))
            .map(|d| d as i64),
        live_photo_video_id: a.live_photo_video_id.clone().filter(|v| crate::worker::valid_asset_id(v)),
        city: a.city.clone().filter(|c| c.len() <= 256),
        country: a.country.clone().filter(|c| c.len() <= 256),
        thumbhash: a.thumbhash.clone().filter(|t| t.len() <= 256),
        created_at: None,
        owner_id: None,
        visibility: a.visibility.clone().filter(|v| v.len() <= 32),
    })
}

/// Removes a photo's row and stored manifest and queues its purge; returns
/// the manifest and the row's month when there was a row.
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
    queue_purge(tx, id, manifest.as_deref())?;
    Ok(Some((manifest, month)))
}

/// A purge of what the phone keeps of a photo, done by the core after the transaction (D36).
fn queue_purge(
    tx: &rusqlite::Transaction<'_>,
    id: &str,
    manifest: Option<&str>,
) -> Result<(), CoreError> {
    tx.execute(
        "INSERT INTO purges (id, manifest) VALUES (?1, ?2)
         ON CONFLICT(id) DO UPDATE SET manifest = COALESCE(excluded.manifest, manifest)",
        params![id, manifest],
    )
    .map(|_| ())
    .map_err(failed)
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
            visibility: Some("timeline".into()),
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

    fn page(v: serde_json::Value) -> crate::worker::ChangesPage {
        serde_json::from_value(v).unwrap()
    }

    const P1: &str = "00000000-0000-4000-8000-000000000001";
    const P2: &str = "00000000-0000-4000-8000-000000000002";
    const P3: &str = "00000000-0000-4000-8000-000000000003";
    const AL: &str = "00000000-0000-4000-8000-0000000000aa";

    #[test]
    fn a_removal_queues_its_purge_in_the_same_transaction() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .apply_changes(&page(serde_json::json!({"cursor": "c1", "assets": [
                {"id": P1, "takenAt": "2026-08-02T00:00:00.000Z", "thumb": {"fileId": "t1"}}]})))
            .unwrap();
        let m: AssetManifest = serde_json::from_str(r#"{"thumbId":"t1"}"#).unwrap();
        index.keep_manifest(P1, &m, 1).unwrap();
        // one stored, one never seen here: both queued, the stored one with its manifest
        index
            .apply_changes(&page(
                serde_json::json!({"cursor": "c2", "deleted": [P1, P2]}),
            ))
            .unwrap();
        let mut queued = index.pending_purges().unwrap();
        queued.sort();
        assert_eq!(queued.len(), 2);
        assert_eq!(queued[0].0, P1);
        assert!(queued[0].1.as_deref().unwrap().contains("t1"));
        assert_eq!(queued[1], (P2.to_owned(), None));
        index.purged(P1).unwrap();
        assert_eq!(index.pending_purges().unwrap().len(), 1);
        assert_eq!(index.changes_cursor().unwrap().as_deref(), Some("c2"));
    }

    #[test]
    fn new_pictures_purge_the_old_ones() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        let one = |thumb: &str, cursor: &str| {
            page(serde_json::json!({"cursor": cursor, "assets": [
                {"id": P1, "takenAt": "2026-08-02T00:00:00.000Z", "thumb": {"fileId": thumb}}]}))
        };
        index.apply_changes(&one("t1", "c1")).unwrap();
        index
            .keep_manifest(P1, &serde_json::from_str(r#"{"thumbId":"t1"}"#).unwrap(), 1)
            .unwrap();
        index.apply_changes(&one("t1", "c2")).unwrap();
        assert!(
            index.pending_purges().unwrap().is_empty(),
            "the same pictures stay"
        );
        index.apply_changes(&one("t2", "c3")).unwrap();
        assert_eq!(index.pending_purges().unwrap()[0].0, P1);
        assert!(index.manifest(P1, 0).unwrap().is_none());
    }

    #[test]
    fn a_full_sync_removes_stale_albums_members_and_packs() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index.begin_full_sync().unwrap();
        index
            .apply_changes(&page(serde_json::json!({"cursor": "c1",
                "assets": [{"id": P1, "takenAt": "2026-08-02T00:00:00.000Z"}],
                "albums": [{"id": AL, "name": "a"}],
                "albumAssets": {"added": [[AL, P1]]},
                "packs": [{"id": P3, "fileId": "f-1", "entries": "e"}]})))
            .unwrap();
        assert_eq!(index.finish_full_sync().unwrap(), 0);
        // a reset whose pages no longer send the album or the pack
        index.begin_full_sync().unwrap();
        index
            .apply_changes(&page(serde_json::json!({"cursor": "c2",
                "assets": [{"id": P1, "takenAt": "2026-08-02T00:00:00.000Z"}]})))
            .unwrap();
        assert_eq!(index.finish_full_sync().unwrap(), 0);
        let conn = index.conn();
        for table in ["albums", "album_assets", "packs"] {
            let n: i64 = conn
                .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
                .unwrap();
            assert_eq!(n, 0, "{table}");
        }
    }

    #[test]
    fn the_grid_counts_and_shows_timeline_rows_and_feed_rows_have_neighbours() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .apply_changes(&page(serde_json::json!({"cursor": "c1", "assets": [
                {"id": P1, "takenAt": "2026-08-03T00:00:00.000Z"},
                {"id": P2, "takenAt": "2026-08-02T00:00:00.000Z", "visibility": "timeline"},
                {"id": P3, "takenAt": "2026-08-01T00:00:00.000Z"},
                {"id": "00000000-0000-4000-8000-000000000004", "takenAt": "2026-08-04T00:00:00.000Z", "visibility": "locked"},
                {"id": "00000000-0000-4000-8000-000000000005", "takenAt": "2026-08-05T00:00:00.000Z", "visibility": "hidden"},
                {"id": "00000000-0000-4000-8000-000000000006", "takenAt": "2026-08-06T00:00:00.000Z", "visibility": "archive"}]})))
            .unwrap();
        index.rebuild_months().unwrap();
        assert_eq!(index.months().unwrap()[0].count, 3);
        // every row comes back (the app hides what is not `timeline`, as K2's columns), newest first
        let rows = index.month(AUG).unwrap();
        assert_eq!(rows.len(), 6);
        let shown: Vec<String> = rows
            .into_iter()
            .filter(|r| r.visibility.as_deref().is_none_or(|v| v == "timeline"))
            .map(|r| r.id)
            .collect();
        assert_eq!(shown, [P1, P2, P3]);
        // positions per month, so the middle photo's neighbours are both sides and nothing hidden
        let mut near = index.neighbours(P2, 4).unwrap();
        near.sort();
        assert_eq!(near, [P1, P3]);
    }

    #[test]
    fn a_page_of_the_wrong_types_keeps_what_it_can() {
        let p = page(
            serde_json::json!({"cursor": 7, "hasMore": "yes", "assets": [
            {"id": P1, "takenAt": "2026-08-02T00:00:00.000Z", "width": "wide", "durationMs": -5,
             "encryptionVersion": "2", "thumb": {"fileId": 3}},
            {"id": 12},
            "nonsense"],
            "deleted": [P2, 9], "albumAssets": {"added": [[AL], [AL, P1], "x"]}}),
        );
        assert_eq!(p.cursor, None);
        assert!(!p.has_more);
        assert_eq!(p.assets.len(), 2);
        assert_eq!(p.assets[0].width, None);
        assert!(!p.assets[0].is_v2());
        assert_eq!(p.assets[0].thumb, None);
        assert_eq!(p.deleted, [P2]);
        assert_eq!(p.album_assets.added, [(AL.to_owned(), P1.to_owned())]);
        let row = feed_row(&p.assets[0]).unwrap();
        assert_eq!(row.duration_ms, None);
        assert!(feed_row(&p.assets[1]).is_none());
        // an old worker's catch-all
        let empty = page(serde_json::json!({}));
        assert!(empty.cursor.is_none() && !empty.reset);
        assert!(page(serde_json::json!({"assets": null})).assets.is_empty());
        // a list past the cap is refused while it is read, never decoded whole
        let many = vec![serde_json::json!({}); crate::worker::PAGE_LIST_CAP + 1];
        assert!(
            serde_json::from_value::<crate::worker::ChangesPage>(
                serde_json::json!({"assets": many})
            )
            .is_err()
        );
    }

    #[test]
    fn zones_dates_and_ratios_are_read_strictly() {
        for (zone, hours) in [
            ("UTC", Some(0.0)),
            ("UTC+5", Some(5.0)),
            ("UTC-3:30", Some(-3.5)),
            ("UTC+14", Some(14.0)),
        ] {
            assert_eq!(offset_hours(zone), hours, "{zone}");
        }
        for bad in [
            "UTC++5",
            "UTC+5:-30",
            "UTC+-1e300",
            "UTC+-inf",
            "UTC--1",
            "UTC+15",
            "UTC+5:60",
            "UTC+",
            "UTC+005",
            "GMT+1",
        ] {
            assert_eq!(offset_hours(bad), None, "{bad}");
        }
        assert_eq!(month_of("2026-08-31T23:00:00.000Z"), AUG);
        assert_eq!(month_of("garbage"), "1970-01-01T00:00:00.000Z");
        assert_eq!(today_iso(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(today_iso(1_772_323_200), "2026-03-01T00:00:00.000Z");
        assert_eq!(today_iso(1_709_164_800), "2024-02-29T00:00:00.000Z");
        let tall = page(serde_json::json!({"assets": [{"id": P1, "width": 1, "height": 1e300}]}));
        let row = feed_row(&tall.assets[0]).unwrap();
        assert_eq!(row.ratio, Some(0.01));
        assert!(
            row.file_created_at.ends_with("T00:00:00.000Z"),
            "no date: today, as timeline.ts"
        );
    }

    #[test]
    fn bulk_manifests_never_bring_back_a_removed_photo() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index
            .apply_changes(&page(serde_json::json!({"cursor": "c1", "assets": [
                {"id": P1, "takenAt": "2026-08-02T00:00:00.000Z"}]})))
            .unwrap();
        let m: AssetManifest = serde_json::from_str(r#"{"thumbId":"t"}"#).unwrap();
        index
            .keep_listed_manifests(&[(P1, &m), (P2, &m)], &[P3], 1)
            .unwrap();
        assert!(index.manifest(P1, 0).unwrap().is_some());
        assert!(
            index.manifest(P2, 0).unwrap().is_none(),
            "removed meanwhile: its key stays gone"
        );
    }

    #[test]
    fn a_meta_counter_adds_in_one_statement() {
        let dir = tempfile::tempdir().unwrap();
        let index = open(&dir);
        index.add_to_meta("uploaded:2026-12-05", 2).unwrap();
        index.add_to_meta("uploaded:2026-12-05", 3).unwrap();
        assert_eq!(
            index.meta("uploaded:2026-12-05").unwrap().as_deref(),
            Some("5")
        );
    }
}
