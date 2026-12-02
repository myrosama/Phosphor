//! K4 Gate 2: a real video's first frame in v2 against v1, both through the
//! core's media server and AVPlayer (examples/avplayer_check.swift).
//! 1. Signs in to the TEST account and picks a multi-part video.
//! 2. Reads it whole (v1), finds its `moov` box, seals it as v2 under a fresh
//!    master that exists only in this run, and sends the parts to the test chat.
//! 3. A second core reads it through a loopback fake worker that serves only
//!    that object's v2 manifest, the library row and the account's Telegram
//!    settings (relayed, never printed).
//! 4. AVPlayer opens the v2 copy, then the v1 original through a fresh core.
//! 5. The sent messages are deleted (fresh). Prints sizes and timings only.
//!
//! Password from the macOS Keychain item `daemonclient-test` (see examples/sign_in.rs).
use std::sync::Mutex;
use std::time::Instant;

use dc_core::chunk_plan::{PART_SIZE, RangePlan, plan_range};
use dc_core::keys::{MasterStore, ensure_master, new_object_key};
use dc_core::reader::Rendition;
use dc_core::sched::Class;
use dc_core::session::{Deployment, HOSTED_API};
use dc_core::v2::{Context, Role, seal_part};
use dc_core::{Core, CoreConfig, CoreError};
use wiremock::matchers::{header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

type Error = Box<dyn std::error::Error>;
type SendError = Box<dyn std::error::Error + Send + Sync>;
const TEST_PASSWORD: &str = "a library password for this run only";

fn security(args: &[&str]) -> Result<String, Error> {
    let out = std::process::Command::new("security").args(args).output()?;
    if !out.status.success() {
        return Err("no Keychain item `daemonclient-test` — see examples/sign_in.rs".into());
    }
    // Never `?` the decode error: its Debug output would print the raw bytes.
    let text = String::from_utf8(out.stdout).map_err(|_| "the Keychain value is not UTF-8")?;
    Ok(text.trim().to_owned())
}

/// The library row of this run's library, in memory.
#[derive(Default)]
struct Row(Mutex<Option<(String, String)>>);

impl MasterStore for Row {
    async fn read(&self) -> Result<Option<(String, String)>, CoreError> {
        Ok(self
            .0
            .lock()
            .map_err(|_| CoreError::Internal("lock".into()))?
            .clone())
    }
    async fn put_if_empty(&self, kdf: String, blob: String) -> Result<(String, String), CoreError> {
        let mut row = self
            .0
            .lock()
            .map_err(|_| CoreError::Internal("lock".into()))?;
        Ok(row.get_or_insert((kdf, blob)).clone())
    }
}

/// The top-level box `moov`: its offset and length.
fn find_moov(bytes: &[u8]) -> Option<(u64, u64)> {
    let mut at = 0usize;
    while let Some(head) = bytes.get(at..at + 8) {
        let size32 = u32::from_be_bytes(head.get(..4)?.try_into().ok()?);
        let size = match size32 {
            0 => (bytes.len() - at) as u64,
            1 => u64::from_be_bytes(bytes.get(at + 8..at + 16)?.try_into().ok()?),
            n => u64::from(n),
        };
        if head.get(4..8)? == b"moov" {
            return Some((at as u64, size));
        }
        if size < 8 {
            return None;
        }
        at = at.checked_add(usize::try_from(size).ok()?)?;
    }
    None
}

async fn avplayer(url: String) -> Result<String, SendError> {
    let script = concat!(env!("CARGO_MANIFEST_DIR"), "/examples/avplayer_check.swift");
    let out = tokio::task::spawn_blocking(move || {
        std::process::Command::new("swift")
            .arg(script)
            .arg(&url)
            .output()
    })
    .await??;
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

#[tokio::main(flavor = "multi_thread")]
async fn main() -> Result<(), Error> {
    // this tool's own HTTP client (the core brings its own TLS settings)
    let _ = rustls::crypto::ring::default_provider().install_default();
    let password = security(&["find-generic-password", "-s", "daemonclient-test", "-w"])?;
    let attributes = security(&["find-generic-password", "-s", "daemonclient-test"])?;
    let email = attributes
        .lines()
        .find_map(|l| {
            l.trim()
                .strip_prefix("\"acct\"<blob>=\"")?
                .strip_suffix('"')
        })
        .ok_or("the Keychain item has no account (email)")?
        .to_owned();
    let dirs = tempfile::tempdir()?;
    let real = Core::start(CoreConfig::new(
        dirs.path().join("a/data"),
        dirs.path().join("a/cache"),
    ))?;
    let session = real
        .sign_in(HOSTED_API, Deployment::Hosted, &email, &password)
        .await?;
    real.sync_library().await?;
    real.library_manifests().await?;

    // 1. a video of two or three parts
    let mut video = None;
    'months: for m in real.months()? {
        for r in real.month(&m.bucket)? {
            if r.is_image {
                continue;
            }
            if let Ok(l) = real.layout(&r.id, Rendition::Original).await
                && (2..=3).contains(&l.parts)
                && l.mime.starts_with("video/")
            {
                video = Some((r.id, l));
                break 'months;
            }
        }
    }
    let (video, layout) = video.ok_or("no video of two or three parts on the test account")?;
    println!(
        "video: {} bytes in {} parts ({})",
        layout.size, layout.parts, layout.mime
    );

    // 2. read it whole (v1), find moov, seal as v2, send
    let started = Instant::now();
    let RangePlan::Partial(slices) = plan_range(layout.size, 0, layout.size - 1) else {
        return Err("empty video".into());
    };
    let mut reader = real
        .range(
            &video,
            Rendition::Original,
            layout.size,
            slices,
            Class::Opened,
        )
        .await?;
    let mut plain = Vec::new();
    while let Some(piece) = reader.next().await {
        plain.extend_from_slice(&piece?);
    }
    println!("read whole (v1) in {} ms", started.elapsed().as_millis());
    let (moov_offset, moov_length) = find_moov(&plain).ok_or("no moov box")?;
    println!(
        "moov: {moov_length} bytes at {:.0} % of the file",
        moov_offset as f64 * 100.0 / plain.len() as f64
    );

    let row = Row::default();
    let (master, _) = ensure_master(&row, TEST_PASSWORD, None).await?;
    let (kdf, blob) = row.read().await?.ok_or("no row")?;
    // asset ids are lowercase hex and dashes (the core checks them): a fresh UUID-shaped one
    let mut id = [0u8; 16];
    getrandom::fill(&mut id)?;
    let h = hex::encode(id);
    let object_id = format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    );
    let (key, object_key) = new_object_key(&master, &object_id)?;
    let parts = u32::try_from(plain.len().div_ceil(usize::try_from(PART_SIZE)?))?;
    let telegram = real.telegram().await?;
    let mut sent = Vec::new();
    let mut failed = None;
    for (i, chunk) in (0..parts).zip(plain.chunks(usize::try_from(PART_SIZE)?)) {
        let ctx = Context {
            object_id: &object_id,
            role: Role::Original,
            tier: 0,
            part: i,
            parts,
        };
        let sealed = seal_part(&key, &ctx, chunk)?;
        let (t, name) = (telegram.clone(), format!("{object_id}.part{:03}", i + 1));
        match real
            .run(async move { t.send_document(&name, sealed).await })
            .await
        {
            Ok(Ok(s)) => sent.push(s),
            // what was sent so far is deleted below before the error is reported
            other => {
                failed = Some(
                    format!("a send failed: {other:?}")
                        .chars()
                        .take(200)
                        .collect::<String>(),
                );
                break;
            }
        }
    }
    println!("sent {} v2 parts", sent.len());

    let run = Run {
        session,
        video,
        object_id,
        object_key,
        kdf,
        blob,
        file_ids: sent.iter().map(|s| s.file_id.clone()).collect(),
        size: plain.len() as u64,
        mime: layout.mime.clone(),
        moov: (moov_offset, moov_length),
        email: email.clone(),
        password: password.clone(),
        sha: <sha2::Sha256 as sha2::Digest>::digest(&plain).to_vec(),
    };
    // its own task: even a panic there cannot skip the clean-up below
    let result = match failed {
        Some(e) => Err(e),
        None => match tokio::spawn(play(run)).await {
            Ok(result) => result.map_err(|e| e.to_string()),
            Err(e) => Err(format!("the timing stopped: {e}")),
        },
    };

    // 5. always delete the fresh messages
    let ids: Vec<i64> = sent.iter().map(|s| s.message_id).collect();
    let t = telegram.clone();
    real.run(async move { t.delete_messages(&ids).await })
        .await??;
    println!("deleted the {} test messages", sent.len());
    result.map_err(Into::into)
}

