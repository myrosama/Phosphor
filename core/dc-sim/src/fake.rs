//! One server that plays Telegram's Bot API and the user's worker, with state, the measured rules, and faults.

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use serde_json::{Value, json};

use crate::rng::Rng;

pub const BOT_TOKEN: &str = "1:SIMULATED";
pub const PASSWORD: &str = "simulated library password";
/// base64 of 16 bytes, as the worker's ZKE config carries it.
pub const SALT: &str = "c2ltdWxhdGVkIHNhbHQhIQ==";
/// Telegram's measured album cap (47.1 MB passed, 52.4 MB was refused: RESEARCH §14).
pub const ALBUM_MAX_BYTES: usize = 45 * 1000 * 1000;
/// Bots download files up to 20 MB.
pub const DOWNLOAD_MAX_BYTES: usize = 20 * 1000 * 1000;
const DELETE_WINDOW_SECS: u64 = 48 * 3600;

/// What goes wrong, chosen per scenario.
#[derive(Debug, Clone, Default)]
pub struct Faults {
    /// Chance a send (document or album) is stored and then the answer is lost: the connection drops.
    pub drop_after_send: f64,
    /// Chance the worker creates the asset and then the answer is lost.
    pub drop_after_create: f64,
    /// Sends a chat accepts in any 60 s before answering 429; `None` = no limit.
    pub sends_per_minute: Option<usize>,
    /// Encrypted library (the test account's case) or not.
    pub encrypted: bool,
    /// A worker not yet updated: no bulk manifest route (404).
    pub old_worker: bool,
    /// Every Nth `/api/v2/changes` call fails (500): a sync cut short at any page; 0 = never.
    pub changes_fail_every: u64,
    /// `/api/v2/capabilities` answers 500: an offline launch, a worker hiccup.
    pub capabilities_fail: bool,
    /// `/api/v2/changes` answers 501: a worker that advertises the feed without D1 behind it.
    pub changes_unserved: bool,
    /// Every Nth `POST /api/v2/assets` answers 500 before writing (Cloudflare refusing); 0 = never.
    pub bulk_fail_every: u64,
    /// Every Nth `POST /api/v2/assets` writes, then leaves one item out of its answer; 0 = never.
    pub bulk_unclear_every: u64,
}

#[derive(Debug, Clone, Default)]
pub struct Stats {
    /// `/api/v2/changes` calls answered (the feed's cost, counted offline).
    pub changes_calls: u64,
    /// `/api/timeline/buckets` calls: the months route, which reads the whole library.
    pub timeline_calls: u64,
    pub sends: usize,
    pub albums: usize,
    pub refused_429: usize,
    pub dropped_answers: usize,
    pub get_files: usize,
    pub downloads: usize,
    pub deletes: usize,
    pub deletes_refused: usize,
    pub creates: usize,
    /// Sends that arrived while a `retry_after` this fake gave was still running: the core ignored the pause.
    pub sends_in_pause: usize,
    /// `GET /api/assets/{id}/dc-manifest` calls, and bulk `POST /api/assets/dc-manifests` calls.
    pub manifest_calls: usize,
    pub bulk_manifest_calls: usize,
    /// `forwardMessage` calls (the sweep reads a lost send's names by forwarding).
    pub forwards: usize,
    /// `POST /api/v2/assets` calls answered.
    pub bulk_creates: u64,
}

struct Message {
    file_id: String,
    /// The document's file name as sent (the sweep finds lost sends by it).
    name: String,
    sent_at: u64,
    deleted: bool,
}

#[derive(Clone)]
struct Asset {
    id: String,
    fields: HashMap<String, String>,
}

struct State {
    rng: Rng,
    faults: Faults,
    /// The fake's own wall clock (UTC seconds); the 48-hour rule reads it.
    now_unix: u64,
    files: HashMap<String, Bytes>,
    messages: BTreeMap<i64, Message>,
    next_message: i64,
    sends_window: VecDeque<Instant>,
    paused_until: Option<Instant>,
    assets: Vec<Asset>,
    /// Contract v2's change feed on Linux's real SQL (K5a); `None` = a worker before R9.
    feed: Option<crate::feed::Feed>,
    stats: Stats,
    packs: BTreeMap<String, Value>,
    /// R10's library row: `kdf`, `masterKeyWrap`, `version`.
    library: (Option<String>, Option<String>, i64),
}

/// What the harness checks its invariants against.
#[derive(Debug, Clone, Default)]
pub struct Snapshot {
    /// Asset id → the worker's stored fields.
    pub assets: BTreeMap<String, HashMap<String, String>>,
    /// File ids whose message still exists.
    pub live_files: HashSet<String>,
    /// File ids whose message was deleted (the files themselves stay downloadable).
    pub deleted_files: HashSet<String>,
    /// Messages still in the chat (a forward shares its original's file id).
    pub live_messages: usize,
    /// Each live message's id, file id and file name.
    pub live: Vec<(i64, String, String)>,
    /// Pack id → its row's fields (R10's `packs`).
    pub packs: BTreeMap<String, Value>,
    pub stats: Stats,
}

