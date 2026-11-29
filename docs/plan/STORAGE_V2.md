# Storage format v2 — streaming, checked blocks and thumbnail packs

**Status: research done on the Mac (R-1, R-2, R-3 input, R-4, R-6, R-7 —
RESEARCH §16); proposed decisions in §10 await the operator and Linux (R-5).
Nothing is built.** Started
2026-11-30 from the operator's direction (SPEC D32): *"implement this fully to
the whole uploads, photos and everything"*, *"research combining with the album
findings … pack it all together and upload as albums … but what if the user only
uploads one photo manually, it must work either way"*, *"do a big research and
finalize the core, then build the animation stuff"*.

It changes what **every** client writes and reads, so it is designed **with the
Linux machine** and lands in the worker contract v2
([CONTRACT_V2.md](CONTRACT_V2.md) §7) before anyone builds it. Order of work:
§9.

## 0. The goal — the operator, 2026-11-30 (verbatim intent, the bar every decision is judged by)

> "The expected final result is a product with **blazing fast opening rate**,
> being able to **play the videos, any part, blazing fast**, opening and
> handling **big thumbnails**, and opening and managing **over 50k+ photos
> without hitting any limit or any struggles** — making the core **as fast as
> possible and as intelligent as possible**."

> "We need **one big and the most perfect core** that we will build our whole
> ecosystem around. We **cannot afford to change it with every feature
> update**; we build our apps around that core."

> "At night when the phone is connected to charge, it does work like merging
> the thumbnails and optimization work — it sees the whole library and handles
> automation … the best and most perfect core algorithm possible, capable of
> **rebuilding and optimizing itself for the whole ecosystem**."

> "Each context should be recorded in the docs — each understanding, each
> finding. We can't lose any context."

> "Let's do a big research, then a big plan, and build around that plan. I
> need the most perfect possible core ever." (2026-11-30)

> "We also have to do something for detecting faces and creating memories —
> maybe a small AI model, optional, inside the app — or asking for an API
> key, or downloading a mini model to do all that. Is this second-level
> research? After the apps we may add these features. And also the search."
> (2026-11-30)

**Second level — after the apps, but the core reserves room for it now**, so
adding it never means changing the core:
1. **Derived data.** Faces and face groups, image embeddings for search,
   memories and tags get an encrypted, versioned place in the core's index.
   They are synced through the worker to the other devices (the operator's
   earlier idea: computed on the phone at night, then shared with the web and
   Android), and stay end-to-end encrypted.
2. **A job slot in the overnight engine**, for on-device analysis while
   locked and charging, in resumable steps.
3. **A search index in the core:** text (dates, places, file names, text in
   photos) and similarity search over embeddings.

**To research later (its own track):**
- on-device models: Apple's MobileCLIP (search by description), Apple Vision
  and Google ML Kit (faces), and what Immich does on its server;
- a downloadable mini model vs one built into the app;
- "bring your own API key": a cloud model would send photos off the phone,
  so it could only be an opt-in setting, clearly explained.

**The way of working that follows:**
1. The deep research (six tracks, §0 below).
2. **One core plan** written from it: the core's charter, architecture,
   formats, algorithms, the tests that prove it, and the build order.
   Approved by the operator and agreed with Linux where the worker or the
   websites are touched.
3. The build, task by task through the four gates, around that plan. The
   apps' feel (D33, D34) comes after the core.

