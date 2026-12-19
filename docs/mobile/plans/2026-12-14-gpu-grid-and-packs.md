# The grid on the GPU, drawn from packs on the phone: Implementation Plan (Mac, 2026-12-14)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

The operator, 2026-12-14: *"yes approve the gpu plan, plan it with packs"*. This is K8 step 3
(`K8-grid-engine.md`) and P3 of `2026-12-13-smooth-grid-and-backup.md`, with the GPU drawing added.

**Goal:** never an empty or white/black frame while scrolling or zooming at any level, at 40,000+ photos. Every
cell always shows at least its 64 px square, drawn by the GPU from packs kept on the phone.

**Architecture:**
- **The phone's packs (`SquareStore`):** every photo's 64 × 64 square, as raw pixels, in a few large files. They
  are filled ahead of time: on demand, while the app is idle, and at night. Reading needs no decoding.
- **One Metal layer under the whole grid (`GPUGrid`):** each frame it draws every placement
  `ZoomEngine.placements()` returns, mid-pinch both levels with their opacities, from squares already in GPU
  memory. This is why the GPU is needed: a pinch's in-between layout depends on the fingers (`ZoomPath.phases`), so
  no level can be drawn ahead of it. The GPU draws any layout in under a millisecond.
- **The sharp tiles stay on top:** at 5, 3 and 1 columns, the existing CALayer tiles show the sharp pictures,
  selection, badges and accessibility. Until a sharp picture arrives, the square shows through from below.
- **The year and month mosaics are deleted** (block drawing, block cache, the 0.4 s hold).

**Tech Stack:** Swift 6, Metal (CAMetalLayer, instanced quads, one `texture2d_array`), CoreGraphics, PhotoKit;
Rust dc-core + UniFFI for the cloud packs (task 6).

**Spec:**
- `docs/mobile/plans/K8-grid-engine.md` (§2 tiers, §3 mosaics, step 3);
- `docs/mobile/plans/2026-12-13-smooth-grid-and-backup.md` §A3 (the one algorithm);
- `docs/plan/STORAGE_V2.md` P4 (cloud packs).

## What "kept in GPU memory" means (correcting what I told the operator)

"All small squares in GPU memory" does not fit at 40,000 photos. What is resident is a window around the screen.

| Number | Value |
|---|---|
| One square | 64 × 64 × 4 B = 16 KiB |
| One page (one GPU texture slice, 2048 × 2048) | 1,024 squares = 16 MiB |
| The packs on disk | 10,000 photos = 160 MiB; the operator's ~6,200 ≈ 100 MiB; 40,000 = 640 MiB (Photos' own thumbnail tables are of this order) |
| In GPU memory | 8 pages = 128 MiB ≈ 8,000 squares; a year-level screen is ~2,400 (33 × 72) |
| Freed | the mosaic block cache (24 × ~2 MiB) and the blocks' bitmaps |
| A year-level fling | a new screen is ~38 MiB read from flash (~20–40 ms on a background queue); a cell whose page is still on its way shows the grey for those few frames |

## Global Constraints

- **Square format:**
  - edge `SquareStore.side = 64` px, centre crop, BGRA8 premultiplied in Display P3;
  - CoreGraphics side: `premultipliedFirst | byteOrder32Little` (as the mosaic draws today);
  - Metal side: `.bgra8Unorm`, with `CAMetalLayer.colorspace` = Display P3.
- **Calibration knob:** if 15 columns looks soft on the phone, `side` goes to 80 (25 KiB a photo). The operator
  judges; it is one constant.
- **Store location and protection:**
  - in `Library/Caches/packs/`;
  - file protection `.completeUntilFirstUserAuthentication`, so the night task can write while the phone is locked.