pub struct Fake {
    pub url: String,
    state: Arc<Mutex<State>>,
    server: tokio::task::JoinHandle<()>,
}

impl Drop for Fake {
    fn drop(&mut self) {
        self.server.abort();
    }
}

impl Fake {
    pub async fn start(seed: u64, faults: Faults) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let state = Arc::new(Mutex::new(State {
            rng: Rng::new(seed ^ 0xFA4E),
            faults,
            now_unix: 1_800_000_000,
            files: HashMap::new(),
            messages: BTreeMap::new(),
            next_message: 1,
            sends_window: VecDeque::new(),
            paused_until: None,
            assets: Vec::new(),
            feed: None,
            packs: BTreeMap::new(),
            library: (None, None, 0),
            stats: Stats::default(),
        }));
        let shared = state.clone();
        let server = tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    continue;
                };
                let state = shared.clone();
                tokio::spawn(async move {
                    let service =
                        hyper::service::service_fn(move |request| handle(state.clone(), request));
                    let _ = hyper::server::conn::http1::Builder::new()
                        .serve_connection(TokioIo::new(stream), service)
                        .await;
                });
            }
        });
        Self { url, state, server }
    }

    /// A worker with contract v2's change feed (R9+): `/api/v2/changes` on a real SQLite log.
    pub fn enable_feed(&self) {
        self.state.lock().unwrap().feed = Some(crate::feed::Feed::new());
    }

    /// Changes the feed's library as another device or the website would (SQL on its tables; the triggers log).
    pub fn with_feed<T>(&self, change: impl FnOnce(&mut crate::feed::Feed) -> T) -> T {
        change(
            self.state
                .lock()
                .unwrap()
                .feed
                .as_mut()
                .expect("enable_feed first"),
        )
    }

    /// Moves the fake's wall clock on (the 48-hour delete rule).
    pub fn advance(&self, secs: u64) {
        self.state.lock().unwrap().now_unix += secs;
    }

    /// Another device adds an asset: these fields as the worker stores them. Its id.
    pub fn put_asset(&self, fields: HashMap<String, String>) -> String {
        let mut s = self.state.lock().unwrap();
        let id = format!("{:08x}-{:08x}", s.assets.len() + 1, s.rng.next_u64() as u32);
        s.assets.push(Asset {
            id: id.clone(),
            fields,
        });
        id
    }

    /// Another device deletes an asset.
    pub fn remove_asset(&self, id: &str) {
        self.state.lock().unwrap().assets.retain(|a| a.id != id);
    }

    /// Another device changes a field (`visibility`, `isFavorite`, `fileCreatedAt`, …).
    pub fn set_field(&self, id: &str, key: &str, value: &str) {
        let mut s = self.state.lock().unwrap();
        if let Some(a) = s.assets.iter_mut().find(|a| a.id == id) {
            a.fields.insert(key.to_owned(), value.to_owned());
        }
    }

    pub fn set_faults(&self, faults: Faults) {
        self.state.lock().unwrap().faults = faults;
    }

    pub fn snapshot(&self) -> Snapshot {
        let s = self.state.lock().unwrap();
        let mut snap = Snapshot {
            stats: s.stats.clone(),
            ..Snapshot::default()
        };
        for a in &s.assets {
            snap.assets.insert(a.id.clone(), a.fields.clone());
        }
        snap.live_messages = s.messages.values().filter(|m| !m.deleted).count();
        snap.live = s
            .messages
            .iter()
            .filter(|(_, m)| !m.deleted)
            .map(|(id, m)| (*id, m.file_id.clone(), m.name.clone()))
            .collect();
        snap.live.sort();
        snap.packs = s.packs.clone();
        for m in s.messages.values() {
            if m.deleted {
                snap.deleted_files.insert(m.file_id.clone());
            } else {
                snap.live_files.insert(m.file_id.clone());
            }
        }
        snap
    }
}

type Reply = Result<Response<Full<Bytes>>, std::io::Error>;

fn reply(status: StatusCode, body: Value) -> Reply {
    Ok(Response::builder()
        .status(status)
        .header("content-type", "application/json")
        .body(Full::new(Bytes::from(body.to_string())))
        .unwrap())
}

fn ok(result: Value) -> Reply {
    reply(StatusCode::OK, json!({"ok": true, "result": result}))
}

fn tg_error(code: u16, description: &str) -> Reply {
    reply(
        StatusCode::from_u16(code).unwrap(),
        json!({"ok": false, "error_code": code, "description": description}),
    )
}

/// The answer never arrives: the connection drops after the work was done.
fn lost() -> Reply {
    Err(std::io::Error::new(
        std::io::ErrorKind::ConnectionReset,
        "simulated: answer lost",
    ))
}

