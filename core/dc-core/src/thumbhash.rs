//! ThumbHash (Evan Wallace's algorithm, MIT): a ~25-byte blurred placeholder
//! of a picture. Under v2 the worker never sees a picture, so the phone makes
//! it (K5b.4); in the core so every app gets the same hash from the same pixels.
//! Checked byte for byte against the reference `thumbhash` package (0.1.1).

// every value cast here is small and bounded: at most 100 pixels a side, factors of at most 63
#![allow(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_precision_loss
)]

use base64::Engine as _;

/// The hash of `width` × `height` RGBA pixels (at most 100 × 100), in base64
/// as the worker and the apps store it; `None` for a size it does not take.
pub fn encode(width: usize, height: usize, rgba: &[u8]) -> Option<String> {
    if width == 0 || height == 0 || width > 100 || height > 100 || rgba.len() != width * height * 4
    {
        return None;
    }
    let pixels = || rgba.as_chunks::<4>().0.iter();
    let (w, h) = (width as f64, height as f64);
    // the average colour, weighted by alpha
    let (mut avg_r, mut avg_g, mut avg_b, mut avg_a) = (0.0, 0.0, 0.0, 0.0);
    for &[r, g, b, a] in pixels() {
        let (r, g, b, a) = (
            f64::from(r),
            f64::from(g),
            f64::from(b),
            f64::from(a) / 255.0,
        );
        avg_r += a / 255.0 * r;
        avg_g += a / 255.0 * g;
        avg_b += a / 255.0 * b;
        avg_a += a;
    }
    if avg_a > 0.0 {
        avg_r /= avg_a;
        avg_g /= avg_a;
        avg_b /= avg_a;
    }
    let has_alpha = avg_a < w * h;
    let l_limit = if has_alpha { 5.0 } else { 7.0 };
    let longest = w.max(h);
    let lx = (l_limit * w / longest).round().max(1.0) as usize;
    let ly = (l_limit * h / longest).round().max(1.0) as usize;
    // to luminance, yellow-blue, red-green and alpha, composited atop the average colour
    let n = width * height;
    let (mut l, mut p, mut q, mut a) = (
        Vec::with_capacity(n),
        Vec::with_capacity(n),
        Vec::with_capacity(n),
        Vec::with_capacity(n),
    );
    for &[pr, pg, pb, pa] in pixels() {
        let alpha = f64::from(pa) / 255.0;
        let r = avg_r * (1.0 - alpha) + alpha / 255.0 * f64::from(pr);
        let g = avg_g * (1.0 - alpha) + alpha / 255.0 * f64::from(pg);
        let b = avg_b * (1.0 - alpha) + alpha / 255.0 * f64::from(pb);
        l.push((r + g + b) / 3.0);
        p.push((r + g) / 2.0 - b);
        q.push(r - g);
        a.push(alpha);
    }
    let channel =
        |values: &[f64], nx: usize, ny: usize| encode_channel(values, width, height, nx, ny);
    let (l_dc, l_ac, l_scale) = channel(&l, lx.max(3), ly.max(3));
    let (p_dc, p_ac, p_scale) = channel(&p, 3, 3);
    let (q_dc, q_ac, q_scale) = channel(&q, 3, 3);
    let alpha_channel = has_alpha.then(|| channel(&a, 5, 5));
    let landscape = width > height;
    let header24 = round(63.0 * l_dc)
        | (round(31.5 + 31.5 * p_dc) << 6)
        | (round(31.5 + 31.5 * q_dc) << 12)
        | (round(31.0 * l_scale) << 18)
        | (u32::from(has_alpha) << 23);
    let header16 = (if landscape { ly } else { lx }) as u32
        | (round(63.0 * p_scale) << 3)
        | (round(63.0 * q_scale) << 9)
        | (u32::from(landscape) << 15);
    let mut hash = vec![
        (header24 & 255) as u8,
        ((header24 >> 8) & 255) as u8,
        (header24 >> 16) as u8,
        (header16 & 255) as u8,
        (header16 >> 8) as u8,
    ];
    if let Some((a_dc, _, a_scale)) = &alpha_channel {
        hash.push((round(15.0 * a_dc) | (round(15.0 * a_scale) << 4)) as u8);
    }
    // the varying factors, four bits each
    let mut acs: Vec<&[f64]> = vec![&l_ac, &p_ac, &q_ac];
    if let Some((_, a_ac, _)) = &alpha_channel {
        acs.push(a_ac);
    }
    let start = hash.len();
    for (i, f) in acs.into_iter().flatten().enumerate() {
        let at = start + i / 2;
        if hash.len() <= at {
            hash.push(0);
        }
        if let Some(byte) = hash.get_mut(at) {
            *byte |= (round(15.0 * f) << ((i & 1) * 4)) as u8;
        }
    }
    Some(base64::engine::general_purpose::STANDARD.encode(hash))
}

