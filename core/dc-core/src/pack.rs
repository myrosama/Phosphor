//! Thumbnail packs (K5b.1, CORE_PLAN §5.3; byte layout in the K5 plan): one
//! Telegram document holding a batch's micros and thumbnails. Each record is a
//! v2 object under its own photo's key, so a photo stays shreddable on its own;
//! the index of records is sealed under a key from the master and the pack id,
//! so any device of the library reads it and the worker cannot. The index is
//! the pack's trailer and, in base64, the pack row's `entries`. Frozen by
//! `compat/pack-vectors.json`.

use std::collections::HashSet;
use std::ops::Range;

use base64::Engine as _;
use sha2::{Digest, Sha256};

use crate::keys::{MasterKey, ObjectKey};
use crate::v2::{self, Context, Role, V2Error};

const MAGIC: &[u8; 4] = b"DCP1";
/// Records one pack may hold (a batch of 200 photos is 400; a month pack ~1,600).
pub const MAX_RECORDS: usize = 4096;
const B64: base64::engine::GeneralPurpose = base64::engine::general_purpose::URL_SAFE_NO_PAD;

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum PackError {
    #[error("a pack is over the part size or holds too many records")]
    TooLarge,
    #[error("a pack's index does not add up")]
    BadIndex,
    #[error("a pack record does not match its index")]
    BadRecord,
    #[error(transparent)]
    V2(#[from] V2Error),
}

/// One picture to pack: a photo's micro or thumbnail.
pub struct Record<'a> {
    pub object_id: &'a str,
    pub role: Role,
    pub key: &'a ObjectKey,
    pub plaintext: &'a [u8],
}

/// Where one record sits in its pack, and what it holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub object_id: String,
    pub role: Role,
    pub tier: u8,
    pub offset: u32,
    pub sealed_len: u32,
    pub plain_len: u32,
    /// SHA-256 of the record's sealed bytes: checks what a range read brought
    /// (and a copy made without keys), and says nothing about the picture, so
    /// it outlives no shredded photo (K5b Gate 3; D36).
    pub sealed_sha256: [u8; 32],
}

impl Entry {
    /// The bytes of the pack file holding this record (one ranged read).
    pub fn range(&self) -> Range<u64> {
        u64::from(self.offset)..u64::from(self.offset) + u64::from(self.sealed_len)
    }

    fn context(&self) -> Context<'_> {
        record_context(&self.object_id, self.role, self.tier)
    }
}

/// A sealed pack: the document to send, the pack row's `entries`, and its index.
pub struct Sealed {
    pub bytes: Vec<u8>,
    pub entries: String,
    pub index: Vec<Entry>,
}

/// Seals a pack: the micros first, then the thumbnails, each in the order given
/// (capture time, newest first). Fresh salts every time: a retry re-sends the
/// bytes it kept, never a new seal.
pub fn seal(master: &MasterKey, pack_id: &str, records: &[Record]) -> Result<Sealed, PackError> {
    seal_inner(master, pack_id, records, &mut |key, ctx, plain| {
        v2::seal_part(key, ctx, plain)
    })
}

type Sealer<'s> = dyn FnMut(&ObjectKey, &Context, &[u8]) -> Result<Vec<u8>, V2Error> + 's;