- **Reads use `pread`, never `mmap`:** a file purged or truncated under a mapping crashes (SIGBUS).
- **Wiped at sign-out and account switch**, the files and the GPU pages both (Gate 3 2026-12-13: another
  account's pictures in memory).
- **A photo's square is keyed by item id + picture version:**
  - cloud: its ThumbHash;
  - phone: `PHAsset.modificationDate`;
  - a new version gets a new square, and the old one is never drawn.
- **GPU work only while the app is active:** no command buffer when `applicationState == .background`. The night
  task writes bytes only.
- **At most 8 resident pages.** A memory warning drops all pages but the ones drawn in the last frame. A page
  drawn in the last 3 frames is never overwritten.
- **Per-frame cost:**
  - item lookups and store lookups happen only when a level's visible range changes, never per frame;
  - a frame only recomputes positions and encodes one draw.
- **Background work yields to the finger** (`OfflineSync.userBusy` / `TimelineView.motion`).
- **Tests run on `SampleLibrary`, the Simulator or dc-sim, never against the live account** (D1 read quota).
- **Logs:** never a photo's name or place. Counts and times only.
- **Process:**
  - Gate 3 (security + spec reviewers) after each task; HIGH and MEDIUM fixed before the next;
  - commits without AI trailers;
  - records updated each task: this file, K8 row 3, `EXECUTION_STATUS.md`, `NOW.md`.

## Acceptance (from the phone's own log)

- **A new `PerfLog` number per gesture:**
  - "… Ruckler N ms/s · längstes Bild N ms · **leer N**";
  - `leer` = cell-frames drawn with no square;
  - it must be **0** at every level once the packs are filled.
- **Stutter:** Ruckler ≤ 5 ms/s at 33, 15, 5 and 3 columns on the operator's iPhone (release build). No HÄNGER
  line while scrolling or zooming.
- **Simulator:**
  - `testStutter40k` no worse than today (zooms 0–13 ms/s);
  - `testZoomFlash` frames with no blank grid area.

## Review Focus

1. **A photo edited elsewhere** (ThumbHash or modification date changes) must never show its old square. The
   new one fills on the next visit. Test: task 1, `newVersionGetsNewSlot`.
2. **Sign out, then sign in to another account:** nothing of the previous account is drawn, neither from disk
   nor from the GPU pages. Test: task 2, `signOutDropsSquares` (UI test).
3. **The library changes under the GPU grid** (a new photo taken, a delete, a phone copy paired with its cloud
   copy so the item's id changes): the right squares, no crash, no stale index. Test: task 2,
   `libraryChangeRedrawsFromStore`.
4. **A memory warning mid-fling:** residency shrinks, frames keep drawing (grey for what was dropped), no crash.
   Test: task 2, `memoryWarningKeepsDrawing`.
5. **Disk full, or the app killed mid-write:** the index is never corrupt (written whole and atomically); a
   half-written square is never referenced. Test: task 1, `reopenAfterInterruptedPut`.

---

### Task 1: The phone's packs (`SquareStore`)

**Files:**
- Create: `apps/ios/Packages/FluidTimeline/Sources/FluidTimeline/Media/SquareStore.swift`
- Test: `apps/ios/Packages/FluidTimeline/Tests/FluidTimelineTests/SquareStoreTests.swift`

**Interfaces:**
- Produces:
  - `final class SquareStore: @unchecked Sendable`, locked with `NSLock` like `Flag`;
  - `init(folder: URL)`;
  - `static let side = 64`, `static let perPage = 1024`;
  - `struct Slot: Hashable, Sendable { let page: Int32; let index: Int32 }`;
  - `func slot(id: String, version: String) -> Slot?`;
  - `func put(_ image: CGImage, id: String, version: String) throws -> Slot`: centre-crops and scales into a new
    slot, writes the 16 KiB, then records it;
  - `func readPage(_ page: Int32, into buffer: UnsafeMutableRawPointer)`: the 16 MiB page, squares contiguous;
  - `func square(_ slot: Slot) -> CGImage?`: for tests and stand-ins;
  - `var pageCount: Int32`;
  - `func flush()`: writes the index atomically, debounced by its callers;
  - `func wipe()`.
- Layout:
  - `pages/NNNN`: each square is 16 KiB contiguous at `index * 16 KiB`;
  - `index.json`: `[id: {v, page, index}]` plus `next` (the next free slot);
  - a square is in the index only after its bytes are written.
- Cost: no UIKit, so `swift test` runs it on the Mac.

- [ ] **Step 1: Write the failing tests**

```swift
@Suite struct SquareStoreTests {
    @Test func putThenReadBack()                 // put a solid red 300×200 image → slot(id:v:) non-nil; square(slot) is 64×64, centre pixel red
    @Test func newVersionGetsNewSlot()           // put id "a" v "1", then v "2" → different slots; slot(id:"a", version:"1") == nil
    @Test func idsWithSlashesAreFine()           // PhotoKit ids "ABC/L0/001" round-trip
    @Test func pagesRollOver()                   // 1,500 puts → pageCount == 2; readPage(1) holds square 1,024's bytes at offset 0
    @Test func reopenAfterInterruptedPut()       // put 10, flush, put 1 more without flush, new SquareStore(folder:) → 10 slots, the 11th nil, next put works
    @Test func wipeEmptiesEverything()           // wipe → slot == nil for all, pageCount == 0, folder empty
}
```

- [ ] **Step 2: Run them and see them fail.** Run `cd apps/ios/Packages/FluidTimeline && swift test --filter SquareStoreTests`. Expected: FAIL, "cannot find 'SquareStore'".
- [ ] **Step 3: Implement `SquareStore`** as in Interfaces. Crop as the mosaic does today (`GridRenderer.render`: the centre square).
- [ ] **Step 4: Run them and see them pass.** Run the same command. Expected: all 6 pass, and the earlier suites still pass.
- [ ] **Step 5: Gate 3 and records, then commit:** `feat(ios): the phone's packs: every photo's 64 px square, raw, in a few files`.

### Task 2: `GPUGrid`, the Metal base under every level

**Files:**
- Create: `.../FluidTimeline/Timeline/GPUGrid.swift`, `.../FluidTimeline/Resources/Grid.metal`
- Modify: `.../Timeline/TimelineView.swift`:
  - make it in `init`;
  - put its layer at index 0 of `stage.layer`;
  - call it in `refresh()` inside the existing `CATransaction`;
  - `public static func takeEmptyCells() -> Int`.
- Modify: `.../Timeline/GridRenderer.swift`: overview levels return before `updateMosaics` (no blocks made; the code is deleted in task 3).
- Modify: `apps/ios/App/Core/PerfLog.swift`: `motionEnded` appends ` · leer N` from `TimelineView.takeEmptyCells()`.
- Modify: `apps/ios/App/FotosApp.swift` `signOut`: `TimelineView.wipeSquares()`, which wipes the store and drops the GPU pages.
- Test: `.../Tests/FluidTimelineTests/GPUGridLayoutTests.swift`; `apps/ios/UITests/LibraryK8Tests.swift`.

**Interfaces:**
- Consumes:
  - task 1's `SquareStore`;
  - `ZoomEngine.Placement`;
  - `GridRendererDelegate.rendererItem(at:)` and `rendererLoad(at:id:tier:handler:)` with `tier: 96`, which fills a missing square on demand: the handler `put`s it and writes it into the resident page.
- Produces:
  - `@MainActor final class GPUGrid`, with `let layer: CAMetalLayer` and `init(store: SquareStore, delegate: GridRendererDelegate)`;
  - `func draw(_ placements: [ZoomEngine.Placement], levels: [GridLevel], viewport: CGRect)`;
  - `func dropPages()`;
  - `static func cells(for placement: ZoomEngine.Placement, level: GridLevel, viewport: CGRect, scale: CGFloat) -> [(index: Int, frame: CGRect)]`: a pure function, the same snapped frames as `GridRenderer.frame(of:)`;
  - `MediaItem.pictureVersion: String?` (new field):
    - `CoreMediaLibrary`: the ThumbHash;
    - `PhotoKitLibrary`: the modification date;
    - `SampleLibrary`: `"s"`.

**How it draws (decided here):**
- **Draw order and blending:**
  - one instanced draw per frame, levels in placement order (the denser one first, opaque, the next with its opacity);
  - premultiplied alpha blending.
- **Instance data:**
  - each instance is `{ rect (viewport pt), slice: UInt16 (0xFFFF = grey), cell in page: UInt16, opacity: Float }`;
  - UVs are inset half a texel, so neighbouring squares never bleed.
- **Frame sync:** `presentsWithTransaction = true`, so the Metal frame lands in the same Core Animation commit as
  the tile layers and month labels: no one-frame double image while scrolling.
- **Pages:**
  - loaded on a serial background queue (`pread` into a staging buffer, `replace(region:)` per square into a
    free slice of one `texture2d_array` of 8 slices, LRU);
  - the grid redraws itself with its last placements when a page lands.
- **Per-frame cost:** the visible cells' `(slot or nil)` are cached per level and recomputed only when the
  visible range changes, the library changes, or a square arrives.

- [ ] **Step 1: Write the failing test**

`cellsMatchTileFrames`: for placements at 33, 15 and 5 columns, scale 1 and 0.6, with and without `wraps`,
`GPUGrid.cells` returns the same indices and frames (± 0.5 pt) as the CALayer tiles' `frame(of:)` at the same
placement. Expose `frame(of:)` as `static` for the test.

- [ ] **Step 2: Run it and see it fail.** Run `swift test --filter GPUGridLayoutTests`. Expected: FAIL, "cannot find 'GPUGrid'".
- [ ] **Step 3: Implement `GPUGrid.cells`, the shader, the residency and the wiring.** Run the test again. Expected: PASS.
- [ ] **Step 4: UI checks on the Simulator** (`-DCSampleLibrary 40000`):
  - `testMosaicLevels`, `testZoomFlash`, `testOverviewEnd` pass;
  - screenshots at 33 and 15 columns show photos, not grey;
  - `testStutter40k`: zooms ≤ 13 ms/s;
  - the log's `leer` is 0 on a second pass over the same places.
- [ ] **Step 5: New UI tests:**
  - `signOutDropsSquares`: sign-out wipes the folder (`SquareStore.pageCount == 0` via a debug launch flag);
  - `libraryChangeRedrawsFromStore`: `SampleLibrary` inserts 50 items mid-scroll, no crash, `leer` returns to 0;
  - `memoryWarningKeepsDrawing`: `simctl` memory warning mid-fling, the app stays up.
- [ ] **Step 6: Install on the operator's phone; read `leistung.log`** after they use it (Ruckler and leer per level).
- [ ] **Step 7: Gate 3 and records, then commit:** `perf(ios): the grid's base is drawn by the GPU from the phone's packs`.

### Task 3: Delete the mosaics and the hold

**Files:**
- Modify: `GridRenderer.swift`: delete `Chunk`, `Canvas`, `Flag`, `BlockKey`, the block cache, `updateMosaics`, `render`, `forgetDrawings`, `isReady`, `lastPlacement`.
- Modify: `TimelineView.swift`: delete `holding`, `holdStarted`, `rendererDrew` and its delegate method.
- Modify: `GridRenderer.add`: a tile's layer background is clear until its picture arrives, so the square below shows (not the tiles' grey).
- Modify: `CoreMediaLibrary.miniRequest` / `cloudRequest`: drop the stand-in chain (mini, ThumbHash), which the base now provides; keep the requests themselves.

- [ ] **Step 1:** Delete the code above. Build. Run: `xcodebuild … build`. Expected: BUILD SUCCEEDED, no warnings added.
- [ ] **Step 2:** Run the UI checks from task 2 step 4, the app tests (`DCPhotosTests`) and `swift test`. Expected: all pass.
- [ ] **Step 3:** `testZoomFlash` frame check (a screen recording of the Simulator, the blank-area script re-made in the scratchpad). Expected: 0 frames with blank grid area.
- [ ] **Step 4: Gate 3 and records, then commit:** `refactor(ios): drop the CPU mosaics and the hold: the GPU base replaces them`.

### Task 4: Fill the packs ahead of time (idle and at night)

**Files:**
- Create: `.../FluidTimeline/Media/SquareFill.swift`
- Modify: `apps/ios/App/Backup/BackupEngine.swift` `handle(_:)`: the night task also fills (bytes only), stopped at the task's expiration.
- Modify: `apps/ios/App/FotosApp.swift`: start the fill when the app is idle on screen. It pauses while `motion` is set and on Low Power Mode or a hot phone (`ProcessInfo.thermalState >= .serious`).
- Test: `.../Tests/FluidTimelineTests/SquareFillTests.swift`.

**Interfaces:**
- Produces: `final class SquareFill`, with `init(store: SquareStore, library: MediaLibrary)`, `func run(until shouldStop: @escaping @Sendable () -> Bool) async -> Int` (squares written).
- Behaviour:
  - newest first;
  - 4 at a time;
  - skips items whose `(id, pictureVersion)` has a slot;
  - flushes the index every 200;
  - phone photos through PhotoKit's `fastFormat` at 64 px `aspectFill`;
  - cloud photos through the library's existing small-picture path.

- [ ] **Step 1: Write the failing tests:**
  - `fillsEveryItemNewestFirst`: `SampleLibrary` of 2,000, run to the end → 2,000 slots; the first page holds the newest 1,024;
  - `stopsAndResumes`: stop after ~300, run again → 2,000 total, no duplicates.
- [ ] **Step 2: Run them and see them fail.** Expected: FAIL, "cannot find 'SquareFill'".
- [ ] **Step 3: Implement it.** Run again. Expected: PASS.
- [ ] **Step 4:** On the phone, the log line `packs: N filled in X s` (counts only). Expected: the operator's ~6,200 within one idle session or one night.
- [ ] **Step 5: Gate 3 and records, then commit:** `feat(ios): the phone's packs fill ahead of time, idle and at night`.

### Task 5: The night repack (the operator's "tidying job at the end of each day")

**Files:**
- Modify: `SquareStore.swift`: add `func repack(order: [String: String], shouldStop: () -> Bool) throws -> Bool` (`order` is newest first, mapping id → version).
- Modify: `BackupEngine.handle(_:)`: run it after the fill.
- Test: `SquareStoreTests`.

**Rules:**
- Runs only when worthwhile: more than 10 % of slots are holes (deleted or old versions), or more than 2 % of squares sit out of timeline order.
- Writes new pages beside the old ones; one atomic index swap; then deletes the old pages.
- A stop before the swap leaves the old store untouched.

- [ ] **Step 1: Write the failing tests:**
  - `repackOrdersAndDropsHoles`: 1,500 squares, 400 replaced by new versions, shuffled order → after repack: `pageCount == 2`, squares in `order`'s order, every current version readable, old versions gone;
  - `stopBeforeSwapKeepsOldStore`: `shouldStop` true halfway → the same slots as before.
- [ ] **Step 2: Run them and see them fail.** Then implement; run them and see them pass.
- [ ] **Step 3: Gate 3 and records, then commit:** `feat(ios): the night task repacks the phone's packs in timeline order`.

### Task 6: Cloud packs: micros in bulk for cloud-only photos

Matters when cloud-only photos are many: after "Optimize storage" (B3), or on a new phone. Today the operator's
cloud-only photos number ~460.

**Files:**
- Modify: `core/dc-core/src/core.rs`: add `Core::micros(asset_ids: Vec<String>) -> Result<Vec<Micro>, CoreError>`:
  - groups the ids by pack;
  - reads each pack's micro records with one range read (micros sit first in a pack, `pack.rs`);
  - opens each under its photo's key;
  - v1 photos and photos with no pack are left out.
- Modify: `core/dc-ffi/src/lib.rs`: `backup_micros(asset_ids) -> Vec<Micro { asset_id, jpeg }>`.
- Modify: `apps/ios/App/Library/CoreMediaLibrary.swift`: `SquareFill`'s cloud path asks `micros` for up to 200 ids at a time before falling back to the thumbnail path.
- Test: `core/dc-core/src/core.rs` tests; `core/dc-sim/tests/`.

**Note:** cloud micros are 64 px on the *long* edge (`ImageEngine.microSide`), so a 4:3 photo's centre square is
48 px. That is fine at 33 columns. At 15 columns the fill later swaps in the thumbnail-made square.

- [ ] **Step 1: Write the failing core test** `micros_reads_a_packs_micros_in_one_range`:
  - a dc-sim batch of 3 photos;
  - `micros` of all 3 → 3 JPEGs equal to what was packed;
  - the fake Telegram saw exactly 1 range read;
  - an unknown id is left out, not an error.
- [ ] **Step 2: Run it and see it fail.** Run `cd core && cargo test -p dc-core micros_`. Expected: FAIL, "no method `micros`".
- [ ] **Step 3: Implement `micros` and the FFI.** Run `cargo test -p dc-core` and `cargo test -p dc-sim`. Expected: all pass.
- [ ] **Step 4: Wire it into `SquareFill`'s cloud path.** Check on the Simulator with a dc-sim library (never the live account).
- [ ] **Step 5: Gate 3 and records, then commit:** `feat(core): cloud-only photos' squares come from the packs, one range per batch`.

## Order and checkpoints

1. Tasks 1 → 2 → 3, then the phone build. **This is where the operator sees the change.**
2. Then 4 and 5, which make it complete for the whole library.
3. Then 6.

Each checkpoint: the phone's log (Ruckler, leer, HÄNGER) per level, written into this file.

## Progress (2026-12-14, Mac)

| Task | State | Commits | Checked |
|---|---|---|---|
| 1 The phone's packs (`SquareStore`) | done | `802c928c` | `swift test` (store tests incl. a fill from before a wipe refused) |
| 2 `GPUGrid` under every level | done | `c5d76c91` | the cell math shared with the tiles (`GridCells`, tested); Simulator: year and month levels drawn by the GPU, mid-fling fully drawn; 40,000 sample photos: scrolls 0–19, zooms 0–19 ms/s, `leer 0` |
| 3 Mosaics and hold deleted | done | `47fda52a` | 39 app tests, `testMosaicLevels`, `testZoomFlash` |
| 4 Filled idle and at night | done | `37556090` | fill tests; Simulator idle 60 s: index of 614 squares saved, "packs: 499 squares filled in 115 s" (cloud-heavy test library). Found and fixed on the way: the index was never saved; a square written after its page was read drew see-through |
| 5 Night repack | done | `d52a5b70` | repack tests (order, gaps, stop before the switch, leftovers removed on open) |
| 6 Cloud micros in bulk | **deferred to B3 "Optimize storage"** | — | Found: cloud photos' squares already come from the cloud packs (a v2 photo's grid picture is `packed_thumbnail`, one ranged read of its batch's pack, 270×360). Pack micros (64 px long edge: a 4:3 photo's square is 48 px) would be softer and only speed up libraries with thousands of cloud-only photos (the operator has ~460). |

