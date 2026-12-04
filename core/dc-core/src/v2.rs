//! The v2 container (CORE_PLAN §5.2, K3 plan K3.1): every new stored part,
//! sealed in 64 KiB blocks that are each checked on their own, under keys
//! bound to the object, its role and its place, with a key commitment
//! checked before any block is opened.
//!
//! A part is `header (89 bytes) ‖ block 0 ‖ … ‖ block n-1`, each block its
//! plaintext (64 KiB, the last one shorter or empty) plus a 16-byte tag.

use std::ops::Range;

use aes_gcm::aead::{AeadInOut, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce, Tag};
use hmac::{Hmac, Mac};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

use crate::format::{Access, Features, access};
use crate::keys::ObjectKey;

pub const MAGIC: &[u8; 3] = b"DC2";
pub const HEADER_VERSION: u8 = 1;
pub const HEADER_LEN: usize = 89;
/// Where the commitment starts: everything before it is bound into the keys.
const COMMIT_AT: usize = 57;
/// AES-256-GCM blocks, keys by HKDF-SHA256.
pub const ALG_AES256GCM_HKDF_SHA256: u8 = 1;
/// log2 of the block size.
pub const BLOCK_SIZE_CODE: u8 = 16;
pub const BLOCK: u64 = 1 << BLOCK_SIZE_CODE;
pub const TAG_LEN: u64 = 16;
const BLOCK_USIZE: usize = 1 << BLOCK_SIZE_CODE;
const TAG_USIZE: usize = 16;
/// Plaintext bytes per part: Telegram's 20 MB download cap, as v1.
pub const PART_SIZE: u64 = crate::chunk_plan::PART_SIZE;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Role {
    Original = 1,
    Preview = 2,
    Thumbnail = 3,
    Micro = 4,
    /// A thumbnail pack's index (K5b.1), sealed under the pack key.
    PackIndex = 5,
}

/// Where a part belongs. Bound into its keys, so a part read in the wrong
/// place (another object, role or position) fails at the commitment.
#[derive(Debug, Clone, Copy)]
pub struct Context<'a> {
    pub object_id: &'a str,
    pub role: Role,
    pub tier: u8,
    pub part: u32,
    pub parts: u32,
}

impl Context<'_> {
    fn encode(&self) -> Result<Vec<u8>, V2Error> {
        let id = self.object_id.as_bytes();
        let id_len = u16::try_from(id.len()).map_err(|_| V2Error::BadContext)?;
        if self.parts == 0 || self.part >= self.parts {
            return Err(V2Error::BadContext);
        }
        let mut out = Vec::with_capacity(2 + id.len() + 10);
        out.extend_from_slice(&id_len.to_be_bytes());
        out.extend_from_slice(id);
        out.push(self.role as u8);
        out.push(self.tier);
        out.extend_from_slice(&self.part.to_be_bytes());
        out.extend_from_slice(&self.parts.to_be_bytes());
        Ok(out)
    }
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum V2Error {
    #[error("not a v2 part")]
    NotV2,
    #[error("this part needs a newer app ({0})")]
    Unsupported(&'static str),
    #[error("a v2 part has the wrong length (expected {expected} bytes, found {found})")]
    Length { expected: u64, found: u64 },
    #[error("a v2 part does not belong here, or its key is wrong")]
    Commitment,
    #[error("block {0} of a v2 part failed authentication")]
    Block(u64),
    #[error("a v2 part is over the part size")]
    TooLarge,
    #[error("a v2 part's place is not valid")]
    BadContext,
    #[error("the system random number generator failed")]
    Random,
}

/// Blocks in a part of `len` plaintext bytes: an empty part is one empty block.
pub fn block_count(len: u64) -> u64 {
    len.div_ceil(BLOCK).max(1)
}

/// The exact stored length of a part of `len` plaintext bytes; `None` over a part.
pub fn sealed_len(len: u64) -> Option<u64> {
    (len <= PART_SIZE).then(|| HEADER_LEN as u64 + len + TAG_LEN * block_count(len))
}

/// The plaintext length of a part stored in `sealed` bytes, when that is a
/// length a part can have (a pack's trailer carries no length of its own).
pub fn plain_len_of(sealed: u64) -> Option<u64> {
    let body = sealed.checked_sub(HEADER_LEN as u64)?;
    let len = body.checked_sub(TAG_LEN * body.div_ceil(BLOCK + TAG_LEN))?;
    (sealed_len(len) == Some(sealed)).then_some(len)
}

/// The blocks and stored bytes that serve plaintext bytes `start..=end_inclusive`
/// of a part of `part_len` bytes (K4's seeking). `skip` plaintext bytes of the
/// first block come before `start`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlockSpan {
    pub first: u64,
    pub last: u64,
    pub fetch: Range<u64>,
    pub skip: u64,
}

