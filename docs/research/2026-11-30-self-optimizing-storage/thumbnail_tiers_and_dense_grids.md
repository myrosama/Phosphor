# Thumbnail tiers and dense grids: how photo apps make a huge grid show up instantly

Researched 2026-11-30. Labels used below: **[RE]** = reverse-engineered by a third party (not documented by the vendor). **[src]** = read from the project's source code on its default branch that day. **[doc]** = vendor documentation. Our system for comparison: ~250 px JPEG/WebP thumbnails, median 12.5 KB (2,123 items = 28 MB), 25-byte ThumbHash per item, previews ~1.1 MB median, Telegram first byte ~0.6 s per request.

## 1. Apple Photos library internals (thumbnail tables, tiers, the dense "Years" zoom)

### Takeaway
Modern Apple Photos does almost exactly what we are considering. It keeps three **fixed-slot table files** (`.ithmb`), one per small tier: a **32×32 square crop (1,052 B per slot)**, a **64×48 aspect-fit (4,124 B)** and a **120×90 aspect-fit (14,428 B)**. They are stored as **BC7 GPU-compressed textures** (1 byte per pixel, no decode step) and addressed by `ZASSET.ZTHUMBNAILINDEX × slot size`. Larger thumbnails ("5005") are separate per-asset JPEG files. All of this is reverse-engineered on macOS 26 / Photos 11. Nothing confirms that iOS uses the same formats.