fn seal_inner(
    master: &MasterKey,
    pack_id: &str,
    records: &[Record],
    seal: &mut Sealer,
) -> Result<Sealed, PackError> {
    if records.is_empty() || records.len() > MAX_RECORDS {
        return Err(PackError::TooLarge);
    }
    if !crate::worker::valid_asset_id(pack_id) {
        return Err(PackError::BadIndex);
    }
    let mut seen = HashSet::new();
    for r in records {
        let ok = matches!(r.role, Role::Micro | Role::Thumbnail)
            && crate::worker::valid_asset_id(r.object_id)
            && seen.insert((r.object_id, r.role as u8));
        if !ok {
            return Err(PackError::BadRecord);
        }
    }
    let ordered = records
        .iter()
        .filter(|r| r.role == Role::Micro)
        .chain(records.iter().filter(|r| r.role == Role::Thumbnail));
    let fits = |n: usize| u32::try_from(n).map_err(|_| PackError::TooLarge);
    let (mut bytes, mut index) = (Vec::new(), Vec::with_capacity(records.len()));
    for r in ordered {
        let sealed = seal(r.key, &record_context(r.object_id, r.role, 0), r.plaintext)?;
        index.push(Entry {
            object_id: r.object_id.to_owned(),
            role: r.role,
            tier: 0,
            offset: fits(bytes.len())?,
            sealed_len: fits(sealed.len())?,
            plain_len: fits(r.plaintext.len())?,
            sealed_sha256: Sha256::digest(&sealed).into(),
        });
        bytes.extend_from_slice(&sealed);
        if bytes.len() as u64 > v2::PART_SIZE {
            return Err(PackError::TooLarge);
        }
    }
    let trailer = seal(
        &pack_key(master, pack_id),
        &index_context(pack_id),
        &encode(&index)?,
    )?;
    bytes.extend_from_slice(&trailer);
    bytes.extend_from_slice(&fits(trailer.len())?.to_be_bytes());
    if bytes.len() as u64 > v2::PART_SIZE {
        return Err(PackError::TooLarge);
    }
    Ok(Sealed {
        entries: B64.encode(&trailer),
        bytes,
        index,
    })
}

/// The index from the pack row's `entries` (what a phone syncs).
pub fn open_entries(
    master: &MasterKey,
    pack_id: &str,
    entries: &str,
) -> Result<Vec<Entry>, PackError> {
    let trailer = B64.decode(entries).map_err(|_| PackError::BadIndex)?;
    open_index(master, pack_id, trailer)
}

/// The index from a whole pack file (a phone rebuilding from Telegram alone):
/// the trailer from its end, and the records ending exactly where it starts.
pub fn open_trailer(
    master: &MasterKey,
    pack_id: &str,
    pack: &[u8],
) -> Result<Vec<Entry>, PackError> {
    let (rest, len) = pack.split_last_chunk::<4>().ok_or(PackError::BadIndex)?;
    let len = usize::try_from(u32::from_be_bytes(*len)).map_err(|_| PackError::BadIndex)?;
    let start = rest.len().checked_sub(len).ok_or(PackError::BadIndex)?;
    let trailer = rest.get(start..).ok_or(PackError::BadIndex)?.to_vec();
    let index = open_index(master, pack_id, trailer)?;
    if index.last().map(|e| e.range().end) != Some(start as u64) {
        return Err(PackError::BadIndex);
    }
    Ok(index)
}

/// One record's picture, from the bytes of its range, under its photo's key.
pub fn open_record(key: &ObjectKey, entry: &Entry, sealed: Vec<u8>) -> Result<Vec<u8>, PackError> {
    if Sha256::digest(&sealed).as_slice() != entry.sealed_sha256 {
        return Err(PackError::BadRecord);
    }
    Ok(v2::open_part(
        key,
        &entry.context(),
        sealed,
        u64::from(entry.plain_len),
    )?)
}

/// HKDF-Expand(HKDF-Extract("dc pack v1", master), "pack" ‖ pack id).
pub fn pack_key(master: &MasterKey, pack_id: &str) -> ObjectKey {
    let prk = v2::hkdf_extract(b"dc pack v1", master.bytes());
    ObjectKey::derived(v2::hkdf_expand32(&prk, &[b"pack", pack_id.as_bytes()]))
}

fn record_context(object_id: &str, role: Role, tier: u8) -> Context<'_> {
    Context {
        object_id,
        role,
        tier,
        part: 0,
        parts: 1,
    }
}

fn index_context(pack_id: &str) -> Context<'_> {
    record_context(pack_id, Role::PackIndex, 0)
}

