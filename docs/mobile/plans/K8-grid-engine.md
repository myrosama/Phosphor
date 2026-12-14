# K8: one grid engine for phone and cloud photos, instant at every level (proposal, 2026-12-12)

The operator, 2026-12-12: *"the app is lagging when I go to year level, it should be able to directly open the
photos like the photos native app do like smart stuff for that i dont ned any lag, i need perfecgt alghorithm to
be able to open and show bothl ocal and the cloud photos on the same grid, if the photo is both on cloud and the
local then show from local, implemennt a perfect iron still alghotrithm that opens all the local stuff at instant
without lags or trouble and build around that the same idea like optimized packs and etc and propose ur plan to
me"*.

Status: **approved by the operator, 2026-12-12** (*"approved, delete from both, start with the mosaics"*). Step 1
is built and on the phone; step 2, the mosaics, is next.

**Decided with it (D50):** deleting a photo that is on both the phone and the cloud deletes it from both, with
iOS's own confirmation for the phone copy, as Photos with iCloud does. Until the worker has its Trash (D30), the
cloud copy goes for good behind the warning; the Linux machine is asked to bring the Trash forward.

## What is slow today, and why (measured)

| Where | What the operator sees | Cause |
|---|---|---|
| The year level (33 columns) | lag, empty grey bands while scrolling | One layer and one image request per tile. The smallest picture size the grid keeps is 96 px, so each 39 px tile asks for a 96 px picture: about 2,300 requests, decodes and layers per screen. |
| Opening a phone photo | a blur for 2–3 s (recordings 2026-12-08) | All PhotoKit work went through one queue in order; the opened photo waited behind the grid's tiles. Before the first phone scan of a launch, each tile also looked its photo up by id on that queue. |
| Opening a cloud photo | sometimes slow | The preview comes from the core (pack or Telegram) unless it is in the memory or disk cache. The neighbours are fetched after it (`next`); nothing is fetched before the tap. |
| Launch | "0 Items" and a spinner, then the phone photos 2–4 s later | The cloud index loads in 0.2 s; the phone list came from a scan (now saved and shown at once, B3). |

## The design

### 1. One item, two sources; the phone is preferred

- Every grid cell is one item. It knows its cloud id, its phone id, or both. They are paired by the backup's
  record (phone id ↔ cloud id) and, for photos backed up from elsewhere, by checksum.
- **A picture is always drawn from the phone when the phone holds it locally.** A photo kept in iCloud only
  ("Optimize iPhone Storage") is drawn from our cloud if it is there; else PhotoKit downloads it, with the ring.
- A phone copy deleted means the cloud copy draws; a cloud copy deleted means the phone copy draws again, marked
  "not backed up" and queued for backup.

### 2. Picture tiers, the same on both sides (the packs' idea, on the phone)

| Tier | Size | Used for | Phone photo | Cloud photo |
|---|---|---|---|---|
| micro | 64 px | the year and month levels | PhotoKit's fast format, once | the pack's micro record (v2), or made from the thumbnail (v1) |
| tile | ~360 px | 3 and 5 columns | PhotoKit's caching manager | the pack's thumbnail (270 × 360) |
| preview | screen size | the viewer, at once | PhotoKit, from the local file | the core's 2,048 px preview |
| original | full | after a moment, or on zoom | PhotoKit (iCloud download with progress) | the core |

- **A micro store on the phone.** Every item's micro sits in a few large page files with one index: the same
  layout as the cloud's packs, memory-mapped, no per-photo files. Cloud items' micros come straight out of the
  packs the phone has already read; phone items' micros are written once. It is filled in the background and
  is what the year and month levels draw from.

### 3. The year and month levels as mosaics

- The overview levels do not draw 2,300 tiles. Each month is drawn once into one bitmap at that level's size,
  from the micro store, off the main thread, and kept on disk.
- A screen of the year level is then about ten bitmaps. Scrolling and zooming there costs what Photos'
  costs. A month whose photos change has its mosaic redrawn.
- **While pinching between levels,** the mosaic crossfades with the 15-column grid the same way the levels
  crossfade now.

### 4. One scheduler for both sources, by priority

- **Classes, highest first:**
  1. the photo opened;
  2. tiles on screen;
  3. the neighbours of the photo opened;
  4. the tiles ahead in the scroll's direction;
  5. background (micros, mosaics).
- **Separate lanes** for PhotoKit (local) and the core (network), so neither waits for the other. The opened
  photo has its own lane on both (step 1 did this for PhotoKit; the core already has its classes).
- **Cancelled when scrolled away.**
- **During a fast fling** only micros and mosaics are drawn; sharper tiles are asked for once the scroll slows,
  as Photos does.

### 5. Opening: instant