### Cited Findings
- **[RE]** The macOS Photos library keeps table thumbnails in `resources/derivatives/thumbs/*.ithmb`. Each file is a headerless array of fixed-size slots, and "file size is always an exact multiple of the slot size." Tested on "macOS 26.x / Photos 11" with thumbnailConfiguration **v31** — [Thracky/ithmb_decode FORMAT.md](https://github.com/Thracky/ithmb_decode/blob/main/FORMAT.md); [Thracky/ithmb_decode README](https://github.com/Thracky/ithmb_decode)
- **[RE]** The three table formats, from FORMAT.md — [Thracky/ithmb_decode FORMAT.md](https://github.com/Thracky/ithmb_decode/blob/main/FORMAT.md):
  - `3356`: "32×32 grid-index thumbnails (small)". Slot 1,052 B = 1,024 B payload (8×8 BC7 blocks) + 28 B trailer.
  - `4133`: "64×48 (aspect-fit, medium)". Slot 4,124 B (3,072 B payload, 1,024 B pad, 28 B trailer). Content is 64×48 or 48×64.
  - `4532`: "120×92 (aspect-fit, large)". Slot 14,428 B (11,040 B payload, 3,360 B pad, 28 B trailer). Content is e.g. 120×90 or 90×120, with the canvas rounded up to a multiple of 4 (92).
  - `5005`: "Not table-backed; dynamically sized."
- **[RE]** The plist `thumbnailConfiguration` holds `PLThumbnailManagerThumbnailFormatKey = 5005`, `PLThumbnailManagerThumbnailFormatsKey = [5005, 4532, 4133, 3356]` and `PLThumbnailManagerVersionKey = 31` — [FORMAT.md](https://github.com/Thracky/ithmb_decode/blob/main/FORMAT.md)
- **[RE]** Pixel format: "BC7 (DXGI_FORMAT_BC7_UNORM, BGRA, premultiplied)". That means 4×4 texel blocks of 16 bytes in raster order. Pad blocks copy the edge texels. Images are stored already rotated upright (EXIF orientation applied) — [FORMAT.md](https://github.com/Thracky/ithmb_decode/blob/main/FORMAT.md)
- **[RE]** Each slot is `[BC7 payload][zero pad][28-byte trailer]`. The trailer holds the 16-byte asset UUID (= `ZASSET.ZUUID`), u32 width, u32 height, and u32 reserved = 0. Slot offset = `ZTHUMBNAILINDEX × slot size`. Deleted or free slots are all zeros and get reused from a free list. As a cross-check, `ZTHUMBNAILINDEX × 64` appears at byte 3 of `ZASSET.ZIMAGEREQUESTHINTS` — [FORMAT.md](https://github.com/Thracky/ithmb_decode/blob/main/FORMAT.md)
- **[RE]** In a test library, all three formats had **identical slot counts**: 23,819 slots each, 16,003 non-empty and 7,816 empty, matching 15,820 database rows with a non-null `ZTHUMBNAILINDEX` plus free-list reuse. So one index addresses every tier — [FORMAT.md](https://github.com/Thracky/ithmb_decode/blob/main/FORMAT.md)
- **[RE]** A second, independent decoder found the same layout: record k starts at k × stride, with BC7 pixels, a 16-byte UUID, then u32 LE width and height, and `stride = P + 28`. The UUIDs matched assets with `ZTHUMBNAILINDEX` 0–6 in one real library. The author notes the format "resembles ASTC … but it isn't." The packed cache holds images "up to 120 × 120." In one 13,087-item iCloud library, about 11,500 items existed **only** in this packed cache (530 full originals, about 1,000 cached previews) — [calebzaleski/photodiff](https://github.com/calebzaleski/photodiff)
- **[RE]** `ZTHUMBNAILINDEX` is an integer column on the generic asset table in the Photos 5 schema — [osxphotos wiki: Photos 5 database schema](https://github-wiki-see.page/m/RhetTbull/osxphotos/wiki/Photos-5-database-schema)
- **[RE, iOS]** On iOS, per-asset thumbnail JPEGs sit under `/var/mobile/Media/PhotoData/Thumbnails/V2/…` with fixed names. `5003.JPG` sits under `V2/PhotoData/CPLAssets/<asset>/`, and its presence alone may suggest the original was never opened on the device — [Forensic Focus forum](https://www.forensicfocus.com/forums/general/file-path-question-please-advise-iphone-var-mobile-media-photodata-thumbnails-v2-photodata-cplassets/). `5005.JPG` is the thumbnail for a camera-roll image in `V2/DCIM/100APPLE/<name>/` (from a search-result summary of the page) — [The Forensic Scooter, 2022-12-05](https://theforensicscooter.com/2022/12/05/do-you-have-a-full-sized-assetor-just-a-thumbnail-did-optimized-iphone-storage-process-occur/)
- **[RE, legacy]** Old iPod/iOS 1.x `.ithmb` formats were also fixed-slot tables: F3004 at 55×55 (8,192-byte slots), F3008 at 640×480, F3009 at 120×160, F3011 at 75×75. This is a third-party table and does not describe the modern formats — [Steee29/ithmb_converter](https://github.com/Steee29/ithmb_converter)
- **[community]** On macOS, larger derivatives are per-asset files in `resources/derivatives/`, named `<UUID>_1_105_c.jpeg` — [Apple Community thread 252555759](https://discussions.apple.com/thread/252555759). One user describes the derivatives folder as holding medium-resolution copies such as 1024×768 — [Apple Community thread 254439499](https://discussions.apple.com/thread/254439499). Neither source decodes what "1_105_c" means.
- **[doc]** PhotoKit's public API for grids is `PHCachingImageManager`: "optimized for batch preloading large numbers of assets … prepare asset images in the background in order to eliminate delays … use a caching image manager when you want to populate a collection view … with thumbnails" — [Apple: PHCachingImageManager](https://developer.apple.com/documentation/photos/phcachingimagemanager)
- **[doc]** The `.opportunistic` delivery mode "may call your result handler once to provide a low-quality image suitable for displaying temporarily while it prepares a high-quality image. If low-quality image data is immediately available, this first call may occur before the requestImage… method returns" — [Apple: deliveryMode.opportunistic](https://developer.apple.com/documentation/photos/phimagerequestoptionsdeliverymode/opportunistic). `.fastFormat` "provides only a fast-loading image, possibly sacrificing image quality … check PHImageResultIsDegradedKey" — [Apple: deliveryMode.fastFormat](https://developer.apple.com/documentation/photos/phimagerequestoptionsdeliverymode/fastformat)

### Inferences
- The densest Apple grids (the Years/Months style zooms) almost certainly draw from table `3356` (32×32 square crops, labelled "grid-index"), then `4133` and `4532`. Apple does **not** hold a 3×-native thumbnail for its densest zoom: a ~17 pt tile is ~51 px at 3×, so 32 px is upscaled about 1.6×. At that density the eye does not see the difference. Which zoom maps to which table is my inference from the labels and sizes. No source states it.
- Why it is instant: every tier is one memory-mappable file, and a slot's offset is a single multiplication. BC7 needs no CPU decode (the GPU samples it directly), and a slot holds exactly one tile. The densest view of 10k items reads about 10 MB of `3356` with no decode.
- Apple's per-slot sizes for our 2,123-item library would be: `3356` → 2.2 MB, `4133` → 8.8 MB, `4532` → 30.6 MB (slot size × 2,123). BC7 is 8 bits per pixel, a fixed-size *GPU* format, not a *network* format. A 32–64 px JPEG/WebP is several times smaller to download (see section 5). For our pack, the takeaway is the **layout** (fixed slots, one index for every tier, all tiers built at import), not the BC7 encoding.
- Apple builds every small tier for every asset, even when the original is not on the device (photodiff's 11,500 cache-only items). This is the model for "micro tier for the whole library."

### Gaps
- No source decodes the **iOS** `.ithmb` format IDs or pixel format for current iOS (26). On iOS it might be ASTC rather than BC7. Not verified. Both decoders are macOS-only.
- No primary or RE source says which zoom level reads which table, or the pixel size of `5005` on iOS/macOS. A vague search for the "ThumbJPGTable" name found nothing.
- What the `_1_105_c` / `_1_201_a` derivative suffixes mean and how large those files are: not confirmed. osxphotos docs were not reached.

## 2. Google Photos (sizes, `=w..-h..` resizing, dense-grid loading)

### Takeaway
Google serves every size from one base URL with size suffixes (`=w2048-h1024`, `-c` crop at 1–16383 px). So a client asks for exactly the tile size it will show. Its web grid shows only about 50 photos in the DOM at once, inside nested sections and segments. The original engineering post's details on placeholders and thumbnail sizes could not be read (Medium returned 403).

### Cited Findings
- **[doc]** Library API base URLs need "a download parameter, or both the maximum width and the maximum height". "You must specify the dimensions that you plan to display in your application." Example: `…=w2048-h1024`. The crop `-c` "size (in pixels) should be in the range [1, 16383]" and the image "is scaled down and cropped (maintaining the aspect ratio)". `=d` downloads with Exif except location. `=dv` gives transcoded video. Base URLs "remain active for 60 minutes" — [Google Photos Library API: Access media items](https://developers.google.com/photos/library/guides/access-media-items)
- **[secondary, repost]** From a repost of Antin Harasymiv's "Building the Google Photos Web UI" (Google Design, 2018): only nearby photos are attached to the DOM, and "there are probably never more than 50 photos present" while scrolling through tens of thousands. Photos are grouped into sections → segments → tiles, each absolutely positioned relative to its parent, so whole groups detach at once (CSS `contain`). Layout takes about 10 ms per 1,000 photos and 50 ms per 10,000, but only a few hundred are laid out at a time (2–3 ms). Section heights are estimated, then corrected. The frame budget is "around 10ms". It cites about 50 KB per thumbnail (1,000 photos ≈ 50 MB of memory) — [Steemit repost](https://steemit.com/art/@whatspal/buildingthegooglephotoswebui-sinr80fhdv); original (unreadable, HTTP 403) — [Medium: Building the Google Photos Web UI](https://medium.com/google-design/google-photos-45b714dfbed1)

### Inferences
- The `=wN-hN` pattern means Google keeps no fixed tiers on the client side. Its servers resize (and cache) per requested size. We cannot copy this, because Telegram serves fixed bytes and has no resizer. Our tiers have to be made ahead of time at upload, the way Apple and Immich do it.
- Estimated section heights plus small virtualized groups is the same trick as a UICollectionView that knows all item aspect ratios and dates up front. The layout must never wait for thumbnails.

### Gaps
- The Medium original returned 403. The auto-mode permission check denied an archive.org copy, and a timkadlec.com bookmark of it failed (connection reset). Not obtained: the original article's text on placeholder colours, low-res-first loading, and what happens on very fast scrolling or scrubbing (Medium blocked the fetch, and the repost leaves those parts out). No primary source found for Google Photos **mobile** thumbnail sizes, sprites/mosaics, or how its dense (month/year) zoom loads. I found no evidence that Google uses sprite sheets for the grid.

## 3. Open-source apps: Immich, Ente, PhotoPrism, Nextcloud Memories, LibrePhotos

### Takeaway
Every open-source app keeps **one file per thumbnail per tier** and adds a ThumbHash (Immich, LibrePhotos) or a tiny colour tile (PhotoPrism 3×3) as the instant placeholder. None ships a packed micro tier for the whole library. The nearest thing to packing is Nextcloud Memories' `multipreview`, which streams many thumbnails in **one HTTP response**. Immich's timeline API sends every tile's aspect ratio and ThumbHash, in column arrays per month bucket, before any thumbnail loads. Grid tiers vary a lot: PhotoPrism 50/100/224/500 px squares, LibrePhotos WebP squares, Immich WebP at 250 px short side (360 px on current main), Ente up to 720 px JPEG capped at 100 KB.

### Cited Findings
**Immich**
- **[src]** Current `main` defaults: thumbnail `format: Webp, size: 360, quality: 80, progressive: false`; preview `format: Jpeg, size: 1440, quality: 80, progressive: false` — [immich server/src/dtos/config.dto.ts](https://github.com/immich-app/immich/blob/main/server/src/dtos/config.dto.ts)
- **[src]** The thumbnail default was `size: 250` in v1.120.0, v1.130.0 and v2.0.0 (`server/src/config.ts`) — [immich v2.0.0 config.ts](https://github.com/immich-app/immich/blob/v2.0.0/server/src/config.ts). Immich has since raised it to 360.
- **[src]** **Immich's `size` is the SHORT side.** The resize helper defaults to `fit = 'outside'` (`private transform({ size, fit = 'outside', edits = [] })`). In sharp/libvips semantics, 'outside' keeps the aspect ratio with both sides ≥ size, so a 4:3 photo becomes 333×250 at the old default and 480×360 today. The ThumbHash is computed from a separate `fit: 'inside', size: 100` render — [immich server/src/repositories/media.repository.ts](https://github.com/immich-app/immich/blob/main/server/src/repositories/media.repository.ts)
- **[src]** How the timeline loads. `GET /timeline/buckets` "Retrieve[s] a list of all minimal time buckets" (each has `timeBucket` and `count`). `GET /timeline/bucket` returns one bucket's assets as **column arrays**: `id[]`, `ownerId[]`, `ratio[]` (width/height), `isImage[]`, `thumbhash[]`, `fileCreatedAt[]`, local offset hours, `duration[]`, stack, `livePhotoVideoId[]`, `country[]`. So the client knows every tile's count, aspect ratio and ThumbHash before it fetches any thumbnail — [immich timeline.controller.ts](https://github.com/immich-app/immich/blob/main/server/src/controllers/timeline.controller.ts); [immich time-bucket.dto.ts](https://github.com/immich-app/immich/blob/main/server/src/dtos/time-bucket.dto.ts)
- **[src]** Immich now offers **JPEG XL** as an image format (`ImageFormat { Jpeg, Jxl, Webp }`) — [immich server/src/enum.ts](https://github.com/immich-app/immich/blob/main/server/src/enum.ts). Its constants file has `THUMBNAIL_DECODING_TIER = 4` with the comment "The fastest JPEG XL tier skips smoothing filters, which also keeps small thumbnails sharper" — [immich server/src/constants.ts](https://github.com/immich-app/immich/blob/main/server/src/constants.ts)
- **[doc]** "By default Immich creates 3 thumbnails for each asset": a blurred thumbhash placeholder, small thumbnails (used for "grouped views like the main timeline and albums"), and large previews (single-photo view and ML). WebP "produces smaller files than jpeg, but is slower to encode" — [Immich docs: System settings](https://docs.immich.app/administration/system-settings)
- **[src]** The mobile grid tile (`Thumbnail` widget) takes a `thumbhashProvider` for remote assets with a stored thumbHash and no local copy, then fades the real thumbnail in over it (`_doFadeIn`) — [immich mobile thumbnail.widget.dart](https://github.com/immich-app/immich/blob/main/mobile/lib/presentation/widgets/images/thumbnail.widget.dart)

**Ente** (end-to-end encrypted, so the closest model to us)
- **[src]** Web upload makes the thumbnail on the client: `maxThumbnailDimension = 720`, `maxThumbnailSize = 100 * 1024`, JPEG starting at quality 0.7 and dropping by 0.1 (not below 0.5) while the blob is over 100 KB and each step still saves ≥10% — [ente web thumbnail.ts](https://github.com/ente-io/ente/blob/main/web/packages/gallery/services/upload/thumbnail.ts)
- **[src]** Mobile constants: `thumbnailSmallSize = 256`, `thumbnailLargeSize = 512`, `thumbnailQuality = 50`, `compressedThumbnailResolution = 1080`, `thumbnailDataLimit = 100 * 1024`, and `galleryThumbnailDiskLoadDeferDuration` / `galleryThumbnailServerLoadDeferDuration` = 80 ms — [ente mobile constants.dart](https://github.com/ente-io/ente/blob/main/mobile/apps/photos/lib/core/constants.dart)

**PhotoPrism**
- **[doc]** Sizes: `colors` 3×3 (colour detection), `tile_50` 50×50 (list view), `tile_100` 100×100 (places), `tile_224` 224×224 (AI, mosaic view), `tile_500` 500×500 (cards view), `fit_720` 720×720 aspect-kept (mobile). All of these are "Always" generated. Larger `fit_*` sizes (1280…15360) are on-demand or optional. The documented example path is a `.jpg`: `storage/cache/thumbnails/1/a/3/<hash>_100x100_center.jpg`. The size is part of the file name, which points to one file per size per image — [PhotoPrism: Thumbnails](https://docs.photoprism.app/developer-guide/media/thumbnails/)

**Nextcloud Memories**
- **[src]** `multipreview(array $files)` takes many `{reqid, fileid, x, y, a}` requests, **sorts them by area ascending** (smallest first) and streams one `application/octet-stream` response. Each item is framed as `[1 byte JSON length][JSON {reqid, len, type}][image bytes]`. Items whose previews are missing are skipped — [memories lib/Controller/ImageController.php](https://github.com/pulsejet/memories/blob/master/lib/Controller/ImageController.php)

**LibrePhotos**
- **[src]** Static thumbnails are WebP in `thumbnails_big` and `square_thumbnails`. The old "250 px squares made up to 1.6: the grid's blurred preview" (`square_thumbnails_small`) were **replaced by the ThumbHash** and are no longer made — [librephotos api/models/thumbnail.py](https://github.com/LibrePhotos/librephotos/blob/dev/apps/backend/api/models/thumbnail.py)

### Inferences
- Ente's 80 ms delay on starting a server thumbnail load in the gallery is most likely a scroll guard: cells that fly past in under 80 ms never start a network request. We need this even more, with a 0.6 s first byte from Telegram. The constant's purpose is inferred from its name; the code using it was not read.
- Memories' framing (length-prefixed records, smallest first, one round trip) is the request-time version of our "pack" idea. For Telegram, where we cannot build packs on demand, the same framing would have to be built at **upload** time.
- No open-source app here has a whole-library micro pack. The closest are LibrePhotos and Immich, which lean on ThumbHash for the instant layer, and PhotoPrism's always-built `tile_50` (a separate 50 px file per photo).

### Gaps
- Pixel sizes of LibrePhotos `thumbnails_big` / `square_thumbnails`: not found in the model file.
- How many buckets the Immich web client loads ahead of the viewport (client code in `web/src/lib/managers/timeline-manager/`) was not read; only the server API shape was. When Immich moved from 250 to 360 px: not pinned down (somewhere after v2.0.0).
- Whether *our* "~250 px" is the long side or the short side: not given in the brief. If it is the long side, it is noticeably smaller than Immich's old 250 px short side.
- How many items the Memories client batches into one `multipreview` call, and at what sizes: not read.

## 4. Placeholders, sprite/mosaic tiles, and progressive formats

### Takeaway
ThumbHash is now the usual instant placeholder: 21–25 bytes, it holds the aspect ratio, average colour and alpha, and it beats BlurHash at the same size. Immich and LibrePhotos use it, and LibrePhotos dropped its 250 px blurred squares in favour of it. Apple uses real (tiny) images rather than hashes, plus degraded-then-full delivery. I found no source for any major app using sprite sheets for its grid. Progressive JPEG is available but **off** by default in Immich.

### Cited Findings
- ThumbHash "encodes more detail in the same space", "also encodes the aspect ratio", "gives more accurate colors" and "supports images with alpha". BlurHash at 3×3/4×3/3×4 components "is roughly the same size as a ThumbHash encoded using base64". The demo hash is 21 bytes. Luminance uses up to 7 DCT terms per dimension, chroma 3. The average colour can be read straight from the DC terms (`l_dc`, `p_dc`, `q_dc`). Downside: its parameters "are not configurable". Implementations exist in JS, Rust, Swift and Java — [ThumbHash (Evan Wallace)](https://evanw.github.io/thumbhash/)
- Immich creates a thumbhash for every asset as the first of its 3 tiers — [Immich docs](https://docs.immich.app/administration/system-settings). Its mobile grid shows the thumbhash first, then fades the thumbnail in — [immich thumbnail.widget.dart](https://github.com/immich-app/immich/blob/main/mobile/lib/presentation/widgets/images/thumbnail.widget.dart)
- LibrePhotos' blurred 250 px square grid preview was "replaced by the ThumbHash" — [librephotos thumbnail.py](https://github.com/LibrePhotos/librephotos/blob/dev/apps/backend/api/models/thumbnail.py)
- PhotoPrism keeps a 3×3 `colors` thumbnail for every photo — [PhotoPrism: Thumbnails](https://docs.photoprism.app/developer-guide/media/thumbnails/)
- Apple's model is degraded first, then full quality (`.opportunistic`), or degraded only (`.fastFormat`, flagged by `PHImageResultIsDegradedKey`) — [Apple: opportunistic](https://developer.apple.com/documentation/photos/phimagerequestoptionsdeliverymode/opportunistic); [Apple: fastFormat](https://developer.apple.com/documentation/photos/phimagerequestoptionsdeliverymode/fastformat)
- Immich's thumbnail and preview configs both have `progressive: false` by default — [immich config.dto.ts](https://github.com/immich-app/immich/blob/main/server/src/dtos/config.dto.ts)

### Inferences
- In the densest zoom (about 54 px tiles), a ThumbHash looks nearly like a real 32 px image. ThumbHash alone (2,123 × 25 B ≈ 53 KB, already in our metadata) can fill the 23-column view the moment layout finishes. The micro tier then adds real detail. The order ThumbHash → micro → thumb → preview matches Apple's degraded→full pattern.
- A sprite sheet (one image, many tiles) is just a pack whose records are pixels instead of separate files. For us the useful property is the same one Apple's tables have: **fixed or indexed offsets** inside one Telegram file, so one download (or a byte range) fills many tiles. A single big JPEG sprite would break that, because one changed item means re-encoding the whole sprite.

### Gaps
- No sources gathered on JPEG XL progressive decoding or AVIF/HEIF embedded thumbnails for grids, so I make no claims about them. ThumbHash's maximum decoded size (I believe 32 px on the long side) is not stated on the page I read.

## 5. Tier sizes for a phone grid at 3× (1, 3, 5, 15, 23 columns)

### Takeaway
Grid tiles are square and cropped to fill, so a tier has to be judged by its **short side**. Pixels needed per tile at 3× are roughly screen px / columns: **51–57 px at 23 columns, 79–88 px at 15, 236–264 px at 5, 393–440 px at 3**, and full width (preview) at 1. The range runs from a 393 pt to a ~440 pt wide phone. Apple serves its densest grids from a **32×32 square-crop** table and medium zooms from **64×48 / 120×90** aspect-fit tables (short sides 48 / 90). Immich's timeline thumb is 250 → 360 px on the **short** side. So a **64×64 square-crop micro tier** covers 23 columns fully and 15 columns with ~1.3× upscale. An aspect-fit micro tier would need a short side of about 80 px or more to do the same. Whether our 250 px thumb covers 5 columns depends on whether 250 is the long side or the short side.

### Cited Findings
- Apple's small tiers: 32×32 square, 64×48 aspect-fit, 120×90 aspect-fit; per-asset JPEG ("5005") above that — [FORMAT.md](https://github.com/Thracky/ithmb_decode/blob/main/FORMAT.md)
- PhotoPrism's always-built grid tiles: 50, 100, 224, 500 px squares; 720 fit for mobile — [PhotoPrism: Thumbnails](https://docs.photoprism.app/developer-guide/media/thumbnails/)
- Immich timeline thumbnail: 250 px **short side** (`fit: 'outside'`) through v2.0.0, 360 px on current main, WebP q80 — [immich media.repository.ts](https://github.com/immich-app/immich/blob/main/server/src/repositories/media.repository.ts); [immich v2.0.0 config.ts](https://github.com/immich-app/immich/blob/v2.0.0/server/src/config.ts); [immich config.dto.ts](https://github.com/immich-app/immich/blob/main/server/src/dtos/config.dto.ts)
- Ente thumbnails: ≤720 px, ≤100 KB JPEG (web upload); 256/512 px sizes on mobile — [ente thumbnail.ts](https://github.com/ente-io/ente/blob/main/web/packages/gallery/services/upload/thumbnail.ts); [ente constants.dart](https://github.com/ente-io/ente/blob/main/mobile/apps/photos/lib/core/constants.dart)
- Google: clients request exactly the displayed size (`=wN-hN`, crop range 1–16383) — [Google Photos Library API](https://developers.google.com/photos/library/guides/access-media-items)

### Inferences
- **Arithmetic.** Assumes 393 pt / 1179 px wide (6.1") and ~440 pt / ~1320 px wide (Pro Max) iPhones at 3×, with gaps ignored. Phone widths come from general knowledge, not a cited source. Square tiles are cropped to fill, so the column to read is the tier's **short side**:

  | Columns | Tile at 3× (px, 393→440 pt) | Square 64 micro | 250 thumb if short side (Immich-style) | 250 thumb if long side (4:3 → 250×188) |
  |---|---|---|---|---|
  | 23 | ~51 → ~57 | 1:1 (sharp) | overkill | overkill |
  | 15 | ~79 → ~88 | ×1.2–1.4 upscale | overkill | overkill |
  | 5 | ~236 → ~264 | — | ~1:1 | ×1.26–1.4 upscale |
  | 3 | ~393 → ~440 | — | ×1.6–1.8 (why Immich went to 360) | ×2.1–2.3 upscale |
  | 1 | ~1179 → ~1320 | — | preview | preview |

- **Micro tier size:** make it a **64×64 centre-crop square**, like Apple's 32×32 "grid-index" table, which is also square. Dense grids crop to squares anyway, so an aspect-fit micro wastes its long side. A 64 px *long-side* aspect-fit micro (64×48 at 4:3) would upscale ~1.65× at 15 columns. To match the square it would need a short side of about 80 px or more. Apple's 120×90 table (short side 90, just above the ~79–88 px need at 15 columns) may be the reason a 90 px short side exists, but that is inference. A 48 px square is enough for 23 columns only. Apple chose 32 px for its densest table, so a 64 px square is generous. The cost to weigh is bytes, not sharpness.
- **Micro tier bytes (estimate, not measured):** a 64×64 WebP/JPEG at quality ~50–70 should be roughly 1–2 KB. The whole 2,123-item library would then be ~2–4 MB: one or two Telegram downloads (~0.6 s first byte each) instead of 2,123 round trips. For comparison, Apple's on-disk BC7 equivalents would be 2.2 MB (`3356`) or 8.8 MB (`4133`) for the same library. I measured nothing here; encode a sample of our own library to confirm.
- **Pack layout, borrowed from Apple:** fixed or indexed slots, one index shared by every tier (Apple's three tables all use the same `ZTHUMBNAILINDEX`), records carrying their asset id (Apple's UUID trailer) so a wrong offset is caught, and free-slot reuse for deletions. On the phone, a decoded local copy kept as fixed-size raw pixels (in the spirit of Apple's BC7 tables) lets the 23-column view draw with no per-tile decode at all.
- **The normal 250 px tier per upload batch:** this matches how the other apps already treat thumbnails (one tile per asset). Packing per batch saves round trips for views that show photos from the same time, which batches usually are. Upgrading the default thumb to ~360 px (as Immich did) would make the 3-column view sharp. It would cost roughly double the bytes, an estimate from area (360²/250² ≈ 2.07×).
- **Load order that matches the evidence:** ThumbHash (already in metadata, instant) → micro pack (one download for the whole library) → 250/360 thumb only for tiles visible at ≤5 columns, after an ~80 ms scroll guard (Ente) → preview at 1 column. At 15 and 23 columns, never fetch the 250 px thumbs.

### Gaps
- No measured byte sizes for 32/48/64 px WebP/JPEG/JXL tiles; the 1–2 KB figure is an estimate. Before choosing, measure on our real library at 2–3 quality levels.
- No source on how Apple or Google decide when to switch tiers during pinch-zoom (thresholds, hysteresis).
