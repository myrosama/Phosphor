//! The worker's timeline answers read into the index's rows (K2.2). A port of the iPhone app's `BucketColumns` and
//! `Millis` (apps/ios/App/API/Models.swift), so every app gets the same tolerant reading from one place: a column
//! whose length differs from `id`'s refuses the whole month (the previous rows stay); a duration may be a number or
//! Immich's "H:MM:SS.mmm" text, and anything else is no duration rather than a lost month.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use serde::Deserialize;
use serde_json::Value;

use crate::CoreError;
use crate::index::{Index, Month, Row};
use crate::worker::{AssetManifest, Worker};

/// When the last sync fetched every month (UTC seconds), in the index's meta table.
const FULL_SYNC: &str = "fullSyncAt";

/// What a sync changed: the months whose rows were fetched again, and months the worker answered with columns
/// that do not add up (their previous rows stay).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Synced {
    pub fetched: Vec<String>,
    pub refused: Vec<String>,
}

/// Pages one feed sync may take before stopping (500 rows each); the rest come next time.
const MAX_PAGES: usize = 1000;
/// The cursor goes back in a URL: longer than this the worker could never be reached again.
const CURSOR_CAP: usize = 4096;
/// One page, end to end: the HTTP read timeout restarts with every chunk.
const PAGE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(60);

/// The change feed into the index (K5a). Pages until `hasMore` is false, each
/// page and its cursor in one transaction, so an interrupted sync resumes; a
/// `reset` starts over (at most three a call). A first sync, or one after a
/// reset, ends by removing every row it did not send.
pub async fn sync_changes(
    index: Arc<Index>,
    worker: Arc<Worker>,
    alive: Arc<AtomicBool>,
) -> Result<Synced, CoreError> {
    let mut cursor = index.changes_cursor()?;
    if cursor.is_none() {
        index.begin_full_sync()?;
    }
    let mut months = std::collections::BTreeSet::new();
    let mut resets = 0;
    for _ in 0..MAX_PAGES {
        if !alive.load(Ordering::Relaxed) {
            return Err(CoreError::SignedOut);
        }
        let page = tokio::time::timeout(PAGE_TIMEOUT, worker.changes(cursor.as_deref()))
            .await
            .map_err(|_| CoreError::Network("the change feed timed out".to_owned()))??;
        if page.items() > crate::worker::PAGE_LIST_CAP
            || page.cursor.as_ref().is_some_and(|c| c.len() > CURSOR_CAP)
        {
            return Err(CoreError::Server("a change page out of bounds".to_owned()));
        }
        // a page that neither starts over nor says where to go on is not a page (an old worker's `{}`)
        if !page.reset && page.cursor.is_none() {
            return Err(CoreError::Server(
                "a change page without its cursor".to_owned(),
            ));
        }
        if page.reset {
            resets += 1;
            if resets > 3 {
                return Err(CoreError::Server(
                    "the change feed keeps starting over".to_owned(),
                ));
            }
            index.begin_full_sync()?;
            cursor = None;
            continue;
        }
        // more to come at the same cursor would ask for the same page forever
        if page.has_more && page.cursor == cursor {
            return Err(CoreError::Server(
                "the change feed does not move on".to_owned(),
            ));
        }
        months.extend(index.apply_changes(&page)?.months);
        if !page.has_more {
            index.finish_full_sync()?;
            break;
        }
        cursor = page.cursor;
    }
    index.rebuild_months()?;
    Ok(Synced {
        fetched: months.into_iter().collect(),
        refused: Vec::new(),
    })
}

