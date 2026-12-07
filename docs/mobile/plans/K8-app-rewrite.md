# K8 — The iPhone app, rewritten

**Phase K8 of [CORE_PLAN.md](../../plan/CORE_PLAN.md) §13** ("the apps' feel"),
widened by the operator on 2026-12-07 into a rewrite of the whole iPhone app.
This plan is written before the code (GATES.md, Gate 1).

**Branch:** `ios/k8-rewrite`, on `core/k5b-uploads`.

## What the operator asked (2026-12-07)

- *"the mobile ios app rewritten with the best optimizations and animations and
  visuals … super duper optimized and animations should be perfect like the
  iphone app, also the liquid glass should be perfect too, album view and
  collections part too also settings part"*. iPhone only.
- Sources named: [FluidMechanics](https://github.com/myrosama/FluidMechanics)
  ("for the zoom in and zoom out animations … and the timeline stuff and
  others"; it "needs small fixes"),
  [PhotoZoomAnimator](https://github.com/jhrcook/PhotoZoomAnimator) and
  [InteractiveImageView](https://github.com/vospennikov/InteractiveImageView) "if
  useful", and a post in a private Telegram channel (not readable from here; to
  be pasted by the operator).
- During D42: the backup *"gives 0 info about the status of backup"*.
- *"the correct app should show all the albums no matter if they are backed up
  or not backed up and the icon should change to backed up one by one"*.

## Decisions (SPEC D47–D49)

- **D47: FluidMechanics drives the grid and the viewer.** It supersedes D34
  (`UICollectionViewTransitionLayout`), which FluidMechanics' `HOW_IT_WORKS.md`
  measures and rejects: items fly across the screen when a whole layout is
  interpolated. Its replacement is two stacked grids at one pitch, aligned on the
  photo under the fingers, with springs in log space. It also supersedes D33
  (Imora's viewer), because FluidMechanics brings its own spring-driven hero
  viewer.
- **D48: one timeline of everything.** The library shows every photo on the
  phone and every photo in the cloud, once each. A phone photo not backed up
  yet carries a "not backed up" mark. The mark changes to "backed up" when that
  photo's upload finishes, one by one, and then fades. The phone's own albums
  are listed in Collections whether or not they are backed up.
- **D49: the backup is always visible.** The library shows a glass status line:
  done and left, the current speed, the time remaining, and the last error.
  Tapping it opens a full backup screen.

## Sources and licences

| Source | Licence | Use |
|---|---|---|
| FluidMechanics (`c69247e`) | MIT, the operator's own | vendored as the local package `apps/ios/Packages/FluidTimeline`; fixes made there and offered upstream later |
| InteractiveImageView | MIT | read for zoom-to-point and double-tap behaviour; code copied only with its notice in `NOTICE` |
| PhotoZoomAnimator | **no licence file** | ideas only, no code (all rights reserved by default) |
| HomeRoll (GPL-3.0) | GPL-3.0 | its notice stays in `NOTICE` while any of its code remains; each screen replaced removes some |

The HomeRoll security review stays private (memory), and no third-party code is
described in public text beyond its name and licence.

## Shape

- **SwiftUI shell** (iOS 26): a native `TabView` (Library, Collections, Search)
  with the system's Liquid Glass tab bar, `NavigationStack`, glass toolbars,
  `glassEffect` / `GlassEffectContainer` for floating controls. The blur
  fallbacks in FluidMechanics are removed, since the app's target is iOS 26.
- **UIKit where frames matter:** FluidTimeline's `TimelineView` (CALayer
  tiles, a display link at 120 Hz) and `ViewerController`, hosted through
  `UIViewControllerRepresentable`. Album grids reuse the same `TimelineView`
  with their own library.
- **The data layer stays.** These are not rewritten: `CoreBridge`, the core,
  `BackupEngine`, `ImageEngine`, `Keychain`, `OfflineStore` and the image cache
  (`ImageCache`). Only the screens are new. While D42 runs, nothing under
  `App/Backup/` changes behaviour, and no build goes onto the operator's
  iPhone until the operator says D42 is finished.

## The adapter (`CoreMediaLibrary: MediaLibrary`)

FluidTimeline asks synchronously for `item(at:)`. Our timeline loads month by
month.
- **Items:** a flat snapshot, oldest first. It merges `TimelineStore`'s loaded
  assets (from the core's index) with the phone's own photos (D48). It is
  rebuilt off the main thread when either side changes, then swapped in with
  `onChange`. The index loads every month at launch (`restoreFromIndex`), so
  the snapshot holds the whole library within a second or two.
- **Keeping position across a reload:** FluidTimeline keeps the photo at the
  centre by *index*. Months arrive newest first, so older months insert above
  and the index moves. **Fix (vendored):** keep the anchor by id, and find its
  new index after the reload.
- **Pictures:** `requestImage(kind:)` maps onto what the core serves.
  1. The ThumbHash placeholder is sent first, as not final.
  2. The grid thumbnail (from a pack in v2) covers every tier up to 480 px.
  3. The 2,048 px preview covers larger tiers and `.full`.
  4. The original follows D44 in the viewer.
  5. Phone photos come from PhotoKit (`PHCachingImageManager`).

  Requests cancel when a tile scrolls away. The overview never asks for
  previews.
- **Video:** FluidTimeline's viewer has no video. A video page is added, ported
  from today's `VideoState`, `ScrubberStrip` and `PlaybackAudioSession` (AVPlayer,
  waiting state, the scrubber). The core decides whether a video streams from
  the core or from the worker (`CoreBridge.videoFromCore`), as today.

## Feature parity: nothing may silently disappear

The current app (about 11,700 lines) does all of this. Each item is either
carried over in a phase below or listed under "dropped".

| Area | Today | Phase |
|---|---|---|
| Library | months/days/all scales, pinch columns, date scrubber, selection with drag, local not-uploaded items, footer counts, filters (favourites, media type), sort | A |
| Viewer | photo zoom, paging, drag-to-close into the tile, info, favourite, share (options sheet), delete/hide, add to album, video with scrubber + audio session, Live Photo, slow-mo, Visual Look Up, original after ~1 s (D44) | B |
| Backup | consent, switch, Wi-Fi only, v2 switch, progress, failures, background tasks, daily limit with the estimate bar (D46) | C |
| Collections | pinned, albums (create, rename, delete, key photo, add/remove), media types, days, trips, map, hidden (Face ID), recently deleted, the phone's albums (D48) | D |
| Settings | account, sign out, backup, offline copies, preview size, originals on mobile data (D44), diagnostics | D |
| Sign-in | through the core | E |

## Phases

Each phase passes all four gates (GATES.md) before the next begins. The app
builds and runs at the end of every phase, with old screens still in use where
new ones have not replaced them yet.

- **A: the library.** Vendor FluidTimeline and fix it: anchor by id, localised
  strings, glass on iOS 26 only, `CADisableMinimumFrameDurationOnPhone`. Build
  the adapter and the merged timeline (D48) with backup marks. Then the
  library screen in the new shell, selection, and the scrubber.
- **B: the viewer.** FluidTimeline's viewer plus the video page, Live Photo,
  actions, and D44's original.
- **C: backup.** The status line and backup screen (D49), consent, and the
  daily limit (D46).
- **D: collections, albums, settings.** These use the new shell and the same
  grid.
- **E: sign-in, clean-up.** Remove every replaced file. Update `NOTICE` and
  `check-identity.sh`. Finish the string catalogue in English and Russian.

## Gates, the rewrite's own

- **Gate 1:** tests first for the adapter (merge, dedup by the backup map,
  keeping the anchor by id, tier mapping) and for FluidTimeline's fixes
  (`swift test` on its core). UI tests for open/close and selection.
- **Gate 2:** on the Simulator against the TEST account. Every sync is
  estimated first and launches are not looped (D1 read budget). **The feel is
  judged on the operator's iPhone after D42**, because the Simulator cannot
  show 120 Hz. Frame times are measured with `PerfLog` / Instruments on the
  device.
- **Gate 3:** two separate reviewers per phase.
- **Gate 4:** code and docs as separate commits. The operator reviews before
  any push.

## Open, for the operator

1. The Telegram post (`t.me/c/2669179805/977`) is in a private channel, and
   the Telegram connector is down. Paste it or a screenshot.
2. FluidMechanics fixes: vendored here by default. Should they also go back to
   the public FluidMechanics repo? A push there needs the operator's OK.

## Phase A as built so far (2026-12-07, `db150c7`, `6acf270`, `32b5ab8`)

**FluidTimeline, vendored** (`apps/ios/Packages/FluidTimeline`, its README lists the changes):
- iOS 26 glass only; strings in a catalogue (en, ru).
- A reload keeps the centre photo by id, and so does the viewer.
- Per-tile badge symbols, refreshed per item.
- VoiceOver is told when tiles change.
- **The operator's two zoom complaints** ("too fast"; "on max zoom out it zooms in to the min level with 1 tap"):
  - A release now settles on one of the two levels around the fingers. It used to project the speed up to
    two levels on.
  - The settle keeps less speed (±4, was ±9) and runs a little slower (response 0.58 s, was 0.5).
  - An overview tap zooms in one level (it went to the start level, 3 columns).
  - `aFastPinchMovesOneLevel` fails on the original engine (3 of 4 cases) and passes now.

**The library:**
- `CoreMediaLibrary` feeds the grid from `TimelineStore` and `ImageCache`. Grid tiles up to 480 px use
  thumbnails (packs in v2); larger tiles and the viewer use previews.
- **D48:**
  - Every phone photo is merged by date (`TimelineStore.merge`), with a mark: not backed up (`icloud.slash`),
    uploading, or backed up. A just-backed-up cloud photo shows the mark for ~4 s, then fades.
  - The 30-day window is gone, and the PhotoKit read moved off the main thread.
- The header has a dark fade with white text. The operator found the first, light blur "foggy".
- **The tab bar is ours:** Library and Collections on the left, search on the right (operator). The system bar on
  iOS 27 keeps a `role: .search` tab inside the capsule, even with `.searchable` on the `TabView`.
- **Search (new):** places, months and years (en/ru month names) and kinds, from the index, shown in the same
  grid.
- **Videos play in Apple's `AVPlayerViewController`** inside the viewer (operator: "add native video player"):
  - It starts when the page settles, PiP and AirPlay included.
  - A video rests between the top bar and the filmstrip, so the player's controls never cover the viewer's.

**Gate 1:**
- 28 package tests.
- 25 app unit tests, three new: `PhotoSearchTests` (search, places, and the phone/cloud date merge).

**Gate 2 (Simulator, TEST account, while D42 fills it):**
- `LibraryK8Tests` walks open, page, half-drag, drag-close, back, zoom in/out and search with screenshots.
- `testVideoPlaysInline` covers the native player.
- The grid filled from the index as D42's photos arrived: 12 → 49 items over 15 minutes. The thumbnails
  come from packs.

**Found, open:**
- **VoiceOver exposed one tile** in a UI test snapshot. The test now taps by position; to check with
  VoiceOver on the phone.
- **The old engine's state outlives a cloud delete.** After the wipe, phone photos it once uploaded show
  "backed up" with no cloud copy. Phase C.
- **Thumbnails look soft at 3 columns.** v2 packs are 270×360 on ~390 px tiles. To decide with the
  operator: a bigger pack thumbnail, or previews at ≤ 3 columns.

**D42, seen meanwhile (K5 plan):**
- Batch 1: 10 items, 2,494 MB, 1,270 s sending (2.0 MB/s), 10 new.
- Preparing the next batch took ~20–30 s a photo (iCloud downloads, likely).
- Proposed for Phase C, not changed during D42:
  - newest first;
  - a size cap per batch;
  - preparing overlapped with sending.

## Since (2026-12-07, later): Collections, Settings, viewer actions, D44 originals

- **Selection** (`d5835c3`): Select/Cancel, taps, a sideways drag selects a run. The existing selection bar acts
  on it.
- **Collections** (`1d4d1e1`):
  - pinned cards, cloud albums, the iPhone's own albums (D48) and media types;
  - every collection opens in the FluidTimeline grid.
- **Settings** (`ea5c827`): account, backup, D46's daily limit with the core's estimate bar, appearance, version,
  the performance log, sign out.
- **Viewer actions** (`d458653`):
  - a "…" menu (Copy, Add to Album, Hide) and a trash button;
  - share sends the original (D44);
  - confirmations in UIKit over the viewer. On iOS 26 the delete question is a popover on the button, with
    no Cancel.
- **D44 originals:**
  - after 1 s on a photo, on Wi-Fi or with "Download originals on mobile data" on (Settings, off by default);
  - zooming always fetches;
  - kept in memory (`OriginalImages`, the last three).
  - **Measured on the Simulator** (debug log, `d96fc99`): a moment on a photo fetched its original (1080×2400)
    in ~1.1 s with mobile data allowed, and declined it without. The Simulator reports no Wi-Fi, so the Wi-Fi
    path itself is checked on the phone.

## Gate 3 for Phase A (2026-12-07): two reviews, every finding fixed (`f670f0e`)

**Security review:** 1 HIGH, 2 MEDIUM, 5 LOW.
- **HIGH — D48 failed open.** It removed the old 30-day window and the "backup on" guard:
  - Hiding or deleting a backed-up photo brought its phone copy back marked "backed up". It was searchable and
    outside the Face ID lock.
  - The stale marks kept `.processing` for ever, so `reloadSoon` re-synced every ~6 s while the app was open.
  - **Gate 2 reach:** the Simulator was in that state during the UI test runs (about 10 minutes open). Estimated
    at ~2 D1 rows per idle change-feed sync, that is a few hundred reads, far below the 5M daily limit, but it
    is the 2026-12-02 pattern.
- **Fixed:**
  - **`MarkState`:** "backed up" only within 3 minutes of an upload here; otherwise "not backed up". The
    repeated-refresh test fails on the first version of the fix, found on the Simulator.
  - The store keeps each month's hidden ids, and Hide counts at once.
- **MEDIUM:**
  - Progress ticks diffed 85k marks; now they touch one tile.
  - The UIKit viewer could outlive sign-out. It now closes with its grid and stops its player. Picture in
    picture is off: there is no background audio, and a playing video would be out of reach.
- **LOW, all fixed:** hostile ratios, bounds, iCloud-only phone videos going to the worker, sign-out leftovers
  (search text, selection, marks), and photos without a date rebuilding the library every refresh.

**Spec review:** 3 HIGH, 8 MEDIUM.
- **HIGH:**
  - **Doubles for imported libraries.** Phone photos before the import cutoff stay out unless "check whole
    library" is on, as before. **Partly fixed:** photos still show twice after a reinstall (the backup state
    is lost until the engine re-checks them) and for photos uploaded from the website or another app, because
    the backup map cannot pair them. **Operator:** accept this, or match by checksum (every phone photo
    hashed once).
  - **Months ran newest first** (the core's order, since K5a). Every month is now sorted oldest first, with a
    test in the core's order.
  - The ~6 s loop, as above.
- **MEDIUM:**
  - Viewer dates shifted by the UTC offset: the package now gets real instants.
  - A library change reset the viewer: pages now move by id and the video plays on.
  - A change mid-pinch reset the zoom: the reload now waits for rest.
  - A video loading during a drag never started.
  - A phone photo whose upload lands now stays open as its cloud copy.
  - Main-thread costs: a shared day formatter, header writes only on change. **Partly fixed, open:**
    - `LocalPending.snapshot`/`apply` still build and compare library-sized maps on the main thread.
    - `TimelineStore.rebuildNow` calls `LocalPending.refresh()` whenever phone photos are shown. Under D48 that
      is almost always, so every rebuild (every 0.8 s while months load) means a full PhotoKit pass off the
      main thread.
    - The likeliest cost at 85,000 photos. **Direction:** refresh on PhotoKit changes and on finished batches,
      not on every rebuild; diff off the main thread.
  - Picture in picture: off, as above.
  - The Gate 1 tests the plan promised: picture sizes, the month order, the id mapping, the marks.
- **LOW:** scrolling no longer waits on the select drag.

**Gate 1 after the fixes:** 32 app unit tests, 28 package tests. `check-identity.sh` passes again (`d96fc99`):
the package's catalogue had no English entries.

**Gate 3, second round:** see the section below.

**Gate 2 after the fixes (Simulator):**
- 52 items (40 cloud, 12 phone).
- The 6 phone photos whose cloud copies the wipe deleted now show "not backed up".

## Gate 3, second round (2026-12-07, on `d5835c3..d96fc99`; fixes in `b4ab27e`)

**Security review:** 1 HIGH, 4 MEDIUM, 6 LOW.
- **HIGH:** the round-1 fix dismissed the viewer with `viewer.dismiss`, which closes only what the viewer shows
  (share sheet, question, Add to Album). A hidden photo could stay over the lock or the sign-in.
  **Fixed:** the viewer is dismissed from its presenter.
- **MEDIUM, fixed:**
  - Shares that finish after a relock or sign-out do not open.
  - Worker originals bypass the 1 GB disk cache (a session without one).
  - Collection grids follow hides and deletes.
  - Phone albums leave out photos whose cloud copy is hidden, covers too. This fails closed; the operator
    may want it otherwise (D48 says "whatever their backup state").
- **LOW, fixed:**
  - the delayed reload ran when cancelled;
  - originals and share copies outlived sign-out;
  - the long-press menu now goes with its grid;
  - sign-out from the error state is asked first;
  - phone-album marks check the library, not only the engine's record.

**Spec review:** 2 HIGH, 8 MEDIUM.
- **HIGH, fixed:**
  - The viewer's delete question lost "permanent, cannot be undone" (the worker has no trash, D30).
  - Nothing could be unhidden: both menus now show "Einblenden" in Hidden.
- **MEDIUM, fixed:**
  - Collection grids refresh.
  - Album management is back on the album cards, plus Remove from Album and Set Key Photo in album grids.
  - Pages and the video follow their photo across every change, not just the first.
  - D46's limit shows only for v2, the path the core caps.
  - The viewer's buttons follow each page.
  - A hide survives a relaunch (kept per account until the months say so).
  - Sideways originals are turned upright before they show.
- **MEDIUM 9 (main-thread cost), partly:** the engine map is no longer copied on the main thread, and a stale
  PhotoKit pass is cancelled. **Open:** an O(n) key set per library rebuild and a full badge comparison per
  refresh, to measure on the phone.
- **LOW, fixed:**
  - the original's wait and autoplay follow ids;
  - the lifted tile goes with its menu;
  - pending reloads are never lost;
  - edited photos map by their edited id;
  - DST, with a Berlin test that fails on the old conversion at 01:30;
  - phone originals are capped at 4,096 px;
  - iCloud-only phone videos play;
  - search does not reload unchanged results.
- **LOW, accepted and tracked:**
  - A phone-only photo shares the picture on screen, not its original (Phase B).
  - The busy badge and toasts draw under the viewer (Phase B).
  - Two shares at once clear each other's copies. This is older than K8 and needs a per-share folder; Phase B.
- **Not automated:** the viewer's page move on a library change (UIKit, needs an upload landing while a photo is
  open) and the upright originals (the Simulator's test photo is already upright). Both are for the phone.

**After round 2:**
- 34 app unit tests and 28 package tests pass.
- The K8 UI tests pass one by one.
- **The full UI run flakes on cold launches.** Every launch hangs the main thread for 0.3–2.0 s in its first
  3 seconds (the performance log; the same in this morning's builds and in the old app), and the tests' fixed
  sleeps are too short for it.
- **To profile on the phone (Instruments) before Phase B ends:** the launch hang. Suspects:
  - the synchronous core restore in `AppModel.init`;
  - every month read one after another in `restoreFromIndex`;
  - all three tabs starting their tasks at once.

**After round 2 (`10d847c`):**
- **An automated security review of `b4ab27e` found two MEDIUMs, both fixed:**
  - Sign-out deleted the wrong key, so the account's list of photos hidden here stayed.
  - A phone photo whose *edited* cloud copy is hidden still showed in phone albums.
- **D49's progress card counted the engine's record:** "6 of 12" on the Simulator, all six deleted by the wipe.
  It now counts photos whose cloud copy is in the library ("0 of 12").
- **A slip of mine, fixed the same sitting:**
  - The new sign-out test removed the hosted app's real `timeline.user` (app unit tests run inside the
    Simulator's signed-in app).
  - It was put back by hand (the value read earlier from the app's preferences), and the test now restores it.

## Later on 2026-12-07: the operator's next round

The operator gave answers and asks: change the engine now; "Optimize iPhone Storage" is on; match by checksum
(the website will be rewritten for the new core); hide phone copies of hidden photos in phone albums; put the
FluidMechanics fixes upstream; study Ente's ML and other apps' settings. During the round they added:
- "a black tinted layer at the top thats wrong";
- "liquid glass … on the library and collection switch is wrongly implemented";
- "where did the loader go";
- "the video player is weird research and fix";
- Live Photos "should play on open and on swipe arrival like the official app and when on long press it should
  play the full";
- "load the new app to my phone" (installed twice; the third install waits: the phone shows as unavailable).

**Built (each checked on the Simulator):**
- **Header (`9d51a17`):** UIKit, registered with `UIScrollEdgeElementContainerInteraction`, so iOS 26's own soft
  edge effect blurs the tiles behind it. No tint of ours, white or black; `EdgeBlurView` deleted.
- **Tab switch:** a platter at rest; pressed, a clear glass lens follows the finger, stretches with speed, ticks
  per tab and lands where it is let go (`testTabLens`).
- **The original's loader:** a glass spinner above the toolbar after 0.35 s, never for a declined request
  (`MediaRequest.isPending`). Seen with a debug-only slow-original switch.
- **Video (`0ebf000`):**
  - **Research (Photos on iOS 26):** no player chrome; the video fills the screen like a photo; a bar of its own
    frames with a playhead above the toolbar; play/pause beside it; mute at the top.
  - Built that way with an `AVPlayerLayer` inside the page; the AVKit controller and the band are gone.
- **Live Photos (`0ebf000`):**
  - a silent hint on arrival, the whole clip with sound while held, a LIVE badge;
  - cloud clips stream, phone clips come from PhotoKit.
- **Found and fixed:** `b4ab27e`'s "skip an unchanged list" left every collection grid empty. The fixed-list test
  now checks the starting state.
- **Backup engine, phase C (`2acd413`):**
  - newest first;
  - batches of 10 items or ~150 MB;
  - the next batch prepared while one sends;
  - live byte progress from the core (`backup_batch_with`, simulation test; 314 core tests and clippy pass);
  - "interrupted" logged apart from "failed";
  - iOS 26 `BGContinuedProcessingTask` so a backup goes on after the app leaves.

  **Found on the Simulator:** registering the wildcard at launch made BackgroundTasks assert (a crash). Each
  request now registers its own identifier just before submitting.
- **Status:**
  - the library's line says what it does and how fast;
  - the backup screen shows the batch's byte bar, the speed, and whether it goes on in the background.
- **Small live run on the TEST account (Simulator, 2-item batches by a debug switch):** 3 batches, 6 new, 0
  failed, preparing overlapped with sending.
- **Research:** `docs/research/2026-12-07-on-device-ml-and-settings.md` covers Ente's Rust ML crate, read in its
  code, and the settings of Immich, Ente, Google Photos and Apple Photos, with proposals.
- **FluidMechanics upstream:**
  - branch `phosphor-improvements` (`938868f`), made from the vendored package and kept on iOS 17;
  - its tests pass (28/28), and the package and demo build;
  - **pushing it was refused by the session's safety check:** the operator pushes and opens the PR.

**Slips, recorded:**
- **The scratchpad vanished between sittings.** A command then ran `git clone` and `git sparse-checkout` in
  `apps/ios`. Checked at once: the repository is not sparse and nothing changed; the stray clone was moved out.
  Paths are now absolute and guarded.
- **A unit test removed the Simulator app's real `timeline.user`.** It was put back by hand, and the test now
  restores it.

**Not yet:** the third phone install and the live D42 run on the new engine (the phone unavailable); checksum
matching (decided: match; design next); the Settings proposals from the research.

## Parity: what the old library did that the new one does not (yet)

From the spec review. Each item has a phase, or a question for the operator.

| The old library | Now | Where |
|---|---|---|
| Years / Months / day cards | the overview level with month labels (as Photos since iOS 18) | **operator:** drop? |
| Date scrubber | the system's draggable scroll indicator, no date label | Phase A follow-up |
| Filters (favourites, media type), sort by date added | Collections has Favorites and the media types | Phase A follow-up (library menu) |
| Aspect-ratio grid | square tiles only (FluidMechanics) | **operator:** needed? |
| Footer counts, backup pause/resume | header count, the backup line | Phase C (backup screen) |
| Favourite / shared marks on tiles | favourite heart (done, `430ccad`); shared: none | shared later |
| Long-press menu on a tile | done (`430ccad`): lifted preview + the action menu | — |
| Drag a photo onto an album | none | later (Phase D) |
| Video autoplay in the grid | none | later, if wanted |
| "Show in Library" from a collection | done (`430ccad`) | — |
| Tap the tab again: jump to the newest | done (`430ccad`) | — |
| Empty and error states (Retry, sign out / other server) | done (`430ccad`) | — |
| Edge scrolling during a drag-select | none (select in steps) | Phase A follow-up |
| Months loaded on scroll without a core session | months stay grey (the debug token path only) | dropped (developer path) |
| Viewer: Live Photo, the info panel's EXIF, slow-mo | FluidTimeline's basic info | Phase B |
| Collections: album rename, delete, folders, pin | back on the album cards (`b4ab27e`) | — |
| Collections: Remove from Album, Set Key Photo | in album grids (`b4ab27e`) | — |
| Collections: Recently Viewed, Recently Shared, Recent Days | not on the new screen | **operator:** keep? |
| Collections: section reorder and collapse, card sizes | not on the new screen | **operator:** keep? |
| Collections: the map card | not on the new screen | Phase D (later) |

## Open, after Phase A (2026-12-07)

- **Russian:** most strings written in K8 are English keys with no Russian yet (Phase E: the catalogue,
  `check-identity.sh`).
- **The feel on the device:** 120 Hz, the zoom's new speed, VoiceOver. All of it waits for D42 to finish on the
  operator's iPhone.
- **For the operator:**
  - Is "Optimize iPhone Storage" on (the slow preparing in D42)?
  - Accept the doubles after a reinstall or a website upload, or match by checksum?
  - Drop the Years/Months/day views and the aspect-ratio grid?
  - Change the backup engine during D42 (newest first, a size cap per batch, prepare while sending, progress
    inside a batch)?
  - The Telegram post.
  - Should the FluidMechanics fixes go upstream?

## Next in Phase A

1. Selection (tap and drag) with the selection bar.
2. Collections opens albums in the same grid.
3. Gate 3 (two reviews) for Phase A.
