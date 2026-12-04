//! Uploads in v2 (K5b.3, design in the K5 plan): a batch of at most 10 photos
//! sealed under fresh keys, sent as Telegram albums with the batch's thumbnail
//! pack, then created on the worker in one request.

use std::ops::Range;

/// Documents one album takes (Telegram: 2 to 10).
pub const ALBUM_DOCUMENTS: usize = 10;
/// Bytes one album takes: 47.1 MB passed and 52.4 MB was refused (CORE_PLAN §6b).
pub const ALBUM_BYTES: u64 = 45 * 1000 * 1000;
/// Photos one batch holds: one bulk create (R10 takes at most 10 items).
pub const BATCH_PHOTOS: usize = 10;

/// The albums for documents of these sizes, in order, first fit: an album takes
/// documents until the next would pass 10 documents or 45 MB. A range of one
/// document is sent alone (`sendDocument`); one over the album limit goes alone
/// too (a part is never over 19.93 MB, so this does not happen with v2 parts).
pub fn albums(sizes: &[u64]) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    let (mut start, mut bytes) = (0, 0u64);
    for (i, &size) in sizes.iter().enumerate() {
        if i > start && (i - start == ALBUM_DOCUMENTS || bytes.saturating_add(size) > ALBUM_BYTES) {
            out.push(start..i);
            (start, bytes) = (i, 0);
        }
        bytes = bytes.saturating_add(size);
    }
    if start < sizes.len() {
        out.push(start..sizes.len());
    }
    out
}

#[cfg(test)]
#[allow(clippy::cast_possible_truncation, clippy::single_range_in_vec_init)] // small test sizes; one-album plans
mod tests {
    use super::*;

    const PART: u64 = 19_929_000; // a sealed 19 MiB part

    #[test]
    fn documents_fill_albums_first_fit() {
        // the plan's example: a 190 KB pack, 12 originals of ~3 MB, 12 previews of ~1 MB
        let mut sizes = vec![190_000];
        sizes.extend([3_000_000; 12]);
        sizes.extend([1_000_000; 12]);
        assert_eq!(albums(&sizes), [0..10, 10..20, 20..25]);
        // big video parts go two to an album
        assert_eq!(albums(&[PART; 5]), [0..2, 2..4, 4..5]);
        assert_eq!(albums(&[]), Vec::<Range<usize>>::new());
        assert_eq!(albums(&[5]), [0..1]);
        assert_eq!(albums(&[ALBUM_BYTES + 1, 1]), [0..1, 1..2]);
    }

    #[test]
    fn every_document_goes_once_in_order_within_the_limits() {
        let mut rng = 0x9e37_79b9_7f4a_7c15u64;
        let mut next = |below: u64| {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            rng % below
        };
        for _ in 0..2_000 {
            let n = next(40) as usize;
            let sizes: Vec<u64> = (0..n)
                .map(|_| match next(4) {
                    0 => PART,
                    1 => 1 + next(4_000_000),
                    _ => 1 + next(300_000),
                })
                .collect();
            let plan = albums(&sizes);
            let flat: Vec<usize> = plan.iter().flat_map(Clone::clone).collect();
            assert_eq!(flat, (0..n).collect::<Vec<_>>(), "each once, in order");
            for (k, r) in plan.iter().enumerate() {
                let bytes: u64 = sizes[r.clone()].iter().sum();
                assert!(r.len() <= ALBUM_DOCUMENTS && (bytes <= ALBUM_BYTES || r.len() == 1));
                // first fit: the next document would not have fitted
                if let Some(next_range) = plan.get(k + 1) {
                    let more = bytes + sizes[next_range.start];
                    assert!(
                        r.len() == ALBUM_DOCUMENTS || more > ALBUM_BYTES,
                        "{sizes:?} {plan:?}"
                    );
                }
            }
        }
    }
}