pub fn block_span(part_len: u64, start: u64, end_inclusive: u64) -> Option<BlockSpan> {
    if start > end_inclusive || end_inclusive >= part_len || part_len > PART_SIZE {
        return None;
    }
    let (first, last) = (start / BLOCK, end_inclusive / BLOCK);
    Some(BlockSpan {
        first,
        last,
        fetch: block_range(part_len, first).start..block_range(part_len, last).end,
        skip: start - first * BLOCK,
    })
}

/// Stored bytes of block `i` (plaintext and tag) inside a part of `part_len` bytes.
pub fn block_range_of(part_len: u64, i: u64) -> Range<u64> {
    block_range(part_len, i)
}

fn block_range(part_len: u64, i: u64) -> Range<u64> {
    // saturating: an index past the part (refused by callers) never wraps around
    let start = (HEADER_LEN as u64).saturating_add(i.saturating_mul(BLOCK + TAG_LEN));
    let plain = part_len.saturating_sub(i.saturating_mul(BLOCK)).min(BLOCK);
    start..start.saturating_add(plain + TAG_LEN)
}

/// Seals one part with a fresh salt and nonce prefix (drawn through `env`, so
/// the simulation reproduces them).
pub fn seal_part(key: &ObjectKey, ctx: &Context, plaintext: &[u8]) -> Result<Vec<u8>, V2Error> {
    let mut salt = [0u8; 32];
    let mut prefix = [0u8; 7];
    crate::env::fill_random(&mut salt).map_err(|_| V2Error::Random)?;
    crate::env::fill_random(&mut prefix).map_err(|_| V2Error::Random)?;
    seal_with(key, ctx, plaintext, Features::default(), &salt, &prefix)
}

/// The deterministic core of `seal_part`, for fixtures and tests.
pub(crate) fn seal_with(
    key: &ObjectKey,
    ctx: &Context,
    plaintext: &[u8],
    features: Features,
    salt: &[u8; 32],
    prefix: &[u8; 7],
) -> Result<Vec<u8>, V2Error> {
    let len = plaintext.len() as u64;
    if len > PART_SIZE {
        return Err(V2Error::TooLarge);
    }
    let bits = |b: u64| u32::try_from(b).map_err(|_| V2Error::BadContext);
    let mut out = Vec::with_capacity(
        sealed_len(len)
            .and_then(|n| usize::try_from(n).ok())
            .ok_or(V2Error::TooLarge)?,
    );
    out.extend_from_slice(MAGIC);
    out.push(HEADER_VERSION);
    out.extend_from_slice(&bits(features.compat)?.to_be_bytes());
    out.extend_from_slice(&bits(features.ro_compat)?.to_be_bytes());
    out.extend_from_slice(&bits(features.incompat)?.to_be_bytes());
    out.push(ALG_AES256GCM_HKDF_SHA256);
    out.push(BLOCK_SIZE_CODE);
    out.extend_from_slice(salt);
    out.extend_from_slice(prefix);
    let (file_key, commit) = derive(key, salt, &out, &ctx.encode()?);
    out.extend_from_slice(&*commit);

    let cipher = Aes256Gcm::new(&(*file_key).into());
    let n = block_count(len);
    let empty: &[u8] = &[];
    let blocks = plaintext
        .chunks(BLOCK_USIZE)
        .chain((len == 0).then_some(empty));
    for (i, block) in (0..n).zip(blocks) {
        let at = out.len();
        out.extend_from_slice(block);
        let body = out.get_mut(at..).ok_or(V2Error::TooLarge)?;
        // AES-GCM's only failure is a plaintext over 64 GiB; a block is 64 KiB.
        let tag = cipher
            .encrypt_inout_detached(&nonce(prefix, i, i + 1 == n)?, &[], body.into())
            .map_err(|_| V2Error::TooLarge)?;
        out.extend_from_slice(&tag);
    }
    Ok(out)
}

