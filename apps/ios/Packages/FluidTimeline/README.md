# FluidTimeline (vendored)

[FluidMechanics](https://github.com/myrosama/FluidMechanics) at `c69247e` (MIT, `LICENSE`), the
timeline's zoom and the viewer of the iPhone app (SPEC D47, `docs/mobile/plans/K8-app-rewrite.md`).
How it works: `docs/HOW_IT_WORKS.md`. The demo app and media are left out.

Changed here (to offer upstream):
- iOS 26 only: Liquid Glass without the blur fallbacks.
- Strings in a catalogue (English, Russian).
- A reload keeps the photo at the centre by id (`MediaLibrary.index(of:)`), and the viewer keeps its photo,
  when items are inserted before it.
- Tiles show a badge symbol (`MediaItem.badgeSymbol`), refreshed per item with `TimelineView.reloadItems`.
- VoiceOver learns when tiles change (`layoutChanged` after a reload and a settled zoom).
- Zoom: a release settles on one of the two levels around the fingers (never two levels on), keeps less
  of the fingers' speed, and settles a little slower; a tap in the overview zooms in one level.
- Two compiler warnings in `PhotoKitLibrary`.
