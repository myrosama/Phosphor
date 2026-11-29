# V1 — the viewer feels like a photo, not a page

**From the operator's first phone test (2026-11-27 recording),** set beside
Apple Photos and another app's viewer. Their words: the animations "don't feel
real", there is "a white top and bottom", and opening photos or videos had
"long moments of silence". Branch `ios/viewer-feel` (off `ios/i2-i3-v1-scope`).

## What the recording showed, and why

| Seen | Cause |
|---|---|
| Opening grows a black card (bars, small letterboxed photo) out of the tile | the system `.navigationTransition(.zoom)` zooms the whole cover |
| Dragging down shows black behind the photo, not the library; release cuts to the grid and leaves a ghost card on it | the cover is opaque; the zoom transition's dismissal |
| Grey page for 1–2 s after a swipe | `AssetThumb` started empty until its task ran; neighbours' previews were not fetched ahead |
| "Offline" on 5G; full photos and videos stop and never retry | one `.timedOut` / `.networkConnectionLost` request set the whole app offline; the original's task did not re-run when it cleared |
| A photo shifted right and cut off | `ZoomScrollView` set a centring inset but kept a stale content offset |
| Video at 0:00 with its bars hidden | the bars hid on "asked to play", not on "playing" |
| Heavy white bands at the top and bottom of the library | `TopBlur` / `BottomBlur` gradients up to 70–75 % opaque |

## As built

- **Open:** the cover appears without its own animation and with a clear
  background. The photo (the cached thumbnail, then the preview) flies from
  its tile to its fitted place on a 0.4 s spring while the black fades in
  separately and the bars fade in with it. Then the pages take over, drawn
  under the photo first, so the swap shows nothing.
- **Close** (drag or back button): the photo flies from where the finger left
  it into its tile, carrying the flick's speed. The grid scrolls the tile into
  view first. When there is no tile (the album list, Reduce Motion) it shrinks
  a little and fades. The cover then goes without an animation.
- Tile frames come from the grid that opened the viewer, in window
  coordinates (`AppModel.tileFrame`): the library and collection grids.
- The viewer's own swipe-down gesture no longer switches off Apple's
  transition gestures by class name, since there are none.
- **Offline:** only connection-level errors mean offline. When the network
  comes back, one cheap request (`users/me`) decides, and the original is
  asked for again.
- **Never blank:** `AssetThumb` shows the memory copy (or the thumbhash blur)
  in its first frame, and the viewer prefetches the previews of the next,
  previous and next-but-one photos.
- **Video:** `VideoState.waiting` comes from `timeControlStatus`. The page
  shows a spinner and the bars stay up until the video really plays.
- **Library edges:** both fades at roughly half their old strength; the
  bottom one is shorter.
- **Tests:**
  - `Tests/ViewerGeometryTests`: where the photo lands.
  - `UITests/ViewerFeelTests`: open, swipe, half-drag, drag-close, back
    button. It is recorded with `simctl io … recordVideo` and compared frame
    by frame with the Apple recording.
  - `SignInTests` pastes with ⌘V when iOS 27 shows no edit menu.

## Gate 3 (two reviewers) — fixed

- A drag that ended during the opening flight left the page offset and dimmed.
  It now springs back.
- Opening no longer scrolls the grid: the tile is on screen. Only closing
  reveals it.
- Tiles are looked up by id in the grid as it is now, so closing after a
  delete in the viewer no longer lands one tile off.
- The tile closure is dropped when the viewer goes, and the opening flight
  checks for a window.
- **Offline:** three failed requests in a row, not one. While offline on a
  working network, the app asks the server again after 0, 3, 9, 27 and then
  every 30 s, and the offline download restarts once the server answers.
- **Video:**
  - the bars hide only while frames really move (`rolling`);
  - a failed item is no longer "playing";
  - a neighbouring video page no longer starts off screen when the
    connection returns.
- **Previews:** the viewer's preview prefetch replaces earlier queues
  (`focus`) and is cancelled when the viewer closes.

## Second phone test (2026-11-28 17:48) — "fake smoothness"

