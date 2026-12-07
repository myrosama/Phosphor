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
- **Viewer:**
  - **Video:** Apple's `AVPlayerViewController` plays inside a video's page (`MediaLibrary.playerItem(at:)`). A
    video rests between the bars, so the player's controls never cover the viewer's. Picture in picture is off.
  - **Originals:** `MediaImageKind.original(zoomed:)`, asked after 1 s on a settled photo, and when zooming.
  - **Delegate actions:** a "…" menu, a trash button per item, and sharing (`ViewerControllerDelegate`).
  - **Following its photo:** pages and the player follow their item by id when the library changes, and the
    viewer stops its player whenever it goes.
- **Grid:**
  - **Library changes** wait until the grid is at rest; a pinch is never reset.
  - **Selection:** a check on the tiles and a sideways drag-select (`isSelecting`).
  - **Favourites** carry a heart.
  - **Long press:** a menu with a lifted preview.
