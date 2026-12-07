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