/// The app's rule (TimelineStore.reload): a month is fetched again when it was never stored, its count changed,
/// the rows it holds do not match its count, it is one of the two newest, or once a day for all of them.
/// `alive` turns false at sign-out or another sign-in: the sync stops before its next batch.
pub async fn sync(
    index: Arc<Index>,
    worker: Arc<Worker>,
    now_unix: u64,
    alive: Arc<AtomicBool>,
) -> Result<Synced, CoreError> {
    let months: Vec<Month> = worker
        .timeline::<Vec<Bucket>>(None)
        .await?
        .into_iter()
        .map(|b| Month {
            bucket: b.time_bucket,
            count: b.count,
        })
        .collect();
    let before: HashMap<String, u32> = index
        .months()?
        .into_iter()
        .map(|m| (m.bucket, m.count))
        .collect();
    index.set_months(&months)?;
    let last_full = index
        .meta(FULL_SYNC)?
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    let full = now_unix.saturating_sub(last_full) > 86_400;
    let mut newest_first: Vec<&Month> = months.iter().collect();
    newest_first.sort_by(|a, b| b.bucket.cmp(&a.bucket));
    let mut due = Vec::new();
    for (rank, m) in newest_first.iter().enumerate() {
        let (loaded, shown) = index.month_state(&m.bucket)?;
        if !loaded
            || full
            || rank < 2
            || before.get(&m.bucket) != Some(&m.count)
            || shown != m.count
        {
            due.push(m.bucket.clone());
        }
    }
    let mut synced = Synced::default();
    // six at a time, as the app's loadAll; newest first, so the top of the grid fills first
    for batch in due.chunks(6) {
        if !alive.load(Ordering::Relaxed) {
            return Err(CoreError::SignedOut);
        }
        let mut set = tokio::task::JoinSet::new();
        for bucket in batch {
            let (worker, bucket) = (worker.clone(), bucket.clone());
            set.spawn(async move { (worker.timeline::<Columns>(Some(&bucket)).await, bucket) });
        }
        while let Some(joined) = set.join_next().await {
            let (answer, bucket) =
                joined.map_err(|e| CoreError::Internal(format!("a sync task stopped: {e}")))?;
            // an answer that is not that shape, or an error status, refuses the month; a network failure stops
            match answer {
                Ok(columns) => match rows(columns) {
                    Some(rows) => {
                        index.replace_month(&bucket, &rows)?;
                        synced.fetched.push(bucket);
                    }
                    None => synced.refused.push(bucket),
                },
                Err(CoreError::Server(_) | CoreError::NotFound) => synced.refused.push(bucket),
                Err(e) => return Err(e),
            }
        }
    }
    // as the app did: a month the worker keeps answering badly does not make every sync a full one
    if full {
        index.set_meta(FULL_SYNC, &now_unix.to_string())?;
    }
    Ok(synced)
}

/// The storage fields of every asset in the index this phone does not hold fresh, 500 a call, so opening them
/// costs no worker call. Every asset, not only the months just fetched: a sync cut short heals on the next one.
/// Ids the worker does not return (a partner's, deleted) wait a day before they are asked for again. A worker
/// without the bulk route (`NotFound`) leaves them to be fetched one by one when shown.
pub async fn fetch_manifests(
    index: &Index,
    worker: &Worker,
    now_unix: u64,
    alive: &AtomicBool,
) -> Result<(), CoreError> {
    let missing =
        index.without_manifest(now_unix.saturating_sub(crate::index::MANIFEST_KEEP_SECS))?;
    for ids in missing.chunks(500) {
        if !alive.load(Ordering::Relaxed) {
            return Err(CoreError::SignedOut);
        }
        let manifests = match worker.manifests(ids).await {
            Err(CoreError::NotFound) => return Ok(()),
            other => other?,
        };
        let found: Vec<(&str, &AssetManifest)> =
            manifests.iter().map(|(id, m)| (id.as_str(), m)).collect();
        let returned: std::collections::HashSet<&str> = found.iter().map(|(id, _)| *id).collect();
        let left_out: Vec<&str> = ids
            .iter()
            .map(String::as_str)
            .filter(|id| !returned.contains(id))
            .collect();
        index.keep_listed_manifests(&found, &left_out, now_unix)?;
    }
    Ok(())
}

/// `GET /api/timeline/buckets`, decoded straight into this (a hostile answer never becomes a JSON tree).
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Bucket {
    time_bucket: String,
    count: u32,
}

/// `GET /api/timeline/bucket`: one month's columns, decoded straight into this.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Columns {
    id: Vec<String>,
    is_image: Vec<bool>,
    is_favorite: Vec<bool>,
    file_created_at: Vec<String>,
    local_offset_hours: Option<Vec<Option<f64>>>,
    ratio: Vec<Option<f64>>,
    duration: Option<Vec<Value>>,
    live_photo_video_id: Vec<Option<String>>,
    city: Option<Vec<Option<String>>>,
    country: Option<Vec<Option<String>>>,
    thumbhash: Option<Vec<Option<String>>>,
    created_at: Option<Vec<String>>,
    owner_id: Option<Vec<String>>,
    visibility: Option<Vec<Option<String>>>,
}

/// The month list. `None` when it is not that shape.
pub fn parse_months(json: Value) -> Option<Vec<Month>> {
    let months: Vec<Bucket> = serde_json::from_value(json).ok()?;
    Some(
        months
            .into_iter()
            .map(|b| Month {
                bucket: b.time_bucket,
                count: b.count,
            })
            .collect(),
    )
}

/// One month's columns as rows, in the order sent. `None` refuses the month.
pub fn parse_month(json: Value) -> Option<Vec<Row>> {
    rows(serde_json::from_value(json).ok()?)
}

