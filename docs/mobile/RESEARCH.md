# Mobile apps — research

Findings that the spec (`SPEC.md`) is built on. Each one says where it came
from and when, so a later reader can re-check it instead of trusting it.
Append; when a finding turns out wrong, add a correction under it.

---


> **2026-11-20 — pruned (SPEC D26).** The sections on the dropped Immich
> Flutter fork were removed: "3. Where the Immich fork touches media", "5. Toolchain on the MacBook", "10. The Immich fork's own photo loaders — what the local server must suit", "7. What the existing Photos fork does today — part 1: it does not build", "7 (part 2). What the fork does after sign-in". They are in git history (and on branch
> `archive/p2-flutter-2.3`). Section numbers were kept, so gaps are expected.
## 1. Drive UI/UX — what to model the Drive app on        2026-10-04

**Question:** which open-source app gives the Drive app a slick,
Google-Drive-like experience, with real folders and files that open in the app
without a download step?

### Candidates checked

GitHub data from `gh api repos/<repo>` on 2026-10-04; App Store data from the
iTunes lookup API the same day.

| App | Stack | License | Status | Verdict |
|---|---|---|---|---|
| **Filen** (`FilenCloudDienste/filen-ts` → `packages/filen-mobile`) | Expo / React Native UI on a **Rust core** (`filen-rs`) | AGPL-3.0 | active | **Primary reference — design and architecture.** See below. |
| Proton Drive (`ProtonDriveApps/ios-drive`, `android-drive`) | Swift / Kotlin | GPL-3.0 | active | Design reference: clean list, sort + grid toggle, per-file `⋯` menu. 4.1★ (1,196). |
| Nextcloud iOS (`nextcloud/ios`) | Swift | GPL-3.0 | active | Design reference: "Recommended files" strip above the list, bottom tabs (Files, Favorites, Media, Activity, More). 4.7★ (10,378). Bound to the Nextcloud server. |
| Google Drive | closed | — | — | Information architecture to copy: Home/Recent, My Drive, Shared, Starred; `+ New` sheet (upload, scan, photo, folder); list ⇄ grid. 4.8★ (7.8M). |
| Documents by Readdle | closed | — | — | The operator's favourite. What to copy: **every file opens in the app** (PDF, video, music, images, text), swipe between files. 4.8★ (629k). |
| Nextcloud Neon (`nextcloud/neon`) | Flutter | AGPL-3.0 | active, "Android and Linux supported, others WIP" | Too early; bound to Nextcloud. |
| ArDrive (`ardriveapp/ardrive-web`) | Flutter (web + iOS + Android from one repo) | Apache-2.0 | active, 74★ | Flutter prior art for folders + client-side encrypted "private drives". Reference for Flutter code patterns, not for look. |
| Ente Locker (`ente/ente` → `mobile/apps/locker`) | Flutter + Rust | AGPL-3.0 | active | **Rejected as base.** Checked its code: files live in flat "collections" (`CollectionType { folder, favorites, uncategorized, album }`, no parent field → no folders inside folders), and opening a file downloads it whole, decrypts to a temp file and hands it to another app (`open_file` package, `file_downloader.dart`). No in-app preview. |
| Internxt (`internxt/drive-mobile`) | React Native | AGPL-3.0 | active | Not inspected further; Filen covers the same ground better. |
| Cryptomator, ownCloud, Seafile | Swift / ObjC | GPL-3.0 / Apache-2.0 | active | Vault-oriented or server-bound; nothing Filen/Proton don't show better. |
| Flutter file managers (NFile, FileX, flutter_file_manager) | Flutter | GPL-3.0 / Apache-2.0 | small | Local-disk managers; widget ideas at most. |
| Filen's old app (`filen-mobile`) | React Native | AGPL-3.0 | **archived** | Superseded by `filen-ts`. |

### Why Filen

1. **Its architecture is the one we chose, already shipped.** From the
   `filen-ts` README: "Everything below the UI — networking, encryption,
   authentication, transfer concurrency, retries — belongs to the Rust SDK
   (`filen-rs`), consumed as threaded wasm in the browser and as a native module
   on React Native." The mobile app also ships "an iOS File Provider extension
   and an Android Documents Provider that are built from Rust".
2. **The look is what was asked for.** App Store screenshots (2026-10-04): dark,
   native iOS navigation bar with round `⋯` and search buttons, grid of tinted
   folder tiles, list rows with date and size, coloured folders.
3. **License fits.** AGPL-3.0, same as the DaemonClient repo — we may read and
   reuse its code with attribution, not just look at it.

What we **cannot** reuse from Filen: its UI code (React Native, our apps are
Flutter) and its protocol (Filen's own servers). `filen-rs` is a reference for
*how* to structure a Rust core with mobile bindings (`uniffi-bindgen`,
`uniffi-bindgen-swift`, `filen-mobile-native-cache`), not a dependency.

### Design direction (proposal — needs the operator's approval)

- **Look:** Filen — dark, native-feeling, tinted folder tiles, list ⇄ grid.
- **Structure:** Google Drive — Home (recent + suggested), Files (folder tree),
  Shared, Starred; one `+` button opening a sheet: upload file, upload
  photo/video, scan, new folder.
- **Opening files:** Documents — tap opens in the app, swipe between files in a
  folder, nothing saved to the phone unless the user asks.

---

## 2. One storage format for both apps        2026-10-04

Read from the code, not from memory:
`apps/drive-web/src/crypto.js`, `apps/drive-web/src/App.jsx:28-384`,
`workers/user-worker/src/assets.ts:17-202`, `docs/ARCHITECTURE.md` §"The storage
primitive" and §"Encryption".

Photos and Drive store bytes **the same way**:

| Property | Value | Source |
|---|---|---|
| Chunk size | **19 MiB of plaintext** (`19 * 1024 * 1024`), never merged — Telegram bots cannot download >20 MB | `App.jsx:28`, `assets.ts:22`, `contracts.ts DEFAULT_CHUNK_SIZE` |
| Cipher | AES-256-GCM, fresh random 12-byte IV per chunk | `crypto.js`, `assets.ts:188` |
| Chunk on the wire | `[IV 12 bytes][ciphertext][GCM tag 16 bytes]` — each chunk decrypts on its own | same |
| Key | PBKDF2-HMAC-SHA256, **100,000** iterations, salt base64 in config | `crypto.js:9`, `assets.ts:21` |
| Key scope | one key per user per app — **different** password/salt for Photos (`zke_*` D1 config) and Drive (`drive_zke` D1 config) | `drive.ts:82-107`, `d1-adapter.ts:339` |

Because each chunk carries its own IV and tag, any chunk can be fetched and
decrypted alone.

> **Corrections, 2026-10-05 (Gate 3 of P0 Task 0.3):**
> - The Drive constant is now at `apps/drive-web/src/App.jsx:81` (and `:296`), not `:28`
>   — the 2026-10-04 bug-1 commits moved it.
> - The worker stores **one** part for a 0-byte upload
>   (`assets.ts:1788,1858`: `Math.max(1, Math.ceil(size / CHUNK_SIZE))`), where
>   `Math.ceil` alone gives 0. Readers trust the manifest's part list, never a
>   count computed from the size.
> - Native players treat a short `206` as end-of-file, and iPhone video opens
>   with a suffix range `bytes=-N` to find its index — both stated in the
>   comments of `apps/photos-web/web/src/service-worker/telegram-media.ts`
>   (`planVideoRange`). The phone's media server must serve the full range and
>   handle suffix ranges. That is what makes video seeking and "open without
downloading" possible: a byte range maps to the chunks that cover it.

### Drive specifics

- File record (`/api/drive/files`): `id, parentId ('root' or a folder id),
  type ('file'|'folder'), fileName, fileSize, fileType, messages
  [{message_id, file_id}] in part order, encrypted, encryptionMode
  ('client'|'off'), uploadedAt, updatedAt`. Folders inside folders already work
  (`parentId`).
- Upload: slice → encrypt → `sendDocument` (multipart, document name = 16 random
  hex chars + `.partNNN` when encrypted, so Telegram never sees the real name)
  → collect `{message_id, file_id}` → `POST /api/drive/files`. Resumable per
  part; a resumed upload must keep the encryption mode it started with.
- Download: `getFile(file_id)` → `file/bot…/<file_path>` → decrypt → write at
  `index * 19 MiB`.
- Delete: the **client** deletes the Telegram messages (`deleteMessage`), the
  worker drops only the row.
- Key: `GET /api/drive/zke` → `{enabled, mode: 'auto'|'custom', password, salt}`.
  In `custom` mode the password is never stored — the app must ask the user.
  **Added 2026-10-06 (Linux machine, worker security release):** the response
  gains `check` = base64 of `encryptChunk(UTF-8 "daemonclient-drive-key-check-v1",
  key)` in the same `crypto.js` format (12-byte IV ‖ AES-GCM ciphertext+tag).
  When present it decides whether a custom password is right — the Drive app
  (P3) and core Task 1.1 verify a typed password by decrypting it. The same
  release also: limits the worker's `/proxy` to its own bot token (the apps do
  not use `/proxy`), makes `Bearer` win over a cookie (the apps send `Bearer`),
  requires exact CORS origins (native apps send no `Origin`), and answers
  WebDAV `PUT` with `423` in custom-password mode (the apps do not use WebDAV).
  None of it changes the mobile plan.