**Gate 3, tasks 1–3 (two reviews):** security HIGH (a short ThumbHash with alpha past its end still crashed: fixed, the reviewer's
vector in `testShortHashWithAlphaIsRefusedNotACrash`); spec HIGH (pages reloading in a loop when a screen wants more than 8:
screen pages first, margin pages only into free slices, a slice drawn in the last 3 frames never evicted); MEDIUMs fixed
(edits elsewhere re-look-up squares via `.thumbChanged`; a photo on both phone and cloud is versioned by both; 3 slices after a
memory warning, texture freed off screen; one GPU frame per refresh); LOWs fixed (a refused session wipes the squares; a failed
page load frees its slice; 64 px pictures accepted when PhotoKit marks its one fast picture degraded). All in `af0ba865`.
Deferred LOWs: a 1 px offset between tiles and squares after a rebase (>400 rows at 5/3/1 columns); a failed write leaves its
cell grey for the session; phone photos seen before the first scan are written twice.
After the fixes, 40,000 sample photos on the Simulator: scrolls 0–4 ms/s at every level, zooms 11–22 ms/s (debug build),
`leer 0`. **Next:** the operator's phone (release build) for the real numbers; Gate 3 on tasks 4–5 running.

**Gate 3, tasks 4–5 and the fixes (two reviews, 2026-12-17):** spec HIGH + security MEDIUM: the fill and the repack
used whichever grid was alive (an album, a search, Hidden), and a repack dropped every square not in its list (a
month not loaded yet) or emptied the packs from an empty library. Fixed: only the library's own grid (the one with
the header, `TimelineView.keepsPacks`) fills and tidies; a repack keeps squares it was not told about and refuses an
empty list. MEDIUM (both): after iOS's deadline the night chain restarted the fill and repack: fixed (`expired`,
armed at the task's start). Also fixed: the fill scans 256 a pass; items with no version yet are left for later;
the index is encoded outside the lock; an off-screen grid holds no GPU memory; 5 slices after a memory warning (8 on
return); a picture change clears only that photo's cells; the fill stops at a wipe; an unreadable index keeps its
pages; the repack keeps few files open, checks free space, and moves the old folder aside under the lock.
**Reversed:** the fill runs on Wi-Fi only (a new phone's cloud squares are hundreds of MB). All in `3eafae15`.
After them, 40,000 sample photos on the Simulator: scrolls 0–11 ms/s, zooms 0–14 ms/s (15 → 5 and 5 → 1: 0),
`leer 0`. On the operator's phone 2026-12-17 (release build); its numbers next.

**Rulings taken while building (the ledger):** no worktree (the Xcode project is generated); Gate 3 after every
task pair; the cell math in `Core/GridCells.swift` shared with the tiles; the shader compiled at run time (no Metal
toolchain in builds); pages as a private texture array filled by blits (the Simulator has no shared textures); the
GPU's own delegate hands over final or ≥ 64 px pictures only; `SquareFill` closure-based (testable on the Mac);
`repack(order:)` takes an array; crash safety by a new pages folder switched by the index; the planned UI tests for
sign-out, library change and memory warning not written (reading, unit tests and Gate 3 instead); task 6 deferred.
Deferred LOWs: a 1 px offset between tiles and squares after a rebase; a failed write leaves a cell grey for the
session; the version uses the ThumbHash's first 10 characters (pre-existing); `leer` also counts cells under sharp
tiles.

**On the operator's phone, 2026-12-17 04:14 (release `3eafae15`, first use, packs empty):**
- **No freeze line at all.**
- **Photo opening:** a phone photo opened sharp in 73 ms.
- **5 and 15 columns:** scrolls at 0–2 and 1 ms/s.
- **First visit to the year level:** **151 ms/s**, longest frame 68 ms, `leer` 11,308. Then 0–5 ms/s, `leer` 17–34; one
  later scroll 19 ms/s with `leer 0`.
- **Two causes:**
  1. The phone was on mobile data at launch, and the Wi-Fi-only rule (from Gate 3) skipped the whole fill, phone
     photos included. Nothing restarted it when Wi-Fi came back.
  2. With empty packs the GPU grid asked for ~4,700 pictures at once (screen plus margin). The replies held the main
     thread.
- **Fixed in `d3311927`:**
  - phone photos fill on any network, cloud-only ones on Wi-Fi, and the fill restarts when Wi-Fi returns;
  - at most 48 pictures asked for at a time and 400 looked up a frame, the screen's first;
  - the margin is a quarter screen (it was half);
  - zooms with the Years · Months · All bar are logged too (they were not).
- **The bar's zooms on the Simulator (debug, test library):** 15 → 5 81 ms/s, 5 → 3 110 ms/s. Those levels are the CALayer
  tiles; no earlier figure (they were not measured). The phone's numbers decide what is next.

**On the operator's phone, 2026-12-17 04:21 and 04:33 (`d3311927`):**
- **Filling works:** `leer` is down from 11,308 to 17–244 per gesture.
- **No freeze lines.**
- **The backup sent 45 photos at 1–4 MB/s alongside.**
- **Stutter still too high in places:**
  - years: 0–12 ms/s on most scrolls, but 51 and 67 (a 112 ms frame);
  - months: 24 and 43;
  - 5 columns: 16;
  - a zoom out of 5 columns: 110;
  - a zoom out of 15: 15.
- **Not yet better than the old build's** 5–7 ms/s (spikes to 71).
- **Next:** a CPU profile on the phone while the operator scrolls.
  - Tried 04:35: `xctrace record --template 'Time Profiler' --instrument Hangs --device <phone> --launch --
    uz.daemonclient.photos`. The phone stayed locked, so the recording waited and was cancelled. The installed release
    build has `get-task-allow` (development signing), so attaching works once the phone is unlocked.
  - Attaching to the Simulator's app during `testMosaicLevels` failed twice, both on this setup:
    - "Cannot find process for provided pid";
    - with `--device`, the recorder hung after the app exited and saved nothing.
- **Suspects, by reading only (to confirm with the profile):**
  - `SquareStore.flush` writes the 3 MB index file under the store's lock, while `render()` takes that lock every
    frame (`generation`, `slot`);
  - `presentsWithTransaction` needs `waitUntilScheduled` on the main thread each frame;
  - the 5 and 3 column tiles (CALayers, sharp pictures decoded per tile) during bar zooms (Simulator: 81–110 ms/s).


**2026-12-17 12:40 (`f487c30b`), the app measures itself:**
- **Why:** the phone profile failed again (the recorder timed out waiting for the phone).
- **The new numbers:** every gesture's log line now ends with "Takt n× Ø a max b ms · GPU n× Ø c max d ms". That is
  the main-thread time per frame of the whole timeline frame, and the GPU base's part of it.
- **One fix from reading:** the index is now written outside the store's lock (only the atomic rename is under it).
- **Simulator, `testMosaicLevels`:**
  - the timeline frame costs Ø 1.4–7.3 ms, at most 38.7 ms, nearly all of it the GPU base's;
  - at 5 and 3 columns (~100 cells) it is still Ø 7 ms, so the cost is the frame's hand-off (drawable, scheduling,
    present), not the cells;
  - stutter at 33 columns (33 ms/s) came with frames of at most 6.6 ms: some of it lies outside the grid's drawing.