fn open_index(
    master: &MasterKey,
    pack_id: &str,
    trailer: Vec<u8>,
) -> Result<Vec<Entry>, PackError> {
    let len = v2::plain_len_of(trailer.len() as u64).ok_or(PackError::BadIndex)?;
    let plain = v2::open_part(
        &pack_key(master, pack_id),
        &index_context(pack_id),
        trailer,
        len,
    )?;
    decode(&plain)
}

fn encode(index: &[Entry]) -> Result<Vec<u8>, PackError> {
    let mut out = Vec::with_capacity(8 + index.len() * 90);
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(
        &u32::try_from(index.len())
            .map_err(|_| PackError::TooLarge)?
            .to_be_bytes(),
    );
    for e in index {
        let id = e.object_id.as_bytes();
        out.extend_from_slice(
            &u16::try_from(id.len())
                .map_err(|_| PackError::BadRecord)?
                .to_be_bytes(),
        );
        out.extend_from_slice(id);
        out.push(e.role as u8);
        out.push(e.tier);
        out.extend_from_slice(&e.offset.to_be_bytes());
        out.extend_from_slice(&e.sealed_len.to_be_bytes());
        out.extend_from_slice(&e.plain_len.to_be_bytes());
        out.extend_from_slice(&e.sealed_sha256);
    }
    Ok(out)
}

/// The index, read strictly: contiguous records from byte 0, each exactly the
/// size its plaintext seals to, no record twice, nothing after the last entry.
fn decode(mut plain: &[u8]) -> Result<Vec<Entry>, PackError> {
    fn take<'a>(rest: &mut &'a [u8], n: usize) -> Result<&'a [u8], PackError> {
        let (head, tail) = rest.split_at_checked(n).ok_or(PackError::BadIndex)?;
        *rest = tail;
        Ok(head)
    }
    fn u32_of(rest: &mut &[u8]) -> Result<u32, PackError> {
        Ok(u32::from_be_bytes(
            take(rest, 4)?.try_into().map_err(|_| PackError::BadIndex)?,
        ))
    }
    if take(&mut plain, 4)? != MAGIC {
        return Err(PackError::BadIndex);
    }
    let count = usize::try_from(u32_of(&mut plain)?).map_err(|_| PackError::BadIndex)?;
    if count == 0 || count > MAX_RECORDS {
        return Err(PackError::BadIndex);
    }
    let (mut out, mut seen, mut next) = (Vec::with_capacity(count), HashSet::new(), 0u64);
    for _ in 0..count {
        let id_len = u16::from_be_bytes(
            take(&mut plain, 2)?
                .try_into()
                .map_err(|_| PackError::BadIndex)?,
        );
        let id = std::str::from_utf8(take(&mut plain, usize::from(id_len))?)
            .ok()
            .filter(|id| crate::worker::valid_asset_id(id))
            .ok_or(PackError::BadIndex)?;
        let role = match take(&mut plain, 1)? {
            [3] => Role::Thumbnail,
            [4] => Role::Micro,
            _ => return Err(PackError::BadIndex),
        };
        let tier = *take(&mut plain, 1)?.first().ok_or(PackError::BadIndex)?;
        let (offset, sealed_len, plain_len) = (
            u32_of(&mut plain)?,
            u32_of(&mut plain)?,
            u32_of(&mut plain)?,
        );
        let sealed_sha256: [u8; 32] = take(&mut plain, 32)?
            .try_into()
            .map_err(|_| PackError::BadIndex)?;
        if u64::from(offset) != next
            || v2::sealed_len(u64::from(plain_len)) != Some(u64::from(sealed_len))
            || !seen.insert((id.to_owned(), role as u8))
        {
            return Err(PackError::BadIndex);
        }
        next += u64::from(sealed_len);
        if next > v2::PART_SIZE {
            return Err(PackError::BadIndex);
        }
        out.push(Entry {
            object_id: id.to_owned(),
            role,
            tier,
            offset,
            sealed_len,
            plain_len,
            sealed_sha256,
        });
    }
    if !plain.is_empty() {
        return Err(PackError::BadIndex);
    }
    Ok(out)
}

