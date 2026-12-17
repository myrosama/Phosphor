# Live Photos as Photos plays them (2026-12-17)

**Ask (operator, 2026-12-17):** "there is just a big zoom out and in animation at the start of playing the live photos
… check the zooming in while live photo is playing too and what would the real apple app do for that and for all the
cases of interacting with the live photos, check that all and build it around that."

## How it was measured

No operator photo was used. A synthetic Live Photo (`LIVE_TEST.JPG` + `.MOV`, made by a script in the session's
scratchpad, linked by a content identifier and a still-image-time mark, added with `simctl addmedia`) has a
**magenta-framed still** and a **green-framed clip** with a grid and a white dot that moves left to right (frame 45 of
90 is the still's). Apple's Photos and ours ran the same steps on the Simulator (`CompareWithPhotosTests.testPhotosLive`,
`testOurLive`, `testPhotosLiveMenu`) under `simctl io recordVideo`. Readers took every frame: which border shows and
where, the grid's line spacing (scale), the dot's place (which clip frame) and the background.

## What Photos does, and what we did

| Case | Photos (measured) | Ours before |
|---|---|---|
| Press and hold | After the hold is recognised, the **motion scales from 100 % to ~107.5 % over ~0.28 s** (ease in-out) about the screen's centre, **clipped to the photo's frame**; still → motion crossfade in the first ~0.1 s; plays **from the clip's start**, with sound. Buttons and background unchanged. | Motion faded in over 0.12 s at 100 %; no scale. |
| Let go | Scale back to 100 % over ~0.28 s, crossfading to the still near the end. | Faded out over 0.3 s. |
| Short press (0.6 s) | The scale-up runs to its end, then straight back. | Fade in, fade out. |
| Hold while zoomed in | Same ~7 % scale on top of the zoom, about the screen's centre. | No scale. |
| Swiping onto a Live Photo | A muted hint **starts while the photo is still sliding in**, plays the **~0.45 s before the still's frame** (clip frames 32 → 45), ends exactly on the still (no jump), **no scale**. | Started only once the page rested, played the clip's first 1.4 s, ended away from the still frame. |
| Bouncing at the end of the library | Nothing plays. | The hint replayed on every bounce. |
| The LIVE badge | A button ("◎ LIVE ⌄") with a menu: **Live** (checked), **Loop**, **Bounce**, **Long Exposure**, **Live Off**. | A label, no menu. |
| The operator's "big zoom out and in" | — | Not seen on the Simulator (its test clip has the photo's shape). Cause by reading: the player's `videoGravity` changed from fit to fill each time a Live Photo played, and AVPlayerLayer **animates a gravity change**: a clip of another shape than its photo (a 16:9 photo's 4:3 clip) showed fitted (smaller), then grew to fill. |

## Built now