- **On the phone next.**

**2026-12-17 12:48: a CPU profile on the phone (Time Profiler + Hangs, 150 s)**
- **The grid's own work is not the stall:**
  - the timeline frame averages 0.4–2.6 ms;
  - in the worst scroll windows the main thread ran only 19–24 % of the time;
  - only 5–12 stretches ran past a frame.
- **The 12–60 ms stalls were:**
  - SwiftUI (14 of 33 medium ones): the bar's Years · Months · All brings in `ScalePage` and rebuilds `RootView`, with
    spring animations and a collection view's layout;
  - UIKit's long-press menu on every touch-down;
  - Core Animation commits.
- **But the app's own figures showed GPU-base frames of 13–53 ms while the main thread was not running, so it was
  waiting.** Every frame waits for its draw to be scheduled (`presentsWithTransaction`), and all pages share one
  tracked texture. A page copy in flight (1,024 squares) therefore held the next draws back.
- **Fixed in `3c1ad8e8`:** pages and squares are copied on their own queue into an untracked texture, and count as there
  only when their copy has completed (until then grey). Also the fill's index save moved off the main thread (a 0.66 s
  freeze in the log).
- **Still to do:**
  - the SwiftUI cost of the bar's level switch (`ScalePage`, `RootView`);
  - the long-press menu's work on touch-down.