The operator: it is still not native and laggy; "if we can't achieve
smoothness, let's fake it"; "the zoom is still broken"; the swipe-down is
good but sloppy. The recording showed:

- **Grid pinch (80–86 s):** the old grid shrank over black, and the new
  level faded in afterwards. Now the next level is laid out under the fingers
  as soon as the pinch's direction is clear, and both scale together, so the
  screen stays full of tiles. The level follows the pinch's current
  direction, a pinch let go short puts the grid back exactly where it was,
  and tap-zoom grows the new level the same way.
- **Close landing (13.0 s, 28.0 s):** the flying photo was a loading view,
  and on landing it became a big blur, then a grey box. It now carries one
  fixed picture, taken when you let go (the original, preview, thumbnail or
  blur already in memory).
- **"Offline – previews only" on 5G (70–91 s):** timeouts and dropped
  connections mean a slow worker, not offline. Only "can't connect" errors,
  three in a row, count.
- **Thumbnails stored on the phone on any network,** not only Wi-Fi: the
  newest 5,000 on mobile data (about 75 MB), all of them on Wi-Fi, so the
  grid scrolls and zooms from local files. Large previews stay Wi-Fi only.
- **Dense levels:** a tile shows its photo's average colour (from the hash
  header) in the first frame, never a dark hole.
- **The photo is never on screen twice:** while the viewer is up, the open
  photo's tile is left empty (`GridController.hide`). Dragging down shows the
  gap it goes back into, and the tile returns in the same frame the photo
  lands.
- **Simulator note:** a synthesized zoom-out pinch never reaches the grid
  (it scrolls instead), so zooming out is checked on the phone.

## Third phone test (2026-11-29 22:18) — zoom buggy, hot phone

The operator: the grid zoom is "just not working and very buggy"; zooming out
to the densest level lags, and the iPhone overheats; "optimized as much as
possible"; and a loader like Photos' ring on photos that take 2+ seconds.

- **Zoom in showed black around a shrinking grid:** a collection view only
  has cells for its own bounds. Zooming in, the new level now stays full size
  under the growing snapshot.
- **A different photo under the fingers after zooming:** the level change
  centred the anchor tile on the fingers. It now keeps the same spot of that
  photo there.
- **Heat:**
  - My round-2 change downloaded thumbnails on mobile data in the
    background. Background downloads are Wi-Fi only again, and pause when the
    phone is hot (serious or critical) or in Low Power Mode.
  - The densest level decoded every tile's stored thumbnail at full size.
- **Densest level** (profiled on the Simulator, 30 s of flicking at 23
  columns):
  - Tiles decode at their own size (72 px), three at a time, into their own
    memory cache. They are also kept on disk once made (Caches/minis), like
    Photos' thumbnail tables, and dropped on edit or sign-out.
  - No blur images and no server requests while moving; at 15 columns the
    missing tiles are fetched once the grid rests.
  - The scroll bar no longer re-sorts ~1,000 tile views on every frame. It
    sits above them by z position, and the grid hands it its touches.
  - Measured: image work 4.5 s → 1.8 s, scroll-bar work 0.4 s → 0.02 s.
- **Loader:** after 2 s without the sharp picture, a white ring with a turning
  wedge appears at the photo's corner, like Photos' download ring. It shows no
  percentage because the download reports none. Videos already show a
  spinner while waiting.
- **Tests:** `UITests/DenseScrollTests` (load for the profiler).
  `ViewerFeelTests` ends with a zoom-in pinch, checked frame by frame.

## Not in this pass

- The sideways poster of some videos: the thumbnail on the worker is wrong.
  That one is for Linux (NOW.md).
- Fast-scroll blur in the grid: that is I5, the core's media server.
- **Still open from the recording:**
  - Collections (152–154 s): the Media Types rows show empty boxes, and the
    section jumps when switching tabs. Not looked into yet.
  - Cold start (2–5 s): an empty grid with one tiny floating thumbnail for
    about 3 s. It does not happen on the Simulator, which has no photos of its
    own; it is probably a not-yet-backed-up iPhone photo. It needs the phone.
- A look of our own ("a little different from Apple's"): the operator
  chooses after trying this build.
