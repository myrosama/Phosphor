//! K2 Gate 2: a synthetic library index (default 50,000 items over ten
//! years), then the time to open it, list its months and read every month,
//! as the app does at launch. No network, no account.
//! `cargo run --release -p dc-core --example index_fill -- <file> [items]` (the file is deleted first)
use std::path::PathBuf;
use std::time::Instant;

use dc_core::index::{Index, Month, Row};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let path = PathBuf::from(
        args.next()
            .ok_or("usage: index_fill <file, deleted first> [items]")?,
    );
    let items: u32 = args.next().map_or(Ok(50_000), |n| n.parse())?;
    // a fresh file: an old run's WAL would otherwise be replayed into it
    for end in ["", "-wal", "-shm"] {
        match std::fs::remove_file(format!("{}{end}", path.display())) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
    }
    let months: Vec<Month> = (0..120)
        .map(|m| Month {
            bucket: format!("{}-{:02}-01T00:00:00.000Z", 2026 - m / 12, 12 - m % 12),
            count: items / 120 + u32::from(m < items % 120),
        })
        .collect();

    let t = Instant::now();
    let index = Index::open(&path)?;
    index.set_months(&months)?;
    let mut n = 0u32;
    for m in &months {
        let day = &m.bucket[..8];
        let rows: Vec<Row> = (0..m.count)
            .map(|i| {
                n += 1;
                Row {
                    id: format!("{n:08x}-0000-4000-8000-{n:012x}"),
                    is_image: i % 10 != 0,
                    is_favorite: i % 50 == 0,
                    file_created_at: format!(
                        "{day}{:02}T{:02}:{:02}:00.000",
                        28 - i % 27,
                        i % 24,
                        i % 60
                    ),
                    local_offset_hours: Some(5.0),
                    ratio: Some(if i % 3 == 0 { 0.75 } else { 1.333 }),
                    duration_ms: (i % 10 == 0).then_some(12_000),
                    live_photo_video_id: None,
                    city: Some("Tashkent".into()),
                    country: Some("Uzbekistan".into()),
                    thumbhash: Some("3OcRJYB4d3h/iIeHeEh3eIhw+j2w".into()),
                    created_at: Some(format!("{day}28T00:00:00.000Z")),
                    owner_id: Some("00000000-0000-4000-8000-000000000001".into()),
                    visibility: None,
                }
            })
            .collect();
        index.replace_month(&m.bucket, &rows)?;
    }
    println!(
        "wrote {n} items in {} months: {:.1} s",
        months.len(),
        t.elapsed().as_secs_f64()
    );
    drop(index);

    for run in 1..=3 {
        let t = Instant::now();
        let index = Index::open(&path)?;
        let opened = t.elapsed();
        let listed = index.months()?;
        let months_at = t.elapsed();
        let mut read = 0;
        let mut biggest = std::time::Duration::ZERO;
        for m in &listed {
            let one = Instant::now();
            read += index.month(&m.bucket)?.len();
            biggest = biggest.max(one.elapsed());
        }
        println!(
            "run {run}: open {:.1} ms, months {:.1} ms, all {read} rows {:.0} ms (slowest month {:.1} ms)",
            opened.as_secs_f64() * 1e3,
            months_at.as_secs_f64() * 1e3,
            t.elapsed().as_secs_f64() * 1e3,
            biggest.as_secs_f64() * 1e3
        );
    }
    println!(
        "file: {:.1} MB",
        std::fs::metadata(&path).map_or(0, |m| m.len()) as f64 / 1e6
    );
    Ok(())
}