/// A part whose header and commitment checked out: its blocks can be opened
/// one by one, in any order (range reads).
pub struct Opened {
    cipher: Aes256Gcm,
    prefix: [u8; 7],
    len: u64,
    /// The header carries ro_compat bits this core does not know: read, never rewrite.
    pub read_only: bool,
}

impl Opened {
    /// `plaintext_len` comes from the index, never from the storage's answer.
    pub fn open(
        header: &[u8],
        key: &ObjectKey,
        ctx: &Context,
        plaintext_len: u64,
    ) -> Result<Self, V2Error> {
        let head: &[u8; HEADER_LEN] = header
            .get(..HEADER_LEN)
            .and_then(|h| h.try_into().ok())
            .ok_or(V2Error::NotV2)?;
        let (bound, commit_found) = head.split_at(COMMIT_AT);
        let (magic, rest) = split::<3>(bound)?;
        let (version, rest) = split::<1>(rest)?;
        let (compat, rest) = split::<4>(rest)?;
        let (ro_compat, rest) = split::<4>(rest)?;
        let (incompat, rest) = split::<4>(rest)?;
        let (algorithm, rest) = split::<1>(rest)?;
        let (block_size, rest) = split::<1>(rest)?;
        let (salt, prefix) = split::<32>(rest)?;
        let prefix: [u8; 7] = prefix.try_into().map_err(|_| V2Error::NotV2)?;
        if magic != MAGIC {
            return Err(V2Error::NotV2);
        }
        if version != &[HEADER_VERSION] {
            return Err(V2Error::Unsupported("header version"));
        }
        if algorithm != &[ALG_AES256GCM_HKDF_SHA256] {
            return Err(V2Error::Unsupported("algorithm"));
        }
        if block_size != &[BLOCK_SIZE_CODE] {
            return Err(V2Error::Unsupported("block size"));
        }
        if plaintext_len > PART_SIZE {
            return Err(V2Error::TooLarge);
        }
        let (file_key, commit) = derive(key, salt, bound, &ctx.encode()?);
        if !bool::from(commit.ct_eq(commit_found)) {
            return Err(V2Error::Commitment);
        }
        // after the commitment, which covers them: a damaged header reads as damaged, not as newer
        let found = Features {
            compat: u64::from(u32::from_be_bytes(*compat)),
            ro_compat: u64::from(u32::from_be_bytes(*ro_compat)),
            incompat: u64::from(u32::from_be_bytes(*incompat)),
        };
        let read_only = match access(found, Features::KNOWN) {
            Access::Refuse => return Err(V2Error::Unsupported("features")),
            Access::ReadOnly => true,
            Access::ReadWrite => false,
        };
        Ok(Self {
            cipher: Aes256Gcm::new(&(*file_key).into()),
            prefix,
            len: plaintext_len,
            read_only,
        })
    }

    pub fn blocks(&self) -> u64 {
        block_count(self.len)
    }

    /// Stored bytes of block `i` inside the part.
    pub fn block_range(&self, i: u64) -> Range<u64> {
        block_range(self.len, i)
    }