/// The reference rounds with JavaScript's `Math.round` (halves up); every value
/// rounded here is at least 0, where Rust's rounding agrees.
fn round(x: f64) -> u32 {
    x.round().max(0.0) as u32
}

/// The DCT of one channel into its constant term, its varying terms (scaled
/// to 0..1) and their scale.
fn encode_channel(
    channel: &[f64],
    w: usize,
    h: usize,
    nx: usize,
    ny: usize,
) -> (f64, Vec<f64>, f64) {
    use std::f64::consts::PI;
    let (mut dc, mut ac, mut scale) = (0.0, Vec::new(), 0.0f64);
    let mut fx = vec![0.0; w];
    for cy in 0..ny {
        let mut cx = 0;
        while cx * ny < nx * (ny - cy) {
            for (x, f) in fx.iter_mut().enumerate() {
                *f = (PI / w as f64 * cx as f64 * (x as f64 + 0.5)).cos();
            }
            let mut f = 0.0;
            for y in 0..h {
                let fy = (PI / h as f64 * cy as f64 * (y as f64 + 0.5)).cos();
                for (x, fxx) in fx.iter().enumerate() {
                    f += channel.get(x + y * w).copied().unwrap_or_default() * fxx * fy;
                }
            }
            f /= (w * h) as f64;
            if cx > 0 || cy > 0 {
                ac.push(f);
                scale = scale.max(f.abs());
            } else {
                dc = f;
            }
            cx += 1;
        }
    }
    if scale > 0.0 {
        for f in &mut ac {
            *f = 0.5 + 0.5 / scale * *f;
        }
    }
    (dc, ac, scale)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Made by the reference `thumbhash` 0.1.1 (npm) `rgbaToThumbHash` on the same
    /// generated images (K5b.4); the generator is the same in both.
    const REFERENCE: [(usize, usize, bool, &str); 9] = [
        (1, 1, false, "jZUZpxoI9wiIh4hwj3CI+AiIcH/494cP"),
        (3, 2, true, "IpeFE4AzVahQiofQ4WgKpXd4h4iHiAg="),
        (17, 13, false, "3wcCBYD6umAUcmesaXeIagCGKuEO"),
        (64, 48, true, "IAiCBIAHmFqaP4peKIIOTbCytqWpOi8xCw=="),
        (48, 64, false, "3wcCBQA2iniHaAVsDriMh0gNTOMK"),
        (100, 100, true, "4AeCBQAIt/aYaHio14UJR/dejo6Gh/hoiA=="),
        (100, 7, false, "IAgCAYC4+VB4eJmnQKkxj1U="),
        (7, 100, true, "3/eBAQAYf1uYxziYm3B1DWd3Zoh8VvU="),
        (33, 33, false, "IPgBBwBGd3j5eHh0apiWd4d49wzG7iAO"),
    ];

    fn image(k: usize, w: usize, h: usize, alpha: bool) -> Vec<u8> {
        let mut rgba = vec![0u8; w * h * 4];
        for y in 0..h {
            for x in 0..w {
                let i = (x + y * w) * 4;
                for c in 0..3 {
                    rgba[i + c] = ((x * 37 + y * 91 + c * 53 + k * 11) % 256) as u8;
                }
                rgba[i + 3] = if alpha {
                    ((x * 13 + y * 7 + 40) % 256) as u8
                } else {
                    255
                };
            }
        }
        rgba
    }

    #[test]
    fn hashes_match_the_reference_byte_for_byte() {
        for (k, (w, h, alpha, want)) in REFERENCE.iter().enumerate() {
            assert_eq!(
                encode(*w, *h, &image(k, *w, *h, *alpha)).as_deref(),
                Some(*want),
                "{w}x{h}"
            );
        }
    }

    #[test]
    fn sizes_it_does_not_take() {
        assert_eq!(encode(0, 1, &[]), None);
        assert_eq!(encode(101, 1, &[0; 404]), None);
        assert_eq!(encode(2, 2, &[0; 15]), None);
    }
}
