//! K3 Gate 2: ~40 MB of random bytes sealed into v2 parts, sent as documents
//! to the TEST account's chat, read back, opened whole and as the blocks that
//! byte ranges need (across a part boundary, a block boundary, the end), then
//! deleted (fresh messages). Password from the macOS Keychain item
//! `daemonclient-test` (see examples/sign_in.rs). Prints sizes and timings only.
use std::time::Instant;

use dc_core::chunk_plan::{PART_SIZE, RangePlan, plan_range};
use dc_core::keys::ObjectKey;
use dc_core::session::{Deployment, HOSTED_API};
use dc_core::v2::{Context, HEADER_LEN, Opened, Role, block_span, open_part, seal_part};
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

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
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
    let dir = std::env::temp_dir().join("dc-v2-check");
    let core = Core::start(CoreConfig::new(dir.join("data"), dir.join("cache")))?;
    core.sign_in(HOSTED_API, Deployment::Hosted, &email, &password)
        .await?;
    let telegram = core.telegram().await?;

    let size: u64 = 40_000_000;
    let mut plain = vec![0u8; usize::try_from(size)?];
    getrandom::fill(&mut plain)?;
    let mut id = [0u8; 8];
    getrandom::fill(&mut id)?;
    let object_id = hex::encode(id);
    let key = ObjectKey::random()?;
    let parts = u32::try_from(size.div_ceil(PART_SIZE))?;
    let ctx = |part: u32| Context {
        object_id: &object_id,
        role: Role::Original,
        tier: 0,
        part,
        parts,
    };

    let started = Instant::now();
    let mut sealed = Vec::new();
    for (i, chunk) in (0..parts).zip(plain.chunks(usize::try_from(PART_SIZE)?)) {
        sealed.push(seal_part(&key, &ctx(i), chunk)?);
    }
    println!(
        "sealed {size} bytes into {parts} parts in {} ms",
        started.elapsed().as_millis()
    );

    let mut sent = Vec::new();
    for (i, part) in sealed.iter().enumerate() {
        let (t, bytes, started) = (telegram.clone(), part.clone(), Instant::now());
        let name = format!("{object_id}.v2part{:03}", i + 1);
        let message = core
            .run(async move { t.send_document(&name, bytes).await })
            .await??;
        println!(
            "sent part {} ({} bytes) in {} ms",
            i + 1,
            part.len(),
            started.elapsed().as_millis()
        );
        sent.push(message);
    }

    // Read back, then always delete the test messages before reporting.
    let mut back = Vec::new();
    for s in &sent {
        let (t, file_id, started) = (telegram.clone(), s.file_id.clone(), Instant::now());
        let bytes = core.run(async move { t.download(&file_id).await }).await;
        println!("read a part back in {} ms", started.elapsed().as_millis());
        back.push(bytes);
    }
    let ids: Vec<i64> = sent.iter().map(|s| s.message_id).collect();
    let t = telegram.clone();
    core.run(async move { t.delete_messages(&ids).await })
        .await??;
    println!("deleted the {} test messages", sent.len());
    let back: Vec<Vec<u8>> = back
        .into_iter()
        .map(|b| {
            b.map_err(|e| e.to_string())
                .and_then(|b| b.map_err(|e| e.to_string()))
        })
        .collect::<Result<_, _>>()?;

    let mut whole = Vec::new();
    let started = Instant::now();
    for (i, stored) in (0..parts).zip(&back) {
        let part_len = PART_SIZE.min(size - u64::from(i) * PART_SIZE);
        whole.extend(open_part(&key, &ctx(i), stored.clone(), part_len)?);
    }
    println!(
        "opened all parts in {} ms; identical: {}",
        started.elapsed().as_millis(),
        whole == plain
    );
    if whole != plain {
        return Err("the bytes read back differ".into());
    }

    // Ranges: across the first part boundary, across a block boundary, the last bytes.
    let ranges = [
        (PART_SIZE - 100, PART_SIZE + 100),
        (65_536 - 10, 65_536 + 10),
        (size - 70_000, size - 1),
    ];
    for (start, end) in ranges {
        let RangePlan::Partial(slices) = plan_range(size, start, end) else {
            return Err("a test range was refused".into());
        };
        let mut got = Vec::new();
        for slice in slices {
            let i = u32::try_from(slice.index)?;
            let stored = back.get(usize::try_from(slice.index)?).ok_or("no part")?;
            let part_len = PART_SIZE.min(size - slice.index * PART_SIZE);
            let span = block_span(part_len, slice.start, slice.end_inclusive).ok_or("bad span")?;
            let opened = Opened::open(
                stored.get(..HEADER_LEN).ok_or("short")?,
                &key,
                &ctx(i),
                part_len,
            )?;
            let mut bytes = Vec::new();
            for b in span.first..=span.last {
                let r = opened.block_range(b);
                let mut block = stored
                    .get(usize::try_from(r.start)?..usize::try_from(r.end)?)
                    .ok_or("short part")?
                    .to_vec();
                let n = opened.block(b, &mut block)?;
                bytes.extend_from_slice(block.get(..n).ok_or("block")?);
            }
            let skip = usize::try_from(span.skip)?;
            let take = usize::try_from(slice.end_inclusive - slice.start + 1)?;
            got.extend_from_slice(bytes.get(skip..skip + take).ok_or("span")?);
        }
        let want = plain
            .get(usize::try_from(start)?..=usize::try_from(end)?)
            .ok_or("range")?;
        println!(
            "range {start}..={end}: {} bytes, identical: {}",
            got.len(),
            got == want
        );
        if got != want {
            return Err("a range read differs".into());
        }
    }
    Ok(())
}