**Targets, as numbers** (the Mac's restatement, to be tested against):

| Target | Pass when |
|---|---|
| Opening | the grid shows from the phone's own index at once (well under 1 s), never waiting for the network |
| Thumbnails | a full screen in ~1 s cold and instant warm, at every zoom level including the densest |
| Video, any part | first frame ~1 s; a seek anywhere plays in ~1 s; any file size |
| 50,000+ items | browsing, zooming and syncing never hit Telegram's or Cloudflare's limits and do not slow down as the library grows |
| Intelligent core | it lays out and tidies its own storage overnight (packs, conversions, checks) and decides what to load first, without the user |
| One stable core | apps and features build on a fixed core (format, index, crypto, scheduler, maintenance) with versioned extension rules, not by changing it |

**Arithmetic at 50,000 photos** (from RESEARCH §16's measurements):
- One thumbnail per Telegram file at ~60 reads a second is ~14 minutes for
  the whole library.
- Packs at ~13 KB each make ~650 MB, about 35 files.
- A ~1 KB micro tier for the densest zoom is ~50 MB, about 3 files, a few
  seconds.

**Research in progress (2026-11-30):** six sourced research tracks.
1. Packed storage and compaction (Haystack/f4, restic, Kopia, git, LSM).
2. Thumbnail tiers and dense grids (Apple, Google, Immich).
3. Overnight phone maintenance (iOS BackgroundTasks, Android WorkManager).
4. Multi-device coordination, crash safety and Telegram's exact rules.
5. Streaming encryption and video layout.
6. Long-lived shared-core design.

**All six tracks finished 2026-11-30:**
- **Public** in `docs/research/2026-11-30-self-optimizing-storage/`:
  overnight phone maintenance, thumbnail tiers and dense grids, long-lived
  core design.
- **Held privately** until the operator decides, because they touch security
  properties of storage and deletion: packed storage and compaction,
  coordination and Telegram's rules, streaming encryption and video.
- The combined report is done (held with the private material).
- **The plan built from it is [CORE_PLAN.md](CORE_PLAN.md),** which
  supersedes §10's P1–P6.
§10's proposals P1–P6 are **not approved**: the operator asked for this
deeper research first.

---

## 1. Why — what is slow or fragile today (measured)

Test account, 2026-11-29/30. Every number is in
[`docs/mobile/RESEARCH.md`](../mobile/RESEARCH.md) §15 and
[`plans/I5-media-from-core.md`](../mobile/plans/I5-media-from-core.md).

| What | Through the worker (today) | Straight from Telegram through the core (today's format) |
|---|---|---|
| A video's first bytes | 1.3–2.1 s **per request**; a player sends several | **10.9 s** — a whole encrypted 19 MB part must arrive first |
| 60 grid thumbnails | 6.7 s (8 at a time) | 4.2 s (24 at a time) |
| A preview opened | — | 1.8 s |

- **The video wait is the format, not the network.** A stored part is
  `[12-byte IV][ciphertext][16-byte GCM tag]` over up to 19 MiB
  ([SPEC](../mobile/SPEC.md) §4.2, `core/dc-core/src/crypto.rs`).
  - Decrypting a byte range is possible (GCM is counter mode inside), but
    *checking* it is not: the tag covers the whole part.
  - So a client either waits for all 19 MB, or plays bytes nobody has checked.
  - P1 1.9 already saw this ("a video's first bytes took 9.2 s cold … only a
    smaller first part would change that, a format change on both sides").
- **The worker's byte path is the fragile one.** For every request it
  downloads and decrypts a whole part inside a free-plan worker's memory and
  CPU limits. That caused the 1102/502/503 errors in June 2026, and the website
  has read bytes straight from Telegram since then. Seeking and long videos
  multiply the work.
- **Telegram serves byte ranges** (measured 2026-11-30):
  - `Range: bytes=0-1048575` on a 19 MB part returns `206`, first byte
    0.53 s, total 1.09 s;
  - the whole part took 6.0 s;
  - four parallel ranges took 5.4 s (the link was the limit, not Telegram).
- **A grid thumbnail costs** one worker call (its manifest) plus one Telegram
  download, and that is per tile.
  - About 0.5 s to the first byte, whatever the size.
  - Reads are capped at 60 a second (P1 1.9).
  - A 2,123-item library is 2,123 downloads.
- **Albums count as one send** (P1 1.9, RESEARCH §14): up to 10 files and
  ~45 MB per `sendMediaGroup`. Sends are paced at 1 per 3.5 s (~17 a minute
  per channel).

## 2. What other systems do (sources)

- **STREAM** (Hoang, Reyhanitabar, Rogaway, Vizár, 2015: "Online
  Authenticated-Encryption and its Nonce-Reuse Misuse-Resistance") is the
  standard way to encrypt a stream so each piece can be checked on arrival:
  - split the plaintext into fixed-size segments, each sealed with the AEAD;
  - the nonce carries the segment's counter and a last-segment flag, so
    reordering, dropping or truncating segments fails the check.
- **age** ([spec](https://github.com/C2SP/C2SP/blob/main/age.md),
  [Go source](https://sources.debian.org/src/age/1.3.1-3/internal/stream/stream.go),
  [why](https://words.filippo.io/age-authentication/)) uses STREAM with
  **64 KiB** chunks and ChaCha20-Poly1305:
  - the nonce is an 11-byte big-endian counter plus 1 byte for "last chunk";
  - the last chunk may be short, never empty (unless the file is).
- **Google Tink**'s streaming AEAD
  ([guide](https://developers.google.com/tink/encrypt-large-files-or-data-streams))
  uses **AES-GCM-HKDF**, which matters because our key is AES-256 and is
  **one key for a whole library**. Each file gets a random salt, and HKDF
  derives that file's own key from it, so segment counters can never repeat
  a (key, nonce) pair across files.
- **Telegram Bot API** (getFile):
  - bots download files of up to 20 MB;
  - `file_path` links stay valid for at least an hour (then getFile again);
  - mirrors: [bump.sh](https://bump.sh/joscha-goetzer/doc/botapi/operation/operation-post-getfile).
  - Range support is measured above, not documented.

## 3. Format v2 — every encrypted file in checked blocks

**Direction approved by the operator (D32); the numbers below are the draft.**

- A **file** (a part, a thumbnail, a preview, a pack — anything we encrypt) is:
  ```
  header: magic "DC2" | version 1 | salt (16 bytes) | nonce prefix (7 bytes) | block size code
  then:   block 0 | block 1 | … | last block      (each = ciphertext + 16-byte tag)
  ```
- **Key:** `file_key = HKDF-SHA256(library_key, salt, "dc2 block")` (Tink's
  construction). The library key stays the PBKDF2 key of today; nothing about
  passwords changes.
- **Nonce per block:** `nonce prefix (7) | block index (4, big-endian) |
  last flag (1)` — 12 bytes, as AES-GCM wants. Up to 2³² blocks a file.
- **Block size:**
  - draft **64 KiB**, as age uses;
  - overhead 16 bytes a block (0.024 %);
  - small enough that the first frame waits for one block;
  - big enough that a whole-part download is one request.
  - To measure in R-1 (§8): 64 KiB vs 256 KiB vs 1 MiB on the phone (decrypt
    cost, request count when seeking).
- **Small files are one block.** A thumbnail is the same format with one
  block, so "everything uses v2" costs nothing.
- **Parts stay ≤ 19 MiB of plaintext** (the 20 MB bot download cap), so the
  number of Telegram messages does not change. The blocks are inside the
  part.
- **How a client reads a range:**
  - it maps plaintext offsets → (part, block) → ciphertext byte range;
  - it asks Telegram for that range (one request);
  - it checks and decrypts each block as it lands, and hands it on at once.
  - Normal playback is still one continuous request per part. Extra requests
    only happen on a seek.
- **Video at upload** (the phone, I9): move the `moov` box to the front
  (`AVAssetExportSession` passthrough with `shouldOptimizeForNetworkUse`, no
  re-encode), so the first blocks are enough to start.
- **Versioned:** the manifest says `encryptionVersion: 2`. Every reader
  keeps reading v1 forever (old files), and only writers switch.

### What v2 makes faster

| | Faster? | Why |
|---|---|---|
| Video | **yes** | first frame after the first block(s) (~1 s on the measured link); seek fetches only the blocks needed; any size |
| Large originals, Drive files | **yes** | checked while streaming: small memory on phones and in the web's service worker; a broken download resumes at a block, not a 19 MB part |
| **Drive on the web** (operator) | **yes** | a PDF or any file opens by the parts it needs (pdf.js reads ranges) instead of waiting for the whole file |
| One thumbnail or preview | no — not alone | it is one block either way; its time is Telegram's ~0.5 s first byte |
| The grid | **yes, through packs (§4)** | v2's blocks are what make packs possible |

## 4. Thumbnail packs — many small pictures in one Telegram file

**To research (R-3), not decided.** Operator: *"pack it all together and upload
as albums and even add the thumbnails together … but what if the user only
uploads 1 photo manually too, so it must work either way."*

- **Idea:** a pack is one v2 file holding many thumbnails, each its own block
  run, with an index (asset id → offset, length) in the worker's rows. One
  Range request fetches one thumbnail, a screen's worth, or the whole pack.
- **Why it matters:**
  - 2,123 thumbnails at ~15–20 KB is ~35–40 MB: **2–3 Telegram files instead
    of 2,123**;
  - the densest zoom level fills from one or two requests, the way Apple's
    thumbnail tables feel;
  - far fewer reads against Telegram's limit.
- **Writing packs — both ways the operator named:**
  - **Batches** (automatic backup, many photos): the batch's originals go up
    as albums (D24, up to 10 a send). Its thumbnails go into **one pack file**,
    sent in the same album or as its own document.
  - **A single manual upload:** a pack of one, which is simply today's one
    thumbnail file in v2. Optionally merged into a bigger pack later, when the
    phone is idle (the night job the operator described for AI work).
  - Either way the asset row says where its thumbnail is: `{packId, offset,
    length}` or a plain `thumbId`. Readers handle both.
- **Open questions (R-3):**
  1. **Deletes:** a deleted photo leaves a hole. Holes are cheap (~20 KB).
     Repack when a pack is mostly holes?
  2. **Edits:** a new thumbnail goes to a new pack (or a single), and the row
     points there.
  3. **Previews too?** They are ~300 KB, and the viewer wants a neighbour or
     two. Packing a batch's previews may help prefetch; it may not be worth
     it. Measure.
  4. **Range limits:** how many ranges a second Telegram serves on one file;
     whether a 200 KB range costs the same 0.5 s first byte.
  5. **Website:** the service worker reads packs the same way (ranges +
     WebCrypto per block).
  6. **The worker's D1 budget:** pack ids per row; one pack row per pack.

## 5. Old files (v1) — the operator chose: re-encrypt in the background (c)

- Readers keep v1 forever. A v1 video plays from the worker until it is
  converted (2026-11-30: the app keeps video on the worker for now).
- **Conversion job** (the core, on the phone):
  - download a v1 part, check it whole, re-encrypt it as v2;
  - upload it (albums), switch the row to the new file ids (one worker call),
    and delete the old messages once Telegram confirms (as R3 deletes do).
- **It costs sends:** one per part, paced at 17 a minute. So it runs on
  Wi-Fi, charging and idle only — the same rules as the night jobs — newest
  first, videos first (they gain the most), resumable through the core's
  journal.
- Thumbnails of old photos can be packed by the same job.
- The website could run the same conversion; decide with Linux.

## 6. What it touches — every product

| Product | Reads | Writes | Notes |
|---|---|---|---|
| Rust core (iPhone, Android, later the Drive apps; the websites as wasm, D25) | v1 + v2, ranges per block, packs | v2, packs, faststart video | the read path (`reader`, `chunk_plan`, `crypto`, `media_server`) and the uploader change; scheduler, caches, session, worker client stay |
| Photos website (service worker) | v1 + v2 | v2 (its uploader) | WebCrypto per block; or the engine as wasm (D25) |
| Drive website and apps | v1 + v2 | v2 | page-by-page opening (§3) |
| Worker | v1 for its byte routes (old files) | — | rows carry `encryptionVersion`, pack fields; byte routes can stop for v2 files (the core and the service worker read Telegram) |

**It is not a rewrite of the core:** its structure stays. It adds the v2 codec
next to v1 and teaches the read and upload paths to use it.

## 7. Security notes (for the Gate 3 review of the design)

- Every byte a player or viewer gets is checked first (per block). No
  "play before check".
- Per-file key through HKDF and a random salt, so there is no nonce reuse
  under the one library key. The last-block flag stops truncation.
- Range answers from Telegram are untrusted. A block that fails its check is
  an error, never shown, and its cached part is dropped.
- Packs: the index lives in the worker's rows (authenticated as today). A
  wrong offset fails the block check, so it cannot show another user's
  picture (keys differ anyway).
- Nothing in v2 is readable by the worker unless it holds the key, which it
  does today only for "server" encryption mode. That stays as is.

## 8. Research before deciding (R-tasks)

| # | Question | How |
|---|---|---|
| R-1 | Block size: 64 KiB / 256 KiB / 1 MiB — decrypt cost on the phone, first-frame time, seek requests | a `dc-cli bench` + an iPhone run |
| R-2 | Telegram ranges: ranges a second on one file, first-byte time vs range size, behaviour past the 1-hour link | `dc-cli bench ranges` on the test account |
| R-3 | Thumbnail packs (§4): write paths (batch, single, merge), deletes, edits, previews too or not | design + a prototype pack read in `dc-cli` |
| R-4 | Faststart on the phone for every video format the iPhone records (HEVC, Dolby Vision, ProRes) | an iPhone run |
| R-5 | The website: WebCrypto speed per block, service-worker memory | Linux |
| R-6 | Conversion job: sends a day it may use without hurting new backups | from D24's pacing |
| R-7 | Album + pack sending: does a pack ride in the same `sendMediaGroup` as the originals (document albums: same type only) | `dc-cli bench albums` variant |

## 9. Order of work (operator, 2026-11-30: "finalize the core, then the animations")

1. **This research** (R-1…R-7) and the design agreed with Linux. Write
   CONTRACT_V2 §7, and record the outcome as SPEC decisions.
2. **I6 — the timeline from the core's index.** Biggest grid win with no
   format change: no worker call per thumbnail (file ids are in the index).
   Bootstraps from today's timeline routes (ENGINE Q2).
3. **Format v2 in the core** (codec + read path + uploader), proven by the
   differential harnesses (ENGINE §10, H1/H2/H4 extended to v2), then the
   website (Linux), then the conversion job.
4. **Packs** once R-3 is decided.
5. **Then the app's feel:** the Apple-style pinch (D34) and Imora's viewer
   transition (D33), on a core that serves everything fast.

## 10. Proposed decisions (2026-11-30, from RESEARCH §16) — for the operator, then Linux

Each becomes a SPEC decision (D36…) once approved. Nothing is built before.

| # | Proposal | Evidence |
|---|---|---|
| P1 | **Block format:** STREAM over AES-256-GCM. Header `"DC2" \| version \| 16-byte salt \| 7-byte nonce prefix \| block-size code`. Per-file key `HKDF-SHA256(library key, salt, "dc2 block")`. **64 KiB** blocks with nonce `prefix(7) \| index(4, big-endian) \| last(1)`. | R-1: 64 KiB decrypts at 2.9 GB/s (23 µs a block), ~1,000× the network. Same construction as age and Tink. |
| P2 | **Reading:** one continuous request per part, checked and handed on block by block. A seek is one new range request. Several ranges may run at once within the scheduler's limits. **Never** block-by-block requests in sequence. | R-2: first byte ~0.6 s whatever the size; 40 ranges at once in 1.0 s; 20 one after another took 16 s. |
| P3 | **Video:** new uploads move `moov` to the front (passthrough, no re-encode). Old videos: the reader fetches the head and the tail in parallel. The conversion job (P5) also moves `moov`. | R-4: every sampled video has `moov` at the end. |
| P4 | **Thumbnail packs:** a pack is a sequence of separately sealed *records* (one thumbnail each). Each record's nonce carries its index, so a wrong offset fails the check. The row holds `{packFileId, index, offset, length}`. **One pack per upload batch, sent in the batch's album** (no extra send). A single upload is a pack of one. An idle job may merge small packs. Deletes leave holes; repack when more than half is holes. An edited thumbnail goes into a new pack of one. **Previews are not packed** for now. | R-3 sizes: 12.5 KB median, the whole library 28 MB = 2 files; a screen ≈ one 400 KB range ≈ 1 s. R-7: documents share albums. Previews are 1.1 MB median and opened one at a time. |
| P5 | **Conversion of old files:** the core, newest first, videos first. It runs only on Wi-Fi, charging, idle, and with the backup queue empty. Re-encrypt as v2, move `moov`, pack old thumbnails, swap the row's file ids, then delete the old messages once Telegram confirms. Resumable through the journal. | R-6: uplink-bound; one row update per asset. |
| P6 | **Compatibility:** v1 is read forever by the core, the website and the worker. The worker's byte routes serve only v1. Writers switch to v2 together (core and website), at a date agreed with Linux. | Old files and old app versions keep working. |

**Still open:**
- **R-5:** the website's WebCrypto per block (Linux).
- **The exact contract fields:** CONTRACT_V2 §7.
- **Whether the website's uploader switches at the same time.**
