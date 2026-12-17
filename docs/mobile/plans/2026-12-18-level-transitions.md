# Years · Months · All: the zoom between them, as Photos does it (2026-12-18)

**Ask (operator, 2026-12-17):** "there are also animation differences on months and years with the original apple
photos app like the zoom out and zoom in."

## Measured (Simulator, `CompareWithPhotosTests.testPhotosScales` / `testOurScales` under `simctl io recordVideo`)

Each switch read frame by frame (spans found by a frame-difference reader, contact sheets at 30 fps). Photos' library on
the Simulator; ours on the sample library for All (its Years and Months pages come from the signed-in account; the
recordings stay on the Mac and are deleted).

| Change | Photos | Ours (before) |
|---|---|---|
| Months → All (bar, or tapping a month card) | **The middle month card's photo shrinks into that photo's own tile** in the grid (corner radius to none), the grid fading in around it, the other cards fading out; ~0.40 s. | Crossfade, ~0.15 s |
| All → Months (bar) | The grid fades out; the Months page fades in **from slightly larger (~1.1×) to its size**; the month of the grid's centre in the middle; ~0.40 s. | Crossfade, ~0.15 s; Months at its newest end |
| Months → Years (bar) | **The middle month card morphs into its year's card** (grows, crossfading to the year's photo); the year cards settle in; ~0.35 s. | Crossfade |
| Years → Months (a year card) | The year card turns into **its year's newest month card in the same place**; ~0.28 s. | Crossfade; Months scrolled to the year's first month at the top |
| The bar's selection | Slides to the new segment over ~0.3 s while the content changes. | Jumps |

Durations: Photos 0.28–0.40 s each; ours 0.15–0.18 s.

## Design

One **flight** layer above the pages (RootView): a picture that flies from one frame to another (and corner radius)
while the pages crossfade with the same timing. Where it starts and lands:

- **Cards** report their on-screen frames (ScalePage, `onGeometryChange`, global space) into a registry by page and
  group (year "2021", month "2021-02"), with the group's key photo.
- **The grid** reports a photo's tile frame and the photo at its centre (LibraryScreen over `TimelineView`'s
  `frameForItem` and `nearestItem`).
- **The anchor** is the card or tile the change is about: the tapped card, else the one nearest the screen's middle.

Per change:

1. **Months/Years → All:** the anchor card's photo flies from the card to its tile (the grid revealing that photo
   first), radius 28 → 0, 0.40 s ease in-out; Months fades out, the grid fades in.
2. **All → Months/Years:** no flight; the page comes in from 1.08× to 1× and opacity 0 → 1 in 0.40 s, at the month (or
   year) of the grid's centre photo, which sits in the middle.
3. **Months → Years:** the anchor month card's photo flies to its year's card, fading out over the last third, onto
   the year's own photo; the Years page positioned with that card in the middle.
4. **Years → Months:** the anchor year card's photo flies to its newest month's card, the Months page positioned with
   that card where the year card was.

## Steps (each checked by recording both apps again and reading the frames)

1. The registry, the grid's frames, the flight layer, change 1 (the most visible: the operator's "zoom in").
2. Change 2.
3. Changes 3 and 4.
4. The durations of every switch 0.35–0.40 s; the bar's selection slides (if the glass bar allows it).

## Acceptance

- Each change, recorded, shows the same motion as Photos (anchor, direction, radius) within ±0.05 s of its duration.
- No frame at rest after a switch (the flight layer is removed), the bar switch's stutter stays at 0 ms/s on the
  Simulator, and nothing of the flight shows when Reduce Motion is on: a plain crossfade then, as Photos (to measure).
