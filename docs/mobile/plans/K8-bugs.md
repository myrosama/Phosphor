# K8 bug hunt on the operator's iPhone (Mac, from 2026-12-07)

The operator, 2026-12-07: *"note the problems I have told you, do research on that problems, detect more problems by
running bug tests by using the every feature of the app try acting like a normal person and detct other problemw too
and do a big task plan and fix them one by one"*, then *"no just run on my phone"*.

**How it is tested:**
- Only on the operator's iPhone (iOS 27.2, 120 Hz, the operator's real library of about 6,000 phone photos).
- An XCUITest walk (`UITests/PhoneWalkTests.swift`, `TEST_RUNNER_DC_TEST_WALK=1`) drives the app like a person and
  keeps a screenshot per step in the test results. The screenshots show the operator's photos: they stay on this Mac
  and are never committed or shared.
- **Read-only:** the walk never deletes, hides, edits, adds to albums, shares out or signs out.
- **Measured** with Time Profiler (`xctrace --all-processes`) and the app's own `leistung.log`.

Each problem gets its evidence, its cause and its fix, in the order fixed. One commit per fix where possible.

## Reported by the operator

| # | Problem (operator's words) | Status |
|---|---|---|
| R1 | "its kind of lagging" / "lags at certain points" | open |
| R2 | "not showing the photos on this device", "it shows black for moment": phone photos need fast thumbnails, "thumbnails for both" | open |
| R3 | "Bug while swiping": the incoming page sits about 65 pt below centre (screenshot) | open |
| R4 | "the original is not loading and there is no loading animation" (the old app showed it) | open |
| R5 | "the backup status goes outdated too so not that being useful" | open |
| R6 | "live photos are being treated as videos" | open |
| R7 | "check whether the optimized new rust core is working and the thumbnail packing and etc all, showing the previews and then loading the original as time passes, and the mix with the local photos on the phone" | open |
| R8 | "the lack of landscape view and for the videos": the app does not turn to landscape | open |
| R9 | "the good stuff about the old homerool fork we were building is that it had the optimized pack loading and the uploads also the streaming was better with the slow load on originals and fast streaming on the previews": compare the new app's loading with the old app's, keep what was better | open |
| R10 | "pay attention to the metadata too! the uplaoded photos should have all the metadata like map and lens ninfo and etc and improve the design for that part of the app": every upload keeps its full metadata (place for the map, camera, lens, exposure); the info panel redesigned | open |
| R11 | "the app should be able to save and remember the state wherre the app is left at which position and which level like zoom level okay to feel like native photos app": relaunching opens at the same tab, grid level and scroll position | open |
| R12 | "the photos that exsit on the phone's own library should be directly loaded from the storage, and even if its both on cloud and the phone, choose the phone, do like optimizations for the local photo viewers too with icloud download functuionality so they load lighting fast": a photo on the phone is always drawn from the phone (PhotoKit), its cloud copy only when the phone copy is gone; iCloud-only phone originals download through PhotoKit with progress | open |
| R13 | "i think when using the app while its running an active dowlnoad wil stall the rate limit of telegram": browsing (thumbnails, previews, originals from Telegram) during a backup may hit the bot's rate limits and stall the upload | open (research) |
| R15 | "does it seem to me that the previews remove some brightness from originals or originals have more brightens that gives this shining feeling when the oriiginal and preview is swapped" (recording 2026-12-08 15:15): the swap from preview to original jumps in brightness. Likely HDR (the iPhone's originals carry a gain map; the previews are SDR JPEGs) and the colour space (Display P3 originals, sRGB previews). Photos ramps HDR in gradually. | open (research) |
| R16 | "do you also think we could make our share button and feature like this too?" (recording 15:17): Photos' share sheet: "1 Photo Selected · Location Included · Options", a carousel to tick more photos, Copy Photo, Add to Album, Export Unmodified Original. Ours can: the header with a preview and the count; Options (location in or out, the original or a compatible copy); our own actions. The carousel inside the sheet is private to Photos; a quick picker before the sheet gives the same result. | open |
| R17 | "study this animation too, the photos or videos that are full screen should be treated like this" (recording 2026-12-08 15:46, Apple Photos with screenshots): a photo or video the shape of the screen is a card with rounded corners between the bars while they show; one tap hides the bars, the background goes black and the card grows to fill the screen edge to edge, its corners straightening; another tap shrinks it back. Swiping keeps the cards apart. | **done** (on the Simulator, `testScreenShapedCard`: the card between the bars, full screen on a tap, back on the next) |
| R14 | "zoom levels should be fixed too, here is a comparision with the real iphone photos app" (two screenshots): our densest level is 15 columns with month labels; Photos goes to about 33 columns with year labels. The levels and their labels should match Photos'. | open |

## The plan (for the operator's approval before any more code)

The operator, 2026-12-07: *"please plan first rather than going to implementing right away, we will note all and
fix one by one at this rate its super super unefficient"*.

**How each item is done, one at a time:**
1. Confirm the cause on the phone where it is not yet known.
2. Fix it.
3. Check it on the phone: the walk, Time Profiler or the log, as the item says.
4. One commit.
5. Its line here marked done.

Nothing starts before the operator approves this order. Sizes: S (under an hour), M (a few hours), L (a day or
more).

### A. Evidence first (no app changes; on the phone)

| # | What | For | Size |
|---|---|---|---|
| A1 | **Walk 2** (running now): viewer, video, Live Photos, landscape, collections, search, settings, and three minutes of scrolling during a backup with each slow step timed in the log. | R1, R3, R6, R8, W4–W6 | S |
| A2 | **Done 2026-12-08.** Photos' own zoom levels. XCUITest's pinch does not register on a real phone (it failed on Photos as on ours), so the operator sent a screenshot of each level. The tile period, measured from the files: **1, 3, 5, 15 and 33 columns** on the iPhone 15 Pro Max. | R14 | S |
| A3 | **Time Profiler while opening videos, and during a batch landing while scrolling**, with Auto-Lock off (the last recording slept and caught almost nothing). | W11, R1 | S |
| A4 | **One v2 photo's metadata from the worker** (one request, no loop): is everything the backup sent there? | R10 | S |

### B. Speed and loading (the operator's biggest complaints)

| # | Problem | Cause | Fix | Checked by | Size |
|---|---|---|---|---|---|
| B0 | **W11, R1** opening a video freezes the app for up to 6 s | Not yet known. The timed steps (grid reload, phone list, timeline) stayed under 30 ms, so it is in the video path. A3 profiles a video opening. | after the cause | log: no freeze on opening a video; walk screenshots at 0.5 s show the viewer | M |
| B1 | **R1** freezes up to 5.7 s after a batch lands | Likely each library change reloads the whole grid on the main thread (`TimelineView.reloadData`), several times per batch: the phone list, the cloud months 6 s later, the phone list again. To confirm in A1 and A3. | Change the grid in place (only the items that changed); one library change per batch instead of three; whatever is left, off the main thread. | log: no "slow:" or hang lines after a batch; Time Profiler | L |
| B2 | **R2, R12, W3** phone photos black or slow; a photo on the phone should come from the phone | Phone tiles waited for full-quality decodes (`LocalPending.image`); cloud photos with a phone copy came from the network. | PhotoKit's caching manager for every photo on the phone, cloud copies included: a quick image, then the sharp one, decoded off the main thread, the tiles around the screen kept ready. iCloud-only originals through PhotoKit with progress. A placeholder colour instead of black. | walk: no black tiles in a fast scroll; viewer opens a phone photo at once | M |
| B3 | **W1** phone photos appear 4 s after launch | PhotoKit scanned at every launch | The last scan saved and shown at launch, refreshed quietly. | launch screenshots at 0.3 s: the full count | S |
| B4 | **R9, R13** previews slow while a backup runs | The current page and both neighbours load at the same priority; the original competes with them; downloads share the connection with the upload. | The photo on screen first; neighbours as `next`; the original only after the preview is shown. While a backup runs, the screen's reads come first. If A1 shows Telegram 429s, the core paces reads too. | log: each preview's time and any 429; walk paging screenshots | M |
| B5 | **R4** originals do not load, no loader | On 5G, D44 fetches originals only on zoom unless "Download originals on mobile data" is on (it exists). On Wi-Fi, `Connectivity` was created too late. | `Connectivity` at launch. The setting stays (default off) and is checked. The loader stays for originals only (operator). | log: "D44 original arrived … ms" | S |
| B6 | **R1 (part)** the backup's photo preparation on the main thread | `ImageEngine.pictures` ran on the main actor. | Off the main thread. | Time Profiler | S |

### C. The viewer

| # | Problem | Cause | Fix | Checked by | Size |
|---|---|---|---|---|---|
| C1 | **R3, W5** the incoming page sits lower, or the pager stops between two pages | **Found 2026-12-08 (Simulator, `testSwipesSettleOnAPage`):** at the halfway point of a swipe the viewer switches to the next photo and asks for a layout. That layout set the pager's offset while it still moved, which stopped it there. 6 of 16 swipes stuck. | **Done, `2bcd251`:** the offset is left alone while the pager is dragged or gliding; 0 of 16 stuck. R3's vertical offset is to be rechecked on the phone. | the test; the operator's phone | M |
| C2 | **R6** Live Photos treated as videos | Not yet known: the index and the viewer's Live Photo path look right; A1 reaches the Live Photos collection this time. | after the cause | walk Live Photo screenshots | S–M |
| C3 | **R8** no landscape, for photos and videos | The new viewer never unlocked rotation (the old one did). | Unlock while the viewer is open; the grid stays upright. | walk landscape screenshots | S |
| C4 | **W4** the first double-tap did not zoom | not known; by hand first | after the cause | by hand | S |
| C5 | **R10** metadata and the info panel (target: the operator's screenshot of Photos' info, 2026-12-08: Ask Siri and Image Search; caption; date and time with Adjust, the file name with its cloud state; camera with the format and Live badges; lens line "Main Camera — 24 mm ƒ1.78"; "24 MP · 4284 × 5712 · 3.6 MB"; the row ISO · mm · ev · ƒ · shutter; a map with the photo as its pin; the place with Adjust; keywords) | The info panel shows only the date, name and size. Videos upload no camera information; v2 uploads get no place names. | An info panel like Photos': caption, date and zone, camera and lens, an exposure row, size, and a map. Data from the worker (cloud) and PhotoKit (phone). Videos send their camera information; place names filled in. | walk info screenshots; A4 | L |

### D. The grid and the library

| # | Problem | Cause | Fix | Checked by | Size |
|---|---|---|---|---|---|
| D1 | **R14** zoom levels unlike Photos' | ours: 15 (months), 5, 3, 1 columns | **Photos' levels, measured (A2 done 2026-12-08):** 1 (whole photos, full width), 3 and 5 (square, the date range under the title), 15 (month pills, no date under the title), 33 (year pills). Ours gain the 33-column year level; the 1-column level keeps each photo's shape. | screenshots side by side | M |
| D2 | **R11** the app forgets where it was | nothing is saved | **Done (to check on the phone):** on going to the background the library saves its level (by columns) and the photo at the centre (none at the newest end); a launch opens at that level and scrolls the photo back to the middle once its month is in (within 5 s; a scroll of the person's cancels it). The tab (Library or Collections) is kept too. Sign-out forgets the place. Simulator: `testRelaunchKeepsThePlace` (level and tab come back). | relaunch screenshots | M |
| D3 | **W2, W7** the backup pill and the Cancel button wrap | titles may wrap; the header is not laid out again when its texts change | one line, cut at the end; layout on every change | screenshots | S |
| D4 | **W6** the Videos card and some video tiles are black | not yet known | after the cause | walk collections screenshots | S |

### E. Backup

| # | Problem | Cause | Fix | Checked by | Size |
|---|---|---|---|---|---|
| E1 | **R5, W9, W10** the status goes stale and says little | Bytes are reported only per album. Nothing shows the wait for Telegram or the worker. Two cards disagree, and three different counts appear. | The redesign in R5 below: never frozen, one clear line, a backup screen with the whole library, now, holds, runs and failures, one count everywhere. Byte progress from the core while each album uploads. | walk backup screenshots over a minute | L |
| E2 | **W8** the backup stops on the home screen and does not resume; **no batch at all since 2026-12-07 21:54** (the phone's log). **Cause found 2026-12-08:** the backup was **switched off** (`backup.enabled = false` in the phone's settings; the log now says "backup not started: backup off"). Consent was saved for the worker's own address (`https://dc-…`), while the app now reaches the same server at api.daemonclient.uz, so `needsConsent` (a string compare) asked again at launch. "Not now" on that prompt turns the backup off. **Slip:** most likely one of the phone walk's blind coordinate taps (2026-12-07 evening) hit "Not now". Fixed: consent belongs to the account (`backup.consentedAccount`; an old address consent carries over). The cancellable download stays (it was a real hang risk). | **Suspect (2026-12-08):** a stopped run waits for good inside `write` (PhotoKit's `writeData` cannot be cancelled) while an original comes from iCloud. `running` is the phase, so the engine stays "running" and `runIfDue` never starts another run. Not confirmed yet: the operator's 15:08 screenshot shows no backup line at all (idle?). | Drafted: originals through `requestData`, cancellable. The run's start and end, slow items (> 10 s) and slow cloud checks (> 3 s) now go to the log (counts, sizes, seconds; no names). | the phone's log | M |
| E3 | **R13** Telegram limits during browsing | A1 answers it. | If 429s show: pacing in the core. If not: B4 covers it. | log | S–M |

**R5 in detail** (the operator: *"make the backup status stuff more informative and useful"*):
- **Never frozen:**
  - bytes while each album uploads;
  - the line redrawn every second ("no progress for 40 s" rather than an old speed);
  - everything refreshed on return.
- **One line in the header:**
  - "Backing up 1,234 of 6,012 · 8.1 MB/s · about 25 min left";
  - "Telegram is saving the batch…";
  - "Getting 3 photos from iCloud";
  - "Waiting for Wi-Fi";
  - "Daily limit reached, goes on at 05:00";
  - "Up to date · last backup 2 min ago".
- **The backup screen:**
  - **the whole library:** backed up and left, photos and videos apart, size left;
  - **now:** the photos being sent as tiles, with bytes, speed and time left;
  - **what holds it back,** and the switch for it;
  - **recent runs;**
  - **failures,** each with "Try again".
- **One count everywhere:** the header, the ring and Settings agree.

### F. Proving it

| # | What | Size |
|---|---|---|
| F1 | **R7:** tiles from the packs, previews then originals, phone and cloud mixed without gaps or doubles. Checked from the log and the walk. | S |
| F2 | Time Profiler again after B; the main thread's top costs listed here. | S |
| F3 | The whole walk again; every row here done, or left open with its reason. | S |
| F4 | Gate 3 (two separate reviews, security and spec) after B, after C–E. | M |

### Drafted before the operator's "plan first" (uncommitted, not verified)

This code was written on 2026-12-07 before the instruction above. It is **not** counted as done: each piece goes
through its item's steps (cause confirmed, checked on the phone, its own commit) or is dropped.

| Draft | Files | Item |
|---|---|---|
| `Connectivity` created at launch | `FotosApp.swift` | B5 |
| Viewer unlocks rotation | `LibraryScreen.swift` | C3 |
| `PhotoKitImages` (FluidTimeline's PhotoKit code shared); phone tiles and prefetch through it | `PhotoKitLibrary.swift`, `CoreMediaLibrary.swift` | B2 |
| Phone first for cloud photos with a phone copy (`LocalPending.phoneCopies`) | `LocalLibrary.swift`, `CoreMediaLibrary.swift` | B2 |
| The phone list saved and shown at launch, with a round-trip test (`Asset` made `Codable`) | `LocalLibrary.swift`, `Models.swift`, `LocalMarksTests.swift` | B3 |
| The backup's photo preparation off the main thread | `BackupEngine.swift` | B6 |
| The header pill and Cancel on one line | `LibraryHeaderView.swift` | D3 |
| D44 lines in release builds; slow steps timed (`PerfLog.slow`); the core's rate-limit lines in the log | `CoreMediaLibrary.swift`, `PerfLog.swift`, `LocalLibrary.swift`, `TimelineStore.swift`, `CoreBridge.swift` | A1, A3, E3 |
| Checksum pairing of photos already in the cloud (from earlier, the operator's answer 4) | `BackupEngine.swift` | E (doubles) |
| The phone walk and the half-swipe test | `UITests/PhoneWalkTests.swift`, `UITests/LibraryK8Tests.swift` | A1, A2 |

### Questions for the operator

1. Is this order right: A (evidence) → B (speed) → C (viewer) → D (grid) → E (backup) → F (proof)? Or should
   backup (E) come before the viewer (C)?
2. **R14:** match Photos' levels exactly once A2 has measured them?
3. **Originals on mobile data:** keep the setting off by default, as now?
4. **Still open from earlier:** should the old Years/Months views, uncropped tiles, and Recently Viewed, Shared and
   Recent Days come back? This overlaps with R14.

## Found by the walk

**Walk 1, 2026-12-07 21:43–21:49.** The wave 1 build was on the phone. Screenshots stay on the Mac. Four of the six
parts ran through; the viewer and the video-and-Live-Photo parts stopped at a step.

| # | What the walk showed | Status |
|---|---|---|
| W1 | At launch the library shows only the cloud's 443 items. The 5,738 phone photos arrive about 4 s later (6,178), so the grid jumps. Photos shows everything at once. The operator, 2026-12-07: *"what happened to storing the mini lthumnails on the phone so it will open instantly"*. The cloud's small previews are stored (Backup & Offline: 439 of 453, 11.3 MB) and the grid reads them first. What is slow is the phone's list: the app scans PhotoKit at every launch. **Fix:** keep the last scan on disk, show it at launch and refresh it quietly. | open |
| W2 | The backup pill's text wraps onto two lines ("… · getting photos ready"), is clipped, and covers the subtitle under the title (the item count, "2 Selected"). | open |
| W3 | In a fast scroll, phone tiles are still solid black 250 ms later; cloud tiles show their ThumbHash. | open (wave 1's PhotoKit change helps; a placeholder is still missing) |
| W4 | The first double-tap on a photo did not zoom; the second did. | to check by hand |
| W5 | After a swipe from a playing video to the next item, the pager was still between two pages 2 s later, half of each on screen. Likely the same family as R3. | open |
| W6 | Collections: the pinned Videos card is black (its key photo never loads); one tile in the Videos grid is black too. | open |
| W7 | Select mode: the glass Cancel button is too narrow; its text wraps ("Cance / l"). | open |
| W8 | The backup stopped after 20 s on the home screen ("Backup is on · 10 uploaded · Back Up Now") and did not start again on return. | open |
| W9 | **The backup screen:**<ul><li>It showed "Sending 40.9 MB of 40.9 MB" for 30 s: every byte sent, the batch waiting on Telegram or the worker, and nothing to say so.</li><li>A second card said "0 of 5,738 backed up · Last run 8 minutes ago" during the run.</li><li>The counts disagree between screens: 6,178 items (header), 432 of 6,157 (backup ring), 453 items on the server (Settings).</li></ul> | open (part of R5) |
| W10 | The header showed "Backing up 0 of 5,738" for over 20 s, with no speed and no bytes. | open (R5) |
| W12 | **The operator's recording (2026-12-08 15:35):**<ul><li>Long and old videos show black tiles (1:42:02, 2:06:50, some short ones).</li><li>A 2012 video plays (its playhead moves) but shows no picture for over 37 s, with the play button and an empty frame strip. A 2023 video is black for about 3 s.</li><li>Some photos stay blurry with the ring for over 10 s; see B2.</li></ul> | open (B0) |
| W13 | The filmstrip under a photo used to tick (haptics) as it scrolled, in the old app; it does not now. | open |
| W14 | The "not backed up" marks on tiles are too small; study Immich's. | **done, to check:** Immich draws a 16 pt outlined cloud, bottom right. Ours was fitted into 11–17 pt; `icloud.slash` is wider than tall, so at 3 columns it was about 13 pt high. Now 18 % of the tile, 14–22 pt (22 at 3 columns), a stronger shadow. It stays top right: the bottom right holds a video's duration. |
| W15 | In landscape, the viewer closed itself about 0.9 s after a swipe onto a video page, back to the grid in portrait (the recording, 191.6–192.8 s; it was the viewer's own close animation). Not reproduced on the Simulator (an iPhone 18 Pro: a photo, a swipe and a video turned, 8 s each). Only the Back button, a drag down or a pinch closes it; asked the operator which happened. | open (cause unknown) |
| W11 | **Walk 2:** tapping a video tile left the grid on screen for more than 5 s (screenshots at 0.5, 2.5 and 5.5 s) before the viewer opened. The log has 6,156 ms, 5,870 ms, 4,571 ms and several 2.3–2.8 s freezes in that part, with no batch landing. **Opening a video blocks the main thread.** | open |

**The test's own faults (fixed in the walk, not in the app):**
- Taps landed on an empty spot past the last photo.
- A tap meant for the Library tab hit the viewer's Share button.
- XCUITest's pinch on the device scrolled the grid instead of changing the level. To be checked by hand before it
  counts as an app bug.
- The Live Photo part was never reached.

## Evidence and causes so far

- **R1, R2 (Time Profiler on the phone, earlier on 2026-12-07):**
  - Phone thumbnails: `LocalPending.image` asks `PHImageManager.default()` for `.highQualityFormat`, so each tile
    waits for a full decode (about 4,000 background samples). No caching manager, no fast first image, no
    prefetch.
  - Main thread: `BackupEngine.prepareV2` runs `ImageEngine.pictures(photoAt:)` (decode and scale of a full
    photo) on the main actor, about 250 samples. The ThumbHash placeholder and image decoding in the
    `requestImage` closure also run on the main thread.
- **R4:** `Connectivity.shared` starts with `onWiFi = false` until its first `NWPathMonitor` update. It is created
  lazily, by the first viewer dwell, so that first dwell is declined as "not on Wi-Fi": no original, no loader.
- **R8:** the old viewer (`ViewerView`) unlocked rotation on appearing (`Orientation.set(.allButUpsideDown)`); the
  new FluidTimeline viewer never did, so the app-wide lock (`AppDelegate`, portrait) stayed on. The viewer lays
  itself out from its bounds, so it can turn.
- **R6:** the phone's index is right: 41 Live Photos, each clip linked, and no clip shown on its own (index copy,
  counts only). The fault is in how the app shows them; it is being traced.
- **R5:** the header follows the engine (`followHeaderState`), but the core reports a batch's bytes only before
  its first album and after each album is sent (`Batch::report`). An album holds up to 10 items, and a batch up to
  150 MB. So the bytes and the speed sit unchanged for a minute or more while the radio is busy. To be confirmed
  in the walk's screenshots.
- **R7 (index copy, counts only):** 55 thumbnail packs, all live, about 232 KB each, one per backup batch. The v2
  uploads write their packs. Whether the grid reads its tiles from them is checked in the phone's log after the
  walk.
- **R9 (code):** the old viewer (`ViewerView`)
  - fetched the original only when zoomed in (or with "always original" on);
  - queued the neighbours' previews as `next` (lower class in the core's media server) after the photo on
    screen (`ThumbPrefetcher.focus`);
  - showed a ring for any load past 2 s, the preview's too.

  The new viewer asks for the current page's and both neighbours' previews at the same class, then the original
  after a 1 s dwell on Wi-Fi (D44), which competes with the previews.
- **R10 (code):**
  - **What the backup sends** (`ImageEngine.capture`): make, model, lens, aperture, focal length, ISO, shutter
    speed, orientation, GPS from PhotoKit, and the capture time with its zone. The worker stores all of them
    (`v2-write.ts`, `photoRow`).
  - **Gaps:**
    - Videos send no camera information.
    - Place names (city, country) stay empty for v2 uploads.
    - The new viewer's info panel (`InfoPanelView`) shows only the date, file name, kind and pixel size. The old
      app's info sheet (caption, camera, lens, exposure, map, place) was not carried over.
- **The phone's log (`leistung.log`, release build, 21:33–21:49; sizes and times only):**
  - **R1:** the main thread hangs right after each v2 batch lands. Examples:
    - at 21:33 a batch at 44 s, then hangs of 1,114, 552, 516 … ms over the next 6 s;
    - at 21:37 a batch at 122.5 s, then **a 5,747 ms hang at 128.4 s**, then 1,185 ms.

    The refresh after an upload (index sync, the merge with 6,000 phone photos, the grid's rebuild) is the first
    suspect. Time Profiler around a batch landing is next.
  - **R4:** the phone was on 5G throughout (the screenshots' status bar). D44 fetches no original on mobile data
    unless the photo is zoomed into or Settings → Viewing → "Download originals on mobile data" is on. That is
    why no original and no indicator appeared. The D44 lines are debug-only, so they are now written in release
    builds too (no names).
  - **Upload speed on 5G:** 0.2–7 MB/s per batch, mostly 0.4–1.4 MB/s. Example: 145.5 MB took 91 s to prepare
    (iCloud) and 150 s to send.
- **R13 (research so far):**
  - **Telegram's published bot limits:**
    - about 1 message per second in one chat;
    - 20 messages per minute in one group (a media group's items count one by one);
    - about 30 messages per second for the bot overall.

    Reads (`getFile` and file downloads) are not messages and do not use the send budget.
  - **The core:**
    - Sends go through a pacer, which pauses on a 429 for Telegram's `retry_after` and keeps the pause across a
      restart (`telegram.rs`, `note`).
    - Reads go through the scheduler, whose classes put the screen first; it pauses reads on a 429
      (`sched/shell.rs`).
  - **So the likelier stall is the shared connection,** not Telegram's send limit: previews and originals
    downloading while a batch uploads, on 5G.
  - **To settle it:**
    - Both pause lines are now copied into the app's log (they hold only the seconds).
    - The walk's scroll during a backup is read against them and against each batch's speed.
- **Walk 2 (2026-12-07 21:57–22:10; the build with the drafts):**
  - **Results:** five of seven parts passed. The viewer part's new tile finder found no tiles on the device; the
    settings part did not find the menu's Settings button. Both are test faults, to fix before the next walk.
    The Live Photo part was skipped again: the collection's button was not found.
  - **W11:** opening a video took more than 5 s, with main-thread freezes of 2.3–6.2 s in that part (no batch
    landing at the time). None of the timed steps logged as slow.
  - **W5 reproduced:** after a swipe from a playing video, the pager was between two pages at 0.3 s and still at
    2.3 s.
  - **C3 draft works for video:** in landscape, a portrait video shows pillarboxed across the screen.
  - **B4:** a zoomed original (1290 × 2796) arrived 16,042 ms after it was asked for, on LTE.
  - **E2:** no backup batch landed between about 21:55 and 22:10, across five launches. The backup had stopped.
  - **R13:** no Telegram rate-limit line could appear yet (the forwarding is not in this build).
- **R15 (code, 2026-12-08):**
  - **The cause is HDR.** Originals are decoded with `UIImageReader` and `prefersHighDynamicRange = true`
    (`OriginalImages.load`), so the original shows its gain map: brighter highlights. The preview is SDR: the
    backup's previews come from `CGImageSourceCreateThumbnailAtIndex`, which keeps Display P3 but drops the gain
    map. So the swap jumps in brightness. The old app did the same (its setting was "Original immer anzeigen
    (HDR)").
  - **Options:**
    1. Ramp the HDR in over about a second, as Photos does, instead of the 0.2 s crossfade.
    2. Keep the gain map in new previews at upload (HEIC with a gain map; larger previews; new uploads only, older
       ones through K6).
    3. Originals in SDR (no shine, no HDR).
  - **Proposed:** 1 now, 2 with K6.

## 2026-12-08: the operator's session, five recordings and what changed

**Confirmed fixed on the operator's phone:**
- The pager stopping between photos (C1, `2bcd251`).
- Originals load and swap in quietly (after the default went back to "on mobile data too").
- The slow fade-in of phone photos.

**Changed since, uncommitted (each waits for its own check):**
- **B2 regression found and fixed.** Phone first waited for PhotoKit's iCloud download when the phone kept a photo
  in iCloud only. Seen in the recording: a blur with the ring for over 10 s. Now a photo that is in our cloud
  too comes from there when the phone has it in iCloud only (`PhotoKitImages` reports "in iCloud only"; a
  `Fallback` request hands over). A phone-only photo is still downloaded by PhotoKit.
- **The 15-column level's empty tiles:** each phone tile had looked its photo up by id, one at a time on one
  queue. Tiles now use the scan's own PhotoKit objects (`LocalPending.phoneAssets`).
- **B4:**
  - the old app's own ring code (`LoadingRing`, its SwiftUI as it was), shown after 2 s;
  - the original requested 200 ms after the photo settles, once its preview is in;
  - neighbours as `next`, and the image cache no longer merging the screen's request into a preload;
  - the original swapped in with the old app's 0.2 s fade;
  - "Download originals on mobile data" on by default (the old app's "Original immer anzeigen").
- **E2:** originals for the backup through a cancellable PhotoKit request; the run's start and end, slow items
  and slow cloud checks in the log.
- **The audio session** off the main thread (each call measured at 100–170 ms on the phone; it was not the big
  freezes).

**Evidence from the phone's log (2026-12-08):**
- The new build's sessions with many videos show one hang of 270 ms, where earlier builds had 0.7–6 s ones.
- Originals arrive 1.9–2.9 s after being asked for on 5G.

**Open, in order:**
1. **B0/W12:** old and long videos (black tiles; a picture that never shows).
2. **W15:** landscape closing the viewer (waits for the operator's answer).
3. **W13:** filmstrip haptics.
4. **R15:** the HDR fade-in. The operator asked whether HDR previews grow; the answer is yes, about 10–25 %, unless
   previews also move to HEIC.
5. **D1:** the year level. The operator, 2026-12-08: *"I also didnt see the year level zoom out"*; it is not
   built yet.
6. **W14:** bigger backup marks (Immich).
7. **The video player** learning from Photos'. The operator, 2026-12-08: *"we need upgrades for the mobile video
   player, learn from the official photos app"*.
8. **R6:** waits for the operator's description.

### Later on 2026-12-08

**Committed:**
- `edb3904` loading (B2–B5)
- `344646c` the year level (D1), landscape (C3), filmstrip ticks (W13)
- `1471009` backup and logging (E2 part 1, B6, D3)
- `879bbd7` consent per account (E2)
- `0ba0c93` screen-shaped cards (R17)
- `30bb9ab` larger marks (W14)
- `00ecbab` the place kept across launches (R11)
- `f93b7f7` the log's level labels

All installed on the operator's phone.

**The backup is still off on the phone** (the log at 16:03 says so). The operator is asked to switch it on; the
consent fix means no prompt comes back.

**New evidence, 16:03:** freezes of 0.25–1.1 s in the first 50 s, with none of the timed steps slow. The log's
label could not say which level they were at (it showed the old app's column setting). It now does, so the next
session ties them to a level. The first suspect is the new 33-column level: about 2,300 tiles on screen, each
asking for its picture.

**Waiting for the operator:**
- W12: do the two long films play in Apple Photos?
- W15: what closed the viewer in landscape?
- R6: what looks like a video on a Live Photo?
- R15: fade the HDR in over about a second?
- The video player: a recording of what to copy from Photos.

**Next:**
1. The freezes, by level, once the next session's log is in.
2. B1: the freezes after a batch, once the backup runs.
3. E1: the backup status redesign.
4. R10: the info panel and map.
5. R16: share.

### 2026-12-12: the backup crashed the app (my slip, fixed)

- **The operator:** *"The app is crashing when enabled backup on phone app"*.
- **The phone's crash reports:** 2026-12-10 09:16 to 2026-12-11 07:16, one every 15 minutes (each background
  backup attempt), all the same.
- **The crash:** `EXC_BREAKPOINT` in `_dispatch_assert_queue_fail`, from the data handler of
  `PHAssetResourceManager.requestData` inside `BackupEngine.write`.
- **Cause:** the cancellable download (E2, `1471009`) made its handlers inside the main actor's code, so Swift 6
  checks at run time that they run there. PhotoKit calls them on its own queue, and the check traps on the first
  photo a run fetches. Gate 2 on the phone had not run a backup since; the backup was off until the operator
  switched it on.
- **Fix:** the two handlers are `@Sendable` (not tied to the main actor); the write error is kept by the request
  object. Built and installed 2026-12-12 12:43; checking on the phone waits for the operator (it was locked).
- **Also found:** an uncommitted one-letter typo in `LoginView.swift` from 2026-12-09 (`false` → `fals`) broke
  the build; restored.
- **Lesson:** any closure handed to a framework that calls back on its own queue, from code on the main actor,
  is marked `@Sendable`. Check with a real run on the phone before calling it done.


## Details against Photos (the operator, 2026-12-13: *"compare elements and tiny details of our app with the original iphone app and fix"*)

Method: `UITests/CompareWithPhotosTests.swift` walks Apple's Photos and ours on the same Simulator (iPhone 18 Pro,
402 × 874 pt) through the same screens and prints every button's frame. The operator's phone screenshots of
Photos at the year level (2026-12-13) add what the Simulator's small library cannot show. Frames are in points,
x,y w×h. The shots stay on the Mac.

| # | Where | Photos | Ours | Proposed |
|---|---|---|---|---|
| D1 | Tab bar | Library/Collections at y 795 (54 tall), Search 319,791 62×62 | y 784, Search 320,772: **19 pt higher** (also on the phone: screenshots 13 against 15) | Lower it to Photos' place |
| D2 | Library header | `[Sort and Filter]` 252,66 35×34 (filter icon) then `[Select]` 308,66 73×36. On the phone at the year level: `[account]` `[Select]` | `[Select]` 248,66 80×44 then `[…]` 338,66 44×44 | Icon button left of Select, filter icon, Photos' sizes (36 tall) |
| D3 | Select mode | Header `[filter] [… ] [✕]` (Cancel is a 36×36 ✕); the subtitle keeps the date; bottom: Share 38×38, a **"Show Selected (1)"** button, Delete, at y 803 | Header `[Cancel]` (text, 84×44) `[…]`; subtitle "1 Selected"; bottom: 58×58 buttons at y 778 and the text "1 Photo Selected" | As Photos |
| D4 | Hold menu | Top row **Copy · Duplicate · Hide**; then Share, Favorite; Add To ›, Adjust Info ›; Delete | Top row Share · Favorite · Delete; then Copy, Hide, Add to Album | Photos' order; "Adjust Info" opens our date and place sheets; no Duplicate (the cloud has no copy action) |
| D5 | Viewer bars | Back 16,62 44×44; "…" 346,66 **36×36**; bottom buttons 38×38 at y 803 (Share · Favorite Info Edit · Delete) | Back 20,66; "…" 338,66 44×44; bottom buttons 48 at y 798 | Photos' sizes and places; no Edit (we have no editor) |
| D6 | Info panel (= R10) | Caption field; date card with **Adjust** and the file name; camera and format badge (JPEG); lens, MP, dimensions, size; ISO · focal length · exposure · aperture · shutter row; location / map; keywords. Date written "Saturday • 5 Dec 2026 • 12:02" | Date card ("Monday • 7 Dec 2026 at 18:22") and "Photo / 1 MP • 750 × 1000" only | R10, already planned: as Photos, with the metadata the backup keeps |
| D7 | Collections, Search | Large title right under the status bar, the buttons on the title's line (Collections: `[…] [account]`) | An empty bar row above the title: the title sits **~55 pt lower**; Collections' `[+] [avatar]` above it. Search field: Photos has a mic and a ✕ (close), placeholder "Search your library…" | Title and buttons on one line; the search field as Photos' |
| D8 | Library while scrolling (phone) | The tab bar turns into `[Library icon] [Years · Months · All] [Search]` | The tabs stay | Build it: the level picker in the bar, as Photos |
| D9 | Year level, the newest end | The grid runs down to the tab bar | A black band (the operator's screenshot) | Fixed in 2a (a block never drawn); to confirm on the phone |
| D10 | Library subtitle | Semibold, the label colour ("5 Dec 2026") | Lighter, secondary colour | Photos' weight and colour |

Proposed order: D1, D2, D3, D10, D4, D5, D7 (small, each a few lines), then D8, then D6 (R10). The operator:
"Continue" (2026-12-13).

**Correction (2026-12-13):** the "36 pt" sizes above for Photos' header and viewer buttons are XCUITest's frames
of the icon or text inside the glass, not of the glass. Measured on the screenshots, Photos' buttons are 44 pt,
like ours. D2, D3 and D5 are about order, icons and places, not sizes. D1 holds: both apps report the search
circle's full 62 pt frame, and the operator's phone screenshots show the same offset.

### Done (2026-12-13, Simulator; the frames from `CompareWithPhotosTests`)

- **D1** The bar reaches 15 pt into the home indicator's area (`GlassTabBar.bottomPadding`; 4 pt above the edge
  on an iPhone without one), and the tabs' content clearance follows it. Search circle: Photos 319,791, ours now
  320,791 (was 320,772).
- **D2** Header: `[filter icon]` `[Select]` at Photos' places (ours 254,66 and 306,66 against 250 and 307 on the
  screenshot), 16 pt margins as Photos. The filter button still opens our view options (zoom, settings).
- **D3** Select mode:
  - The header is `[filter] [… ] [✕]` (ours 238, 290, 342; Photos 236, 288, 346), and the dates stay under the
    title.
  - **Found on the way:** K8 had no select-mode actions at all. The old `SelectionMenuButton` lived only in the
    replaced `LibraryView`, and the "…" showed the zoom menu. It is back as Photos' "…": Copy · Hide, Favorite,
    Add to Album.
  - **Fixed on the way:** phone-only photos are in the grid's cells, so a selection's photos include them. This
    corrects yesterday's "known limit", which said the "…" sees cloud photos only. The menu now gives phone
    photos PhotoKit's Favorite and Hide. Copy and Add to Album take the cloud's photos only, so no phone id
    reaches the server.
  - Checked: with the phone-only test image selected, the menu shows Hide and Favorite only.
  - Not yet: Photos' "Show Selected (N)" button (it shows only the selection). Ours keeps "N Photos Selected".
- **D4** Hold menu in Photos' order: Copy · Hide; Share, Favorite; Add to Album; Delete. Phone-only photos: Hide;
  Share, Favorite; Delete. Not yet: Duplicate (no copy action in the cloud), Adjust Info (no date or place sheets).
- **D10** The subtitle in the label colour.
- **Slip, Simulator only:** my capture of Photos' select menu tapped Photos' own "Hide" by accident. A tap meant
  to close the menu did not close it, and the next tap landed on the menu. Photos asked, and the next tap
  dismissed the question; nothing was hidden. Since then the checks close menus low on the screen, away from
them, and the walk on our app (live account) opens the held photo from its preview instead of closing the menu.
- **D5** The viewer's back and "…" at Photos' places (16,62 and 342,62; were 20,66 and 338,66). The bottom row's
  centres already matched (52, 822 in both).
- **D7** Collections and Search put the large title on the buttons' line (`toolbarTitleDisplayMode(.inlineLarge)`),
  as Photos. Not yet: Photos' search field has a mic and a ✕, and the placeholder "Search your library…".

### D8, measured (2026-12-13): bigger than proposed, so it is planned here before it is built

Captured on the Simulator with 300 plain test images dated 2019–2021 (added there only; its backup is off):
- **At the newest end:** Photos' normal tabs.
- **Scrolling toward older photos** folds the bar into `[Library ○]` `[Years · Months · All]` `[Search ○]`.
  Each is 48 pt tall at y 798; the segments are 74 pt, the current one on a platter. Scrolling back toward newer
  photos leaves it folded.
- **Years and Months are not grid levels.** They are views of large cards, one per year or month: Months shows
  the month's name above its card with a day count. The dense grid with year pills (the operator's screenshots)
  belongs to All.
- **What we have:**
  - the old `YearsList`, `MonthsList` and `YearCard`, but only in the replaced `LibraryView`, and they read the
    cloud's month buckets;
  - on the operator's phone that would leave out the 5,771 phone-only photos.
- **Proposal:**
  1. The folding bar and picker, built on `GlassTabBar`, folded by the library's scroll position.
  2. Years and Months card views built from the K8 library (both sources, the phone preferred), styled as Photos'
     cards. Tapping a card goes to that place in All.
  3. Then D6 (the info panel).

### D8 built (2026-12-13, the operator: "Continue")

- **The bar** (`GlassTabBar`):
  - Away from the grid's newest end, and always on Years and Months, it folds into `[Library ○]`
    `[Years · Months · All]` `[Search ○]`. Measured: 28,798 48×48; segments 72×48 from x 92; Search 326,798.
    Photos: 28,798; 74×48 from 90; 326,798.
  - It stays folded when scrolling toward newer photos, and unfolds at the newest end, as Photos does.
  - The circle unfolds the tabs, which fold again after 6 s (the old `tabsExpanded`).
  - The picker is the old `ScaleSwitcher`, reused.
- **Years and Months** (`ScalePage`):
  - A card per year or month, the newest at the bottom, built from the grid's own list (cloud and phone-only
    photos). Each card shows the group's newest picture.
  - A year opens Months at that year; a month opens All at its first photo (`app.reveal`). The grid keeps its
    place underneath.
- **Checked on the Simulator:** `testOurScrollBar` against `testPhotosScrollBar`, `testPhonePhotoActions`, and 36
  unit tests.
- **Made safe on the way:** the D50 check taps "Library" to reach the newest photo. With the bar folded, that
  first tap only unfolds it, so the check could have favourited an older photo, possibly a cloud photo on the
  live account. It now reaches the newest end in two taps, and stops if the menu is a cloud photo's (Copy is
  shown).
- **Not yet:** the number on Photos' month cards (its meaning is unclear); a card's picture comes from the cloud
  when the photo is on both (the grid prefers the phone).

### D6 built (2026-12-13): the info panel as Photos' (R10: the panel only; the cloud's metadata is checked below)

- **The cards:**
  - the date as Photos writes it ("Monday • 7 Dec 2026 • 18:22") and the file name;
  - the camera with a format badge (JPEG, HEIC, MOV); the lens; "10 MP • 2748 × 3664 • 2.2 MB"; the
    ISO · mm · ev · ƒ · s row, with dashes where a value is missing;
  - a map with a pin and the place, when the photo has coordinates.
  The panel scrolls when its cards are taller than it.
- **Where the facts come from:**
  - cloud photos: the cloud's own record of the photo (`GET /assets/{id}`: file name, mime type, size, width and
    height, make, model, lens, ƒ, focal length, ISO, exposure time, coordinates, city and country);
  - phone-only photos: PhotoKit (file name, format, size, pixels, coordinates) and, when the file is on the
    phone, its header (camera, lens, exposure). Nothing is downloaded from iCloud for the panel.
- **Fixed on the way:** the panel showed the grid item's made-up size ("1 MP • 750 × 1000"; the grid keeps only
  a photo's proportions). It now waits for the real pixels and shows nothing until they come.
- **Checked:** the panel on the Simulator (a cloud photo); `DetailsTests` (camera naming, shutter text); 37 unit
  tests. On the operator's phone.
- **Not yet:**
  - the caption, keywords and "Adjust", which need editing;
  - the place name for a phone-only photo (it would need Apple's reverse geocoder; the map shows the place);
  - video details (frame rate, codec).
- **Fixed before the operator used it (advisor and security review, 2026-12-13):**
  - PhotoKit calls the content-editing handler "on an arbitrary serial queue" (its header). Written in
    main-actor code, it would have trapped like the backup (`44c592e`); it is `@Sendable` now.
  - The private file-size key is read only where it exists.
  - A shutter value of 0, a negative one, infinity or NaN (a file can say anything) divided by zero. It shows a
    dash now, with `DetailsTests` cases.
  - Invalid coordinates made MapKit trap; such a place now hides the map.
  - The map view is made the first time a photo has a place, not with every viewer.
  - Checked: `testPhonePhotoInfo` opens the phone-only test image's panel (PNG badge, 2400 × 1800, 104 KB).

### R10: what the cloud holds (checked 2026-12-13)

- **Method:** one count on the Simulator, which signs in to the same account as the phone (460 cloud photos
  against the phone's 458). For the 40 newest cloud photos it fetched each record and counted which facts it
  holds, never a value: about 40 requests and ~100 database rows, once (the live-account rule).
- **Result:** camera 19, lens 16, ISO 16, location 20, file size 40, **place name 0**.
  - About half have camera and location data. The library is full of screenshots and saved images, which have
    none, so this does not point to the upload losing data.
  - The v2 backup sends the camera, lens and exposure (`ImageEngine.capture`) and PhotoKit's coordinates
    (`BackupEngine`, into the core's `latitude` and `longitude`).
  - Corrected: I first told the operator that the location was not sent. My search had stopped before the line
    that sends it.
- **Gap: no place names.** The cloud keeps coordinates but never turns them into a city. The panel shows the
  map and pin without a name. Either the worker does it at upload (Linux's lane), or the app asks Apple's
  reverse geocoder when the panel opens, as Photos does. This is for the operator to choose.
- **Fixed on the way:** the backup computed its shutter text the same way the panel had. An exposure time of
  1e-300 s in a file would have overflowed `Int` and trapped the backup; it now uses the panel's checked
  `shutter`.
- **Place names built (D51, operator 2026-12-13: "1."):** when the panel opens on a photo with coordinates and no
  place name, it asks Apple's reverse geocoder (`MKReverseGeocodingRequest`, "city, country") and cancels the
  request when the photo changes. Checked: `testPhonePhotoInfo` with a phone-only test image located at the
  Eiffel Tower (added on the Simulator only) shows "Paris, France". The panel also scrolls its last card clear of
  the bottom bar now.

### D8: the bar's fold animated (the operator, 2026-12-13: "work on the animations for the photos navigator bar too it looks unfinished")

- **Method:** both apps recorded on the Simulator while a check folds and unfolds the bar (`testPhotosFold`,
  `testOurFold`, `simctl io recordVideo`), and the bottom bar drawn frame by frame (`strips.swift`, scratchpad).
- **Photos (~0.3 s):** the tabs capsule shrinks to the left into the Library circle and its labels fade; the
  search circle shrinks from 62 to 48 pt at the same time; "Years Months All" fades in where it will sit, its
  capsule forming; the platter settles under All.
- **Ours, first:** the whole bar melted into one wide blurred blob with no icons or words for ~0.2 s, then the
  folded bar popped in.
- **What did not work, in order** (each recorded):
  1. Animating the change from the grid: SwiftUI applied it outside the transaction, so it stayed instant.
  2. A smaller merge distance with the picker's glass materialising: the tabs then vanished in one frame.
  3. The bar animating its own `folded`: the glass views were swapped rather than morphed.
  4. A travelling icon (`matchedGeometryEffect`): instant, then stuck half-folded.
  5. The picker fading with its glass: glass ignores opacity, and it showed over the unfolded tabs.
  6. Inserting the picker's glass mid-fold: the tabs' capsule held, then snapped.
- **What works now (`GlassTabBar`):**
  - One glass capsule for the tabs, kept in both states, whose frame animates 200×62 → 48×48. Its contents
    crossfade: the tabs leave in 0.12 s, then the circle's icon comes in.
  - The search circle animates 62 → 48.
  - The picker always sits where it will be (an overlay between the circle and search). Its glass is switched on
    when folded, and its words fade in just after.
  - The bar animates its own fold (`.animation(.smooth(duration: 0.3), value: folded)`). The glass container's
    merge distance is 6 pt, below the bar's gaps.
- **Checked:** the capsule now shrinks into the circle; `testOurScrollBar`, `testPhonePhotoActions` and
  `testPhonePhotoInfo` pass.
- **Not checked:** the timing of the picker's words is uncertain on the Simulator. Its main thread was busy
  loading the grid while it recorded, and the words came ~0.8 s late with a 0.2 s delay set. The operator's phone
  decides.

## The Phosphor look (D53, the operator 2026-12-13: "2") — proposal, waiting for the operator

D53 keeps the App Store possible: Photos' feel, Phosphor's look. What is recognisably Photos' own becomes ours.

| # | What | Proposal |
|---|---|---|
| P1 | The brand colour | **Phosphor green** from the logo: #00A87B in light mode (deepened for contrast where it is text), #4CD9AC in dark mode, instead of the system blue. It covers the selected tab, buttons, links, check marks, the selection ring and the backup line. The logo's blue wave stays the logo's. |
| P2 | The wordmark | the logo mark beside "Library", small, and on the account button in Collections |
| P3 | The level switcher | keep Years · Months · All (plain words), but in our design: the selected segment in Phosphor green, and our own folding (for example the switcher rising out of the search circle rather than the tabs). Options to show the operator before building. |
| P4 | Collections | lead with a **Phosphor card**: the account, the encrypted storage used, and the backup state (Photos has nothing like it). Our names: "Pinned" → "Shortcuts"; our order. |
| P5 | Standard parts | the tab bar, header buttons, menus and viewer stay as iOS 26 places them (D53: the system's components in the system's places) |
| P6 | Before a submission | a check against D28 and Guidelines 4.1(a) and 5.2.5, with screenshots side by side |

The logo's colours (sampled 2026-12-13): mint #4CD9AC, a deeper #00A87B, light layers #D7F9EC–#EAFDF6, and the blue
wave.