**On the phone, 13:15 (`3c1ad8e8`, the phone hot: "backup holds: tooWarm"):**
- **Years:** 0–5 ms/s, except the first scroll after launch (23, pages still loading).
- **Months:** 0–9 ms/s.
- **All (5 columns):** 8–35 ms/s.
- **The GPU base's longest frame is 18 ms (was 53).**
- **Two freezes (0.96 and 0.38 s) were in the viewer, after a video's audio session started** (the known video-open
  freeze, not the grid).
- **Where 5 columns still waits:** the base draws ~70 cells there, so its 17 ms frames are waits. `74bbebea` logs
  which: "Drawable max" (a drawable from the system) and "Planung max" (the GPU scheduling the frame).

**On the phone, 13:22 (`74bbebea`, the phone warm again):**
- **The waits at 5 columns are for a drawable:** "Drawable max" 16.7–17.6 ms. The GPU scheduling wait is gone ("Planung"
  ≤ 0.7 ms after the copy fix).
- **Why:** at the tile levels each frame committed both the tiles and a GPU frame presented with them. On a warm phone
  the system freed drawables too slowly.
- **Fixed in the next commit:**
  - at 5, 3 and 1 columns the tiles show the photo's square from the packs while their sharp picture loads (grey when
    there is none yet);
  - the GPU base draws only the years and months levels and the zooms into them;
  - with neither on screen it clears once, then draws no frames.