async fn handle(state: Arc<Mutex<State>>, request: Request<Incoming>) -> Reply {
    let method = request.method().clone();
    let path = request.uri().path().to_owned();
    let query = request.uri().query().unwrap_or_default().to_owned();
    let content_type = request
        .headers()
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .unwrap_or_default()
        .to_owned();
    let range = request
        .headers()
        .get("range")
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);
    // a body that never arrived whole (the client died mid-request) is refused, never read as empty
    let Ok(body) = request.into_body().collect().await.map(|b| b.to_bytes()) else {
        return reply(
            StatusCode::BAD_REQUEST,
            json!({"message": "incomplete request"}),
        );
    };
    let mut s = state.lock().unwrap();

    let bot = format!("/bot{BOT_TOKEN}/");
    let file_prefix = format!("/file/bot{BOT_TOKEN}/");
    if let Some(m) = path.strip_prefix(&bot) {
        return s.bot(m, &query, &content_type, &body);
    }
    if let Some(p) = path.strip_prefix(&file_prefix) {
        return s.download(p, range.as_deref());
    }
    s.worker(&method, &path, &query, &content_type, &body)
}

impl State {
    fn bot(&mut self, method: &str, query: &str, content_type: &str, body: &[u8]) -> Reply {
        match method {
            "sendDocument" | "sendMediaGroup" | "sendPhoto" => {
                self.send(method, content_type, body)
            }
            "getFile" => {
                self.stats.get_files += 1;
                let id = query_value(query, "file_id").unwrap_or_default();
                match self.files.get(&id) {
                    None => tg_error(400, "Bad Request: invalid file_id"),
                    Some(b) if b.len() > DOWNLOAD_MAX_BYTES => {
                        tg_error(400, "Bad Request: file is too big")
                    }
                    Some(b) => ok(
                        json!({"file_id": id, "file_size": b.len(), "file_path": format!("documents/{id}")}),
                    ),
                }
            }
            "deleteMessage" | "deleteMessages" => {
                let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
                let ids: Vec<i64> = match method {
                    "deleteMessage" => v["message_id"].as_i64().into_iter().collect(),
                    _ => v["message_ids"]
                        .as_array()
                        .map(|a| a.iter().filter_map(Value::as_i64).collect())
                        .unwrap_or_default(),
                };
                if ids.is_empty() || ids.len() > 100 {
                    return tg_error(400, "Bad Request: message identifiers are invalid");
                }
                let now = self.now_unix;
                // test 1c: one message over 48 h makes the whole call fail, and nothing in it is deleted
                let too_old = |m: &Message| now.saturating_sub(m.sent_at) > DELETE_WINDOW_SECS;
                if ids.len() > 1
                    && ids
                        .iter()
                        .any(|id| self.messages.get(id).is_some_and(too_old))
                {
                    self.stats.deletes_refused += 1;
                    return tg_error(400, "Bad Request: message can't be deleted");
                }
                let mut deleted_any = false;
                for id in &ids {
                    match self.messages.get_mut(id) {
                        // measured 2026-11-30 (RESEARCH §17): older than 48 h → refused, admin or not
                        Some(m) if now.saturating_sub(m.sent_at) > DELETE_WINDOW_SECS => {
                            self.stats.deletes_refused += 1;
                            if ids.len() == 1 {
                                return tg_error(400, "Bad Request: message can't be deleted");
                            }
                        }
                        Some(m) if !m.deleted => {
                            m.deleted = true;
                            deleted_any = true;
                            self.stats.deletes += 1;
                        }
                        _ => {}
                    }
                }
                if method == "deleteMessage" && !deleted_any {
                    return tg_error(400, "Bad Request: message to delete not found");
                }
                ok(json!(true))
            }
            // the sweep's probe (test 6): changes nothing, says whether the message is there
            "editMessageReplyMarkup" => {
                let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
                let id = v["message_id"].as_i64().unwrap_or_default();
                if self.messages.get(&id).is_some_and(|m| !m.deleted) {
                    tg_error(
                        400,
                        "Bad Request: message is not modified: specified new message content and reply markup are exactly the same",
                    )
                } else {
                    tg_error(400, "Bad Request: message to edit not found")
                }
            }
            "forwardMessage" => {
                let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
                let id = v["message_id"].as_i64().unwrap_or_default();
                let Some(m) = self.messages.get(&id).filter(|m| !m.deleted) else {
                    return tg_error(400, "Bad Request: message to forward not found");
                };
                let (file_id, name) = (m.file_id.clone(), m.name.clone());
                self.stats.forwards += 1;
                let n = self.next_message;
                self.next_message += 1;
                self.messages.insert(
                    n,
                    Message {
                        file_id: file_id.clone(),
                        name: name.clone(),
                        sent_at: self.now_unix,
                        deleted: false,
                    },
                );
                ok(json!({"message_id": n, "date": self.now_unix,
                          "document": {"file_id": file_id, "file_unique_id": format!("U{id}"), "file_name": name}}))
            }
            _ => tg_error(404, "Not Found"),
        }
    }

