//! Anonymous usage data (D52), queued on the device and sent to the operator's central worker as the
//! contract `docs/plan/INSIGHTS.md` (v1) says. Nothing about the photos or the person: every name,
//! screen and code comes from the lists below, and anything else is dropped before it is queued.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

const VERSION: u32 = 1;
const QUEUE_CAP: usize = 500;
const BATCH: usize = 50;
const ROTATE_MS: u64 = 90 * 24 * 3600 * 1000;
const MINUTE_MS: u64 = 60_000;

/// The contract's lists (v1). A change here is a change of the contract, made on both sides.
const ERROR_CODES: &[&str] = &[
    "network",
    "internal",
    "signed_out",
    "wrong_credentials",
    "not_provisioned",
    "bad_address",
    "not_found",
    "server",
    "corrupt",
    "rate_limited",
    "storage_refused",
    "failed",
];
const SCREENS: &[&str] = &[
    "library.33",
    "library.15",
    "library.5",
    "library.3",
    "library.1",
    "viewer",
    "info",
    "years",
    "months",
    "collections",
    "album",
    "search",
    "settings",
    "backup",
    "login",
];

/// An event's kind and the codes it may carry (empty: none), by its name.
fn rules(name: &str) -> Option<(&'static str, &'static [&'static str])> {
    Some(match name {
        "hang" | "mosaic_fill" | "launch_grid" => {
            (if name == "hang" { "hang" } else { "speed" }, &[])
        }
        "open" => ("speed", &["phone", "cloud", "cloud_cached"]),
        "original" => ("speed", &["wifi", "cellular"]),
        "backup_run" => (
            "use",
            &["done", "stopped", "no_network", "background_time_over"],
        ),
        "upload_failed" | "core_error" => ("error", ERROR_CODES),
        "worker_status" => ("error", &["4xx", "5xx", "timeout"]),
        "screen" => ("use", &[]),
        "feature" => (
            "use",
            &[
                "share",
                "delete",
                "favorite",
                "hide",
                "select",
                "info",
                "years",
                "months",
                "search",
                "album_add",
                "people",
            ],
        ),
        _ => return None,
    })
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
struct Event {
    t: u64,
    kind: String,
    name: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    screen: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    value: Option<f64>,
}

#[derive(Serialize, Deserialize)]
struct Saved {
    enabled: bool,
    install: String,
    born: u64,
    queue: VecDeque<Event>,
}

/// What every request says about the app (never about the person).
#[derive(Clone, Debug, PartialEq)]
pub struct Header {
    pub app: String,
    pub version: String,
    pub os: String,
    pub device: String,
}

impl Header {
    /// Only the three apps, and short plain words: anything else becomes "unknown".
    pub fn new(app: &str, version: &str, os: &str, device: &str) -> Self {
        fn plain(s: &str) -> String {
            let ok = !s.is_empty()
                && s.len() <= 32
                && s.chars()
                    .all(|c| c.is_ascii_alphanumeric() || " .,()_-".contains(c));
            if ok {
                s.to_owned()
            } else {
                "unknown".to_owned()
            }
        }
        Self {
            app: if ["ios", "android", "web"].contains(&app) {
                app.to_owned()
            } else {
                "unknown".to_owned()
            },
            version: plain(version),
            os: plain(os),
            device: plain(device),
        }
    }
}

struct State {
    saved: Saved,
    header: Option<Header>,
    endpoint: Option<String>,
    wait_until: u64,
    failures: u32,
}

pub struct Insights {
    file: PathBuf,
    state: Mutex<State>,
    sending: AtomicBool,
}

/// What a batch's answer means for the queue.
#[derive(Debug, PartialEq)]
enum Answer {
    /// Accepted, or refused for good (400, 413): the batch leaves the queue.
    Done,
    /// Try again later.
    Wait(u64),
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// A new install id starts with an empty queue: events from the old id's time sent under the new one would tie the
/// two together, which is what renewing it is for (sign-out, every 90 days).
fn renew(s: &mut State, now: u64) {
    s.saved.install = new_install();
    s.saved.born = now;
    s.saved.queue.clear();
}

fn new_install() -> String {
    let mut bytes = [0u8; 16];
    if crate::env::fill_random(&mut bytes).is_err() {
        return "0".repeat(32); // shortcut: an install id of zeros if the system has no randomness; it never has none
    }
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

impl Insights {
    /// The queue kept in `dir/insights.json`; a missing or unreadable file starts afresh (on, a new install id).
    pub fn open(dir: PathBuf) -> Self {
        let file = dir.join("insights.json");
        let saved = std::fs::read(&file)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Saved>(&bytes).ok())
            .unwrap_or_else(|| Saved {
                enabled: true,
                install: new_install(),
                born: now_ms(),
                queue: VecDeque::new(),
            });
        Self {
            file,
            state: Mutex::new(State {
                saved,
                header: None,
                endpoint: None,
                wait_until: 0,
                failures: 0,
            }),
            sending: AtomicBool::new(false),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn set_header(&self, header: Header) {
        self.lock().header = Some(header);
    }

    /// The central worker's address: https only, no credentials. None (the default): events are only queued.
    pub fn set_endpoint(&self, url: Option<&str>) {
        let ok = url.filter(|u| u.starts_with("https://") && !u.contains('@') && u.len() < 200);
        self.lock().endpoint = ok.map(str::to_owned);
    }

    /// Turned off, the queue is dropped and nothing more is recorded (D52: on by default, with a switch).
    pub fn set_enabled(&self, on: bool) {
        {
            let mut s = self.lock();
            s.saved.enabled = on;
            if !on {
                s.saved.queue.clear();
            }
        }
        self.persist();
    }

    pub fn enabled(&self) -> bool {
        self.lock().saved.enabled
    }

    /// A new install id (at sign-out), so nothing ties the next account's use to this one's.
    pub fn reset_install(&self) {
        {
            let mut s = self.lock();
            renew(&mut s, now_ms());
        }
        self.persist();
    }

    /// Queues an event if it is on the lists; returns whether it was taken.
    pub fn record(
        &self,
        name: &str,
        screen: Option<&str>,
        code: Option<&str>,
        value: Option<f64>,
    ) -> bool {
        self.record_at(now_ms(), name, screen, code, value)
    }

    fn record_at(
        &self,
        t: u64,
        name: &str,
        screen: Option<&str>,
        code: Option<&str>,
        value: Option<f64>,
    ) -> bool {
        let Some((kind, codes)) = rules(name) else {
            return false;
        };
        if screen.is_some_and(|s| !SCREENS.contains(&s)) {
            return false;
        }
        let code_ok = match code {
            None => true,
            Some(c) => codes.contains(&c),
        };
        if !code_ok {
            return false;
        }
        {
            let mut s = self.lock();
            if !s.saved.enabled {
                return false;
            }
            if t.saturating_sub(s.saved.born) > ROTATE_MS {
                renew(&mut s, t);
            }
            s.saved.queue.push_back(Event {
                t,
                kind: kind.to_owned(),
                name: name.to_owned(),
                screen: screen.map(str::to_owned),
                code: code.map(str::to_owned),
                value: value.filter(|v| v.is_finite()),
            });
            while s.saved.queue.len() > QUEUE_CAP {
                s.saved.queue.pop_front();
            }
        }
        // every event: they are rare (screens, features, hangs; never per frame), and a crash or a killed app kept
        // none of the last nine when it saved every tenth (seen on the Simulator, 2026-12-13)
        self.persist();
        true
    }

    /// Writes the queue (a new file, then renamed over the old one).
    pub fn persist(&self) {
        let bytes = match serde_json::to_vec(&self.lock().saved) {
            Ok(b) => b,
            Err(_) => return,
        };
        let tmp = self.file.with_extension("json.tmp");
        if std::fs::write(&tmp, bytes).is_ok() {
            let _ = std::fs::rename(&tmp, &self.file);
        }
    }

    /// The next batch's body and how many events it holds; None when there is nothing to send. Rotates the
    /// install id once it is 90 days old.
    fn batch_at(&self, now: u64) -> Option<(Vec<u8>, usize)> {
        let mut s = self.lock();
        if !s.saved.enabled || s.saved.queue.is_empty() || now < s.wait_until {
            return None;
        }
        let header = s.header.clone()?;
        if now.saturating_sub(s.saved.born) > ROTATE_MS {
            renew(&mut s, now);
            return None;
        }
        let n = s.saved.queue.len().min(BATCH);
        let events: Vec<&Event> = s.saved.queue.iter().take(n).collect();
        let body = serde_json::json!({
            "v": VERSION,
            "install": s.saved.install,
            "app": header.app,
            "version": header.version,
            "os": header.os,
            "device": header.device,
            "events": events,
        });
        serde_json::to_vec(&body).ok().map(|b| (b, n))
    }

    /// What an answer means: `status` None is a network failure. Waits 1, 2, 4 … up to 60 minutes.
    fn answer_at(
        &self,
        now: u64,
        status: Option<u16>,
        retry_after: Option<u64>,
        n: usize,
    ) -> Answer {
        let mut s = self.lock();
        let answer = match status {
            Some(200..=299 | 400 | 413) => Answer::Done,
            Some(429) => {
                s.failures += 1;
                let backoff = MINUTE_MS << (s.failures - 1).min(6);
                Answer::Wait(
                    now + backoff
                        .max(retry_after.unwrap_or(0) * 1000)
                        .min(60 * MINUTE_MS),
                )
            }
            _ => {
                s.failures += 1;
                Answer::Wait(now + (MINUTE_MS << (s.failures - 1).min(6)).min(60 * MINUTE_MS))
            }
        };
        match answer {
            Answer::Done => {
                for _ in 0..n.min(s.saved.queue.len()) {
                    s.saved.queue.pop_front();
                }
                s.failures = 0;
                s.wait_until = 0;
            }
            Answer::Wait(until) => s.wait_until = until,
        }
        answer
    }

    /// Sends one batch, if there is one and the time has come; returns how many events left the queue. One send at
    /// a time; never an error the app must handle.
    pub async fn flush(&self, http: &reqwest::Client) -> usize {
        if self.sending.swap(true, Ordering::AcqRel) {
            return 0;
        }
        let sent = self.flush_once(http).await;
        self.sending.store(false, Ordering::Release);
        sent
    }

    async fn flush_once(&self, http: &reqwest::Client) -> usize {
        let Some(endpoint) = self.lock().endpoint.clone() else {
            return 0;
        };
        let Some((body, n)) = self.batch_at(now_ms()) else {
            return 0;
        };
        let response = http
            .post(format!("{}/v1/events", endpoint.trim_end_matches('/')))
            .header("content-type", "application/json")
            .timeout(Duration::from_secs(20))
            .body(body)
            .send()
            .await;
        let (status, retry_after) = match &response {
            Ok(r) => (
                Some(r.status().as_u16()),
                r.headers()
                    .get("retry-after")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|v| v.parse().ok()),
            ),
            Err(_) => (None, None),
        };
        let answer = self.answer_at(now_ms(), status, retry_after, n);
        self.persist();
        if answer == Answer::Done { n } else { 0 }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn insights() -> (Insights, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let i = Insights::open(dir.path().to_path_buf());
        i.set_header(Header::new(
            "ios",
            "1.0.29 (30)",
            "iOS 27.2.1",
            "iPhone16,2",
        ));
        (i, dir)
    }

    fn body(i: &Insights) -> serde_json::Value {
        serde_json::from_slice(&i.batch_at(now_ms()).unwrap().0).unwrap()
    }

    #[test]
    fn only_the_lists_get_in() {
        let (i, _d) = insights();
        assert!(i.record("hang", Some("library.33"), None, Some(303.0)));
        assert!(i.record("open", Some("viewer"), Some("phone"), Some(36.0)));
        assert!(i.record("core_error", Some("backup"), Some("rate_limited"), None));
        // free text, unknown names, screens and codes never get in
        assert!(!i.record("photo IMG_0001.HEIC", None, None, None));
        assert!(!i.record("hang", Some("Tashkent"), None, None));
        assert!(!i.record("open", Some("viewer"), Some("someone@example.com"), None));
        assert!(!i.record("hang", None, Some("phone"), None)); // a hang carries no code
        let b = body(&i);
        assert_eq!(b["events"].as_array().unwrap().len(), 3);
        assert_eq!(b["events"][0]["kind"], "hang");
        assert_eq!(b["events"][1]["code"], "phone");
        assert_eq!(b["v"], 1);
        assert_eq!(b["install"].as_str().unwrap().len(), 32);
    }

    #[test]
    fn the_header_is_plain_words_only() {
        let h = Header::new("ios", "1.0.29 (30)", "iOS 27.2.1", "iPhone16,2");
        assert_eq!(h.device, "iPhone16,2");
        let h = Header::new("mac", "1.0\n<script>", "", "x".repeat(40).as_str());
        assert_eq!(
            (
                h.app.as_str(),
                h.version.as_str(),
                h.os.as_str(),
                h.device.as_str()
            ),
            ("unknown", "unknown", "unknown", "unknown")
        );
    }

    #[test]
    fn values_must_be_numbers() {
        let (i, _d) = insights();
        assert!(i.record("hang", None, None, Some(f64::NAN)));
        assert!(body(&i)["events"][0].get("value").is_none());
    }

    #[test]
    fn the_queue_keeps_the_newest_500() {
        let (i, _d) = insights();
        for n in 0..520 {
            i.record_at(n, "screen", Some("viewer"), None, None);
        }
        let s = i.lock();
        assert_eq!(s.saved.queue.len(), 500);
        assert_eq!(s.saved.queue.front().unwrap().t, 20);
    }

    #[test]
    fn batches_of_50_leave_only_when_accepted_or_refused_for_good() {
        let (i, _d) = insights();
        for _ in 0..120 {
            i.record("screen", Some("viewer"), None, None);
        }
        let (_, n) = i.batch_at(now_ms()).unwrap();
        assert_eq!(n, 50);
        // a network failure keeps the batch and waits a minute, then two
        let now = now_ms();
        assert_eq!(
            i.answer_at(now, None, None, n),
            Answer::Wait(now + MINUTE_MS)
        );
        assert!(i.batch_at(now).is_none());
        assert_eq!(
            i.answer_at(now, Some(503), None, n),
            Answer::Wait(now + 2 * MINUTE_MS)
        );
        assert_eq!(i.lock().saved.queue.len(), 120);
        // 429 waits at least what the worker asks
        assert_eq!(
            i.answer_at(now, Some(429), Some(3600), n),
            Answer::Wait(now + 60 * MINUTE_MS)
        );
        // accepted: out of the queue
        assert_eq!(i.answer_at(now, Some(204), None, n), Answer::Done);
        assert_eq!(i.lock().saved.queue.len(), 70);
        // refused for good (400): dropped, so it never loops
        assert_eq!(i.answer_at(now, Some(400), None, 50), Answer::Done);
        assert_eq!(i.lock().saved.queue.len(), 20);
    }

    #[test]
    fn off_means_nothing_kept_and_nothing_sent() {
        let (i, _d) = insights();
        i.record("screen", Some("viewer"), None, None);
        i.set_enabled(false);
        assert!(!i.record("screen", Some("viewer"), None, None));
        assert!(i.lock().saved.queue.is_empty());
        assert!(i.batch_at(now_ms()).is_none());
    }

    #[test]
    fn no_header_or_no_endpoint_means_only_queued() {
        let dir = tempfile::tempdir().unwrap();
        let i = Insights::open(dir.path().to_path_buf());
        i.record("screen", Some("viewer"), None, None);
        assert!(i.batch_at(now_ms()).is_none()); // no header yet
        i.set_endpoint(Some("http://insecure.example"));
        assert!(i.lock().endpoint.is_none());
        i.set_endpoint(Some("https://user:pw@example.com"));
        assert!(i.lock().endpoint.is_none());
    }

    #[test]
    fn the_install_id_turns_over_after_90_days_and_at_sign_out_without_carrying_events_over() {
        let (i, _d) = insights();
        i.record("screen", Some("viewer"), None, None);
        let first = i.lock().saved.install.clone();
        let later = i.lock().saved.born + ROTATE_MS + 1;
        // what was queued under the old id is never sent under the new one
        assert!(i.batch_at(later).is_none());
        assert_ne!(i.lock().saved.install, first);
        assert!(i.lock().saved.queue.is_empty());
        // recorded after the 90 days: the new id, with only the new event
        let second = i.lock().saved.install.clone();
        let much_later = i.lock().saved.born + ROTATE_MS + 1;
        i.record_at(much_later, "screen", Some("viewer"), None, None);
        assert_ne!(i.lock().saved.install, second);
        assert_eq!(i.lock().saved.queue.len(), 1);
        // sign-out: a new id and an empty queue
        let third = i.lock().saved.install.clone();
        i.reset_install();
        assert_ne!(i.lock().saved.install, third);
        assert!(i.lock().saved.queue.is_empty());
    }

    #[tokio::test]
    async fn a_batch_goes_to_the_worker_and_leaves_the_queue() {
        use wiremock::matchers::{body_partial_json, method, path};
        use wiremock::{Mock, MockServer, ResponseTemplate};
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1/events"))
            .and(body_partial_json(
                serde_json::json!({ "v": 1, "app": "ios", "device": "iPhone16,2" }),
            ))
            .respond_with(ResponseTemplate::new(204))
            .expect(1)
            .mount(&server)
            .await;
        let (i, _d) = insights();
        i.record("hang", Some("library.33"), None, Some(303.0));
        i.record("feature", Some("viewer"), Some("share"), None);
        i.lock().endpoint = Some(server.uri()); // the fake server is http; set_endpoint takes https only
        let http = crate::http::client().unwrap();
        assert_eq!(i.flush(&http).await, 2);
        assert!(i.lock().saved.queue.is_empty());
        assert_eq!(i.flush(&http).await, 0); // nothing left to send
    }

    #[test]
    fn the_queue_survives_a_restart() {
        let (i, dir) = insights();
        i.record("hang", Some("viewer"), None, Some(300.0));
        i.persist();
        let again = Insights::open(dir.path().to_path_buf());
        assert_eq!(again.lock().saved.queue.len(), 1);
        assert_eq!(again.lock().saved.install, i.lock().saved.install);
    }
}