/// What the timing needs, owned (it runs as its own task).
struct Run {
    session: dc_core::session::Session,
    video: String,
    object_id: String,
    object_key: String,
    kdf: String,
    blob: String,
    file_ids: Vec<String>,
    size: u64,
    mime: String,
    moov: (u64, u64),
    email: String,
    password: String,
    sha: Vec<u8>,
}

async fn play(run: Run) -> Result<(), SendError> {
    let Run {
        session,
        video,
        object_id,
        object_key,
        kdf,
        blob,
        file_ids,
        size,
        mime,
        moov,
        email,
        password,
        sha,
    } = run;
    // 3. the loopback worker: this object's manifest, the row, the account's Telegram settings
    let telegram_config: serde_json::Value = reqwest::Client::new()
        .get(format!("{}/api/server/telegram-config", session.worker_url))
        .bearer_auth(session.token.expose())
        .send()
        .await?
        .json()
        .await?;
    let fake = MockServer::start().await;
    Mock::given(path("/api/auth/login"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            serde_json::json!({"accessToken": "tok", "userId": "gate2", "workerUrl": null}),
        ))
        .mount(&fake)
        .await;
    Mock::given(path("/api/server/telegram-config"))
        .and(header("authorization", "Bearer tok"))
        .respond_with(ResponseTemplate::new(200).set_body_json(telegram_config))
        .mount(&fake)
        .await;
    Mock::given(path("/api/server/zke-config"))
        .and(header("authorization", "Bearer tok"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            serde_json::json!({"enabled": true, "password": TEST_PASSWORD, "salt": "c2FsdC1zYWx0LXNhbHQhIQ=="}),
        ))
        .mount(&fake)
        .await;
    let chunks: Vec<serde_json::Value> = file_ids
        .iter()
        .enumerate()
        .map(|(i, f)| serde_json::json!({"index": i, "file_id": f}))
        .collect();
    Mock::given(method("GET"))
        .and(path(format!("/api/assets/{object_id}/dc-manifest")))
        .and(header("authorization", "Bearer tok"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "chunks": chunks, "fileSize": size, "mimeType": mime, "encryptionMode": "client",
            "encryptionVersion": 2, "keySource": "wrapped", "objectKey": object_key,
            "moovOffset": moov.0, "moovLength": moov.1,
        })))
        .mount(&fake)
        .await;
    Mock::given(path("/api/v2/library"))
        .and(header("authorization", "Bearer tok"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(serde_json::json!({"kdf": kdf, "masterKeyWrap": blob})),
        )
        .mount(&fake)
        .await;

    // 4. AVPlayer: v2 through a core on the loopback worker, then v1 through a fresh core
    let dirs = tempfile::tempdir()?;
    let v2 = std::sync::Arc::new(Core::start(CoreConfig::new(
        dirs.path().join("b/data"),
        dirs.path().join("b/cache"),
    ))?);
    v2.sign_in(
        &fake.uri(),
        Deployment::SelfHosted,
        "gate2@example.com",
        "x",
    )
    .await
    .map_err(|e| format!("v2 sign-in: {e}"))?;
    // the master is opened once per device (kept in the Keychain on the phone): open it before timing
    v2.layout(&object_id, Rendition::Original)
        .await
        .map_err(|e| format!("v2 layout: {e}"))?;
    let v2_server = v2
        .media_server()
        .map_err(|e| format!("v2 media server: {e}"))?;
    println!(
        "v2 through the core: {}",
        avplayer(format!(
            "{}/api/assets/{object_id}/video/playback",
            v2_server.viewer_base
        ))
        .await?
    );
    // the bytes the core serves for it, whole, against the original's
    let url = format!(
        "{}/api/assets/{object_id}/video/playback",
        v2_server.viewer_base
    );
    let started = Instant::now();
    let served = reqwest::Client::new()
        .get(url)
        .send()
        .await?
        .bytes()
        .await?;
    println!(
        "v2 served whole in {} ms: {} bytes, identical to the original: {}",
        started.elapsed().as_millis(),
        served.len(),
        <sha2::Sha256 as sha2::Digest>::digest(&served).to_vec() == sha
    );
    let v1 = std::sync::Arc::new(Core::start(CoreConfig::new(
        dirs.path().join("c/data"),
        dirs.path().join("c/cache"),
    ))?);
    v1.sign_in(HOSTED_API, Deployment::Hosted, &email, &password)
        .await
        .map_err(|e| format!("v1 sign-in: {e}"))?;
    let v1_server = v1.media_server()?;
    println!(
        "v1 through the core: {}",
        avplayer(format!(
            "{}/api/assets/{video}/video/playback",
            v1_server.viewer_base
        ))
        .await?
    );
    Ok(())
}