- File names and folder structure are **not** encrypted; they sit in the user's
  own D1.
- No thumbnails exist for Drive files today, and no "starred" field.

### Photos specifics

- Each asset: `thumbhash` (D1), `telegramThumbId`, `telegramPreviewId`,
  `telegramChunks` `[{index, message_id, file_id}]`, optional
  `telegramPlaybackChunks` (H.264 rendition).
- `GET /api/assets/:id/dc-manifest` already returns everything a client needs to
  read an asset straight from Telegram (`asset-manifest.ts`).
- `GET /api/server/zke-config` returns the Photos key material to the signed-in
  owner (`server.ts:66-97`).
- The **web** already uploads client-side: it encrypts and sends chunks to
  Telegram itself, then `POST /api/assets` with `clientUpload: 'true'` and the
  `file_id` list (`assets.ts:1146`, ARCHITECTURE.md "The write path"). Only the
  current **mobile** app posts whole files to the worker — the path that
  hits Cloudflare's limits.
- `checksum = base64(SHA-1(plaintext))` is load-bearing: without it
  `bulk-upload-check` never matches and the app re-uploads the whole library.
  *Corrected 2026-11-17 (P1 1.8): that is the Immich app's and the worker's
  spelling; the website stores **hex** SHA-1 (`hash-file.ts`), and the worker
  compares the text — the core asks about both.*

**Consequence:** the mobile core is a port of what the web already does —
the Drive uploader/downloader and the Photos service worker — into Rust. The
worker API it needs mostly exists. Any worker change goes through the Linux
machine first (rule in `project_ios_app` memory).

---

## 4. Rust core — technology        2026-10-04

Versions from crates.io / pub.dev on 2026-10-04.

| Need | Choice | Version | Why |
|---|---|---|---|
| Flutter ⇄ Rust | `flutter_rust_bridge` | 2.13.0 (crate + pub) | Generates the Dart bindings; used by Ente in production. |
| Swift/Kotlin ⇄ Rust (later: iOS File Provider extension, which cannot run Flutter) | `uniffi` | 0.32.2 | Mozilla's binding generator; Filen builds its File Provider from Rust this way. |
| AES-256-GCM | `aes-gcm` (RustCrypto) | 0.11.1 | Pure Rust, hardware AES on ARM; byte-compatible with WebCrypto's AES-GCM. |
| PBKDF2-SHA256 | `pbkdf2` + `sha2` | 0.13.0 | Matches WebCrypto `deriveKey`. |
| HTTP client (Telegram, worker) | `reqwest` (rustls) | 0.13.5 | Streaming bodies, multipart. |
| Local media server | `axum` on `tokio` | 0.8.9 / 1.53.2 | Range requests for video. |

**Precedents:** Filen (`filen-rs`, AGPL-3.0) — a Rust SDK for an encrypted
drive with uniffi mobile bindings and a native cache crate; Ente — Flutter apps
on a Rust core via flutter_rust_bridge.

---

## 1b. Drive UI — second pass, after operator feedback        2026-10-04

**Operator:** liked Filen's look, but Filen mixes Photos and Drive in one app;
wants a better UI reference. Constraint added: **a pure file app** — Photos
lives in its own app.

Looked at in-app screens (App Store screenshots, iTunes lookup API,
2026-10-04). These are design references only — closed source, nothing copied.

| App | Rating | What is worth taking |
|---|---|---|
| **Apple Files** (iOS 26) | 2.9★ (7.5k — complaints are about sync, not UI) | The most native look possible: floating glass tab bar (Recents · Shared · Browse), large titles, round `⋯` button, search field, coloured folders with tag dots, big file thumbnails with date + size. Users already know it. |
| **Microsoft OneDrive** (2025 redesign) | 4.7★ (488k) | Clean structure for a pure drive: Home · My Files · Shared · Vault · Offline; sort control ("Modified"); grid with thumbnails and per-item `⋯`; a floating search bar and a `+` button at the bottom. Its Photos/Files toggle we would drop. "Vault" maps naturally onto our encryption. |
| **Dropbox** | 4.8★ (912k) | The best upload sheet: per-file thumbnail, progress bar, cancel, "Upload photos / Upload files / Cancel all". |
| **Google Drive** | 4.8★ (7.8M) | `+ New` bottom sheet (upload, scan, photo, folder); list ⇄ grid. |
| **Documents by Readdle** | 4.8★ (629k) | Built-in viewers for everything; swipe between files. |
| Box | 4.8★ (191k) | Now AI-centred; floating tab bar only. |
| pCloud, MEGA | 4.7★ / 4.6★ | Older look (pCloud) or media-first (MEGA); not references. |