    fn send(&mut self, method: &str, content_type: &str, body: &[u8]) -> Reply {
        if let Some(limit) = self.faults.sends_per_minute {
            let now = Instant::now();
            if self.paused_until.is_some_and(|until| now < until) {
                self.stats.sends_in_pause += 1;
            }
            while self
                .sends_window
                .front()
                .is_some_and(|t| now.duration_since(*t) > Duration::from_secs(60))
            {
                self.sends_window.pop_front();
            }
            if self.sends_window.len() >= limit {
                self.stats.refused_429 += 1;
                // as Telegram does: how long until the oldest send leaves the minute
                let age = self
                    .sends_window
                    .front()
                    .map_or(Duration::ZERO, |t| now.duration_since(*t));
                let wait = Duration::from_secs(60)
                    .saturating_sub(age)
                    .as_secs_f64()
                    .ceil()
                    .max(1.0) as u64;
                self.paused_until = Some(now + Duration::from_secs(wait));
                return reply(
                    StatusCode::TOO_MANY_REQUESTS,
                    json!({"ok": false, "error_code": 429, "description": format!("Too Many Requests: retry after {wait}"), "parameters": {"retry_after": wait}}),
                );
            }
            self.sends_window.push_back(now);
        }
        let parts = multipart(content_type, body);
        let documents: Vec<(Bytes, String)> = if method == "sendDocument" || method == "sendPhoto" {
            let field = if method == "sendPhoto" {
                "photo"
            } else {
                "document"
            };
            parts
                .iter()
                .filter(|p| p.name == field)
                .map(|p| (p.data.clone(), p.filename.clone()))
                .collect()
        } else {
            let media: Value = parts
                .iter()
                .find(|p| p.name == "media")
                .and_then(|p| serde_json::from_slice(&p.data).ok())
                .unwrap_or(Value::Null);
            let Some(items) = media.as_array() else {
                return tg_error(400, "Bad Request: media is invalid");
            };
            if !(2..=10).contains(&items.len()) {
                return tg_error(400, "Bad Request: wrong number of media in the album");
            }
            let mut docs = Vec::new();
            for item in items {
                if item["type"] != "document" {
                    return tg_error(
                        400,
                        "Bad Request: documents can only be grouped with documents",
                    );
                }
                let name = item["media"]
                    .as_str()
                    .unwrap_or_default()
                    .trim_start_matches("attach://")
                    .to_owned();
                match parts.iter().find(|p| p.name == name) {
                    Some(p) => docs.push((p.data.clone(), p.filename.clone())),
                    None => return tg_error(400, "Bad Request: attached file not found"),
                }
            }
            docs
        };
        if documents.is_empty() {
            return tg_error(400, "Bad Request: there is no document in the request");
        }
        // measured 2026-11-30
        if documents.iter().any(|(d, _)| d.is_empty()) {
            return tg_error(400, "Bad Request: file must be non-empty");
        }
        if documents.iter().map(|(d, _)| d.len()).sum::<usize>() > ALBUM_MAX_BYTES {
            return Ok(Response::builder()
                .status(StatusCode::PAYLOAD_TOO_LARGE)
                .body(Full::new(Bytes::from_static(b"Request Entity Too Large")))
                .unwrap());
        }
        self.stats.sends += 1;
        if method == "sendMediaGroup" {
            self.stats.albums += 1;
        }
        let mut messages = Vec::new();
        for (data, name) in documents {
            let n = self.next_message;
            self.next_message += 1;
            let file_id = format!("SIMF{n}x{:016x}", self.rng.next_u64());
            let file = json!({"file_id": file_id, "file_unique_id": format!("U{n}"), "file_size": data.len(),
                              "file_name": name});
            // a photo comes back as a list of sizes (Telegram makes several; the fake keeps the bytes as sent)
            messages.push(if method == "sendPhoto" {
                json!({"message_id": n, "date": self.now_unix, "photo": [file]})
            } else {
                json!({"message_id": n, "date": self.now_unix, "document": file})
            });
            self.files.insert(file_id.clone(), data);
            self.messages.insert(
                n,
                Message {
                    file_id,
                    name,
                    sent_at: self.now_unix,
                    deleted: false,
                },
            );
        }
        if self.rng.chance(self.faults.drop_after_send) {
            self.stats.dropped_answers += 1;
            return lost();
        }
        if method == "sendMediaGroup" {
            ok(Value::Array(messages))
        } else {
            ok(messages.remove(0))
        }
    }

