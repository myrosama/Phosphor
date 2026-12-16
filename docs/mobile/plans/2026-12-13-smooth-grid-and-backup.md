# Smooth at 40,000 photos, and a backup that behaves like a professional app (Mac, 2026-12-13)

The operator, 2026-12-13 evening, after the zoom fixes of the day (`K8-grid-engine.md` row 2b):
*"scrolling zooming in and out became sloppy"*, *"we need optimization"*, *"our app should be optimized enough to even
run 40k+ photos without any sloppy feel … develop 1 iron steel algorithm"*. And on the backup: it stops when the app is
left or the screen locks, its information is confusing, the settings feel amateur (*"compare the settings menu of the
real iPhone Photos app and build like that"*), "Zero" should read "0", "Backing up x" seems to count one video as 3,
and in the Telegram channel messages get forwarded and deleted while the backup looks stuck.

**Order (the operator: smoothness first):** part A, then part B. Small fixes ("0", the count) go in as their own commits.

## A. Smooth grid

### A1. What was measured (no guessing)

| Evidence | Finding |
|---|---|
| The operator's three recordings, frames analysed (`gaps.swift`: a gap counts only when the screen changed across it) | time lost to late frames per second of movement: **12:02 21 ms**, 12:07 69 ms (block cache, phone hot), **19:26 60 ms** (today's last build, backup running). About 3× worse. Conditions differed (heat, the backup), so an A/B on equal terms comes next (A2). |
| 19:26 recording, frames | black side bands while pinching 15 → 5 (the level underneath not drawn at the edges), a muddy double image mid-pinch, black undrawn blocks (dark mode), up to 17 late frames a second at 46–49 s (15 ↔ 5 ↔ 3). |
| Phone log, 12:38–19:22 | a full backup running (5,797 photos): **main-thread freezes of 2,612 ms** when a run starts (the whole library enumerated on the main thread), **100–500 ms** for "phone photos applied" (5,781 phone photos merged into the grid on the main thread), repeated every few seconds while photos are processed (`LocalLibrary.reloadSoon` → `timeline.reload()` + `refresh()`), and 300–990 ms freezes between. |
| The new grid compared with the old one (`PhotoGrid`) | the old grid told the background downloads to wait while the finger moves (`OfflineSync.userBusy`) and measured its own late frames per scroll and zoom (`PerfLog` "Ruckler ms/s"); **the new grid had lost both**. Restored 2026-12-13 (`TimelineView.motion`). |
| Phone log, 12:07 (hot) | year-level blocks 1–2.2 s to fill, drawings 0.7–1.7 s; root cause: each photo's whole thumbnail per request (fixed in bd5acb61: small copies). |

### A2. The stutter check (built 2026-12-13)