- **Touch-down prefetch:** when a finger lands on a tile, its preview is asked for before the tap is complete
  (about 100 ms head start). Its neighbours follow once it is open.
- **What shows when:**
  - The tile itself shows at once (the flight from the grid).
  - A phone photo's local preview follows in tens of milliseconds.
  - A cloud photo's cached preview is instant; an uncached one arrives in the core's time, with the ring after
    2 s.
  - The original follows quietly after a moment (the old app's logic, now back).

### 6. Launch: instant

- The cloud index (local) and the saved phone list draw the grid at once.
- PhotoKit's objects are fetched in one batch (step 1). The mosaics are on disk, so the year level is instant
  at launch too.

## Targets (checked on the operator's iPhone with the app's log and Time Profiler)

| What | Target |
|---|---|
| Open a phone photo (local file): sharp | ≤ 100 ms |
| Open a cloud photo, preview cached | ≤ 50 ms |
| Open a cloud photo, preview not cached | ≤ 700 ms on 5G, the ring after 2 s |
| Scrolling and zooming at every level | no hang over 50 ms (the log's hang detector) |
| Launch to a full grid | ≤ 300 ms |

## Steps

| # | Step | Size | State |
|---|---|---|---|
| 1 | The viewer's own PhotoKit lane; one PhotoKit fetch for the saved phone list at launch; one fast picture for small tiles; each photo opened timed in the log (`open: phone|cloud … ms`) | S | **built, on the phone 2026-12-12** |
| 2 | Mosaics for the year and month levels (from the tiles already cached, before the micro store exists) | M | **built 2026-12-12**: at the overview levels `GridRenderer` draws blocks of rows (about 512 px: 12 rows at 33 columns, 6 at 15) into one bitmap each, off the main thread, from the pictures at hand, and redraws a block as the rest arrive (batched, every 60 ms at most). A screen is a handful of layers instead of ~2,300. The levels below keep their tiles. Simulator, 2026-12-13: `testMosaicLevels` at 33 (year pills) and 15 (month pills), then 5 and 3. The first version of that check (2026-12-12) was one level off at every shot: it closed the menu with a blind tap on the grid, and a tap at an overview level zooms in. It now steers by the column count (from a tile's width). On the operator's phone next, with the log's hang lines per level. |
| 2a | **Fix 2026-12-13: black blocks at the year level while scrolling** | S | **built, on the phone**. The operator: *"fast scrolls expose a lot of black squares that slowly fill up"*, with a screenshot of a solid black band at the newest end (no grey squares: a block never drawn). Cause (my step 2): a block's finished drawing was dropped whenever a newer one had started, so while pictures kept arriving faster than a drawing took, nothing was ever shown. Now one drawing at a time per block, a finished one is always shown, and the block is drawn once more if pictures came meanwhile. Slow blocks go to the log (`mosaic block: N pictures in X ms`, `left unfilled`), to measure how much of the rest is PhotoKit's per-photo cost, which step 3 removes. The Simulator draws too fast to show the fault; `testMosaicLevels` still passes. **Confirmed on the phone (2026-12-13, 05:44 session):** blocks of 243–429 pictures filled in 180–285 ms, with
drawings of 67–107 ms. Those drawings are longer than the 60 ms window, so the old code would have dropped every
one while pictures arrived. No hangs at 33 columns in that session; the 00:25 session before the fix had
290–1,064 ms. Other evidence from the phone's log (2026-12-13 00:25): the cloud index holds 458 photos and the phone 5,771 not backed up, so the year level is nearly all phone photos; hangs of ~300 ms remain at 33 columns. |
| 2b | **Fix 2026-12-13: the white or black flash between zoom levels** | S | **built, on the phone.** The operator: *"there is still a flashing white or dark between sharp zoom"*. Recorded on the Simulator (`testZoomFlash`, frames analysed for blank grid area): every zoom drew the new level's mosaic blocks from scratch, and each showed the background (white, or black in dark mode) until its first drawing finished, filling in over ~0.4 s. Now finished drawings are kept (24 blocks, ~2 MB each at 3×) by level, place and their first and last photo, and a block shown again uses its drawing in the first frame. A level's first visit after launch still fills in; step 3 (micros and mosaics on disk) removes that. **Then the operator's recording at 12:07 (that build, the phone hot, on mobile data) and the phone's log:** blocks took 1–2.2 s to fill, single drawings 0.7–1.7 s, many blocks left the screen with "0 of 381–429 pictures after 1 s", the viewer stayed blank 3 s, and the whole grid went white for ~0.5 s when zooming out. Revisits came from the cache only where the grid landed exactly as before (Simulator: 2 of 7 blocks at a new place, 7 of 7 coming back). **The cause (choke point):** the year and month levels asked the server for each photo's *whole* thumbnail (one request each, ~2,300 a year-level screen), decoded whole (~390 KB each); the memory caches (200 + 220 MB) hold ~500, so every zoom asked again, and on mobile data that queue held back the viewer and the 5-column tiles. **Fixed:** (1) those levels use the tile-sized copies kept on the phone (the old grid's minis: 72 px, ~2 KB on disk), fetched four at a time after what is on screen; a photo without a hash takes its thumbnail; drawings now 5–16 ms on the Simulator. (2) The level leaving is held over the new one until its blocks are drawn, at most 0.4 s (`TimelineView.holding`). (3) A block's drawing is skipped once it has left. (4) Each overview level logs how many blocks came from the cache. **Open:** a first visit to photos whose thumbnails are not on the phone yet (the background fill runs on Wi-Fi with a cool phone) still fills in: step 3 (packs, as Photos' thumbnail tables). |
| 3 | The micro store (local packs, both sources), filled in the background; the mosaics drawn from it | L | **approved 2026-12-14 with the GPU grid** (the operator: *"yes approve the gpu plan, plan it with packs"*): plan `2026-12-14-gpu-grid-and-packs.md`. The mosaics are replaced by one Metal layer drawing every level from 64 px squares in the phone's packs. **Built 2026-12-14** (tasks 1–5, `802c928c`..`af0ba865`; task 6 deferred, see the plan's Progress). |
| 4 | One scheduler with lanes and classes; prefetch in the scroll's direction; sharper tiles only when the scroll slows | M | proposed |
| 5 | Touch-down prefetch of the preview | S | proposed |
| 6 | The item model's edges: paired by checksum, a phone copy or a cloud copy deleted, the phone always preferred | M | proposed |

