# How it works

The motion in this project was measured, not guessed. A 60 fps screen recording was analysed frame
by frame: tile size by finding the periodic edges between tiles, and opacity from tiles fading in
over plain black. This page explains what those measurements showed and how the code reproduces them.

## The grid never reflows

The obvious approach is to interpolate every photo from its old position to its new one. Photos
then fly across the screen in all directions, because an item that moves by a column at one row
moves by a whole row at another. `UICollectionViewTransitionLayout` does this.

Instead, draw two complete grids at once:

- **Same pitch.** Both use the same tile size at every instant, so their gaps line up exactly.
- **Aligned on an anchor.** The cell of the photo under the fingers coincides in both. Items are in
  order, so the rest of the anchor's *row* coincides too, and that row appears not to change at all.
- **Opaque below, fading above.** The denser grid is drawn fully opaque. The sparser grid, which is
  narrower than the screen until it arrives, fades in on top of it.

The eye follows the steady row under the fingers while everything else dissolves.

## Choosing columns

Aligning on the anchor only works if the anchor may sit in any column. Each level therefore has a
*phase*: the number of empty slots before the first item. Changing the phase slides every item
sideways by whole cells without reordering anything (`GridLayout`).

When a zoom begins, `ZoomPath` assigns the anchor a column at every level: the one underneath the
finger at that level's resting tile size. That gives a list of knots, (tile size, leading edge of the
anchor). Between knots the edge is linear in tile size. This has three useful consequences:

1. **The finger stays on the photo.** It is inside the anchor's cell at both ends of a segment. The
   cell's two edges and the finger are linear functions of tile size, so it is inside throughout.
2. **The opaque grid always covers the screen.** A column under the same finger can only move
   towards the edge by as many columns as the grid loses on that side.
3. **It lands on a column.** At a level's resting size, its grid is exactly flush with the screen.

All three are tested for every level and a spread of finger positions in `CoreTests.swift`.

Close to the start of the library a phase would leave visible holes in the first row, so the path
uses phase zero there. If you scroll up to a row that has a phase, the grid dissolves into the
gap-free arrangement before the first row comes into view.

## The cross-fade

Let *u* run from 0 at the denser level's resting size to 1 at the sparser one's, linearly in the
logarithm of tile size. Going from 15 columns to 5:

| Columns visible | u | Measured opacity | Model |
| ---: | ---: | ---: | ---: |
| 9.0 | 0.46 | 0.05 | 0.01 |
| 8.0 | 0.57 | 0.09 | 0.08 |
| 7.1 | 0.68 | 0.20 | 0.21 |
| 6.4 | 0.77 | 0.35 | 0.38 |
| 5.9 | 0.85 | 0.57 | 0.56 |
| 5.4 | 0.94 | 0.85 | 0.80 |
| 5.0 | 1.00 | 1.00 | 1.00 |

The model is `((u − 0.4) / 0.6)²`.

## Settling

Zooming is multiplicative: 15 to 5 columns should feel like 9 to 3. So the spring acts on
`log(tile size)`. A critically damped spring with a response of 0.5 s follows the recording closely
in log space; in linear space no single response fits both the start and the end.

Springs are stepped in closed form (`Spring.step`), so the result does not depend on frame rate and
an animation can be interrupted at any instant with its exact position and velocity.

### Residuals

On release, the engine picks a level by projecting the velocity forward, works out the scroll offset
that keeps the anchor where it is, clamps it to the content, and *gives that offset to the scroll
view immediately*. Whatever is left over, in zoom and in vertical position, becomes a residual that
springs to zero on top of the scroll view's own position. Where clamping means the anchor has to
travel, most of that distance is tied to the zoom's own progress, so it moves in a straight line
rather than drifting off and back (the two springs live in different spaces and would disagree). Scrolling during a settle therefore needs
no special handling: the two simply add up.

### Catching it

A pinch that lands mid-settle keeps the existing anchor, because two grids are on screen and only
the old anchor aligns them. Only the gripped point changes, so nothing jumps. Once the zoom is within
2% of a level, a new anchor is chosen.

## Drawing it at 120 Hz

`GridRenderer` lays tiles out once, at the level's resting size, in a container layer. A frame of a
pinch sets each container's position, transform and opacity and nothing else. Tiles are created or
recycled only when the visible range of rows or columns changes, which spreads the cost of filling
the overview over many frames.

- Tiles are plain layers showing a `CGImage`. The square crop uses `contentsRect`, not masking.
- Positions are relative to a nearby row, so they stay small and exact in very long libraries.
- Thumbnails come in a few sizes. A level that wants a size that has not loaded yet borrows the best
  one in memory, so a fast zoom does not flash empty tiles.

## The viewer

The photo in flight is a clipped rectangle with the picture aspect-filled inside. Animating the
rectangle from square to the photo's proportions reveals the rest of the photo as it grows. Its
centre and size are four independent springs, so a throw can carry velocity without distorting it.
While closing, the target is read again every frame, so scrolling the grid does not make it miss.

During a drag of *d* points the scale is `1 − 0.32 (1 − e^(−d/250))` and the backdrop's opacity is
`e^(−(d/190)^1.5)`, both fitted to the recording.

## Further reading

- [Designing Fluid Interfaces](https://developer.apple.com/videos/play/wwdc2018/803/), WWDC18
- [Gestures in Fluid Interfaces: on intent and projection](https://medium.com/ios-os-x-development/gestures-in-fluid-interfaces-on-intent-and-projection-36d158db7395), Christian Schnorr
- [Building an AI-first photos app](https://expo.dev/blog/building-an-ai-first-photos-app-with-expo-and-coreviz-sdk), which arrives at stacked grids for React Native
- ["They had the simplest task in the world"](https://unsung.aresluna.org/they-had-the-simplest-task-in-the-world/), on why cross-fading beats sliding