    fn download(&mut self, path: &str, range: Option<&str>) -> Reply {
        self.stats.downloads += 1;
        let id = path.trim_start_matches("documents/");
        let Some(data) = self.files.get(id).cloned() else {
            return Ok(Response::builder()
                .status(StatusCode::NOT_FOUND)
                .body(Full::new(Bytes::new()))
                .unwrap());
        };
        let len = data.len();
        let Some(spec) = range.and_then(|r| r.strip_prefix("bytes=")) else {
            return Ok(Response::builder()
                .status(StatusCode::OK)
                .header("content-length", len)
                .body(Full::new(data))
                .unwrap());
        };
        let (a, b) = spec.split_once('-').unwrap_or((spec, ""));
        let (first, last) = (a.parse::<usize>().ok(), b.parse::<usize>().ok());
        if let (Some(f), Some(l)) = (first, last)
            && l < f
        {
            // RFC 9110: an invalid range is ignored — the whole file
            return Ok(Response::builder()
                .status(StatusCode::OK)
                .body(Full::new(data))
                .unwrap());
        }
        let (start, end) = match (first, last) {
            (Some(s), Some(e)) => (s, e.min(len.saturating_sub(1))),
            (Some(s), None) => (s, len.saturating_sub(1)),
            (None, Some(n)) => (len.saturating_sub(n), len.saturating_sub(1)),
            (None, None) => (0, len.saturating_sub(1)),
        };
        if start >= len || start > end {
            return Ok(Response::builder()
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header("content-range", format!("bytes */{len}"))
                .body(Full::new(Bytes::new()))
                .unwrap());
        }
        Ok(Response::builder()
            .status(StatusCode::PARTIAL_CONTENT)
            .header("content-range", format!("bytes {start}-{end}/{len}"))
            .body(Full::new(data.slice(start..=end)))
            .unwrap())
    }