fn rows(c: Columns) -> Option<Vec<Row>> {
    let n = c.id.len();
    let required = [
        c.is_image.len(),
        c.is_favorite.len(),
        c.file_created_at.len(),
        c.ratio.len(),
        c.live_photo_video_id.len(),
    ];
    let optional = [
        c.local_offset_hours.as_ref().map(Vec::len),
        c.duration.as_ref().map(Vec::len),
        c.city.as_ref().map(Vec::len),
        c.country.as_ref().map(Vec::len),
        c.thumbhash.as_ref().map(Vec::len),
        c.created_at.as_ref().map(Vec::len),
        c.owner_id.as_ref().map(Vec::len),
        c.visibility.as_ref().map(Vec::len),
    ];
    if required.iter().any(|&l| l != n) || optional.iter().flatten().any(|&l| l != n) {
        return None;
    }
    let at = |col: &Option<Vec<Option<String>>>, i: usize| {
        col.as_ref().and_then(|v| v.get(i).cloned().flatten())
    };
    let mut rows = Vec::with_capacity(n);
    for (i, id) in c.id.iter().enumerate() {
        // the single manifest route's rule; a row with another id is left out, the rest of the month shown
        if !crate::worker::valid_asset_id(id) {
            continue;
        }
        rows.push(Row {
            id: id.clone(),
            is_image: *c.is_image.get(i)?,
            is_favorite: *c.is_favorite.get(i)?,
            file_created_at: c.file_created_at.get(i)?.clone(),
            local_offset_hours: c
                .local_offset_hours
                .as_ref()
                .and_then(|v| v.get(i).copied().flatten()),
            ratio: *c.ratio.get(i)?,
            duration_ms: c
                .duration
                .as_ref()
                .and_then(|v| v.get(i))
                .and_then(duration),
            live_photo_video_id: c.live_photo_video_id.get(i)?.clone(),
            city: at(&c.city, i),
            country: at(&c.country, i),
            thumbhash: at(&c.thumbhash, i),
            created_at: c.created_at.as_ref().and_then(|v| v.get(i).cloned()),
            owner_id: c.owner_id.as_ref().and_then(|v| v.get(i).cloned()),
            visibility: at(&c.visibility, i),
        });
    }
    Some(rows)
}

/// `Millis.init(from:)`: a whole number as it is, another number truncated, text parsed, anything else none.
fn duration(v: &Value) -> Option<i64> {
    match v {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().and_then(whole)),
        Value::String(s) => parse_duration(s),
        _ => None,
    }
}

/// `Millis.parse`: "5000" → 5000, "0:00:05.500" → 5500; text with a '-' or anything unreadable → `None`.
fn parse_duration(s: &str) -> Option<i64> {
    if s.contains('-') {
        return None;
    }
    let parts: Vec<&str> = s.split(':').collect();
    if parts.len() == 1 {
        return s.parse().ok();
    }
    let nums: Vec<f64> = parts
        .iter()
        .map(|p| p.parse::<f64>().ok())
        .collect::<Option<_>>()?;
    whole(nums.iter().fold(0.0, |acc, x| acc * 60.0 + x) * 1000.0)
}

