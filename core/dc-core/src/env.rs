//! The core's two windows on the outside world besides the network: the wall
//! clock and randomness (CORE_PLAN §11, K1.3). Everything goes through here so
//! the simulation can hold them still; durations use tokio's clock, which tests
//! pause instead.
//!
//! The `sim` feature lets a simulation set the clock and seed the generator.
//! It is for test builds only: a seeded generator must never encrypt real data.
//! The media server's secrets deliberately use the OS generator directly, never
//! this: they guard against other apps, in every build.

#[cfg(all(feature = "sim", not(debug_assertions)))]
compile_error!("the `sim` feature is for test builds only — it makes randomness predictable");

/// Seconds since 1970 (UTC).
pub fn now_unix() -> u64 {
    #[cfg(feature = "sim")]
    if let Some(t) = sim::now() {
        return t;
    }
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

/// Fills `buf` from the OS's secure generator.
pub fn fill_random(buf: &mut [u8]) -> Result<(), getrandom::Error> {
    #[cfg(feature = "sim")]
    if sim::fill(buf) {
        return Ok(());
    }
    getrandom::fill(buf)
}

#[cfg(feature = "sim")]
pub mod sim {
    //! Test-only control of the clock and the generator. Process-wide: a
    //! simulation runs its scenarios one at a time.

    use std::sync::Mutex;

    struct State {
        now: Option<u64>,
        seed: Option<u64>,
    }

    static STATE: Mutex<State> = Mutex::new(State { now: None, seed: None });

    fn state() -> std::sync::MutexGuard<'static, State> {
        STATE.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn set_now(unix: Option<u64>) {
        state().now = unix;
    }

    pub fn advance(secs: u64) {
        let mut s = state();
        if let Some(t) = s.now.as_mut() {
            *t = t.saturating_add(secs);
        }
    }

    pub fn seed(seed: Option<u64>) {
        state().seed = seed;
    }

    pub(super) fn now() -> Option<u64> {
        state().now
    }

    /// SplitMix64: predictable on purpose, never secure.
    pub(super) fn fill(buf: &mut [u8]) -> bool {
        let mut s = state();
        let Some(seed) = s.seed.as_mut() else { return false };
        for chunk in buf.chunks_mut(8) {
            *seed = seed.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = *seed;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^= z >> 31;
            for (b, v) in chunk.iter_mut().zip(z.to_le_bytes()) {
                *b = v;
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn random_bytes_differ_and_fill_the_buffer() {
        let (mut a, mut b) = ([0u8; 32], [0u8; 32]);
        fill_random(&mut a).unwrap();
        fill_random(&mut b).unwrap();
        assert_ne!(a, b);
        assert_ne!(a, [0u8; 32]);
    }

    #[test]
    fn the_clock_is_recent() {
        assert!(now_unix() > 1_700_000_000);
    }

    #[cfg(feature = "sim")]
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
}