- `-DCSampleLibrary 40000` (UI tests only) gives the grid a made-up library of 40,000 photos (`SampleLibrary`).
- `LibraryK8Tests.testStutter40k`: the same flicks and zooms every run across 3, 5, 15 and 33 columns.
- **A/B run 2026-12-13 (Simulator, 40,000 photos):** 76a1d8e8 (before the day's grid changes) and 49ce1a86 gave the
  same numbers (scrolls 0–40 ms/s, zooms 12–22 ms/s, the same ~300 ms hangs at 33 columns in both, likely the
  test's own accessibility queries of ~2,300 elements). So the day's grid changes did not slow the grid; the
  phone's sloppiness came from the backup running beside it (A1). Next: the backup's main-thread work.
- Its numbers are the app's own meter in the log: "Scrollen/Zoomen … Ruckler N ms/s · längstes Bild N ms". Apple's
  scale: under 5 ms/s good, over 10 ms/s noticeable.
- **Next:** run it on 76a1d8e8 (before the day's grid changes) and on the current build; whatever got worse is fixed
  first. Every later change is judged by this check, on the Simulator, then once on the phone.

### A3. The one algorithm (as Photos does it)

1. **Never wait for a picture while the finger moves.** Every level draws from small pictures already on the phone,
   decoded once. Photos keeps tiny thumbnails of every photo in a few big files ("thumbnail tables") and draws from
   them. Ours: the 72 px copies today (one small file each, filled on Wi-Fi), then **packs** (K8 step 3: many
   small squares in one file, read without decoding), filled for the whole library ahead of time.
2. **The level a pinch goes to is already drawn.** At rest, the neighbouring levels (one denser, one sparser) are
   drawn around the same place, invisible; a pinch only changes their scale and opacity. The denser level is always
   underneath, opaque (the engine already does this); only the upper one fades.
3. **The main thread only places layers.** Merging the library, enumerating PhotoKit, sorting, drawing and decoding
   happen off it; results are swapped in between frames.
4. **Background work yields while the finger moves**: thumbnail fill, backup preparation and library merges wait
   until the scroll or zoom ends (`userBusy`).
5. **Every frame inside its budget** (8 ms at 120 Hz), measured by A2 at 40,000 photos.

### Gate 3, 2026-12-13 (two independent reviews of 76a1d8e8..6bbe99fd)

| Finding | Severity | Fix (verified) |
|---|---|---|
| The tidy-up's Telegram calls ran on the caller's thread: from the app (no runtime) they never reached Telegram, so lost sends' copies were never deleted | MEDIUM (security) | `tidy_lost_sends` runs on the core's runtime (`self.run`); new test `the_tidy_up_called_from_outside_any_runtime_searches_and_cleans` (plain thread, asserts forwards happened) |
| No account check before deleting by message id; kept going after sign-out | MEDIUM (security) | `signed_in_as` after `telegram()`; stops when `alive` drops |
| "A new run stops the tidy-up" was false (a Swift cancel never reaches the core); two tidy-ups at once in the night task; one after every empty run; it competed with batches on the 3.5 s pacer | HIGH (spec) + LOW (security) | the core checks between messages and gives way to any batch that claims a folder; claims each folder it tidies; the app starts it only after a run that sent something, and the night task waits for that one (by reading and review; no test yet) |
| The hold forced a level to full opacity mid-pinch (pops) and froze a held level under moving fingers | MEDIUM (spec) | no override; the hold only after the gesture; undrawn blocks show the tiles' grey (`Chunk` background), never the white or black behind |
| "Finger moving" could stay set forever (thumbnail fill blocked) | MEDIUM (spec) | `userBusy` lasts at most 15 s per start |
| Block drawings never cleared (another account's mosaics in memory) | LOW (security) | cleared on every library change and on a memory warning |
| `-DCSampleLibrary` in release builds | LOW (security) | debug builds only, capped |
| Tracked LOWs, not fixed yet | LOW | the 48 h window counts from the batch's end, not the lost send; copies found but whose delete failed are not retried; `miniRequest` lost the ThumbHash and just-backed-up stand-ins; a cache hit is redrawn at once even when the picture store is empty |

**Round 2** (review of 6bbe99fd..8530de6b): no HIGH. MEDIUM: the night task could run past iOS's end (the tidy-up
now really sweeps and a Swift cancel never reaches the core) → `Core::stop_tidy` (FFI `backup_tidy_stop`), set by the
task's expiration, which also completes the task exactly once (`TaskCompletion`). MEDIUM: the block's grey showed
in the gaps between squares and as a slab under the newest row → the grey only until the first drawing. LOWs
fixed: the screen stays on battery only above 20 % and is re-checked on power changes and when the app opens; the
tidy-up's folder claim uses `Claim` (released on any exit) and reads the journal only once claimed; the night task's
own tidy-up is tracked; drawings cleared on a library swap only (not on every content change); a held level is
dropped when a new pinch starts; `reloadDelay` reset at sign-out. Still tracked: no test for "gives way to a
batch" or "two at once" (checked by reading and review only); a stopped search starts over; unused strings of the
removed continued task.

Checks after the fixes: 324 core tests, the dc-sim batch simulation (7, incl. the new one), 38 app tests, the Simulator zoom checks (`testMosaicLevels`, `testZoomFlash`, `testOverviewEnd`). Found while checking, older than these changes (same on 52579ebe): the 15 → 5 zoom stutters on the Simulator, 104–197 ms/s with frames of 164–236 ms: next under P2.

### P2 step 1, 2026-12-13: the 15 → 5 zoom (profiled, fixed)

- **Measured:** the 15 → 5 zoom stuttered 104–287 ms/s on the Simulator, frames up to 352 ms (older than the day's
  changes: the same on 52579ebe). A CPU profile with hangs (`xctrace`: Time Profiler + Hangs + System Call Trace,
  attached to the Simulator app's host process) caught one 330 ms main-thread hang in it: **284 of 386 samples
  were `ThumbHash.decode`** via `ImageCache.placeholder`, one blur placeholder per new 5-column tile, decoded on the
  main thread in `CoreMediaLibrary.cloudRequest`; 44 more were Core Animation converting those placeholders at
  commit (`CA::Render::copy_image`: built as RGBA from a buffer).
- **Fixed:** a tile's small copy in memory stands in first (it was also swapped for the blur: a visible step back);
  otherwise the ThumbHash is decoded off the main thread and made display-ready once (`preparingForDisplay`).
- **Result:** 24–25 ms/s, longest frame 33–35 ms (two runs); the 40,000-photo check: zooms 0–13 ms/s. Still over
  Apple's 5 ms/s on the Simulator's debug build; the phone (release build) to be measured.

### P2 step 2, 2026-12-13: blocks draw only what changed (b4c79285)

- A mosaic block kept its bitmap and redrew only the squares whose picture changed, instead of all ~430 each time
  a few arrived (phone, hot: 0.7–1.7 s a full drawing). The 15 → 5 zoom: 12 ms/s on the Simulator (from 24–25).
- **Found while doing it:** the neighbouring levels cannot be drawn ahead, because a pinch's in-between layout
  depends on where the fingers are (`ZoomPath.phases`). "Never an empty frame" therefore needs the GPU to draw any
  layout at once from squares already in memory, as Photos does.
- **Approved 2026-12-14** (the operator: *"yes approve the gpu plan, plan it with packs"*); this is P3 now:
  `2026-12-14-gpu-grid-and-packs.md`. It also corrects "all squares in GPU memory": a window of ~8,000 is
  resident (128 MiB), and the rest sit in the phone's packs (16 KiB a photo, raw, no decoding).

## B. Backup like a professional app

### B1. Found so far

- **Forwarded-then-deleted messages, backup looks stuck.** When Telegram's answer to a send is lost (connection
  dropped, app sent to the background, timeout), the core cannot know if the file landed. A bot cannot read its
  channel's history, so `batch.rs::sweep` forwards each message in a window (64–512 ids above the batch, plus 16) to
  read its file name, then deletes the forward (`telegram.rs::document_name`). Forwards are sends, paced one every
  3.5 s (`SEND_EVERY`, Telegram's limit), so a sweep stalls the backup **5 to 30 minutes**; it also ran at the start of every batch for up to 3 earlier batches.
  **Done 2026-12-13:** a batch never searches (it deletes only the copies it knows of); `Core::tidy_lost_sends`
  (FFI `backup_tidy`) searches finished batches of the last 48 h (Telegram's delete window), called after a run that
  finished (stopped by a new run) and in the night task. A stray copy left is encrypted, never shown and costs
  nothing. Checked: `dc-sim` batch simulation (every seed: no forward during the batches, nothing left after the
  tidy-up), 324 core tests.
- **Leaving the app stops the upload.** Log 18:43: "backup: background time over, stopped (no continued task)": iOS
  did not grant the continued-processing task, and in-app sends stop when the app is suspended. To study: the
  continued task (when it is granted), handing prepared parts to the background `URLSession` (it keeps sending while
  the app sleeps or the screen is locked), and the night task.
- **Preparing is slow:** batches spend 12–130 s "preparing" 100–150 MB on the phone (log 18:46), during which
  nothing is sent. To study: where the time goes (iCloud downloads of originals, export, sealing).
- **"Zero KB"**: `ByteCountFormatter`'s default. **Done 2026-12-13:** every size goes through `Fmt.bytes` ("0 KB").
- **"Backing up x" counts one video as 3**: find the exact line the operator saw first; then count photos and videos,
  never their parts.
- **Live progress** (optional): bytes as they are sent, not after each block.

- **The phone's log, 14–16 Dec (build `b4c79285`):**
  - **With the app open, the backup works:** 15 Dec 21:37, 13 v2 batches of 9–10 items, 1–3 MB/s, nothing failed.
  - **The night task's runs upload nothing:** 16 Dec 04:38, four runs, each "0 of 5,574 done, 0 failed" within 5–25 s.
    This is P4's case: a background launch cannot send.
  - **That background launch froze its main thread for 3.3 s, 5.6 s and 2.3 s,** at 8–14 s and 72 s after launch,
    around "phone photos applied (5,557–5,561)". To profile for P4; it is unseen while the screen is off, but iOS may
    end a background launch that stalls.
  - **Overview scrolling on that build:** mostly 5–7 ms/s, with spikes of 25–71 ms/s at 15 and 5 columns. This is the
    baseline for P3's GPU grid, installed 2026-12-17.

### B1b. Done 2026-12-13 (operator's asks during P1)

- **The screen stays on while a backup uploads with the app open** (it locked and the upload stopped). Before, only
  while charging; on battery the low-battery pause (D54) ends the run and with it the rule.
- **The Dynamic Island progress is gone** (the operator: "0 use and so sloppy"): the `BGContinuedProcessingTask`
  code is removed (iOS rarely granted it: log "no continued task"). Leaving the app pauses the backup until P4.
- **P1 step 1:** the run's walk over the whole library (PhotoKit enumeration, ~6,000 photos) moved off the main thread
  (froze the screen 2.6 s at each run start).
- **Research started for P4** (the operator: "we need a big research"): `docs/research/2026-12-13-background-backup-ios.md`.

### B2. Settings and information like Photos

Compare our backup screen and settings with the iPhone's Settings → Photos and Photos' own status (profile sheet):
one state with one line, a few clear switches, the same words Apple uses where they fit (D53: Photos' feel,
Phosphor's look). Research first, then the operator's go, then build.

### B3. Later (the operator, 2026-12-13): "Optimize storage"

Two forms: keep only small copies on the iPhone (with a notice, reversible), or delete photos from the iPhone once
the backup is verified. Facts to plan with: PhotoKit cannot replace a photo's original with a smaller one (an edit
keeps the original); deleting asks the person each time (system dialog) and goes to Recently Deleted for 30 days;
the cloud copy must be checked byte for byte before any delete (lesson from the HomeRoll review: never trust the
server's word alone).
