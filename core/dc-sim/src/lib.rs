//! The core's simulation harness (CORE_PLAN §11, plan `docs/mobile/plans/K1-foundations.md` §K1.4).
//!
//! One in-process HTTP server plays both Telegram's Bot API and the user's worker, keeping state the way the
//! real ones do and following every rule measured on the test account (RESEARCH §14–17): albums of 2–10
//! documents up to ~45 MB, downloads capped at 20 MB, byte ranges, files that outlive their deleted messages,
//! no deleting messages older than 48 hours, a per-chat send budget with `retry_after`, a worker that returns
//! the asset it already made for a retried creation. Faults are injected from a seed: a send that succeeds on
//! the server while the client's connection drops before the answer.
//!
//! The core already takes both addresses as settings, so it runs unchanged against this.

// A test harness: a broken fake must fail loudly, not hide behind error handling.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation
)]

pub mod fake;
pub mod feed;
pub mod rng;

pub use fake::{Fake, Faults, Snapshot};
pub use rng::Rng;