- **Checked:** Simulator 41 checks pass; 5 columns screenshot correct.

**On the phone, 13:34 (`afd74302`, the phone not warm):**
- **Months:** 0 ms/s on 8 of 10 scrolls (one of 13 s), the others 5 and 24 (that one outside our frame: "Takt max
  1.7").
- **All (5 columns):** 0–9 ms/s after the first scroll after launch (28); no GPU frames there now.
- **The pinch from months into 5 columns: 293 ms/s.** Both levels are on screen, and the GPU frame waited for a
  drawable tied to the tiles' commit (26 ms).
- **Fixed in `e36334ee`:** the GPU base presents on its own (`commandBuffer.present`) while any tile level is on
  screen. It stays in the Core Animation commit (with the month labels) when only the years and months are.

**The operator's recording 13:51 and the phone's log, 13:43–13:51 (the phone mostly hot: "tooWarm"):**
- **Hot phone:** months stuttered 255–296 ms/s with drawable waits of 50–60 ms. Not hot (13:48): months 1–5 ms/s,
  5 columns mostly 0.
- **`e36334ee` reverted (`62c44092`):** a zoom from 5 columns waited 1,004 ms for a drawable right where the GPU base
  switched presenting modes.
- **Found:**
  - a 3.8 s freeze while scrolling 5 columns, with the GPU base idle;
  - a phone photo that took 22.5 s to open;
  - up to 170,000 grey cell-frames at the year level (cloud squares not filled off Wi-Fi).
- **The operator, the recording:**
  1. **Launch:** about 1–1.5 s of a white screen, then "Library 0 Items" with a spinner, then the grid (the year level
     with grey lower months for ~1 s). The log has a 0.95 s main-thread freeze at launch. Photos shows its grid at
     once.
  2. **Zoom at the newest end:** frames with the lower half of the screen white mid-pinch (the newest rows leave the
     bottom).
  3. **The bar's Years · Months · All:** a crossfade between the card pages and the grid (both half-transparent).
     Photos zooms between them (the photos move into their cards).
- **Next, in that order:** the launch (profile it on the phone), the zoom's newest end, the bar's transitions as
  zooms.

**The launch, profiled on the phone (2026-12-17 14:00, Time Profiler + Hangs, launched by the recorder):**
- **The main thread** was busy 159 ms in the first 250 ms (the core's session restore, dyld, SwiftUI), then nearly idle
  from 0.75 to 3.75 s. The phone's photos were merged only at ~4–5.5 s (`LocalPending.refresh`).
- **Cause:** `RootView`'s start task showed the phone's saved list only after `ImmichClient.me()` and a reload, both
  network calls. That is the operator's "cloud ones first, then the local photos".
- **Fixed in `f421a886`:** the saved phone list is applied right after the cached index, before any network (the account
  comes from storage). The later refresh stays, so an account switch still rebuilds.
- **Not yet explained:** the 0.95 s main-thread freeze at one launch (13:51). It was not in this trace.

**The bar's Years · Months · All switch (the operator: "the month grid to the all grid switch animation lags a lot"),
2026-12-17:**
- **Measured:** each switch is now logged like a gesture ("Wechsel Alle → Monate …"); new UI check
  `testBarSwitches`.
- **Cause:** every switch removed or rebuilt the Years/Months page (a SwiftUI `List` of cards) inside its 0.25 s
  animation. Its body worked out every photo's month again on each update.
- **Simulator before:** 46–125 ms/s per switch.
- **Fixed in `bca60d49`:**
  - two pages, Years and Months, kept alive and only faded;
  - their groups worked out once per list (a known limit, noted in the code: a swap mid-list keeping the count and
    both ends keeps the old cards);
  - both built 3 s after launch and scrolled to their newest end while hidden.
- **Simulator after:** every switch 0 ms/s, the first ones too; the Months page shows the newest months at the bottom.
- **Still different from Photos:** a fade, where Photos zooms the photos into their cards.

**On the phone, 14:27 (`bca60d49`, hot again from 187 s: "tooWarm"):**
- **The bar's switches:** All → Months 0 ms/s, Years → Months 13; the others 59–72 (Simulator: all 0).
- **Three freezes of 0.8–1.1 s on the year level with no gesture:** at 28 s, 188 s and 190 s, the second just after
  "backup holds: tooWarm".
- **These freezes are blocked time, not work:** in the 12:48 profile the log's 0.35 s freeze had no main-thread run
  longer than 58 ms. A Time Profiler only samples a thread that is running.
- **Next:** a System Trace on the phone (thread states and what they wait on) while the operator uses the app.

**A thread-activity recording on the phone (2026-12-17 15:01; Time Profiler + Thread Activity + Hangs, 40 s):**
- **The first try ran out of disk:** a full System Trace for 90 s wrote 3.6 GB to the temporary folder, and the Mac's
  disk filled.
  - Freed: the operator deleted the trace; then my leftover recordings and 147 test folders went (5.5 GB).
  - The packs' tests now delete their folders (`8ddf36df`).
- **The launch freeze (449 ms in the log):** the main thread was switched out 309 times in `fstatat`, under
  `dc_core::disk_cache::DiskCache::entries`. `DiskCache::open` read the whole media cache folder twice (leftovers, then
  sizes) while the app created the core on its main thread.
- **Fixed in `4c2473e4`:**
  - the core opens the cache without reading it, and measures it on its own thread;
  - only leftover temporary files older than the opening go, so a write in progress is never removed;
  - test `measuring_happens_apart_from_opening_and_spares_new_temporary_files`;
  - 325 core tests, 40 app checks.

**On the phone, 16:29 (`e7934793`, "Haupt max" = the main thread's longest busy stretch per gesture):**
- **The operator: "the app overall looks good for now".**
- **Most scrolls:** 0–11 ms/s, the main thread at most 5–14 ms busy at a stretch.
- **Every stutter left comes with a long busy stretch (21–56 ms): main-thread work, not the GPU:**
  - 5 columns: the timeline frame took up to 24–45 ms while new tiles were made (each new tile reads its square from
    disk on the main thread, `rendererSquare` → `SquareStore.square`): 41 and 119 ms/s;
  - the bar's switches: 21–27 ms of SwiftUI work each (Months → All 66 ms/s, All → Years 40).
- **Next, in order:**
  1. the tile squares read off the main thread (or kept in memory);
  2. the bar switch's SwiftUI work;
  3. the zoom's white lower half at the newest end;
  4. the bar's transitions as zooms (as Photos);
  5. the unexplained 425 ms launch freeze at one launch.
- **Gate 3** on `3eafae15..e7934793` started 2026-12-17.
- **The app's signing ends 2026-12-21 12:47 UTC:** rebuild and install before then.

**Gate 3 on `3eafae15..e7934793` (two reviews, 2026-12-17 evening), all fixed in the next commit:**
- **Security MEDIUM:** the untracked texture could take a copy into a slice still being drawn or copied → a slice is
  reused only when every frame that drew it has finished on the GPU (`finishedFrame`) and no square copy into it runs
  (`copying`).
- **Spec HIGH:** square requests that never answer (offline, cloud-only off Wi-Fi) held the 48 places, and the budget
  then redrew every frame at rest (heat) → the per-frame budget is gone (the packs' answers are free); cells waiting
  for a place are kept in `unasked`, not looked up again; declined requests take no place; unanswered ones give their
  place back after 5 s (their cells stay grey until the next visit or library change); one retry frame 5 s later
  instead of frames at rest.
- **Spec MEDIUMs:**
  - the "clear" frame now counts only once presented;
  - Years/Months groups are worked out off the main thread whenever the library changes (keyed on its version;
    stale cards and the sign-out leak gone), the hidden page jumping to its newest end after its rows are in;
  - the fill reruns when Wi-Fi comes back during a run.
- **LOWs:**
  - tile squares are read off the main thread on one serial queue, by id and version under one lock (a nightly repack
    can't hand back another photo's), kept 24 MB in memory;
  - a square beats a smaller stand-in;
  - a refused login forgets its account before the timeline reads it;
  - index saves are numbered (never an older one last);
  - the launch's early phone-list step skips the full scan;
  - uploads before page loads;
  - the core's comment corrected and a failed cache-measuring start logged;
  - the tests' cleanup works off the main thread.
- **Checked:** core 325 tests, package 49, app 39 unit + testMosaicLevels, testZoomFlash, testBarSwitches,
  testStutter40k. The bar's switches all 0 ms/s on the Simulator (the first ones too, main thread ≤ 10 ms).

## On the phone and Gate 3 again, 2026-12-17 night (`19a587e6`, `1b890d04`, `9aa29157`)

- **First year visit, 110 ms in one frame** (phone log 19:09, `Haupt max 110 ms`): the lookup rework had dropped the
  per-frame limit, so ~2,400 photos were looked up in one frame. `19a587e6` put back 300 a frame; Gate 3 below
  replaced that with **3 ms of looking up a frame** (300 × ~46 µs was still ~14 ms).
- **The operator: "the All level lags, ~30 fps, on the local photos; 120 fps on our cloud pics."** On the phone,
  `testScrollAllNewest` (5 columns, newest end, then 25 flings back) logged **0 ms/s, longest frame 8 ms, main thread
  ≤ 12 ms** in every scroll line (19:14, 19:24), both among phone photos and cloud ones. So whatever the operator sees
  is not on our main thread. Not explained yet; the next step is the operator's own scroll in the log (a render-server
  hitch shows as 0 ms/s there).
  - **Do not record "Animation Hitches" with `--all-processes` on this phone:** its raw kernel trace reached 4.7 GB in
    the Mac's temp folder in a few minutes and filled the disk (ENOSPC for both reviewers). The leftover was deleted.
- **The operator: a 16:9 Live Photo played its motion at 4:3, the still showing above and below.** Cause: an iPhone's
  16:9 (or square) photo is a 4:3 original with a crop edit; the viewer showed the edited still but played
  `.pairedVideo`, the original clip, fitted. Fix (`1b890d04`): the edited clip (`.fullSizePairedVideo`) when there is
  one (cached under a name with the edit's date), and the motion fills its photo's frame (`.resizeAspectFill`,
  clipped), as Photos does; videos keep `.resizeAspect`. On the Simulator four cloud Live Photos (all 4:3) filled their
  frames. **Open:** the photo the operator opened on the Simulator came from the cloud at 1536×2048 (4:3), so the cloud
  shows the uncropped original of a cropped photo. The backup sends originals and an edit as its own version on top;
  whether that version went up for this photo (backup held "tooWarm") is not checked.
- **Gate 3 on `689085c9..19a587e6` + the Live Photo change (two independent reviews):**
  - **HIGH:** a cell waiting for a request place kept the photo id read when it was first looked up. If the library
    shifted before a place freed (a sync during a pinch or a bar switch, when `libraryChanged` waits), the square
    request went to whatever photo was at that index now, and its picture was written into the packs under the old id,
    for good. **Fixed:** waiting cells are not remembered at all; when a place is free they are looked up afresh
    (photo, version, packs, then the request), in the same call.
  - **MEDIUM:** cells whose request was declined, unanswered for 5 s or not written stayed grey for the session.
    **Fixed:** they are forgotten once they leave the screen, and looked up again (the packs first) when they come back.
  - **MEDIUM:** 300 lookups a frame was still ~14 ms. **Fixed:** 3 ms a frame.
  - **MEDIUM:** the fill's rerun undid a `stop()` (a sign-out started a new run) and could swallow the night fill.
    **Fixed:** the rerun is only for Wi-Fi coming back (`wifiReturned`), `stop()` clears it, and a halted run never reruns.
  - **MEDIUM (privacy):** a session refused at launch wiped less than a sign-out (timeline cache, previews, image
    caches, private-photo lists stayed). **Fixed:** the refusal sets `CoreBridge.refused`; the app runs the full
    `signOut` as its first screen appears. An automated security check on that commit (MEDIUM) found the flag lived
    in memory only, with the saved session already gone: a launch killed before the sign-out never wiped. Fixed: the
    flag is kept in UserDefaults until the sign-out has run, and the app counts as signed out while it is set.
  - **LOWs fixed:**
    - Years/Months write no cancelled result and open at the newest end when shown before their first groups;
    - a square replaces a blur that came first;
    - the tiles' squares in memory go at sign-out;
    - the phone list's PhotoKit objects are not written after a cancel;
    - waiting cells cost nothing per frame (the places are checked once, unanswered ones dropped once a frame);
    - comments: memory-warning slices, a shadowed name;
    - `go(to:)` asserts its level; the two new UI tests say they are drivers for the log and the shots, not checks.
  - **LOW left (older than this work):** a page refused a slice only because its frames are still on the GPU asks
    for no later frame (grey until the next movement, mostly after a memory warning). A retry from `frameFinished`
    could loop at rest when the screen needs more pages than slices; left for now.
- **Checked:** package 49, app 39 unit and testMosaicLevels, testZoomFlash, testBarSwitches, testStutter40k (43);
  bar switches 0–13 ms/s on the Simulator. Installed on the operator's phone; signing ends 2026-12-21 12:47 UTC.

## Slower phones: a first check, 2026-12-19 (the operator: "does the app also work well on lower end phones?")

- **Supported floor:** iOS 26 → iPhone 11 and SE (2nd gen): A13, 3–4 GB, 60 Hz. Nothing measured on one yet.
- **Proxy run on the operator's phone** with Low Power Mode said to be on (`testScrollAllNewest` + `testBarSwitches`,
  build `54527ae1`):
  - scrolling at 5 and 3 columns: 32 scrolls, all **0 ms/s**, longest frame **8 ms** — i.e. still 120 Hz, so Low
    Power Mode either wasn't on or didn't cap the display: this run is not a slow-phone measure;
  - level switches: 13–53 ms/s (one or two dropped frames each);
  - **zoom 15 → 5 columns (the View Options menu): 518 ms/s, longest frame 52 ms, main thread 53 ms** — the clear
    weak spot, older than the GPU grid (P2's 15→5 stutter): first to optimise for slower phones;
  - ~500 ms main-thread hangs every ~0.6 s between the tests' steps: XCUITest reading the accessibility tree (slower
    with the 15/33-column grids' many elements), not something a person meets.
- **Expected risks on an A13 (by reasoning, unmeasured):** the scroll freezes the operator feels in All (72–162 ms on
  the A17) roughly doubled; the switches' first-frame work (≤ 16 ms) at a 60 Hz frame's limit; memory at 3 GB with a
  large library; the first fill of the packs taking longer.
- **Next:** the 15→5 zoom's main-thread cost; the scroll freezes in All; a real iPhone 11/12/SE 2 for an hour
  (added to the free team) for a true measure.