/// For the fuzz targets: the index parser alone.
#[cfg(fuzzing)]
pub fn decode_for_fuzzing(plain: &[u8]) -> bool {
    decode(plain).is_ok()
}

#[cfg(test)]
#[allow(clippy::cast_possible_truncation, clippy::type_complexity)] // fixture sizes are small
mod tests {
    use super::*;
    use crate::format::Features;
    use serde_json::{Value, json};

    const PACK_ID: &str = "00000000-0000-4000-8000-00000000ac01";

    fn photo(n: u8) -> String {
        format!("00000000-0000-4000-8000-0000000000{n:02x}")
    }

    fn picture(len: usize, seed: u8) -> Vec<u8> {
        (0..len)
            .map(|i| ((i * 31 + usize::from(seed)) % 251) as u8)
            .collect()
    }

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }

    /// A batch of three photos: micros, thumbnails, one thumbnail over a block.
    fn batch() -> (Vec<String>, Vec<ObjectKey>, Vec<(usize, Role, Vec<u8>)>) {
        let ids: Vec<String> = (1..=3).map(photo).collect();
        let keys: Vec<ObjectKey> = (1..=3)
            .map(|n| ObjectKey::from_raw([n * 0x11; 32]))
            .collect();
        // the writer's order: a thumbnail first, to show the micros still go first
        let pictures = vec![
            (0, Role::Thumbnail, picture(12_500, 1)),
            (0, Role::Micro, picture(1_500, 2)),
            (1, Role::Micro, picture(1_400, 3)),
            (1, Role::Thumbnail, picture(70_000, 4)),
            (2, Role::Micro, picture(0, 5)),
            (2, Role::Thumbnail, picture(9_000, 6)),
        ];
        (ids, keys, pictures)
    }

    fn records<'a>(
        ids: &'a [String],
        keys: &'a [ObjectKey],
        pictures: &'a [(usize, Role, Vec<u8>)],
    ) -> Vec<Record<'a>> {
        pictures
            .iter()
            .map(|(n, role, plain)| Record {
                object_id: &ids[*n],
                role: *role,
                key: &keys[*n],
                plaintext: plain,
            })
            .collect()
    }

    /// Fixed salts and prefixes, one per seal in order, so the bytes are frozen.
    fn sealed_fixed(master: &MasterKey, records: &[Record]) -> Sealed {
        let mut n = 0u8;
        seal_inner(master, PACK_ID, records, &mut |key, ctx, plain| {
            n += 1;
            v2::seal_with(
                key,
                ctx,
                plain,
                Features::default(),
                &[n; 32],
                &[n ^ 0xa5; 7],
            )
        })
        .unwrap()
    }

    #[test]
    fn a_pack_reads_back_from_its_row_and_from_its_file() {
        let master = MasterKey::from_raw([0x55; 32]);
        let (ids, keys, pictures) = batch();
        let sealed = seal(&master, PACK_ID, &records(&ids, &keys, &pictures)).unwrap();
        let roles: Vec<Role> = sealed.index.iter().map(|e| e.role).collect();
        assert_eq!(roles[..3], [Role::Micro; 3], "micros first");
        assert_eq!(
            open_entries(&master, PACK_ID, &sealed.entries).unwrap(),
            sealed.index
        );
        assert_eq!(
            open_trailer(&master, PACK_ID, &sealed.bytes).unwrap(),
            sealed.index
        );
        for e in &sealed.index {
            let n = ids.iter().position(|id| *id == e.object_id).unwrap();
            let range = e.range();
            let plain = open_record(
                &keys[n],
                e,
                sealed.bytes[range.start as usize..range.end as usize].to_vec(),
            )
            .unwrap();
            let want = &pictures
                .iter()
                .find(|(m, role, _)| *m == n && *role == e.role)
                .unwrap()
                .2;
            assert_eq!(&plain, want);
        }
    }

    #[test]
    fn a_pack_opens_only_with_its_master_its_id_and_each_photos_own_key() {
        let master = MasterKey::from_raw([0x55; 32]);
        let (ids, keys, pictures) = batch();
        let sealed = seal(&master, PACK_ID, &records(&ids, &keys, &pictures)).unwrap();
        let other = MasterKey::from_raw([0x56; 32]);
        assert!(open_entries(&other, PACK_ID, &sealed.entries).is_err());
        assert!(
            open_entries(
                &master,
                "00000000-0000-4000-8000-00000000ac02",
                &sealed.entries
            )
            .is_err()
        );
        // a record read with a neighbour's key, or claimed for another photo, fails
        let e = &sealed.index[0];
        let bytes = sealed.bytes[e.range().start as usize..e.range().end as usize].to_vec();
        let n = ids.iter().position(|id| *id == e.object_id).unwrap();
        assert!(open_record(&keys[(n + 1) % 3], e, bytes.clone()).is_err());
        let moved = Entry {
            object_id: ids[(n + 1) % 3].clone(),
            ..e.clone()
        };
        assert!(open_record(&keys[n], &moved, bytes.clone()).is_err());
        let wrong_hash = Entry {
            sealed_sha256: [0; 32],
            ..e.clone()
        };
        assert_eq!(
            open_record(&keys[n], &wrong_hash, bytes),
            Err(PackError::BadRecord)
        );
    }

    #[test]
    fn a_broken_pack_or_index_is_refused() {
        let master = MasterKey::from_raw([0x55; 32]);
        let (ids, keys, pictures) = batch();
        let sealed = seal(&master, PACK_ID, &records(&ids, &keys, &pictures)).unwrap();
        // a byte cut from the records, the length, or the trailer
        let mut short = sealed.bytes.clone();
        short.remove(10);
        assert!(open_trailer(&master, PACK_ID, &short).is_err());
        assert!(open_trailer(&master, PACK_ID, &sealed.bytes[..3]).is_err());
        assert!(open_trailer(&master, PACK_ID, &sealed.bytes[1..]).is_err());
        assert!(open_entries(&master, PACK_ID, &sealed.entries[1..]).is_err());
        assert!(open_entries(&master, PACK_ID, "not base64!").is_err());
        // a well-sealed index that does not add up
        let plain = encode(&sealed.index).unwrap();
        assert!(decode(&plain).is_ok());
        let mut gap = sealed.index.clone();
        gap[1].offset += 1;
        let mut twice = sealed.index.clone();
        twice[1] = Entry {
            offset: twice[1].offset,
            ..twice[0].clone()
        };
        let mut long = sealed.index.clone();
        long[0].sealed_len += 16;
        let mut trailing = plain.clone();
        trailing.push(0);
        for bad in [
            encode(&gap).unwrap(),
            encode(&twice).unwrap(),
            encode(&long).unwrap(),
            trailing,
            b"DCP1\0\0\0\0".to_vec(),
        ] {
            assert_eq!(decode(&bad), Err(PackError::BadIndex));
        }
        // what a writer is refused
        let key = ObjectKey::from_raw([1; 32]);
        let one = |id, role| Record {
            object_id: id,
            role,
            key: &key,
            plaintext: b"x",
        };
        let id = photo(1);
        assert_eq!(seal(&master, PACK_ID, &[]).err(), Some(PackError::TooLarge));
        assert_eq!(
            seal(&master, "Pack/1", &[one(&id, Role::Micro)]).err(),
            Some(PackError::BadIndex)
        );
        assert_eq!(
            seal(&master, PACK_ID, &[one(&id, Role::Preview)]).err(),
            Some(PackError::BadRecord)
        );
        assert_eq!(
            seal(
                &master,
                PACK_ID,
                &[one(&id, Role::Micro), one(&id, Role::Micro)]
            )
            .err(),
            Some(PackError::BadRecord)
        );
    }

    #[test]
    fn a_trailer_length_is_one_a_part_can_have() {
        for len in [
            0u64,
            1,
            65_535,
            65_536,
            65_537,
            131_072,
            131_073,
            v2::PART_SIZE,
        ] {
            assert_eq!(
                v2::plain_len_of(v2::sealed_len(len).unwrap()),
                Some(len),
                "{len}"
            );
        }
        // one byte past a full block: two blocks need 16 bytes more than that
        let full = v2::sealed_len(65_536).unwrap();
        for sealed in [0, 88, 89, 104, full + 1, full + 16] {
            assert_eq!(v2::plain_len_of(sealed), None, "{sealed}");
        }
    }

    fn vectors() -> Value {
        let master = MasterKey::from_raw([0x55; 32]);
        let (ids, keys, pictures) = batch();
        let sealed = sealed_fixed(&master, &records(&ids, &keys, &pictures));
        let index: Vec<Value> = sealed
            .index
            .iter()
            .map(|e| {
                json!({"objectId": e.object_id, "role": e.role as u8, "tier": e.tier, "offset": e.offset,
                       "sealedLen": e.sealed_len, "plainLen": e.plain_len, "sealedSha256Hex": hex(&e.sealed_sha256)})
            })
            .collect();
        json!({
            "about": "K5b.1 thumbnail packs: records under each photo's key, the index sealed under \
                      HKDF(master, pack id); written once, append-only. Pictures are \
                      (i * 31 + seed) % 251 for i in 0..length; salts are [n; 32] and prefixes [n ^ 0xa5; 7] \
                      for the n-th seal (records in pack order, then the index).",
            "masterKeyHex": hex(master.bytes()),
            "packId": PACK_ID,
            "packKeyHex": hex(pack_key(&master, PACK_ID).bytes()),
            "photos": ids.iter().zip(&keys).map(|(id, k)| json!({"id": id, "objectKeyHex": hex(k.bytes())})).collect::<Vec<_>>(),
            "pictures": pictures.iter().enumerate().map(|(i, (n, role, plain))| json!({"photo": n, "role": *role as u8,
                "length": plain.len(), "seed": i + 1})).collect::<Vec<_>>(),
            "index": index,
            "entries": sealed.entries,
            "packSha256Hex": hex(&Sha256::digest(&sealed.bytes)),
            "packB64": base64::engine::general_purpose::STANDARD.encode(&sealed.bytes),
        })
    }

    fn path() -> std::path::PathBuf {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../compat/pack-vectors.json")
    }

    #[test]
    #[ignore = "writes compat/pack-vectors.json once; fixtures are never rewritten"]
    fn write_pack_vectors() {
        assert!(
            !path().exists(),
            "pack-vectors.json exists: fixtures are append-only"
        );
        std::fs::write(
            path(),
            serde_json::to_string_pretty(&vectors()).unwrap() + "\n",
        )
        .unwrap();
    }

    #[test]
    fn the_committed_pack_vectors_are_read_and_reproduced() {
        let committed: Value =
            serde_json::from_str(&std::fs::read_to_string(path()).unwrap()).unwrap();
        assert_eq!(
            committed,
            vectors(),
            "this build packs differently from the frozen format"
        );
        // and read back from the committed bytes themselves
        let master = MasterKey::from_raw([0x55; 32]);
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(committed["packB64"].as_str().unwrap())
            .unwrap();
        let index = open_trailer(&master, PACK_ID, &bytes).unwrap();
        assert_eq!(
            index,
            open_entries(&master, PACK_ID, committed["entries"].as_str().unwrap()).unwrap()
        );
        let (ids, keys, pictures) = batch();
        for e in &index {
            let n = ids.iter().position(|id| *id == e.object_id).unwrap();
            let plain = open_record(
                &keys[n],
                e,
                bytes[e.range().start as usize..e.range().end as usize].to_vec(),
            )
            .unwrap();
            assert_eq!(
                plain,
                pictures
                    .iter()
                    .find(|(m, role, _)| *m == n && *role == e.role)
                    .unwrap()
                    .2
            );
        }
    }
}