    fn worker(
        &mut self,
        method: &Method,
        path: &str,
        query: &str,
        content_type: &str,
        body: &[u8],
    ) -> Reply {
        match (method.as_str(), path) {
            // a worker before R9 answers its catch-all `{}` with 200 (docs/API.md)
            ("GET", "/api/v2/capabilities") if self.faults.capabilities_fail => reply(
                StatusCode::INTERNAL_SERVER_ERROR,
                json!({"message": "injected"}),
            ),
            ("GET", "/api/v2/changes") if self.faults.changes_unserved => reply(
                StatusCode::NOT_IMPLEMENTED,
                json!({"message": "no database"}),
            ),
            ("GET", "/api/v2/capabilities") => reply(
                StatusCode::OK,
                if self.feed.is_some() {
                    json!({"changes": 1, "library": 1, "assets": 1, "packs": 1})
                } else {
                    json!({})
                },
            ),
            ("GET", "/api/v2/changes") if self.feed.is_some() => {
                self.stats.changes_calls += 1;
                let every = self.faults.changes_fail_every;
                if every > 0 && self.stats.changes_calls.is_multiple_of(every) {
                    return reply(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        json!({"message": "injected"}),
                    );
                }
                let param = |name: &str| {
                    query
                        .split('&')
                        .find_map(|kv| kv.strip_prefix(&format!("{name}=")).map(str::to_owned))
                };
                let limit = param("limit")
                    .and_then(|l| l.parse().ok())
                    .filter(|l| (1..=500).contains(l))
                    .unwrap_or(500);
                let cursor = param("cursor");
                let page = self.feed.as_mut().unwrap().page(cursor.as_deref(), limit);
                reply(StatusCode::OK, page)
            }
            ("POST", "/api/auth/login") => reply(
                StatusCode::OK,
                json!({"accessToken": "sim-token", "userId": "sim-user", "name": "Sim", "workerUrl": null}),
            ),
            ("GET", "/api/server/telegram-config") => reply(
                StatusCode::OK,
                json!({"botToken": BOT_TOKEN, "channelId": "-100100"}),
            ),
            ("GET", "/api/server/zke-config") => reply(
                StatusCode::OK,
                if self.faults.encrypted {
                    json!({"enabled": true, "password": PASSWORD, "salt": SALT})
                } else {
                    json!({"enabled": false})
                },
            ),
            ("POST", "/api/assets/bulk-upload-check") => {
                let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
                let results: Vec<Value> = v["assets"]
                    .as_array()
                    .cloned()
                    .unwrap_or_default()
                    .iter()
                    .map(|a| {
                        let id = a["id"].clone();
                        let checksum = a["checksum"].as_str().unwrap_or_default();
                        match self.assets.iter().find(|x| x.fields.get("checksum").map(String::as_str) == Some(checksum)) {
                            Some(x) => json!({"id": id, "action": "reject", "reason": "duplicate", "assetId": x.id}),
                            None => json!({"id": id, "action": "accept"}),
                        }
                    })
                    .collect();
                reply(StatusCode::OK, json!({ "results": results }))
            }
            ("GET", "/api/v2/library") => {
                let (kdf, wrap, version) = &self.library;
                reply(
                    StatusCode::OK,
                    json!({"kdf": kdf, "masterKeyWrap": wrap, "version": version}),
                )
            }
            // set-if-empty, answering what is stored (WORKER_V2 §3b.2)
            ("PUT", "/api/v2/library") => {
                let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
                let (Some(kdf), Some(wrap)) = (v["kdf"].as_str(), v["masterKeyWrap"].as_str())
                else {
                    return reply(
                        StatusCode::BAD_REQUEST,
                        json!({"message": "kdf and masterKeyWrap"}),
                    );
                };
                let created = self.library.0.is_none() && self.library.1.is_none();
                if created {
                    self.library = (
                        Some(kdf.to_owned()),
                        Some(wrap.to_owned()),
                        self.library.2 + 1,
                    );
                }
                let (kdf, wrap, version) = &self.library;
                reply(
                    StatusCode::OK,
                    json!({"kdf": kdf, "masterKeyWrap": wrap, "version": version, "created": created}),
                )
            }
            // R10's bulk create (WORKER_V2 §3b), the rules a phone's retries and copies meet
            ("POST", "/api/v2/assets") => {
                self.stats.bulk_creates += 1;
                let every = self.faults.bulk_fail_every;
                if every > 0 && self.stats.bulk_creates.is_multiple_of(every) {
                    return reply(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        json!({"message": "injected"}),
                    );
                }
                let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
                let items = v["items"].as_array().cloned().unwrap_or_default();
                if items.is_empty() || items.len() > 10 {
                    return reply(StatusCode::BAD_REQUEST, json!({"message": "1 to 10 items"}));
                }
                let pack = v.get("pack").filter(|p| !p.is_null()).cloned();
                if let Some(p) = &pack {
                    let id = p["id"].as_str().unwrap_or_default();
                    if self
                        .packs
                        .get(id)
                        .is_some_and(|stored| stored["fileId"] != p["fileId"])
                    {
                        return reply(StatusCode::CONFLICT, json!({"message": "pack id taken"}));
                    }
                }
                let text = |x: &Value| x.as_str().map_or_else(|| x.to_string(), str::to_owned);
                let mut results = Vec::new();
                let mut stored_any = false;
                for item in &items {
                    let id = item["id"].as_str().unwrap_or_default().to_owned();
                    let valid = (1..=64).contains(&id.len())
                        && id
                            .bytes()
                            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b) || b == b'-');
                    if !valid {
                        results.push(json!({"id": id, "error": "id: [0-9a-f-]{1,64}"}));
                        continue;
                    }
                    let video = item["mimeType"]
                        .as_str()
                        .unwrap_or_default()
                        .starts_with("video/");
                    let copy_of = self.assets.iter().find(|a| {
                        a.id == id
                            || (a.fields.get("deviceId").map(String::as_str)
                                == item["deviceId"].as_str()
                                && a.fields.get("deviceAssetId").map(String::as_str)
                                    == item["deviceAssetId"].as_str()
                                && a.fields
                                    .get("mimeType")
                                    .is_some_and(|m| m.starts_with("video/") == video))
                            || a.fields.get("checksum").map(String::as_str)
                                == item["checksum"].as_str()
                    });
                    if let Some(a) = copy_of {
                        stored_any |= a.id == id;
                        results.push(json!({"id": id, "duplicateOf": a.id}));
                        continue;
                    }
                    let fields: HashMap<String, String> = item
                        .as_object()
                        .map(|o| o.iter().map(|(k, x)| (k.clone(), text(x))).collect())
                        .unwrap_or_default();
                    self.assets.push(Asset {
                        id: id.clone(),
                        fields,
                    });
                    stored_any = true;
                    results.push(json!({"id": id, "created": true}));
                }
                let pack_answer = pack.map(|p| {
                    let id = p["id"].as_str().unwrap_or_default().to_owned();
                    let created = stored_any && !self.packs.contains_key(&id);
                    if created {
                        self.packs.insert(id.clone(), p.clone());
                    }
                    json!({"id": id, "created": created})
                });
                if self.rng.chance(self.faults.drop_after_create) {
                    self.stats.dropped_answers += 1;
                    return lost();
                }
                let unclear = self.faults.bulk_unclear_every;
                if unclear > 0 && self.stats.bulk_creates.is_multiple_of(unclear) {
                    results.pop();
                }
                reply(
                    StatusCode::OK,
                    json!({"results": results, "pack": pack_answer}),
                )
            }
            ("POST", "/api/assets") => {
                let fields: HashMap<String, String> = multipart(content_type, body)
                    .into_iter()
                    .map(|p| (p.name, String::from_utf8_lossy(&p.data).into_owned()))
                    .collect();
                self.stats.creates += 1;
                // as the worker does: a retried creation finds the asset it already made (deviceAssetId + deviceId)
                let same = |a: &Asset| {
                    a.fields.get("deviceAssetId") == fields.get("deviceAssetId")
                        && a.fields.get("deviceId") == fields.get("deviceId")
                        && fields.contains_key("deviceAssetId")
                };
                let id = match self.assets.iter().find(|a| same(a)) {
                    Some(a) => a.id.clone(),
                    None => {
                        let id = format!(
                            "{:08x}-{:08x}",
                            self.assets.len() + 1,
                            self.rng.next_u64() as u32
                        );
                        self.assets.push(Asset {
                            id: id.clone(),
                            fields,
                        });
                        id
                    }
                };
                if self.rng.chance(self.faults.drop_after_create) {
                    self.stats.dropped_answers += 1;
                    return lost();
                }
                reply(StatusCode::CREATED, json!({"id": id, "status": "created"}))
            }
            // as the worker: a month's count is what the timeline shows; its columns include hidden items too
            ("GET", "/api/timeline/buckets") => {
                self.stats.timeline_calls += 1;
                let mut months: BTreeMap<String, u32> = BTreeMap::new();
                for a in self.assets.iter().filter(|a| shown(a)) {
                    *months.entry(month_of(a)).or_default() += 1;
                }
                let list: Vec<Value> = months
                    .into_iter()
                    .rev()
                    .map(|(m, n)| json!({"timeBucket": m, "count": n}))
                    .collect();
                reply(StatusCode::OK, Value::Array(list))
            }
            ("GET", "/api/timeline/bucket") => {
                let bucket = query_value(query, "timeBucket").unwrap_or_default();
                let mut items: Vec<&Asset> = self
                    .assets
                    .iter()
                    .filter(|a| month_of(a) == bucket)
                    .collect();
                items.sort_by(|a, b| {
                    (field(a, "fileCreatedAt"), &a.id).cmp(&(field(b, "fileCreatedAt"), &b.id))
                });
                let col = |f: &dyn Fn(&Asset) -> Value| {
                    Value::Array(items.iter().map(|a| f(a)).collect())
                };
                reply(
                    StatusCode::OK,
                    json!({
                        "id": col(&|a| json!(a.id)),
                        "isImage": col(&|a| json!(field(a, "mimeType").starts_with("image/"))),
                        "isFavorite": col(&|a| json!(field(a, "isFavorite") == "true")),
                        "fileCreatedAt": col(&|a| json!(field(a, "fileCreatedAt"))),
                        "ratio": col(&|a| {
                            let (w, h) = (field(a, "width").parse::<f64>(), field(a, "height").parse::<f64>());
                            match (w, h) {
                                (Ok(w), Ok(h)) if h > 0.0 => json!(w / h),
                                _ => Value::Null,
                            }
                        }),
                        "livePhotoVideoId": col(&|_| Value::Null),
                        "thumbhash": col(&|a| a.fields.get("thumbhash").map_or(Value::Null, |t| json!(t))),
                        "visibility": col(&|a| json!(a.fields.get("visibility").map_or("timeline", String::as_str))),
                    }),
                )
            }
            ("POST", "/api/assets/dc-manifests") if !self.faults.old_worker => {
                self.stats.bulk_manifest_calls += 1;
                let v: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
                let ids: Vec<&str> = v["ids"]
                    .as_array()
                    .map(|a| a.iter().filter_map(Value::as_str).collect())
                    .unwrap_or_default();
                if ids.is_empty() || ids.len() > 500 {
                    return reply(StatusCode::BAD_REQUEST, json!({"message": "1-500 ids"}));
                }
                let (mut found, mut missing) = (Vec::new(), Vec::new());
                for id in ids {
                    match self.assets.iter().find(|a| a.id == id) {
                        Some(a) => {
                            let mut m = manifest(&a.fields);
                            m["id"] = json!(id);
                            found.push(m);
                        }
                        None => missing.push(json!(id)),
                    }
                }
                reply(
                    StatusCode::OK,
                    json!({"manifests": found, "missing": missing}),
                )
            }
            ("GET", p) if p.starts_with("/api/assets/") && p.ends_with("/dc-manifest") => {
                self.stats.manifest_calls += 1;
                let id = p
                    .trim_start_matches("/api/assets/")
                    .trim_end_matches("/dc-manifest");
                let Some(a) = self.assets.iter().find(|a| a.id == id) else {
                    return reply(StatusCode::NOT_FOUND, json!({"message": "Not found"}));
                };
                reply(StatusCode::OK, manifest(&a.fields))
            }
            _ => reply(
                StatusCode::NOT_FOUND,
                json!({"message": format!("Cannot {method} {path}")}),
            ),
        }
    }
}

