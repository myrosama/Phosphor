//! The `sim` seam (K1.3), in a process of its own: it sets the clock and the generator for the whole process, so
//! inside the library's unit tests it raced tests that read the real clock. CI: `cargo test -p dc-core --features sim`.
#![cfg(feature = "sim")]
#![allow(clippy::unwrap_used)]

use dc_core::env::{fill_random, now_unix, sim};

#[test]
fn a_simulation_can_hold_the_clock_and_seed_the_generator() {
    sim::set_now(Some(1_000));
    sim::advance(48 * 3600);
    assert_eq!(now_unix(), 1_000 + 48 * 3600);
    sim::seed(Some(7));
    let (mut a, mut b) = ([0u8; 20], [0u8; 20]);
    fill_random(&mut a).unwrap();
    sim::seed(Some(7));
    fill_random(&mut b).unwrap();
    assert_eq!(a, b, "the same seed gives the same bytes");
    sim::seed(None);
    sim::set_now(None);
    fill_random(&mut b).unwrap();
    assert_ne!(a, b);
}