1. The fill is set without animation (`CATransaction.setDisableActions`).
2. Hold: the clip plays from its start, with sound, and scales to 107.5 % about the screen's centre in 0.32 s ease
   in-out (Photos' 0.28 s looked faster in ours: the slow ends of the curve hide in the measure); it fades in over 0.1 s,
   clipped to the photo's frame (the image view clips). Let go: back to 100 % in 0.32 s, fading out over the last
   0.1 s; let go while it still grows, the growth finishes first (as Photos). The clip stops, and the sound's session
   is given back, once it has shrunk.
3. Hint: muted, the 0.45 s before the still-image time, read from the clip's timed metadata
   (`mdta/com.apple.quicktime.still-image-time`), or the middle of the clip if it has none. It ends on that frame,
   with no scale. It starts when the pager crosses to a new Live Photo after the finger has let go, else when the
   page rests. It plays once per arrival: never again for a bounce on the same photo.

## Not built (needs a decision)

- **Loop, Bounce, Long Exposure, Live Off** are edits Photos stores with the photo. PhotoKit has no public way to set
  them on a library photo, and the cloud (the worker) has nowhere to keep them. Choices for the operator: (a) honour
  phone photos already set to Loop/Bounce in Photos (`PHAsset.playbackStyle`), read-only; (b) our own setting kept by
  the worker per photo (Linux work); (c) leave the badge as a label.
- The **haptic** at a hold's start can't be seen on the Simulator; ours keeps its light tap.
- Clip ending while still held: not measured (the test clip outlasted the hold); ours scales back and fades at the end.

## Checked on the Simulator (the same recorded walk, ours after the change)

- **Hold:** 100 % → 107.5 % in ~0.25 s visible (0.32 s ease in-out), back the same way on release; the short press
  runs up and straight back. Photos: 0.28 s each way.
- **Hold while zoomed in:** the same 7.5 % about the screen's centre (line spacing 1046 → 1124, centre fixed), as Photos.
- **Hint on swiping back:** the clip shows while the photo slides in (from ~86 % in; Photos ~70 %), ~0.47 s (Photos
  ~0.53 s), from clip frame ~34 to 45, then the still at 45: no jump.
- **Bounces at the end:** nothing replays (it did on every bounce before).
- **First run's bug, fixed before this check:** the "hinted" mark was kept when another photo was shown, so coming
  back to a Live Photo played no hint. It is now cleared on every page change (a bounce is not one).
- The synthetic Live Photo stays in the Simulator's library (newest, 2026-12-17 20:21) for later checks.

**Also seen, not Live Photos:** Photos titles a photo of today "Today" in the viewer's header; ours says the weekday.

## Gate 3 (two independent reviews of `1b890d04..a78dedd9`), 2026-12-18 — no HIGH; all fixed in `81fa39e3`

- **MEDIUM (both reviews):** a Live Photo's paused frame could cover the photo: the first frame of a slow (cloud) clip
  arrived after the hold was let go or the hint's cap had ended it, and was shown anyway. Fixed: a playback shows its
  first frame only while it is the viewer's and still plays (`showing`).
- **MEDIUM (both):** the previous round's fix made cells whose square is already in the packs wait behind 48 slow
  requests (offline, a stalled server: ~48 cells per 5 s). Fixed: the packs are looked in first; only a cell not in
  them waits for a place, remembered by index only (its photo read afresh when a place frees, so the earlier HIGH stays
  fixed).
- **MEDIUM:** after a fling, places freed by cells leaving the screen were not used until a 5 s retry. Fixed: freed
  before the next frame is decided, which then runs.
- **MEDIUM:** a streamed cloud clip was read through by AVAssetReader for its still mark before playing. Fixed: files
  only (cloud clips use the middle), the read stops when cancelled, and a hold doesn't wait for it.
- **Reduce Motion (measured in Photos on the Simulator, `ReduceMotionEnabled`):** Photos plays **no arrival hint**,
  and the **hold's 7.5 % growth stays**. Ours now does the same, and also skips the hint with Auto-Play Video Previews
  off (not measured in Photos: its name says so).
- **LOWs fixed:**
  - an earlier hint's 1.5 s cap or a release's pause no longer acts on a later press (`run`);
  - the sound's session is given back after the clip stops, not while it still plays;
  - a press let go before the clip came plays nothing afterwards;
  - a release mid-growth lets the growth finish, as Photos;
  - VoiceOver: the photo is "Live Photo" with a "Play Live Photo" action (English, Russian), and the badge reads as a
    label, not a button that does nothing;
  - the refused-session flag is set before the session is cleared (a kill between them still wipes), and background
    runs do nothing for a refused account (its wipe waits for the next opening);
  - Wi-Fi coming back is told to the fill only on the change, not on every network update;
  - a slow frame still looks up at least 8 cells (it could redraw without progress).
- **Not fixed:** Photos may keep Live Photos silent with the ring switch on silent; ours plays them with sound (older,
  not measured).
- **Checked:** package 49, app and UI 42 (DCPhotosTests, testMosaicLevels, testZoomFlash, testBarSwitches,
  ViewerFeelTests); the recorded walk again: hint while sliding in (~0.45 s), hold 100 → 107.5 % and back, a 0.6 s
  press grows fully then shrinks.
- **Still unproven on the phone:** the "zoom out and in" cause (the animated gravity change) was found by reading; the
  operator's check on the 16:9 Live Photo decides it.