Each step is checked on the phone against the targets above before the next begins.

## Phone photos like cloud ones (D50), built 2026-12-12

The operator's recording of 2026-12-08: hold-to-preview and Select "not working at all". Both were switched off
for phone-only photos (the selection's actions were cloud actions). Now:

- **Select:** a tap and a sideways drag select phone photos too.
- **The hold menu** (with the system's haptic preview): Share, Favourite, Delete, Hide.
- **The viewer:** share, delete, its "…" menu, and the heart.
- **`PhoneActions`:** PhotoKit's share (the edited version, as Photos does), favourite, hide and delete.
- **Delete (D50):**
  - a photo on both goes from the phone first (iOS asks; a "no" keeps every copy), then from the cloud;
  - anything in the cloud is asked here first, because it goes for good until the worker has a Trash;
  - a phone-only selection gets iOS's own question only;
  - the grid drops the tiles once the photos are gone, not before.
- **Sharing a photo that is on the phone** uses the phone's file (R12).
- **Not yet:** "Add to Album" for a phone-only photo (it waits for its backup).
- **Checked, Simulator, 2026-12-13 (`testPhonePhotoActions`):**
  - The check uses a phone-only test image added with `simctl addmedia` (the Simulator's backup is off).
  - The hold menu shows Share, Favorite, Delete and Hide.
  - Favorite goes through PhotoKit, the app stays up, and the menu then reads "Unfavorite", so a phone photo's
    heart follows PhotoKit. It was set back afterwards.
  - Select shows "1 Photo Selected". Nothing was deleted.
- **Why the first check failed (2026-12-12):** the grid was at 15 columns when the finger went down. The hold
  menu is off at the overview levels; the hold then ends as a tap, and a tap there zooms in one level. The
  screenshot showed 5 columns, which hid this. The record had called the cause unknown.
- **Advisor finding, fixed before it reached the operator:** PhotoKit's change blocks (`dispatch_block_t`, not
  Sendable) were written in `@MainActor` code. Swift 6 then ties them to the main actor, and PhotoKit runs them
  on its own queue, which is the same crash as the backup's (`44c592e`). They are `@Sendable` now. The build
  without this was on the phone for a few hours on 2026-12-12; the fixed one replaces it.
- **Security review, 2026-12-12:** sharing from the phone first used PhotoKit's file name as is. It now goes
  through `safeFilename`, as the cloud path does, so a name with `/` or `..` cannot write outside the share
  folder.
- **Corrected 2026-12-13:** this note used to say the selection's "…" acts on cloud photos only. That was
  wrong, because phone photos are in the grid's cells. It did no harm, since K8 showed no select-mode "…" until
  D3 brought it back, and that menu now keeps phone ids away from cloud actions (K8-bugs.md, D3).
- **Open question for the operator:** in our app a hold at the year or month level does nothing and then zooms
  in like a tap. Was that the "hold not working" of 2026-12-08, or was it on phone photos at 5 or 3 columns?