    /// Opens block `i` (its stored bytes, plaintext and tag) in place and
    /// returns its plaintext length. Nothing is usable unless it verifies.
    pub fn block(&self, i: u64, stored: &mut [u8]) -> Result<usize, V2Error> {
        let n = self.blocks();
        if i >= n {
            return Err(V2Error::Block(i));
        }
        let want = self.block_range(i);
        if stored.len() as u64 != want.end - want.start {
            return Err(V2Error::Length {
                expected: want.end - want.start,
                found: stored.len() as u64,
            });
        }
        let plain = stored.len().saturating_sub(TAG_USIZE);
        let (body, tag) = stored.split_at_mut(plain);
        let tag = Tag::try_from(&*tag).map_err(|_| V2Error::Block(i))?;
        let nonce = nonce(&self.prefix, i, i + 1 == n)?;
        if self
            .cipher
            .decrypt_inout_detached(&nonce, &[], body.into(), &tag)
            .is_err()
        {
            // whatever the library left in the buffer is never usable
            stored.fill(0);
            return Err(V2Error::Block(i));
        }
        Ok(plain)
    }
}

/// Opens a whole part in place (no second buffer) and returns its plaintext.
pub fn open_part(
    key: &ObjectKey,
    ctx: &Context,
    mut sealed: Vec<u8>,
    plaintext_len: u64,
) -> Result<Vec<u8>, V2Error> {
    let expected = sealed_len(plaintext_len).ok_or(V2Error::TooLarge)?;
    if sealed.len() as u64 != expected {
        return Err(V2Error::Length {
            expected,
            found: sealed.len() as u64,
        });
    }
    let opened = Opened::open(&sealed, key, ctx, plaintext_len)?;
    let mut plains = Vec::new();
    let body = sealed.get_mut(HEADER_LEN..).ok_or(V2Error::NotV2)?;
    for (i, stored) in (0..opened.blocks()).zip(body.chunks_mut(BLOCK_USIZE + TAG_USIZE)) {
        plains.push(opened.block(i, stored)?);
    }
    // each block's plaintext moves to the front; the write position is always behind its start
    let mut w = 0;
    for (i, plain) in plains.into_iter().enumerate() {
        let start = HEADER_LEN + i * (BLOCK_USIZE + TAG_USIZE);
        sealed.copy_within(start..start + plain, w);
        w += plain;
    }
    sealed.truncate(w);
    Ok(sealed)
}

/// Splits off a fixed-size head (header parsing without indexing).
fn split<const N: usize>(bytes: &[u8]) -> Result<(&[u8; N], &[u8]), V2Error> {
    bytes.split_first_chunk::<N>().ok_or(V2Error::NotV2)
}

fn nonce(
    prefix: &[u8; 7],
    i: u64,
    last: bool,
) -> Result<Nonce<aes_gcm::aead::consts::U12>, V2Error> {
    let index = u32::try_from(i).map_err(|_| V2Error::TooLarge)?;
    let mut n = [0u8; 12];
    let (head, tail) = n.split_at_mut(7);
    head.copy_from_slice(prefix);
    let (index_bytes, last_byte) = tail.split_at_mut(4);
    index_bytes.copy_from_slice(&index.to_be_bytes());
    last_byte.fill(u8::from(last));
    Ok(Nonce::from(n))
}

type HmacSha256 = Hmac<sha2::Sha256>;

/// HKDF-SHA256 (RFC 5869): the file key and the commitment for one part.
/// `head` is the header up to the commitment.
fn derive(
    key: &ObjectKey,
    salt: &[u8],
    head: &[u8],
    ctx: &[u8],
) -> (Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>) {
    let prk = hkdf_extract(salt, key.bytes());
    (
        hkdf_expand32(&prk, &[b"dc2 key", head, ctx]),
        hkdf_expand32(&prk, &[b"dc2 commit", head, ctx]),
    )
}

fn hmac(key: &[u8]) -> HmacSha256 {
    // HMAC accepts a key of any length, so this never fails
    <HmacSha256 as hmac::KeyInit>::new_from_slice(key)
        .unwrap_or_else(|_| <HmacSha256 as hmac::KeyInit>::new(&Default::default()))
}