/// `Millis.whole`: finite and below 1e15, truncated toward zero.
#[allow(clippy::cast_possible_truncation)] // bounded just above
fn whole(x: f64) -> Option<i64> {
    (x.is_finite() && x.abs() < 1e15).then_some(x as i64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn month(v: Value) -> Option<Vec<Row>> {
        parse_month(v)
    }

    fn minimal(n: usize) -> Value {
        json!({
            "id": (0..n).map(|i| format!("{i:08x}")).collect::<Vec<_>>(),
            "isImage": vec![true; n],
            "isFavorite": vec![false; n],
            "fileCreatedAt": vec!["2026-08-01T10:00:00.000"; n],
            "ratio": vec![1.5; n],
            "livePhotoVideoId": vec![Value::Null; n],
        })
    }

    #[test]
    fn reads_every_column() {
        let rows = month(json!({
            "id": ["a"], "isImage": [false], "isFavorite": [true], "fileCreatedAt": ["2026-08-02T10:00:00.000"],
            "localOffsetHours": [5], "ratio": [0.75], "duration": [12345], "livePhotoVideoId": ["v"],
            "city": ["Tashkent"], "country": ["Uzbekistan"], "thumbhash": ["1QcSHQ"],
            "createdAt": ["2026-08-03T00:00:00.000Z"], "ownerId": ["u1"], "visibility": ["archive"],
            "somethingNew": [1]
        }))
        .unwrap();
        assert_eq!(
            rows,
            vec![Row {
                id: "a".into(),
                is_image: false,
                is_favorite: true,
                file_created_at: "2026-08-02T10:00:00.000".into(),
                local_offset_hours: Some(5.0),
                ratio: Some(0.75),
                duration_ms: Some(12345),
                live_photo_video_id: Some("v".into()),
                city: Some("Tashkent".into()),
                country: Some("Uzbekistan".into()),
                thumbhash: Some("1QcSHQ".into()),
                created_at: Some("2026-08-03T00:00:00.000Z".into()),
                owner_id: Some("u1".into()),
                visibility: Some("archive".into()),
            }]
        );
    }

    #[test]
    fn optional_columns_may_be_missing_or_null() {
        let rows = month(minimal(2)).unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[1].id, "00000001");
        assert_eq!(rows[0].ratio, Some(1.5));
        assert_eq!(rows[0].duration_ms, None);
        let mut v = minimal(1);
        v["city"] = Value::Null;
        v["ratio"] = json!([null]);
        let rows = month(v).unwrap();
        assert_eq!(rows[0].city, None);
        assert_eq!(rows[0].ratio, None);
    }

    #[test]
    fn a_column_of_another_length_refuses_the_month() {
        for key in [
            "isImage",
            "isFavorite",
            "fileCreatedAt",
            "ratio",
            "livePhotoVideoId",
        ] {
            let mut v = minimal(2);
            v[key].as_array_mut().unwrap().pop();
            assert_eq!(month(v), None, "{key}");
        }
        let mut v = minimal(2);
        v["thumbhash"] = json!(["x"]);
        assert_eq!(month(v), None);
    }

    #[test]
    fn a_wrong_type_in_a_strict_column_refuses_the_month() {
        let mut v = minimal(1);
        v["isImage"] = json!([1]);
        assert_eq!(month(v), None);
        let mut v = minimal(1);
        v["id"] = json!([7]);
        assert_eq!(month(v), None);
        let mut v = minimal(1);
        v.as_object_mut().unwrap().remove("ratio");
        assert_eq!(month(v), None, "a required column missing");
        assert_eq!(parse_month(json!("not an object")), None);
    }

    #[test]
    fn a_row_whose_id_the_worker_would_refuse_is_left_out() {
        let mut v = minimal(3);
        v["id"] = json!(["0d1b70eb-f83c-452c-a69b-ea9c43bdc95c", "../etc", ""]);
        let ids: Vec<String> = month(v).unwrap().into_iter().map(|r| r.id).collect();
        assert_eq!(ids, vec!["0d1b70eb-f83c-452c-a69b-ea9c43bdc95c"]);
    }

    #[test]
    fn durations_as_the_app_reads_them() {
        let mut v = minimal(9);
        v["duration"] = json!([
            5000,
            5500.9,
            "5000",
            "0:00:05.500",
            "1:02:03.004",
            "-5",
            "abc",
            true,
            null
        ]);
        let got: Vec<Option<i64>> = month(v)
            .unwrap()
            .into_iter()
            .map(|r| r.duration_ms)
            .collect();
        assert_eq!(
            got,
            vec![
                Some(5000),
                Some(5500),
                Some(5000),
                Some(5500),
                Some(3_723_004),
                None,
                None,
                None,
                None
            ]
        );
    }

    #[test]
    fn duration_text_edge_cases() {
        assert_eq!(parse_duration("+5"), Some(5));
        assert_eq!(
            parse_duration("5.5"),
            None,
            "one part must be a whole number"
        );
        assert_eq!(parse_duration("0::05"), None, "an empty part");
        assert_eq!(parse_duration("1:00"), Some(60_000));
        assert_eq!(parse_duration("inf:00"), None);
        assert_eq!(
            parse_duration("99999999999999:00"),
            None,
            "past the app's bound"
        );
    }

    #[test]
    fn huge_or_odd_numbers_are_no_duration() {
        let mut v = minimal(3);
        v["duration"] = json!([1e300, -2.5, 18446744073709551615u64]);
        let got: Vec<Option<i64>> = month(v)
            .unwrap()
            .into_iter()
            .map(|r| r.duration_ms)
            .collect();
        assert_eq!(got, vec![None, Some(-2), None]);
    }

    #[test]
    fn months_and_counts() {
        let got = parse_months(
            json!([{"timeBucket":"2026-08-01T00:00:00.000Z","count":827},{"timeBucket":"2026-07-01","count":0}]),
        );
        assert_eq!(
            got,
            Some(vec![
                Month {
                    bucket: "2026-08-01T00:00:00.000Z".into(),
                    count: 827
                },
                Month {
                    bucket: "2026-07-01".into(),
                    count: 0
                }
            ])
        );
        assert_eq!(parse_months(json!([{"timeBucket":"x","count":-1}])), None);
        assert_eq!(parse_months(json!({"timeBucket":"x"})), None);
    }
}