fn field<'a>(a: &'a Asset, key: &str) -> &'a str {
    a.fields.get(key).map_or("", String::as_str)
}

/// The real worker's count leaves out only `archive` (timeline.ts).
fn shown(a: &Asset) -> bool {
    a.fields.get("visibility").is_none_or(|v| v != "archive")
}

/// The month an asset is listed under, as the worker names it.
fn month_of(a: &Asset) -> String {
    format!(
        "{}-01T00:00:00.000Z",
        field(a, "fileCreatedAt").get(..7).unwrap_or("0000-00")
    )
}

/// The worker's `toAssetManifest` (workers/user-worker/src/asset-manifest.ts).
fn manifest(f: &HashMap<String, String>) -> Value {
    let get = |k: &str| f.get(k).cloned().unwrap_or_default();
    let chunks: Vec<Value> = serde_json::from_str::<Value>(&get("telegramChunks"))
        .ok()
        .and_then(|v| v.as_array().cloned())
        .unwrap_or_default()
        .into_iter()
        .filter(|c| c["file_id"].is_string())
        .map(|c| json!({"index": c["index"].as_u64().unwrap_or(0), "file_id": c["file_id"]}))
        .collect();
    let mime = f
        .get("mimeType")
        .cloned()
        .unwrap_or_else(|| "application/octet-stream".to_owned());
    let mut m = json!({
        "thumbId": get("telegramThumbId"),
        "previewId": get("telegramPreviewId"),
        "originalId": get("telegramOriginalId"),
        "chunks": chunks,
        "encryptionMode": f.get("encryptionMode").cloned().unwrap_or_else(|| "off".to_owned()),
        "mimeType": mime.clone(),
        "fileSize": get("fileSize").parse::<u64>().unwrap_or(0),
        "isHeic": mime.to_lowercase().contains("heic") || mime.to_lowercase().contains("heif"),
    });
    // R10: a v2 row carries these under the same names (absent on v1 rows)
    if f.get("encryptionVersion").is_some_and(|v| v == "2") {
        let number = |k: &str| f.get(k).and_then(|v| v.parse::<u64>().ok());
        m["encryptionVersion"] = json!(2);
        m["keySource"] = json!(get("keySource"));
        m["objectKey"] = json!(get("objectKey"));
        m["previewSize"] = json!(number("previewSize"));
        m["moovOffset"] = json!(number("moovOffset"));
        m["moovLength"] = json!(number("moovLength"));
    }
    m
}

