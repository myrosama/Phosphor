//! K4.2 Gate 2: how long a cold screen of thumbnails takes once the screen
//! before it has been on show (paths fetched ahead, or not on an older build).
//! Signs in to the TEST account, syncs the index, shows one screen of `n`
//! thumbnails, waits as a person would, then times the next screen. Every run
//! starts with an empty cache. Password from the macOS Keychain item
//! `daemonclient-test` (see examples/sign_in.rs). Prints timings only.
//! `cargo run --release -p dc-core --example screens -- [n] [skip]`
use std::sync::Arc;
use std::time::{Duration, Instant};

use dc_core::reader::Rendition;
use dc_core::sched::Class;
use dc_core::session::{Deployment, HOSTED_API};
use dc_core::{Core, CoreConfig};

fn security(args: &[&str]) -> Result<String, Box<dyn std::error::Error>> {
    let out = std::process::Command::new("security").args(args).output()?;
    if !out.status.success() {
        return Err("no Keychain item `daemonclient-test` — see examples/sign_in.rs".into());
    }
    // Never `?` the decode error: its Debug output would print the raw bytes.
    let text = String::from_utf8(out.stdout).map_err(|_| "the Keychain value is not UTF-8")?;
    Ok(text.trim().to_owned())
}

/// Every thumbnail of a screen asked for at once, as the grid does; the time until all are in.
async fn screen(core: &Arc<Core>, ids: &[String]) -> (Duration, usize) {
    let started = Instant::now();
    let mut reads = tokio::task::JoinSet::new();
    for id in ids {
        let (core, id) = (core.clone(), id.clone());
        reads.spawn(async move {
            core.image(&id, Rendition::Thumbnail, Class::Visible)
                .await
                .is_ok()
        });
    }
    let mut ok = 0;
    while let Some(done) = reads.join_next().await {
        ok += usize::from(done.unwrap_or(false));
    }
    (started.elapsed(), ok)
}

#[tokio::main(flavor = "multi_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let n: usize = args.next().map_or(Ok(60), |a| a.parse())?;
    let skip: usize = args.next().map_or(Ok(0), |a| a.parse())?;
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
    let dir = tempfile::tempdir()?;
    let core = Arc::new(Core::start(CoreConfig::new(
        dir.path().join("data"),
        dir.path().join("cache"),
    ))?);
    core.sign_in(HOSTED_API, Deployment::Hosted, &email, &password)
        .await?;
    core.sync_library().await?;
    core.library_manifests().await?;
    // the timeline in the grid's order, hidden ones out
    let mut ids = Vec::new();
    for m in core.months()? {
        ids.extend(
            core.month(&m.bucket)?
                .into_iter()
                .filter(|r| r.visibility.as_deref() != Some("archive"))
                .map(|r| r.id),
        );
    }
    let first = ids.get(skip..skip + n).ok_or("the library is too small")?;
    let second = ids
        .get(skip + n..skip + 2 * n)
        .ok_or("the library is too small")?;
    let (took, ok) = screen(&core, first).await;
    println!("first screen: {ok}/{n} in {} ms", took.as_millis());
    tokio::time::sleep(Duration::from_secs(3)).await; // a person looks at it
    let (took, ok) = screen(&core, second).await;
    println!("next screen:  {ok}/{n} in {} ms", took.as_millis());
    Ok(())
}