pub(crate) fn hkdf_extract(salt: &[u8], ikm: &[u8]) -> Zeroizing<[u8; 32]> {
    let mut mac = hmac(salt);
    mac.update(ikm);
    Zeroizing::new(mac.finalize().into_bytes().into())
}

/// HKDF-Expand for one 32-byte output (RFC 5869's T(1)): every key here is 32 bytes.
pub(crate) fn hkdf_expand32(prk: &[u8; 32], info: &[&[u8]]) -> Zeroizing<[u8; 32]> {
    let mut mac = hmac(prk);
    for part in info {
        mac.update(part);
    }
    mac.update(&[1]);
    Zeroizing::new(mac.finalize().into_bytes().into())
}

#[cfg(test)]
#[allow(clippy::cast_possible_truncation)] // test sizes are small
mod tests {
    use super::*;

    fn key(b: u8) -> ObjectKey {
        ObjectKey::from_raw([b; 32])
    }

    fn ctx(id: &str) -> Context<'_> {
        Context {
            object_id: id,
            role: Role::Original,
            tier: 0,
            part: 0,
            parts: 1,
        }
    }

    /// Deterministic bytes (no randomness in the expectations).
    fn data(len: usize, seed: u8) -> Vec<u8> {
        (0..len)
            .map(|i| (i as u8).wrapping_mul(31).wrapping_add(seed))
            .collect()
    }

    fn seal(k: &ObjectKey, c: &Context, plain: &[u8]) -> Vec<u8> {
        seal_with(k, c, plain, Features::default(), &[7; 32], &[9; 7]).unwrap()
    }

    /// A small seeded generator for the property loops (xorshift64*).
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }
        fn below(&mut self, n: u64) -> u64 {
            self.next() % n
        }
    }

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }

    #[test]
    fn hkdf_matches_rfc_5869() {
        // test cases 1 and 3 (SHA-256)
        let cases = [
            (
                "000102030405060708090a0b0c",
                "f0f1f2f3f4f5f6f7f8f9",
                "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5",
                "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865",
            ),
            (
                "",
                "",
                "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04",
                "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8",
            ),
        ];
        for (salt, info, prk, okm) in cases {
            let got = hkdf_extract(&hex(salt), &[0x0b; 22]);
            assert_eq!(got.to_vec(), hex(prk));
            // T(1), the first 32 bytes of the 42 the RFC derives
            let out = hkdf_expand32(&got, &[&hex(info)]);
            assert_eq!(out.to_vec(), hex(okm)[..32]);
        }
    }

    #[test]
    fn round_trips_at_every_boundary() {
        let k = key(1);
        let b = BLOCK as usize;
        for len in [0, 1, b - 1, b, b + 1, 2 * b, 3 * b + 5] {
            let plain = data(len, 3);
            let sealed = seal(&k, &ctx("a"), &plain);
            assert_eq!(Some(sealed.len() as u64), sealed_len(len as u64), "{len}");
            let opened = open_part(&k, &ctx("a"), sealed, len as u64).unwrap();
            assert_eq!(opened, plain, "{len}");
        }
    }

    #[test]
    fn a_full_part_round_trips_and_one_byte_more_is_refused() {
        let k = key(1);
        let plain = data(PART_SIZE as usize, 5);
        let sealed = seal(&k, &ctx("a"), &plain);
        assert_eq!(block_count(PART_SIZE), 304);
        assert_eq!(open_part(&k, &ctx("a"), sealed, PART_SIZE).unwrap(), plain);
        let over = data(PART_SIZE as usize + 1, 5);
        assert_eq!(
            seal_with(&k, &ctx("a"), &over, Features::default(), &[7; 32], &[9; 7]),
            Err(V2Error::TooLarge)
        );
    }

    #[test]
    fn an_empty_part_is_one_empty_block() {
        let sealed = seal(&key(1), &ctx("a"), &[]);
        assert_eq!(sealed.len(), HEADER_LEN + 16);
        assert_eq!(block_count(0), 1);
        assert!(open_part(&key(1), &ctx("a"), sealed, 0).unwrap().is_empty());
    }

    #[test]
    fn trailing_or_missing_bytes_are_refused() {
        let k = key(1);
        let sealed = seal(&k, &ctx("a"), &data(100, 1));
        let mut longer = sealed.clone();
        longer.push(0);
        assert!(matches!(
            open_part(&k, &ctx("a"), longer, 100),
            Err(V2Error::Length { .. })
        ));
        let mut shorter = sealed;
        shorter.pop();
        assert!(matches!(
            open_part(&k, &ctx("a"), shorter, 100),
            Err(V2Error::Length { .. })
        ));
    }

    #[test]
    fn a_part_cut_after_a_whole_block_fails_on_the_last_flag() {
        // two full blocks; the index claims one: the lengths fit, the flag does not
        let k = key(1);
        let b = BLOCK as usize;
        let sealed = seal(&k, &ctx("a"), &data(2 * b, 1));
        let cut = sealed[..HEADER_LEN + b + 16].to_vec();
        assert_eq!(open_part(&k, &ctx("a"), cut, BLOCK), Err(V2Error::Block(0)));
        // and one block claimed as the first of two: its last flag is early
        let one = seal(&k, &ctx("a"), &data(b, 1));
        let opened = Opened::open(&one, &k, &ctx("a"), 2 * BLOCK).unwrap();
        let mut first = one[HEADER_LEN..].to_vec();
        assert_eq!(opened.block(0, &mut first), Err(V2Error::Block(0)));
    }

    #[test]
    fn blocks_moved_dropped_or_duplicated_fail() {
        let k = key(1);
        let b = BLOCK as usize;
        let plain = data(3 * b, 1);
        let sealed = seal(&k, &ctx("a"), &plain);
        let at = |i: usize| HEADER_LEN + i * (b + 16);
        let mut swapped = sealed.clone();
        let first = sealed[at(0)..at(1)].to_vec();
        swapped.copy_within(at(1)..at(2), at(0));
        swapped[at(1)..at(2)].copy_from_slice(&first);
        assert_eq!(
            open_part(&k, &ctx("a"), swapped, 3 * BLOCK),
            Err(V2Error::Block(0))
        );
        let mut duplicated = sealed.clone();
        duplicated.copy_within(at(0)..at(1), at(1));
        assert_eq!(
            open_part(&k, &ctx("a"), duplicated, 3 * BLOCK),
            Err(V2Error::Block(1))
        );
        let mut dropped = sealed[..at(1)].to_vec();
        dropped.extend_from_slice(&sealed[at(2)..]);
        assert_eq!(
            open_part(&k, &ctx("a"), dropped, 2 * BLOCK),
            Err(V2Error::Block(1))
        );
    }

    #[test]
    fn a_block_from_another_part_or_object_fails() {
        let k = key(1);
        let b = BLOCK as usize;
        let mut part0 = Context {
            parts: 2,
            ..ctx("a")
        };
        let part1 = Context { part: 1, ..part0 };
        let sealed0 = seal(&k, &part0, &data(b, 1));
        let sealed1 = seal(&k, &part1, &data(b, 2));
        // the same header and salt, so only the context differs
        let mut mixed = sealed0.clone();
        mixed[HEADER_LEN..].copy_from_slice(&sealed1[HEADER_LEN..]);
        assert_eq!(open_part(&k, &part0, mixed, BLOCK), Err(V2Error::Block(0)));
        part0.object_id = "b";
        let other = seal(&k, &part0, &data(b, 1));
        let mut mixed = seal(
            &k,
            &Context {
                object_id: "a",
                ..part0
            },
            &data(b, 1),
        );
        mixed[HEADER_LEN..].copy_from_slice(&other[HEADER_LEN..]);
        assert_eq!(
            open_part(
                &k,
                &Context {
                    object_id: "a",
                    ..part0
                },
                mixed,
                BLOCK
            ),
            Err(V2Error::Block(0))
        );
    }

    #[test]
    fn a_wrong_key_or_place_fails_at_the_commitment() {
        let k = key(1);
        let c = Context {
            parts: 3,
            part: 1,
            tier: 2,
            ..ctx("photo")
        };
        let sealed = seal(&k, &c, &data(10, 1));
        let wrong = [
            Context {
                object_id: "photo2",
                ..c
            },
            Context {
                role: Role::Preview,
                ..c
            },
            Context { tier: 3, ..c },
            Context { part: 0, ..c },
            Context { parts: 4, ..c },
        ];
        for w in wrong {
            assert_eq!(
                Opened::open(&sealed, &k, &w, 10).err(),
                Some(V2Error::Commitment),
                "{w:?}"
            );
        }
        assert_eq!(
            Opened::open(&sealed, &key(2), &c, 10).err(),
            Some(V2Error::Commitment)
        );
    }

    #[test]
    fn every_header_byte_is_checked() {
        let k = key(1);
        let sealed = seal(&k, &ctx("a"), &data(10, 1));
        for i in 0..HEADER_LEN {
            let mut bad = sealed.clone();
            bad[i] ^= 0x01;
            assert!(open_part(&k, &ctx("a"), bad, 10).is_err(), "byte {i}");
        }
    }

    #[test]
    fn a_newer_header_asks_for_an_update_and_a_size_over_a_part_is_refused() {
        let k = key(1);
        let sealed = seal(&k, &ctx("a"), b"x");
        for (at, what) in [(3, "header version"), (16, "algorithm"), (17, "block size")] {
            let mut newer = sealed.clone();
            newer[at] += 1;
            assert_eq!(
                Opened::open(&newer, &k, &ctx("a"), 1).err(),
                Some(V2Error::Unsupported(what))
            );
        }
        // a feature bit flipped in storage is damage (the commitment covers it), not a newer file
        let mut damaged = sealed.clone();
        damaged[15] ^= 1;
        assert_eq!(
            Opened::open(&damaged, &k, &ctx("a"), 1).err(),
            Some(V2Error::Commitment)
        );
        assert_eq!(
            Opened::open(&sealed, &k, &ctx("a"), PART_SIZE + 1).err(),
            Some(V2Error::TooLarge)
        );
        assert_eq!(
            open_part(&k, &ctx("a"), sealed, PART_SIZE + 1),
            Err(V2Error::TooLarge)
        );
        assert_eq!(sealed_len(PART_SIZE + 1), None);
    }

    #[test]
    fn unknown_feature_bits_follow_their_class() {
        let k = key(1);
        let seal_bits = |f: Features| seal_with(&k, &ctx("a"), b"x", f, &[7; 32], &[9; 7]).unwrap();
        let incompat = seal_bits(Features {
            incompat: 1 << 31,
            ..Features::default()
        });
        assert_eq!(
            Opened::open(&incompat, &k, &ctx("a"), 1).err(),
            Some(V2Error::Unsupported("features"))
        );
        let ro = seal_bits(Features {
            ro_compat: 1 << 31,
            ..Features::default()
        });
        assert!(Opened::open(&ro, &k, &ctx("a"), 1).unwrap().read_only);
        let compat = seal_bits(Features {
            compat: 1 << 31,
            ..Features::default()
        });
        assert_eq!(open_part(&k, &ctx("a"), compat, 1).unwrap(), b"x");
        assert_eq!(
            seal_with(
                &k,
                &ctx("a"),
                b"x",
                Features {
                    compat: 1 << 32,
                    ..Features::default()
                },
                &[7; 32],
                &[9; 7]
            ),
            Err(V2Error::BadContext)
        );
    }

    #[test]
    fn a_wrong_size_in_the_index_fails_either_way() {
        let k = key(1);
        let b = BLOCK as usize;
        let len = 2 * b + 100;
        let sealed = seal(&k, &ctx("a"), &data(len, 1));
        for claimed in [len - 1, len + 1] {
            let opened = Opened::open(&sealed, &k, &ctx("a"), claimed as u64).unwrap();
            let last = opened.blocks() - 1;
            let r = opened.block_range(last);
            // padded to the claimed length, so the block itself is what refuses
            let mut stored = sealed[r.start as usize..(r.end as usize).min(sealed.len())].to_vec();
            stored.resize((r.end - r.start) as usize, 0);
            assert_eq!(
                opened.block(last, &mut stored),
                Err(V2Error::Block(last)),
                "{claimed}"
            );
            assert!(stored.iter().all(|b| *b == 0), "a refused block is wiped");
        }
    }

    #[test]
    fn a_bad_place_is_refused() {
        let k = key(1);
        assert_eq!(
            seal_part(
                &k,
                &Context {
                    part: 1,
                    parts: 1,
                    ..ctx("a")
                },
                b"x"
            ),
            Err(V2Error::BadContext)
        );
        let long = "x".repeat(usize::from(u16::MAX) + 1);
        assert_eq!(seal_part(&k, &ctx(&long), b"x"), Err(V2Error::BadContext));
        assert_eq!(
            Opened::open(b"DC2", &k, &ctx("a"), 0).err(),
            Some(V2Error::NotV2)
        );
    }

    #[test]
    fn fresh_salts_make_every_seal_different() {
        let k = key(1);
        let a = seal_part(&k, &ctx("a"), b"same").unwrap();
        let b = seal_part(&k, &ctx("a"), b"same").unwrap();
        assert_ne!(a, b);
        assert_eq!(open_part(&k, &ctx("a"), a, 4).unwrap(), b"same");
    }

    #[test]
    fn any_flipped_bit_fails_property() {
        let k = key(4);
        let mut rng = Rng(0x5eed_0001);
        for _ in 0..200 {
            let len = rng.below(3 * BLOCK + 2) as usize;
            let sealed = seal(&k, &ctx("p"), &data(len, 9));
            assert_eq!(
                open_part(&k, &ctx("p"), sealed.clone(), len as u64).unwrap(),
                data(len, 9)
            );
            let mut bad = sealed.clone();
            let at = rng.below(bad.len() as u64) as usize;
            bad[at] ^= 1 << rng.below(8);
            assert!(
                open_part(&k, &ctx("p"), bad, len as u64).is_err(),
                "len {len} at {at}"
            );
        }
    }

    #[test]
    fn range_reads_equal_the_whole_part_property() {
        let k = key(5);
        let mut rng = Rng(0x5eed_0002);
        for _ in 0..100 {
            let len = 1 + rng.below(4 * BLOCK) as usize;
            let plain = data(len, 2);
            let sealed = seal(&k, &ctx("r"), &plain);
            let start = rng.below(len as u64);
            let end = start + rng.below(len as u64 - start);
            let span = block_span(len as u64, start, end).unwrap();
            let opened = Opened::open(&sealed, &k, &ctx("r"), len as u64).unwrap();
            let mut got = Vec::new();
            for i in span.first..=span.last {
                let r = opened.block_range(i);
                assert!(r.start >= span.fetch.start && r.end <= span.fetch.end);
                let mut stored = sealed[r.start as usize..r.end as usize].to_vec();
                let n = opened.block(i, &mut stored).unwrap();
                got.extend_from_slice(&stored[..n]);
            }
            let skip = span.skip as usize;
            let want = &plain[start as usize..=end as usize];
            assert_eq!(&got[skip..skip + want.len()], want, "{len} {start}..={end}");
        }
        assert_eq!(block_span(10, 5, 10), None);
        assert_eq!(block_span(10, 6, 5), None);
        // a size from the worker past a part, and a block index past the end
        assert_eq!(block_span(u64::MAX, u64::MAX - 2, u64::MAX - 1), None);
        let opened = Opened::open(&seal(&k, &ctx("r"), b"x"), &k, &ctx("r"), 1).unwrap();
        assert_eq!(
            opened.block(u64::MAX, &mut [0u8; 17]),
            Err(V2Error::Block(u64::MAX))
        );
    }
}