fn query_value(query: &str, key: &str) -> Option<String> {
    query.split('&').find_map(|kv| {
        let (k, v) = kv.split_once('=')?;
        (k == key).then(|| percent_decode(v))
    })
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(b) = u8::from_str_radix(&s[i + 1..i + 3], 16)
        {
            out.push(b);
            i += 3;
            continue;
        }
        out.push(if bytes[i] == b'+' { b' ' } else { bytes[i] });
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

struct Part {
    name: String,
    filename: String,
    data: Bytes,
}

/// A small `multipart/form-data` reader: enough for what the core sends.
fn multipart(content_type: &str, body: &[u8]) -> Vec<Part> {
    let Some(boundary) = content_type.split("boundary=").nth(1) else {
        return Vec::new();
    };
    let delimiter = format!("--{}", boundary.trim_matches('"'));
    let d = delimiter.as_bytes();
    let mut starts = Vec::new();
    let mut i = 0;
    while i + d.len() <= body.len() {
        if &body[i..i + d.len()] == d {
            starts.push(i);
            i += d.len();
        } else {
            i += 1;
        }
    }
    let mut parts = Vec::new();
    for w in starts.windows(2) {
        let seg = &body[w[0] + d.len()..w[1]];
        let seg = seg.strip_prefix(b"\r\n").unwrap_or(seg);
        let Some(split) = seg.windows(4).position(|x| x == b"\r\n\r\n") else {
            continue;
        };
        let head = String::from_utf8_lossy(&seg[..split]);
        // the parameters are on the Content-Disposition line only
        let head = head
            .lines()
            .find(|l| l.to_ascii_lowercase().starts_with("content-disposition"))
            .unwrap_or_default()
            .to_owned();
        let data = &seg[split + 4..];
        let data = data.strip_suffix(b"\r\n").unwrap_or(data);
        let name = head
            .split(';')
            .find_map(|p| {
                p.trim()
                    .strip_prefix("name=")
                    .map(|n| n.trim_matches('"').to_owned())
            })
            .unwrap_or_default();
        let filename = head
            .split(';')
            .find_map(|p| {
                p.trim()
                    .strip_prefix("filename=")
                    .map(|n| n.trim_matches('"').to_owned())
            })
            .unwrap_or_default();
        parts.push(Part {
            name,
            filename,
            data: Bytes::copy_from_slice(data),
        });
    }
    parts
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_multipart_fields_and_files() {
        let body = b"--B\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n-1\r\n--B\r\nContent-Disposition: form-data; name=\"document\"; filename=\"a.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n\x00\x01\r\n--B--\r\n";
        let parts = multipart("multipart/form-data; boundary=B", body);
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0].name, "chat_id");
        assert_eq!(&parts[0].data[..], b"-1");
        assert_eq!(&parts[1].data[..], b"\x00\x01");
        assert_eq!(
            parts[1].filename, "a.bin",
            "the name alone, not the next header line"
        );
    }

    #[test]
    fn decodes_query_values() {
        assert_eq!(
            query_value("a=1&file_id=AB%2DC", "file_id").as_deref(),
            Some("AB-C")
        );
    }
}
