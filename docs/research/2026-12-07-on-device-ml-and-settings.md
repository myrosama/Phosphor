# On-device ML (how Ente does it) and what photo apps put in Settings (Mac, 2026-12-07)

The operator asked:
- *"check the ente's source codes and analyze how they handle face detecting and ml features on phone that we will
  add to our app later"*
- *"learn the immich app and other photo apps and check which features they have on the settings menu"*

**Sources.**
- **Ente:** read in its code at `ente-io/ente` `9ebfeb4` (2026-12-07):
  - `rust/crates/ml` (about 21,700 lines);
  - `mobile/apps/photos/lib/services/machine_learning` (about 8,000 lines of Dart);
  - `rust/bindings/frb/photos`.

  Ente is **AGPL-3.0**. This note describes the design; no code is copied, and none may be copied into our apps
  without settling the licence first (our iPhone app is GPL-3.0 through HomeRoll).
- **Immich mobile, Google Photos and Apple Photos:** from what those apps show. Their code was not read for this
  note (Immich's mobile app was removed from our tree in D26).

Earlier Ente note: `2026-12-01-ente.md` (keys, storage, Rust workspace).

## Ente: on-device ML

### Shape

- **All of it is one Rust crate, `ente-ml`,** used from Flutter through flutter_rust_bridge
  (`bindings/frb/photos/src/api/ml_indexing_api.rs`). Dart only schedules and stores.
- **That is our shape too:** a Rust core with thin Swift (and later Kotlin) apps. Their split fits our core as it
  is.
- **Runtime:** ONNX Runtime through the `ort` crate. On iOS it uses the **Core ML execution provider**, so the
  Neural Engine or GPU runs the models.
- **Image work:** `image`, `fast_image_resize` (with rayon), `imageproc`, and `nalgebra` for the alignment
  maths.
- **Models are downloaded,** not shipped in the app (`ml_model_download_service.dart`):
  - `face-detection`, `face-embedding`;
  - `clip-image`, `clip-text`;
  - six pet models: face and body detection, and embeddings for dogs and cats.

  The text model loads on its own, only when someone searches.

### Faces (`rust/crates/ml/src/face/`)

1. **Detect:** a YOLO-style detector returns a box, a score and 5 landmarks per face (eyes, nose, mouth
   corners).
   - Non-maximum suppression at IoU 0.4.
   - Faces under score 0.5 are dropped (`detect.rs`).
2. **Align:** a similarity transform (Umeyama, through an SVD) maps the 5 landmarks onto the standard
   ArcFace-style template on a 112 × 112 crop (`align.rs`).
3. **Reject blur:** the Laplacian variance of the aligned face is measured, and anything under 10 is treated as
   blurred (`LAPLACIAN_HARD_THRESHOLD`).
4. **Embed:** a MobileFaceNet embedding of the aligned crop (inputs scaled by 1/127.5; `embed.rs`).
5. **Quality bands** in the app (`face_filtering_constants.dart`):
   - detection ≥ 0.5;
   - shown ≥ 0.75;
   - "quality" ≥ 0.80;
   - "high quality" ≥ 0.90.

   People in search need clusters of at least 10 faces.
6. **Cluster:** by cosine distance, recommended threshold **0.24** (adjustable and saved per user;
   `face_clustering_service.dart`). Running cluster averages and face distances are kept, so a newly indexed face
   joins a person without re-clustering everything.
7. **Feedback:** merges, splits and "not this person" are stored and win over the clustering
   (`face_ml/feedback/`).

### Search ("magic search") and the rest

- **Search:**
  - At indexing time a CLIP image encoder stores one embedding per photo.
  - At search time the CLIP text encoder (with its own tokenizer, in Rust) encodes the query.
  - Results are ranked by cosine similarity.
- **Similar images** (duplicates and near-duplicates) reuse the CLIP embeddings.
- **OCR:** text in photos, through Apple's Vision on iOS and a Rust backend elsewhere.
- **Pets:** detection and embeddings for dogs and cats, clustered like people.

### When it runs

- **Indexing happens on the phone, one file at a time.**
  - A process lock stops two indexers, and a run controller pauses and resumes the work.
  - Results are batched for storage.
- **Network:** it stops when the phone is not on Wi-Fi (in its online mode, `ml_service.dart`).
- **Health policy** (`device_health_policy.dart`), with readings at most 2 minutes old:
  - battery at least 20 %;
  - on Android, battery temperature at most 42 °C and battery health good;
  - thermal state not too high.
- **No double work:**
  - Results are uploaded as **end-to-end encrypted "file data" beside each file**, so a second device fetches
    them instead of indexing again ("remote ML hydration").
  - Results for a phone photo indexed *before* its upload are carried over to the uploaded file (it no longer
    downloads it again).

### For us (K9; nothing built yet)

| Decision | Ente's answer | Ours, proposed |
|---|---|---|
| Where the ML lives | a Rust crate | the same: a module in our core, `ort` with Core ML on iOS (and NNAPI or XNNPACK on Android later) |
| Models | downloaded once | the same, downloaded once over Wi-Fi from a URL the operator controls, with their checksums pinned in the core |
| Faces | YOLO-style detector, 5-point alignment, MobileFaceNet, cosine clustering at 0.24 | the same pipeline; **the model weights' licences are checked first** (YOLOv5-face weights carry YOLOv5's GPL/AGPL terms; MobileFaceNet and CLIP weights vary by source) |
| Search | CLIP image and text | the same; the text model loads only when someone searches |
| When it runs | Wi-Fi, battery ≥ 20 %, cool | the same, plus **charging only by default** (the operator's heat concern, K4), with progress in the backup screen |
| Results | E2E-encrypted per-file data on the server | in the core's index; synced **as encrypted packs in Telegram**, like thumbnail packs, with one D1 row per pack. Not per-photo D1 rows, because of D1's daily write limit (D45, D46). |
| Before upload | carried over | indexed while preparing a backup batch (the photo is decoded there anyway), sealed into the batch's pack |

**Size:**
- about 0.5 KB per face embedding (192 floats as half floats, if MobileFaceNet's), and 1 KB of CLIP per photo
  (512 half floats);
- for 85,000 photos at ~1.5 faces each, ~150 MB of embeddings: packed and encrypted, well within Telegram, too
  much for D1 rows.

**Open for the operator (K9):**
- which licences of model weights are acceptable;
- whether faces start on by default;
- whether indexing runs only on the charger.

## Settings in photo apps

### Immich (mobile app)

- **Backup:**
  - on/off and background backup;
  - Wi-Fi only, charging only;
  - which phone albums to back up or leave out;
  - backup notifications;
  - "Free up space" (removes backed-up photos from the phone).
- **Viewer:** preload the next photo, load originals, loop videos, autoplay.
- **Timeline / grid:** tiles per row, dynamic layout, group by day or month, storage indicator, favourite badge.
- **Theme:** light/dark/system, colour, dynamic colour.
- **Networking:** automatic switch to a local address on home Wi-Fi, custom headers, self-signed certificates.
- **Advanced:** local storage and cache, log level, troubleshooting, sync status.
- **Account:** storage used, server information, sign out. Partner sharing, archive and trash live elsewhere.

### Ente (code above: `lib/ui/settings`)

- **Account:** recovery key, change email/password, two-factor, passkeys, delete account.
- **Security:** app lock (biometrics), active sessions.
- **Backup:**
  - backed-up folders;
  - mobile data allowed or not;
  - videos on/off;
  - backup status;
  - free up space;
  - remove duplicates.
- **Machine learning:** enable faces and magic search, index on this device, status.
- **General:** theme, language, grid size, memories, map.
- **Also:** notifications, referrals, help and support, about.

### Google Photos

- **Backup:**
  - on/off, quality (original / storage saver), device folders;
  - mobile-data limits, roaming;
  - free up space.
- **Memories:** hide people or dates, featured memories.
- **Sharing:** partner sharing; remove location when sharing.
- **Faces:** face groups on/off. **Location:** location estimates.
- **Display:** theme. **Notifications.**

### Apple Photos (Settings → Photos on iOS 26)

- **iCloud:** iCloud Photos on/off; Optimize Storage vs Download and Keep Originals; Shared Albums.
- **Privacy:**
  - Face ID for Hidden and Recently Deleted;
  - show or hide the Hidden album;
  - Enhanced Visual Search.
- **Viewing:** autoplay videos and Live Photos; full HDR.
- **Memories:** show featured content, holiday events, reset suggestions.
- **Data:** use mobile data (and unlimited updates).
- **Transfer to Mac or PC:** automatic or keep originals.

### What our Settings has, and what to add (proposal, in order)

| Area | Ours today | To add |
|---|---|---|
| Backup | on/off, Wi-Fi only, daily limit (v2, D46), the full backup screen | **charging only**, **back up videos on/off**, **which phone albums**, **notifications** (finished, stopped); later **free up space** (with Hidden's rules) |
| Viewing | originals on mobile data (D44) | **autoplay videos and Live Photos** (Photos, Immich), **loop videos** |
| Library | — | **grid: square or whole photos**, **show backup marks** (D48), **show favourite hearts** |
| Privacy | Face ID for Hidden (in Collections) | **app lock**, **show the Hidden album**, **remove location when sharing** (the old share options) |
| Storage | offline copies (backup screen) | **cache size and clear**, **space used on this iPhone** |
| Faces and search | — | (K9) faces on/off, index only on the charger, status |
| Account | name, items, sign out | **storage used** in the user's Telegram (from the index), **sessions** (later) |
| About | version, performance log | **diagnostics**, licences (NOTICE) |