**Leading candidate (needs the operator's choice):** Apple Files' look and
feel, OneDrive's tab structure, Dropbox's upload sheet, Documents' viewers.

---

## 6. Photos — the client-side path the mobile app will use        2026-10-04

Read from `apps/photos-web/web/src/lib/utils/file-uploader.ts:300-448`,
`apps/photos-web/web/src/lib/utils/daemonclient-drive.ts:295-367`,
`workers/user-worker/src/auth.ts:15,110-160`, `helpers.ts:65-150`.

### Login and the per-user worker

- `POST https://immich-api.sadrikov49.workers.dev/api/auth/login` (central,
  no D1) `{email, password}` → `{accessToken, userId, userEmail, name,
  workerUrl, …}`. Every later call goes **straight to `workerUrl`** with
  `Authorization: Bearer <accessToken>` — this is what the web Drive does
  (`apps/drive-web/src/api.js`).
- Session tokens live **~10 years** (`SESSION_TTL_SECONDS`, `auth.ts:15`); the
  worker refreshes the Firebase token inside the session itself
  (`helpers.ts:139`). The app stores one token in the Keychain; no client-side
  refresh flow is needed.
- The current fork pre-fills `https://api.daemonclient.uz` as the server and
  does **not** read `workerUrl` anywhere in `lib/` (grep, 2026-10-04). The
  central worker does not forward API calls to per-user workers (no forwarding
  code in `workers/user-worker/src/index.ts`). **Unverified:** what the fork
  actually does after login today. Phase 0 runs it in the Simulator to find out
  before anything is designed around it.

### Upload, as the web does it today

1. Key: `GET {workerUrl}/api/server/zke-config` → `{enabled, password, salt,
   mode}` → PBKDF2 → AES key (the **Photos** key, not Drive's). Bot token and
   channel: `GET {workerUrl}/api/server/telegram-config` (`server.ts:65`; the
   web's `daemonclient-drive.ts getConfig`).
2. Checksum: `base64(SHA-1(plaintext))`; dedupe first with
   `POST /api/assets/bulk-upload-check`. *(Corrected 2026-11-17: the website
   sends **hex** SHA-1, `hash-file.ts` `bytesToHex`.)*
3. Thumbnail generated on the client; `thumbhash` derived from it.
4. Original sliced at 19 MiB → each slice encrypted → `sendDocument` →
   `telegramChunks: [{index, message_id, file_id}]`.
5. Thumbnail encrypted the same way → `sendDocument` as `thumb.bin` →
   `telegramThumbId`. (Unencrypted installs use `sendPhoto` instead.)
6. `POST {workerUrl}/api/assets` multipart, **no bytes**: `clientUpload=true`,
   `telegramChunks` (JSON), `telegramOriginalId` (the file_id when there is one
   chunk), `telegramThumbId`, `encryptionMode='server'` (= "encrypted with the
   zke_* key"), `fileCreatedAt`, `fileModifiedAt`, `isFavorite`, `width`,
   `height`, `fileName`, `fileSize`, `mimeType`, `thumbhash`, `checksum`,
   optional `visibility`.

The worker already accepts this (`assets.ts:1146`, `clientUpload`). No
preview is uploaded on this path; the detail view uses the original.

### Read

`GET {workerUrl}/api/assets/:id/dc-manifest` → Telegram `getFile` → download →
decrypt with the Photos key. Thumbnails: `thumbId`; originals: `chunks`
(range-mapped for video); `playbackChunks` when an H.264 rendition exists.

### Open items for the Photos phase (verify, don't assume)

- What the Immich mobile app sends that the web does not (`deviceAssetId`,
  `deviceId`, live-photo pairing `livePhotoVideoId`) and whether the
  `clientUpload` handler stores it — the backup screen and dedupe depend on it.
- EXIF: client uploads skip worker-side EXIF parsing (`assets.ts:1686`). The
  app can read EXIF from PhotoKit/MediaStore and send it — needs a field the
  worker accepts, or a worker change (→ Linux first).
- HEIC: the phone can produce a JPEG thumbnail natively, so no HEIC processor
  is needed for app uploads.
- iOS background upload limits: what the core can do while the app is
  suspended.

---

## 8. HEIC on the website — why the apps must upload a preview after all        2026-10-05

**Operator's question:** if the app uploads a HEIC photo with no preview, can
the website open it?

**No — not in Chrome or Firefox** (only Safari decodes HEIC). From the code:

- The web viewer asks for `/thumbnail?size=preview`; the service worker's
  `selectFileIds` (`apps/photos-web/web/src/service-worker/telegram-media.ts`) answers
  with `previewId` if there is one, otherwise — for a single-part asset — the
  **original**, i.e. the HEIC bytes, which the browser cannot draw.
- The service worker has no HEIC conversion (`grep -i heic` in
  `service-worker/index.ts`: nothing).

**The route already exists, so no worker change is needed:**
`POST /api/assets/:id/thumbnail` (`workers/user-worker/src/assets.ts:475`,
`handleThumbnailUpload` at `:1891`) takes a `thumbnail` and an optional
`preview` JPEG, encrypts each with the Photos key for server-encrypted assets,
sends them to Telegram, and sets `telegramThumbId` / `telegramPreviewId`. The
website's HEIC "Fix" tool uses it today. The preview passes through the
worker, but it is a derived JPEG of a few hundred KB, not the file itself.

**Cost:** one more Telegram message per HEIC photo — and iPhones shoot HEIC by
default, so that is most iPhone photos. JPEG/PNG/WebP originals need no
preview: every browser draws them.

---

## 9. Smart loading — what to copy        2026-10-05

**Operator:** find an open-source implementation (Rust preferred) and copy its
work rather than inventing one.

**Rust:** no image-loading scheduler exists as a library or app (GitHub
search 2026-10-05: "image loading priority cancellation", "thumbnail loader
priority", "image pipeline cache coalescing", "prefetch scheduler priority",
language Rust — zero results). Rust has the **building blocks**, all
permissively licensed (crates.io, 2026-10-05):

| Need | Crate | Version | License |
|---|---|---|---|
| Token-bucket rate limit | `governor` | 0.10.4 | MIT |
| Cancellation | `tokio-util` (`CancellationToken`) | 0.7.19 | MIT |
| Concurrency limits, timeouts | `tokio` / `tower` | 1.53 / 0.5.3 | MIT |
| Cache (optional) | `moka` | 0.12.16 | MIT OR Apache-2.0 |

**The design to copy: Nuke** (`kean/Nuke`, Swift, MIT, 8.7k stars, active
2026-10-03) — the most widely used iOS image pipeline, built for "large
(infinite) collections of images".

**How deep this reading went (be honest about it):** read in full —
`Documentation/Nuke.docc/Performance/performance-guide.md` and the
`RateLimiter` + `TokenBucket` in `Sources/Nuke/Internal/RateLimiter.swift`.
Read only its doc comments and declarations — `Sources/Nuke/Pipeline/TaskQueue.swift`.
**Not yet read:** the coalescing and cancellation code (how a task tracks who
is still waiting), `ImagePrefetcher`, and Nuke's tests. P1 Task 1.4 reads
those first and ports their test cases. What the reading shows:

1. **Coalescing** — identical requests share one download
   (`performance-guide.md` "Coalescing").
2. **Priority queue** — `Sources/Nuke/Pipeline/TaskQueue.swift`: per-priority
   buckets, the highest priority dequeued first; a **concurrency limit**;
   **reserved slots** that low-priority work (prefetch) cannot take, "so that
   the work added at a higher priority finds a free slot"; priority can be
   **raised on a running task**; and **`isSuspended`**: "prevents new work from
   starting. Already-running operations continue to completion."
3. **Cancellation** — a task is cancelled when nobody is waiting for it any more.
4. **Rate limiter** — `Sources/Nuke/Internal/RateLimiter.swift`: a token
   bucket (100/s, burst 25 by default) to stop "thrashing of underlying
   systems" during fast scrolling. Crucially, **work cancelled while waiting
   does not spend a token** — so flinging through 10,000 thumbnails costs only
   what actually gets loaded.
5. **Prefetching** at low priority; an **aggressive disk cache** for
   resources whose URL never changes (our Telegram `file_id`s never change).

**What we add for Telegram and the operator's rules:** a global pause on
`429 retry_after`; newest-first order inside the "visible" class (Nuke is FIFO
there; the operator wants the rows the user scrolled *to* first); and the
opened-item rule (D17), which is Nuke's `isSuspended` applied to every class
below "opened", plus a reserved slot so the opened item never waits for one.

Licence: porting Nuke's design (MIT) into Rust needs its copyright notice
kept — add it to `NOTICE` and the module header when P1 Task 1.4 lands.

---

## 11. The worker API the core calls — exact shapes        2026-10-12

Read from `workers/user-worker/src` at `main` (`2aec669`). Every call goes to the
per-user `workerUrl` with `Authorization: Bearer <accessToken>` (R§6). The
Linux machine's unreleased security work adds `check` to `/api/drive/zke`
(R§2 note) — nothing else here changes.

| Call | Request | Response | Source |
|---|---|---|---|
| Sign-in | `POST {base}/api/auth/login` `{email, password}` | `{accessToken, userId, userEmail, name, workerUrl, isAdmin, …}`; session lives ~10 years | `auth.ts:130-150` |
| Bot config | `GET /api/server/telegram-config` | `{botToken, channelId, proxyUrl}` (the apps ignore `proxyUrl`) | `server.ts` `handleTelegramConfig` |
| Photos key | `GET /api/server/zke-config` | `{enabled, password, salt, mode}` | `server.ts:66-97` |
| Read an asset | `GET /api/assets/:id/dc-manifest` | `{thumbId, previewId, originalId, chunks:[{index,file_id}], playbackChunks?, playbackSize?, encryptionMode, mimeType, fileSize, isHeic}` | `asset-manifest.ts` |
| Dedupe | `POST /api/assets/bulk-upload-check` `{assets:[{id, checksum}]}` | `{results:[{id, action:'accept'|'reject', assetId, isTrashed}]}` — `reject` means already stored, `assetId` is it | `assets.ts:441-458` |
| Create asset (no bytes) | `POST /api/assets` multipart: `clientUpload=true`, `telegramChunks` (JSON `[{index,message_id,file_id}]`), `telegramOriginalId`, `telegramThumbId`, `encryptionMode`, `checksum`, `deviceAssetId`, `deviceId`, `fileCreatedAt`, `fileModifiedAt`, `fileName`, `fileSize`, `mimeType`, `width`, `height`, `duration`, `latitude`, `longitude`, `isFavorite`, `livePhotoVideoId`, `thumbhash`, `visibility` | an `AssetResponseDto` (`id` is what the core needs); duplicates — by `deviceAssetId+deviceId` (kind-aware, live-photo safe) or checksum — return the **existing** asset's DTO | `assets.ts:1146-1745` |
| Thumbnail + preview | `POST /api/assets/:id/thumbnail` multipart `thumbnail` (or `thumbData_base64`), optional `preview`, `thumbhash`, `width`, `height` | `{success, telegramThumbId, preview, thumbhash}`; the worker encrypts and sends to Telegram | `assets.ts:475`, `:1891` |
| Drive | `/api/drive/{config,zke,files,files/:id,usage}` | R§2 "Drive specifics" | `drive.ts` |

**Consequences for the core:**
- The no-bytes upload path already takes everything the phone has — device
  identity, live-photo pairing, GPS, duration, size. The open items in R§6
  ("deviceAssetId, live photos, EXIF") need **no worker change**; EXIF beyond
  GPS/size/dates stays a later, additive question.
- Dedupe has two layers the core must use in order: `bulk-upload-check` by
  checksum before any byte is sent (saves Telegram traffic), then the
  server's own `deviceAssetId` check on create (makes retries idempotent).
- A failed create after the parts were sent leaves orphan Telegram messages;
  the core's resume journal must keep the part list so a retry re-posts the
  metadata instead of re-uploading.

---

## 12. Telegram — limits the production worker learned        2026-10-12

From `workers/user-worker/src/assets.ts:3260-3395` (`paceSend`, `isSendUrl`,
`tgFetchWithRetry`, `tgGetFileUrl`) — rules paid for in production incidents:

| Rule | Value | Why (from the code's own comments) |
|---|---|---|
| Pace **sends** per bot (`sendDocument`, `sendPhoto`, …) | token bucket: 1 token / **1.5 s** (~20 per 30 s), burst **8** | Telegram's per-chat flood limit |
| **Do not** pace downloads (`getFile`, file fetch) with the send bucket | — | "burning a send token for every thumbnail download was the root cause of 503 storms" |
| `429` / `420` | wait `parameters.retry_after` | the worker caps it at 6 s only because a Worker request cannot hang; **the phone can wait the full time** |
| `getFile` result (`file_path`) | cache **55 min** | Telegram keeps it valid ~1 h |
| Logging | **never log a Telegram URL** — it contains the bot token (`/bot<TOKEN>/…`) | the token used to leak into logs on every rate-limit |

**What the send limit means for backup speed.** Every stored artefact is one
Telegram message: each 19 MiB part, each thumbnail, each HEIC preview. At ~20
messages per 30 s per bot, a library of small photos (part + thumbnail = 2
messages) backs up at about **20 photos a minute, ~1,200 an hour**, whatever
the phone or network can do; large videos are bounded by bandwidth instead.
The scheduler (SPEC §4.9) must therefore keep sends flowing at exactly that
rate and never waste a send token — e.g. dedupe by checksum *before* sending.
This is a property of Telegram bots, not of the app; it belongs in the
product's expectations (first full backup of a big library takes hours).

**Corrected 2026-11-17 (P1 1.8, measured with `dc-cli bench sends` on the test
bot):** the limit is about **20 messages a minute** per channel, not 20 per
30 s — 20 sends in 20.6 s, then the 21st was refused with `retry_after` 40 s;
paced at 1 per 3 s, 40 sends in 2 minutes, then one refusal with `retry_after`
3 s. A library of small photos therefore backs up at about **10 photos a
minute (~600 an hour)** with a thumbnail each, ~400 an hour for HEIC (a
preview too). The core now paces 1 per 3 s, burst 3. Reads have no such
limit in practice: 126 thumbnails a second without a refusal. *(Superseded
by Task 1.9, §14: the safe pace is 1 per 3.5 s — ~510 JPEGs / ~340 HEICs an
hour one file a request — and albums lift it ~5×.)*

---

## 9b. Nuke — the parts read in full for Task 1.4        2026-10-13

Completes R§9's "not yet read" list (`kean/Nuke` `main`, MIT).

**`Sources/Nuke/Tasks/AsyncTask.swift` (395 lines) — sharing and cancellation:**
- One task per resource; any number of **subscriptions**, each with its own
  priority. The task's priority is the **maximum** of its subscribers'
  (`updatePriority`), recomputed on subscribe, `setPriority` and unsubscribe.
- Removing the **last** subscriber terminates the task as *cancelled*: the
  running operation is cancelled and the task unsubscribes from its
  dependency, so cancellation cascades down a chain (image ← data). A task
  that finished or failed fans the event out to every subscriber, then is
  disposed (removed from the sharing map via `onDisposed`).
- Priority changes propagate to the dependency the same way.

**Behaviour list to port as failing tests** (test names from
`Tests/NukeTests/{TaskQueueTests,TaskQueueLimitTests,RateLimiterTests}.swift`,
`ImagePipelineTests/{ImagePipelineCoalescingTests,ImagePipelineSharedWorkPriorityTests}.swift`):

- *Queue:* respects max concurrency (1, 2); raising the limit drains pending
  work highest-priority first; lowering it lets running work finish; high
  priority first; FIFO within a priority (**we use LIFO for "visible"** —
  operator rule); raising/lowering a pending item's priority moves it;
  priority change of running work is a no-op; low-priority work never takes a
  **reserved** slot but always gets one slot; raising a running item's
  priority frees its low-priority slot; cancelled pending work never runs and
  is skipped during drain; **suspended queue starts nothing, running work
  continues; resume drains pending work**; work added by running work runs
  when a slot frees.
- *Rate limiter:* a burst runs immediately; postponed items don't take tokens
  until they run; deferred work runs in submission order; tokens refill at
  the set rate and never exceed the burst; **deferred work that was cancelled
  does not use up a token**.
- *Sharing:* equivalent requests share one download; **the download is
  cancelled only when the last task leaves**; a task joining mid-download gets
  the same result; an error reaches every subscriber; a request after every
  task was cancelled starts new work; the shared download follows the highest
  priority of its tasks, drops when that task is cancelled, and pending
  downloads start in priority order.

---

## 13. Full quality on the phone, and what makes previews worth keeping        2026-11-16

The operator's rules (2026-11-16): the worker does nothing heavy — the phone's
CPU, in Rust, encrypts, decrypts, uploads and downloads; the worker only
answers small metadata requests; quality is never lost; scrolling is fast.
Read from the fork and the platforms:

- **What the fork's viewer shows.** `presentation/widgets/images/
  remote_image_provider.dart` loads `thumbnail?size=preview` (Immich's
  ~1440 px JPEG) and stops there unless the `loadOriginal` setting is on — it
  is **off by default**. Videos likewise play `video/playback` unless
  `loadOriginalVideo` (off by default). With Immich's defaults an opened photo
  is a downscaled JPEG: a quality loss the operator does not want.
- **Who can decode the originals.**
  - **iOS:** remote images are decoded by ImageIO (`ios/Runner/Images/
    RemoteImagesImpl.swift`, `CGImageSourceCreateThumbnailAtIndex`) — HEIC,
    HEIF and camera RAW natively; AVPlayer plays the iPhone's HEVC `.mov`.
  - **Android** (`minSdk 26`): the native side returns encoded bytes
    (`RemoteImagesImpl.kt`, "always returns encoded") and Flutter's engine
    decodes them — JPEG, PNG, WebP, GIF, and HEIF through the platform decoder
    on Android 9+; **not RAW**. HEVC plays on most current phones (hardware).
  - **Browsers:** only Safari decodes HEIC; none decodes RAW; HEVC only with
    hardware support. The website needs JPEG previews for HEIC/HEIF/RAW (D18).
- **What a preview is for, then:** the website (HEIC/RAW), Android RAW, and an
  instant first paint in the viewer (~100–300 KB) while the original (MBs)
  arrives. It never replaces the original, which is stored byte for byte with
  all its EXIF (D22).
- **Scrolling:** the grid uses the 256 px thumbnail, kept decrypted on disk
  (1.5) and ordered by the scheduler (1.4); measured on a phone in P2.
- **Where pictures and metadata can be made on the phone:** decoding HEIC/RAW
  needs the platform's image engine (ImageIO, Android's `ImageDecoder`); in
  Rust it would mean bundling libheif/libraw. The same engines read EXIF and
  video metadata (ImageIO properties, `ExifInterface`,
  `MediaMetadataRetriever`) while the file is open for the thumbnail; a Rust
  parser (`nom-exif`, JPEG/HEIC/TIFF/MOV/MP4) is the alternative.

---

## 14. Telegram's official limits, and how the website reads phone uploads        2026-11-17

**Telegram's own words** (Bot FAQ, `core.telegram.org/bots/faq#my-bot-is-hitting-limits-how-do-i-avoid-this`;
Bot API, `core.telegram.org/bots/api`):
- "In a single chat, avoid sending more than one message per second" — bursts
  are tolerated, "eventually you'll begin receiving 429 errors".
- "In a group, bots are not able to send more than **20 messages per minute**."
  The account setup makes a **supergroup**, and P1 1.8 measured exactly that:
  20 sends in 20.6 s, the 21st refused with `retry_after` 40 s. So the backup
  ceiling with one file a request (~510 JPEGs an hour at the safe 17 a
  minute) is a documented rule, not luck — albums lift it (below, SPEC D24). Channels are
  not named in the FAQ — only the one-a-second guidance would apply; untested.
- Broadcasts: about 30 messages a second across chats; paid broadcasts reach
  1,000 a second (0.1 Stars a message) — for messaging many users, no help
  for one storage chat.
- `retry_after` (`ResponseParameters`) is the wait before the request may be
  repeated; ignoring it makes the waits grow (community reports).
- `sendMediaGroup`: 2–10 items per call, returns an array of Messages;
  "documents and audio files can be only grouped in an album with messages of
  the same type". How an album counts is not documented — **measured in P1
  1.9: an album counts as one request.** 30 albums of 10 documents one at a
  time: 300 files in 192.6 s, no refusal (each album request takes ~6 s);
  three albums in flight: refused after 3 with `retry_after` 6 s (the
  one-a-second rule). So a backup that batches small files into albums, one
  album at a time, moves ~93 files a minute against ~17 single sends.
- Files: `sendDocument` up to 50 MB; `getFile` downloads up to 20 MB; a file
  link is valid at least an hour. A local Bot API server lifts these (2,000 MB
  up, no download limit) but needs a server — not for the hosted product.
- Deleting: "a message can only be deleted if it was sent less than **48
  hours** ago" (the admin rules beside it may lift this in a supergroup — a
  test message `14362` was kept in the test chat on 2026-11-17 ~07:45 UTC to
  try after 48 hours). `deleteMessages` deletes 1–100 at once. File ids "can
  be treated as persistent" — and measured: **a deleted message's file still
  downloads by its file id**. Deleting removes the message, not the file:
  encrypted libraries leave only ciphertext behind; plain ones cannot be
  fully erased. The product should say so.

**How the website reads what the phone uploads** (the website's service worker
`apps/photos-web/web/src/service-worker/` and `telegram-media.ts` `selectFileIds`; the
worker's `assets.ts`, `asset-manifest.ts`):
- **Grid:** the thumbnail by `thumbId`, decrypted in the browser — works
  (the phone sends it exactly as the website does).
- **Opening a photo:** `size=preview` → `previewId`, else the original. The
  phone sends a JPEG preview for HEIC, but the worker drops it until W2, so
  the website serves the raw HEIC as `image/heic`: **phone HEICs do not open
  outside Safari** until W2. JPEGs open (the original is shown).
- **Video:** `playback` takes an H.264 rendition when one exists — none ever
  does — so the original `.mov` plays: iPhone video is HEVC, which Safari
  plays, Chrome only with hardware support, Firefox mostly not. Each range
  request downloads and decrypts a whole 19 MiB part again (no part cache, no
  next-part prefetch): opening re-reads the first part two or three times and
  playback stalls at each part boundary — the lag the operator saw on the P1
  exit video. The core fixed the same in 1.6 (a 3-part cache, the next part
  fetched while one plays).
- **EXIF:** until W2 the worker ignores the phone's EXIF and leaves
  `exifChecked` unset, so its background EXIF backfill downloads and decrypts
  the first part of every phone image to read EXIF — the heavy work D23 takes
  off the worker.
- **Deleting:** the worker deletes only the messages in `telegramChunks`; it
  never stores the thumbnail's or preview's message ids, so their messages
  stay in the chat (a visible picture in a plain library). The tombstone row
  keeps its file ids, and the manifest still answers for it: a deleted photo
  stayed downloadable through the manifest (P1 1.8, `dc-cli download` after
  `dc-cli delete`). `deleteMessage`'s answer is not checked.
- **Duplicates:** the website stores hex SHA-1, the phone base64 (see 1.8);
  the website re-uploads what the phone stored until the worker normalises.
- **Sending:** the website's own uploader does not pace at all (it waits out
  each 429), and the worker's pacer allows 1 per 1.5 s — twice the group
  limit, so long website uploads stall 40 s at a time.

**Measured in P1 Task 1.9 (2026-11-17, this Mac: upload ~2 MB/s, download ~3
MB/s a connection, ~8 MB/s in all; the test account; every run in
P1 task 1.9, in git history):**

| Test | Result |
|---|---|
| Single sends, 1 per 3.5 s, burst 3, 10 minutes | 170 sends, 17.4 a minute, **no refusal** |
| The same at burst 2 (the core's pace: ≤ 19 in any minute) | 170 sends in 589 s, **no refusal** |
| Single sends, 1 per 3 s | one refusal after 40 sends |
| A new process right after another's sends | refused after 4 (`retry_after` 19 s) — the minute is per account |
| Albums of 10 tiny files, one at a time | 300 files in 192.6 s (93 a minute), no refusal; ~6 s an album |
| Albums of 5 / 10 | ~4 / ~6 s each: **~0.6–0.8 s a file** (the run of 2 measured the pacer, not the album) |
| Albums started together (3, or 2) | refused after 3 (`retry_after` 6 s / 5 s) |
| Album of 47.1 MB / 52.4 MB | sent / **HTTP 413** — a request is capped at ~50 MB |
| 3 MB files: one by one / albums of 10 | 19.2 files a minute, 0.98 MB/s / **37.7 a minute, 1.93 MB/s** |
| 19 MiB parts: one / two in flight | 1.95 / 1.80 MB/s — the uplink is the bound |
| Album files read back by file id | byte-identical |
| Downloads: 1 / 2 / 3 / 4 parts at once | ~3.2 / 3.9–6.4 / 5.3–7.9 / 3.1–6.2 MB/s |
| Fling of 2,000 thumbnails: 12/40 → 24/60 → 32/80 (at once / per s) | 21.7 → 43.5 → 44.9 a second, no refusal |
| A photo tapped mid-fling, without / with the manifest gate | 13.1 or 4.5 s / **2.1 or 2.5 s** (1.9 s with nothing running) |
| A video's first bytes | 9.2 s cold (one run); 2.6–5.0 s when Telegram had the part warm (a whole 19 MiB first part) |

**Cloudflare's free plan (each user's own account):** 100,000 worker
requests a day (Error 1027 until 00:00 UTC), no per-second limit, 10 ms CPU a
request; D1 5 M rows read and **100,000 rows written** a day, 500 MB a
database. A new photo writes ~6–7 D1 rows (the row, 5 index entries, and
perhaps the primary key's) — so a backup can add **~14,000–16,000 photos a
day at most**, whatever the upload speed; dropping the `isTrashed` index
(one boolean, no use as an index) saves a row a photo. (The worker can read
the exact count from `meta.rows_written` on one insert.)

**What it means — photos backed up an hour** (HEIC = original + thumbnail +
preview, 3 files; JPEG = 2 files; ~3 MB a photo):

| | Today: one file a request | With albums (one at a time, ≤ 10 files, ≤ 45 MB) |
|---|---|---|
| Bound | 17 requests a minute | ~95 files a minute, or the uplink |
| HEIC, this Mac (~2 MB/s up) | ~340 an hour | **~1,900 an hour** (5.5×) |
| JPEG, this Mac | ~510 an hour | **~2,200 an hour** (4×) |
| Any faster uplink | the same — the request limit | ~1,900 HEIC / ~2,800 JPEG — the per-file cap |
| A day, free plan | — | ~14,000–16,000 photos (D1 writes), then tomorrow |
| Video | the uplink: ~7 GB an hour at 2 MB/s; capped at ~5.6 MB/s (20 GB/h) by the request limit on faster links | the same (parts go alone) |

Telegram's per-file time in an album overlaps the upload (the 3 MB album:
15.9 s against ~15.7 s of pure upload), so the bound is whichever is slower,
not their sum.

**Downloads:** thumbnails ~44 a second (from ~22) — a whole 10,000-photo
library in ~4 minutes (extrapolated from 2,000-thumbnail flings), a screen of
40 in about a second; a photo opens in ~2 s even mid-fling; originals ~4–6
MB/s (two parts at once); a video's first bytes took 9.2 s cold on this link
(one run) — one encrypted 19 MiB part has to arrive before
its first byte can be checked (SPEC C6); only a smaller first part would
change that, a format change on both sides.

## 15. Reading straight from Telegram: what is slow, and the format that fixes it        2026-11-30

Measured on the test account from the MacBook (2026-11-29/30) for I5 and the
storage v2 design ([`docs/plan/STORAGE_V2.md`](../plan/STORAGE_V2.md)).

**The worker's video route** (`/api/assets/:id/video/playback`, a 30 MB
`.mov`, two parts, `encryptionMode: server`):
- `Range: bytes=0-1` answered in 2.1 s and 1.3 s, and `0-65535` in 2.3 s.
- For each request the worker downloads and decrypts a whole 19 MB part.

**Through the core** (`dc-cli bench scroll`, cache empty, a fresh process —
so the slow-by-design key derivation is included):

| | |
|---|---|
| 60 thumbnails at once | 4.2 s, 14.4/s, p50 2.2 s, p95 4.2 s, 0 rate-limited; one worker manifest call per thumbnail |
| a preview opened mid-fling | 1.8 s |
| a video's first bytes | **10.9 s** (P1 1.9: 9.2 s) |
| for comparison, 60 thumbnails from the worker, 8 at a time | 6.7 s, p50 0.8 s, p95 1.1 s |

**Telegram's file server answers byte ranges** (bot file link, one 19 MB
part):
- `bytes=0-1048575` → `206`, first byte 0.53 s, total 1.09 s;
- the whole part → 6.0 s (3.3 MB/s);
- four 5 MB ranges in parallel → 5.4 s (the link, not Telegram, was the
  limit).

**Why the video waits:** a v1 part is one AES-GCM message. The bytes can be
decrypted at any offset, but only checked once all of the part has arrived.

**How others solve it:**
- **STREAM** (Hoang, Reyhanitabar, Rogaway, Vizár, 2015):
  - [age](https://github.com/C2SP/C2SP/blob/main/age.md) uses 64 KiB chunks
    with an 11-byte counter and a 1-byte last-chunk flag in the nonce;
  - [Tink's AES-GCM-HKDF streaming AEAD](https://developers.google.com/tink/encrypt-large-files-or-data-streams)
    derives a per-file key from a random salt, which is what one library-wide
    key needs.
- **Telegram:** bots download ≤ 20 MB a file, and a `file_path` link lasts at
  least an hour. Range support is measured above, not documented.

**What follows:**
- Checked blocks for every file (SPEC D32) start a video after its first
  block, at no extra sends.
- A grid thumbnail's time is Telegram's first byte (~0.5 s) plus one worker
  manifest call. The index (I6) removes the call, and thumbnail packs (R-3)
  remove most of the downloads.

## 16. Storage v2 research — R-1, R-2, R-3, R-4, R-6, R-7        2026-11-30

For [`docs/plan/STORAGE_V2.md`](../plan/STORAGE_V2.md) §8, measured from the
MacBook on the test account.

**R-2: Telegram ranges** (one 19 MB part of a video, bot file link):

| | |
|---|---|
| first byte, by range size | 16 KB 0.62 s · 64 KB 0.65 s · 256 KB 0.65 s · 1 MB 0.61 s — **latency-bound, not size-bound** |
| total, by range size | 16 KB 0.62 s · 64 KB 1.02 s · 256 KB 1.02 s · 1 MB 1.28 s |
| 20 × 64 KB ranges one after another | 16.3 s (0.81 s each) — **never read block by block in sequence** |
| 40 × 64 KB ranges at once, same file | **1.0 s for all 40, all `206`, no throttling** |
| one 1.2 MB range (≈ a screen of 60 packed thumbnails) | first byte 0.68 s, total 1.55 s |

**R-1: block size** (the core's own `aes-gcm` 0.11.1, release build, Apple M2
— the same ARM crypto instructions as recent iPhones), decrypt and check:

| block | throughput | time a block |
|---|---|---|
| 16 KiB | 1.8 GB/s | 9 µs |
| **64 KiB** | **2.9 GB/s** | **23 µs** |
| 256 KiB | 3.4 GB/s | 77 µs |
| 1 MiB | 3.8 GB/s | 278 µs |
| 19 MiB (v1 part) | 3.8 GB/s | 5.3 ms |

- Decryption runs ~1,000× faster than the network (~3 MB/s), so the block
  size costs nothing in CPU.
- Smaller blocks are checked and handed on sooner after their bytes arrive
  (64 KiB ≈ 20 ms of download at 3 MB/s, against ~330 ms for 1 MiB).

**R-4: where the test account's videos keep `moov`** (top-level boxes read
with small ranges through the worker): all 6 sampled, from 1 MB to 740 MB, are
`ftyp [wide] mdat moov` — **the index is at the end** (6–87 KB).
- With v1 a player needs the first and the last 19 MB part before its first
  frame.
- With v2, two small ranges in parallel (~0.6 s).
- Faststart at upload (moving `moov` to the front) makes it one.

**R-3 input: sizes** (the app's offline store, all 2,123 items):
- thumbnails: median **12.5 KB**, mean 13.1 KB, p95 21.2 KB, **28.4 MB in
  all**, so the whole library's thumbnails fit in **two** 19 MB Telegram files;
- previews: median 1.1 MB, p95 4.8 MB (25 stored).

**R-7: a pack in the same album as the parts.** Telegram: "documents and audio
files can be only grouped in an album with messages of the same type" (§14).
Every file we send is a document, so a batch's thumbnail pack can ride in the
batch's album: **no extra send**. Limits unchanged: up to 10 files, ~45 MB a
request (P1 1.9).

**R-6: a budget for converting old files:**
- Sends stay at 17 a minute per channel. An album of two 19 MB parts is one
  send, so conversion is bound by the uplink, not by Telegram.
- It shares the channel with new backups, so it may only run when the
  backup queue is empty (plus Wi-Fi, charging, idle).
- D1 cost: one row update per converted asset.

**Not measured here:** R-5 (the website's WebCrypto per block, Linux).

## 17. K0 live tests (CORE_PLAN §12) — first round        2026-11-30

Test account, test supergroup. The bot is an administrator with
`can_delete_messages: true`. Run 2026-11-29 22:38–22:50 UTC from the MacBook.

**Test 1 — deleting a 13-day-old message** (id 14362, a 9-byte file sent
2026-11-17 07:20 UTC and kept for this):
- `deleteMessage` → `400 Bad Request: message can't be deleted`;
- `deleteMessages [14362]` → the same 400 (here it did *not* return True);
- the message is still there afterwards;
- a forward made seconds earlier, and a test message seconds old, deleted
  fine.
- **Confirmed: in our supergroup a bot cannot delete messages older than 48
  hours, admin or not.** Bots can only add; real deletion is destroying keys
  (D36).

**Test 3 — editing that old message:** `editMessageMedia` replacing the
document with an 11-byte placeholder → **ok**, and `edit_date` is set. The
**old file id still downloads** after the edit (the original 9 bytes).
- An edit tidies what a person scrolling the chat sees.
- It does not make the old file unreachable by its id.

**Test 2 — a deleted message's file:**
- a fresh 1 KB random file was sent and its message deleted (ok, seconds
  old);
- its file id still downloads, byte-identical, right after deletion
  (re-confirms RESEARCH §14).
- **Re-checks due:** 1 hour (≈ 23:38 UTC 2026-11-29), 1 day, 1 week. The
  file id is kept privately.

**Test 4 — getFile** (one call per file, before any download):

| | |
|---|---|
| cold, one at a time (20 files never asked for before) | p50 **458 ms**, p90 485 ms, max 550 ms |
| warm (the same 20 again) | p50 445 ms: no server-side speed-up |
| getFile + the file's first byte, cold | p50 **973 ms**, p90 1.04 s, max 2.0 s |
| 120 getFile calls fired at once | all `200`, no 429, 1.7 s wall, p50 567 ms |

- **getFile adds ~0.45 s to every cold read.** That is why the plan fetches
  file paths ahead of need, and why packs (few files) matter.
- Its rate is not the limit.
- **Re-check due:** a file path taken at 22:41 UTC, reused after more than
  an hour.

**Test 7 — an album of one 200 KB "pack" plus two 19.93 MB files** (≈40 MB,
documents) → ok:
- 3 messages in one media group, 18.3 s including the upload from the Mac;
- a 64 KB range from the middle of the second file → `206` in 0.72 s,
  bytes identical;
- all three deleted afterwards (seconds old).

**Test 10 — micro tier sizes:**
- **Method:** every one of the 2,123 stored thumbnails, centre-cropped to a
  square, encoded with ImageIO on the Mac.
- **WebP** cannot be encoded by ImageIO on macOS or iOS (decode only), so it
  is not an option on the phone without a library.

| | median | at 50,000 items |
|---|---|---|
| 32 px HEIC q50 / JPEG q50 | 1.2 KB / 1.6 KB | 57 / 75 MB |
| 48 px HEIC q50 / JPEG q50 | 1.6 KB / 2.0 KB | 75 / 94 MB |
| **64 px HEIC q50 / JPEG q50** | **1.9 KB / 2.4 KB** | **88 / 117 MB** |
| 64 px JPEG q60 / q70 | 2.8 / 3.2 KB | 133 / 153 MB |

- HEIC is ~25 % smaller, but Chrome and Firefox cannot decode it, and the
  micro tier must open on the websites too.
- **Result:** 64 px (23 columns need 51–57 px; 48 px would be upscaled),
  **JPEG q50**: ~2.4 KB, ~117 MB at 50,000 items, ~5 MB for the test
  library.

**Re-checks, 2026-11-30 07:36 UTC (~9 h later):**
- **Test 2:** the deleted message's file still downloads, byte-identical,
  9 hours after deletion. The 1-day and 1-week re-checks are still due.
- **Test 4:** a file path from `getFile` taken at 22:41 UTC still served
  the file (`200`) after 535 minutes.
  - Telegram only promises "at least one hour", so the core keeps its
    55-minute path cache. A path that has expired is simply asked for
    again.

**Not run in this round (later phases or Linux):** 5, 6, 8, 11, 12, 13, 16
(with the code they test); 9, 14, 15 (Linux: D1, WebCrypto, first-sync CPU).

**Batch deletes and the 2.4-day re-check, 2026-12-02 09:12 UTC:**
- Whether a message still exists was checked without sending anything:
  `editMessageReplyMarkup` with no markup answers "message is not modified"
  for a message that is there, and "message to edit not found" for one that
  is gone.
- **Test 1b:** `deleteMessages [15446, 15447]`, both kept since 2026-11-30
  07:51 UTC (49 h old) → `400 message can't be deleted`. Both messages are
  still there. A batch of old ids fails loudly; it does not answer `true`
  while deleting nothing.
- **Test 1c:** one message seconds old plus one 49 h old in the same
  `deleteMessages` call → the same `400`, and **the fresh message was not
  deleted either**. One old id makes the whole batch fail. The fresh one was
  then deleted on its own (ok).
- **Test 1d:** a fresh id plus an id already deleted → `true`, the fresh
  message is gone; the same call repeated → `true` again. Ids already gone
  are skipped quietly, so a retried delete is safe, and `true` proves
  nothing (CORE_PLAN §9, step 5).
- **For the core's deletes (K5):** only batch ids it knows are well under
  48 h old; on `can't be deleted`, split the batch and retry one at a time.
  The worker's delete route already falls back to one photo per call.
- **Test 2, 2.4 days:** the file of the message deleted 2026-11-29 still
  downloads (`200`, 1,024 bytes, the size sent). Its hash is kept privately
  for the 1-week re-check (due ~2026-12-06). The 1-day re-check was missed;
  this one is later than it.

**Live test 14, the Mac's part (Safari), 2026-12-02 (K3 Gate 2):**
- **What ran:** a local page and its service worker read the committed v2
  vectors (`core/compat/v2-vectors.json`) with WebCrypto only: HKDF and
  AES-GCM per block, and PBKDF2 plus AES-GCM with AAD for the key wraps.
- **Result:** every part opened, a damaged block was refused, and every key
  unwrapped, in Safari 27 on the Mac and in iOS Safari on the Simulator.
- **Speed per 64 KiB block, in the service worker:**
  - Mac Safari 25–29 µs; iOS Safari on the Simulator 23 µs;
  - Linux measured Chrome at 68 µs and Firefox at 199 µs;
  - PBKDF2 with 600,000 rounds took 88–101 ms.
- **So the 64 KiB block holds on every browser** (CORE_PLAN §5.2). The real
  iPhone's Safari was not run: WebCrypto needs HTTPS there.

**Test 6 (K5b, 2026-12-04, before the upload journal is designed)** — test
account, test supergroup, documents of random bytes named `k5b-6*`, from the
MacBook. No D1.
- **6a, an album of three documents, the middle one empty:**
  `sendMediaGroup` → `400 Bad Request: file must be non-empty`, and **no
  message of it exists** between two marker messages (counted by
  `forwardMessages` over the ids between them, which skips missing ids).
  **A failing album is all or nothing**, at least for a document Telegram
  refuses.
- **6b, an answer lost:** the whole `sendMediaGroup` request (two 4 KB
  documents) was written to a raw TLS socket, which was closed before reading
  the reply. The retry that followed never reached Telegram: this network
  reset its TLS handshake. Afterwards **exactly one copy of the album
  existed**, so it was the send whose answer was lost. **Telegram carries out
  a request whose answer never arrives**, and the Bot API has no idempotency
  key, so a retry after a lost answer sends a second album.
- **So the journal must treat a lost answer as "sent, ids unknown".** It
  keeps each attempt's random document names and the chat's last known
  message id; a sweep finds the attempt's messages above that id and deletes
  them within 48 hours (test 1c). Messages are found the way this test's
  clean-up did: `editMessageReplyMarkup` with no change answers "not found"
  for a missing id and creates nothing; `forwardMessage` of an existing one
  shows its file name, and the forward is deleted at once.
- **Clean-up:** the test's three markers were deleted at the end; the lost
  album's two messages, whose ids were never returned, were found that way
  and deleted (with the sweep's own marker). The chat holds nothing of the
  test.
- **On the way:** this python.org Python has no CA store (Telegram sends its
  self-signed root in the chain): the macOS system roots, exported with
  `security find-certificate`, fixed it. Python's connections to
  `api.telegram.org` were reset several times in a row while curl's were not;
  the core's sends must already expect resets (they retry).

