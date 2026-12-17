# Years · Months · All: the zoom between them, as Photos does it (2026-12-18)

**Ask (operator, 2026-12-17):** "there are also animation differences on months and years with the original apple
photos app like the zoom out and zoom in."

## Measured (Simulator, `CompareWithPhotosTests.testPhotosScales` / `testOurScales` under `simctl io recordVideo`)

Each switch read frame by frame (spans found by a frame-difference reader, contact sheets at 30 fps). Photos' library on
the Simulator; ours on the signed-in library (the sample library has none of the cards' photos, so nothing could land;
the recordings stayed on the Mac and were deleted after reading).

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

## Built and checked on the Simulator, 2026-12-18 (steps 1–3)

- **Months/Years → All** (bar or a month card): the card's photo flies from the card to its tile (radius 28 → 0,
  0.40 s ease in-out); the grid puts that photo in the middle first (`PhotoGridController.revealNow`), so the flight
  starts at once (the first try waited ~0.2 s for an observation hop). Recorded: the card shrinks into its tile from
  the first frames, as Photos. At the newest end the bar turns back into the tabs (D8), as it should.
- **All → Months/Years:** the page comes in from 1.08× and fades in, 0.40 s; the page leaving fades at its size
  (`leavingScale`). Months opens at the month of the grid's middle photo, centred.
- **Months → Years / Years → Months** (bar or a year card): the middle (or tapped) card's photo flies to its year's
  card, or to its year's newest month's card, crossfading onto that card's photo over the last 45 %; the page scrolls
  that card to the middle at once (a built page no longer waits 50 ms). Recorded: the morph starts within ~0.1 s and
  ends at 0.38 s (Photos 0.33–0.35 s).
- **The grid behind Months ⇄ Years:** it showed through the crossfade. First fix (fading the grid itself) cost a frame
  or two per switch: the grid's tiles faded as a group. Now a plain fill between the grid and the pages fades instead.
- **Durations:** every switch 0.35–0.42 s (Photos 0.28–0.40 s); before, 0.15–0.18 s.
- **Cost:** the bar test's switches 0–53 ms/s on the Simulator (mostly one dropped frame, main thread ≤ 16 ms), before
  0–13 ms/s: the grid's jump to the card's photo and the page's scroll to the matching card, both on the switch's
  first frame. To measure on the phone.
- **Tests:** `go(to:)` goes to All first (the grid is hidden from VoiceOver at Years and Months now, as it is covered);
  `testBarSwitches` folds the bar again when All opened at the newest end.
- **Not done (step 4):** the bar's selection already slides with the switch (its matched pill runs on the same
  animation). Reduce Motion: no flight (a crossfade) — Photos not measured with it.

## Gate 3 (two independent reviews of `81fa39e3..12b0ea08`), 2026-12-18 — no HIGH; fixed in the next commit

- **MEDIUM (both):** leaving All opened the month (or year) before the right one east of UTC: the grid's middle date
  had already been moved into the phone's zone and was then read in UTC. Now the photo's own date; a unit test
  (`WallClockTests.testScaleCardMonths`) pins the months, late on the 31st included.
- **MEDIUM (both):** a switch's late task (its `leavingScale` reset) and its flight acted on a newer switch (quick
  A→B→A→B: a page jumped to 1.08×, two flights at once). Now a switch counter, and one flight at a time.
- **MEDIUM:** Reduce Motion still zoomed the page in; now a crossfade (no flight, no zoom).
- **MEDIUM:** the photo showed twice during Months → All (the tile under the flying copy); the tile is hidden until
  the copy lands.
- **LOW–MEDIUM:** a card's photo was taken from its frame changes, so a new cover that didn't move the card was missed;
  now every card's photo and month are set with each library's groups (worked out off the main thread).
- **LOWs:**
  - durations per change as Photos measured (year → month 0.3 s, month → year 0.35 s, to/from All 0.4 s); recorded:
    0.30, 0.33–0.35, 0.35–0.38 s;
  - a year card's month comes up where the year card was, as Photos (it was centred);
  - a reveal that misses falls back to the grid's own reveal;
  - the launch's saved place no longer pulls the grid back after a jump;
  - a `scrollTarget` that matched nothing is cleared;
  - "Today"/"Yesterday" follow a change of time zone;
  - comments and the tests' reasons corrected.
- **Acceptance, stated plainly:**
  - **Motion and duration:** met for every change (recorded again after the fixes).
  - **"Stutter stays at 0 ms/s on the Simulator": not met.** The bar test's switches were 0–53 ms/s (mostly one dropped
    frame) against 0–13 before; the cost is the grid's jump to the card's photo and the page's scroll to the matching
    card on the switch's first frame. Open: measure on the phone; if it shows there, move that scroll a frame later.
  - **Reduce Motion:** a crossfade now (Photos itself not measured with it).
- **Behaviour changes users will see** (all as Photos does them):
  - All from the bar moves the grid to the month that was in the middle of Months (it kept its old place);
  - a month card opens All at its photo (it opened at the month's first photo);
  - a year card opens its newest month with a picture (it opened its first month);
  - "Show in Library" centres the photo even when it was on screen;
  - the grid is hidden from VoiceOver at Years and Months (it is covered there).
- Not measured against Photos: Years → All by the bar (it flies the year card's photo to its tile, as Months → All).

## The operator on the phone, 2026-12-18: "moving through screens from months to years or all while scrolling has bug"

- **Reproduced on the Simulator** (`CompareWithPhotosTests.testOurScrollSwitches`: a fling on each page, then a switch
  tapped where the switcher was): from Years with 2022 in the middle, Months stayed at June 2024 and the flying photo
  faded where it was; intermittent (2 of 5 runs).
- **Not the cause:** the anchor (debug lines: the right card every time) and the "where the card was" position (a custom
  `UnitPoint`; centring failed the same way). **The cause:** the review fix had the page scroll to its card in the
  switch's own update, and the `List` sometimes dropped that scroll. Now 20 ms later (50 ms for a page not built yet):
  3 of 3 runs land every switch on its card (debug lines name the card asked for and the card in the middle 0.6 s on).
  Centred, as a `List` stops only at its top, middle or end (Photos puts a year's month where the year card was).
- The phone's session (01:39): switches 0–27 ms/s, the worst Months → All 61 ms/s (one 37 ms frame); scrolls in All
  still freeze 72 ms (and 162 ms in an earlier session): the operator's "30 fps", next.
- **Also seen:** at 33 columns, a library shorter than the screen sits at the top with white below (Photos keeps the
  newest at the bottom): the "white lower half", open.
- Checked: app 39 + UI (testMosaicLevels, testZoomFlash, testBarSwitches, ViewerFeelTests) 43 passed; on the phone.
