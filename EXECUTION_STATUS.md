# Execution status

> **The self-host installer is PAUSED — since 2026-09-30, by the operator.**
> Do not resume it unless the operator asks. Current work is fixing bugs in the
> live product. Everything needed to pick self-hosting back up is in
> [Paused 2026-09-30 — how to resume](#paused-2026-09-30--how-to-resume).

**Read this first after any context reset.** For self-host work, then
`docs/plan/PRODUCT_SPEC.md` (what we are building), `docs/plan/BUILD_ORDER.md`
(the parts and their wiring order — this is what to work from),
`docs/plan/MASTER_PLAN.md`, then `git log --oneline`.

> **Two different things share the brand.** The **installer** is what this plan
> builds — an interactive setup script, run once. The **DaemonClient CLI** is a
> separate product for automating Drive from a terminal; it is parked in the
> private ops repo and comes back later.

| | |
|---|---|
| **Date** | 2026-10-05 |
| **Phase** | **Self-host installer PAUSED.** Shipped before the pause: P11, P8, P6, P0, P1/P2/P4, P5, P9, P10; Phase 0 done. |
| **Just finished** | 2026-10-12: Photos media scheduler (PR #3, on the priority model the mobile apps use — `apps/photos-web/web/src/service-worker/media-scheduler.ts`), with three rounds of review fixes, deployed and measured in a real browser on a real library: grid fill after a fling 8–25% faster than before, the opened photo ahead of the grid. Before that (2026-10-06): per-user worker release `9e7badce0e86` to every worker, and the scheduled fleet update. |
| **Live on the web** | 2026-12-03: `daemonclient-deployment` version `46f0ebf2` (previous `18967be4`) from `main` `ea2cce1`: worker releases **R9 + R10** together (bundle `491f24e42d94`), one worker per 10-minute run: `/api/v2/changes` (the native apps' sync on a change log filled by triggers, created on first use), `/api/v2/library`, `POST /api/v2/assets` (bulk create with thumbnail packs), packs, capabilities; the v2 fields in the manifests; `+ownerId`/`+isTrashed` read fixes (80 ids read 160 rows instead of the whole library; the timeline listing half; the checksum lookup 137 instead of 2,734 per 10); v1 byte-rewriting routes refuse v2 photos; a delete shreds a v2 photo's key. Gates: two reviews each, Gate 2 on a real D1 (R9, then the same worker upgraded to R10). 2026-11-30: `daemonclient-deployment` version `18967be4` (previous `8e1c9f6e`) from `main` `120c3b3`: worker release R8 (`4c93e13ccdab`) for the core's K2: `POST /api/assets/dc-manifests {ids}` (up to 500 manifests in one call, the single route's shape plus `id`; deleted, unknown or another owner's ids in `missing`), and `/proxy` forwards `Range` on Telegram file downloads (206 passes back). The Trash is folded into contract v2 (operator, 2026-11-30). 2026-11-28 (later): `daemonclient-deployment` version `8e1c9f6e` (previous `17033f8f`) from `main` `2e2a7cc`: worker release R7 (`08cf20ead5fe`), the fixes the iPhone app needed: `durationMs` beside `duration` (two-digit-hour text, which also fixes 0:00 video lengths on the website); both month routes honour `visibility` as Immich does (named view only; none = timeline + archive; locked and hidden only when asked); uploads keep `visibility`; PUT takes `dateTimeOriginal` (time zone kept, `localDateTime`/`timeZone`/`localOffsetHours` reported) and `visibility`; album sort order saved; `/api/search/metadata` understands Immich v3.2 `{filter, size, orderBy, cursor}`. 2026-11-28: Firebase Hosting `docs` version `ab61bcb48a601583` (previous `7babe13bf7b05c2d`) from `main` `f3dbdf8`: breadcrumb links without underline. 2026-11-28: `daemonclient-deployment` version `17033f8f` (previous `e00d4c16`) from `main` `59307d4`: worker release R6 (`961336619753`) to every worker that can update, one per 10-minute run: search leaves out deleted photos (real `isTrashed`, `withDeleted` honoured); the deployment service records the worker's owner (`owner_uid`) at setup and on every update, so an app signing in straight to the worker with a Firebase ID token works on a new account. 2026-11-21: Firebase Hosting `docs` version `7babe13bf7b05c2d` (previous `6bf5ea28279f383b`) from branch `docs-site` `05aaf65`: docs.daemonclient.uz rebuilt as a Vite + React site laid out like core.telegram.org (pages prerendered, strict content policy, clean URLs), text rewritten in plain language and fact-checked against the code; checked live (all pages 200, 404 and redirects correct, headers present, no console errors). 2026-11-20 (later), the first deploys from the regrouped paths: `daemonclient-deployment` version `e00d4c16` (previous `88544f81`) from `main` `3b9ee68`: worker release R4 (`eda544eb01af`, the HEIC processor removed) to every worker that can update; Firebase Hosting `photos` `2cddaf0b6ad13998` (previous `fbd84e865bc5703b`) without the Automate dialog, and `accounts` `0c522be2c1ec60cc` (previous `65b85276c6ec5cb0`) without the processor setup step. Anyone with their own processor keeps it running until every cloud has updated. Earlier 2026-11-20: `daemonclient-deployment` version `88544f81` (previous `006e9e04`) from `main` `faa8134`: worker release R3 (`4d636f7c2d20`, the delete fix) to every worker, one per 10-minute run: deletes go to Telegram in batches of 100 (deleteMessages), a photo's parts are forgotten only once Telegram confirms, a deleted photo is never served or restored, and old tombstones expire again. 2026-11-18: `daemonclient-deployment` version `006e9e04` (previous `b1bf0fce`) from `main` `d4cc468`: worker release R2 (`ffbe63b44e9a`: the phone's preview, EXIF and playback copy on a client upload) to every worker, one per 10-minute run; Cloudflare's reason is logged when a renewal fails and a refused account is marked for a reconnect; one update at a time spends a worker's refresh token. Firebase Hosting `accounts` version `65b85276c6ec5cb0` (previous `5afc339c91325860`) from the same commit: the dashboard asks a marked account to reconnect Cloudflare, shown after signing in with the form. 2026-11-15: `daemonclient-deployment` version `b1bf0fce` (previous `abc2d3d5`, before that `d34f3b97`) releases worker W1 (`a7656240c9ad`) to every worker, one per 10-minute run; on `main` since merge `4ba30e4`. Firebase Hosting `drive` version `be57d21e38aaf46f` (previous `039836ec32ca364d`) from `main` `74199f8`: "not set up" is re-checked once with a fresh shared session. Checked live on a new account: sign-in through the portal, upload and byte-identical download, W1 Trash/restore/delete-forever on its real database. 2026-11-14: Firebase Hosting `accounts` version `5afc339c91325860` (previous `e3672116a7ed1618`) from `main` `9689705`: a new account's worker is contacted only once public DNS has its address. 2026-11-10: Firebase Hosting `accounts` (version `e3672116a7ed1618`, previous `4d08d3b056133e97`) and `drive` (version `039836ec32ca364d`, previous `8e2dfef1702f345f`) from `main` `ebcc314`: Drive signs in through the accounts portal, sign-out through the portal. `daemonclient-deployment` version `abc2d3d5` from `feat/drive-w1` `862bcb5` with worker release W1 (`a7656240c9ad`) limited to the test account; previous `d34f3b97`. 2026-10-12: Firebase Hosting `photos` from `main` `aea5b2d` (the media scheduler). 2026-10-06: `daemonclient-deployment` (version d34f3b97, from `main` `289eb0e`) with the fleet update on a 10-minute schedule; per-user worker bundle `9e7badce0e86`; central `immich-api` (version 11fb5586) from `7445da4`. 2026-10-05: auth hub `daemonclient-auth` (version fb3b7c32), Hosting `accounts`, Firestore rules — from `9b498b4`. Each checked live. Update this row on every deploy. |
| **Working on now** | **2026-12-19 (Mac): `ios/k8-rewrite` pushed to the public repo after the operator's review** (317 commits, 26 Nov – 19 Dec; scanned: no secrets, no personal data, no unfixed weakness; two plan sentences that stated a private I0b finding about HomeRoll reworded in `e63f1fd1` — their old wording stays in two commits' history, no more than `main` already says). **2026-12-19 (Mac): the operator's switch-while-scrolling bug fixed** (`54527ae1`: a List dropped the page's scroll asked for in the switch's own update; on the phone). **Slower phones** (operator's question): floor iPhone 11/SE 2; a Low Power Mode proxy run on the operator's phone still ran at 120 Hz (not a slow-phone measure): scrolls 0 ms/s, switches 13–53 ms/s, the 15→5 zoom 518 ms/s — first to optimise; a real older iPhone needed (P3 plan, last section). **2026-12-18 later (Mac): Years · Months · All zoom into each other as Photos does** (`cb5c4148`, plan `docs/mobile/plans/2026-12-18-level-transitions.md`): Photos recorded and read frame by frame; ours built to match (a card's photo flies into its tile or its year's/month's card, 0.4 s), on the operator's phone; Simulator cost one dropped frame on most switches, to measure on the phone. Also "Today/Yesterday" titles (`5faafc53`). Gate 3 done (no HIGH; MEDIUMs fixed in `8fb38a82`: east-of-UTC months, overlapping switches, Reduce Motion, the photo shown twice); acceptance stated plainly in the plan (stutter on the Simulator not met: one dropped frame on most switches; phone to measure). Signing renewed (the operator signed Xcode in again): the app runs until 2026-12-24 20:13 UTC. **2026-12-18 (Mac): Live Photos as Photos plays them** (`a78dedd9`, `81fa39e3`; plan `docs/mobile/plans/2026-12-17-live-photos-like-photos.md`): Photos measured frame by frame on the Simulator with a synthetic Live Photo (hold grows 7.5 %, the arrival hint is the 0.45 s before the still and starts while sliding in, nothing on a bounce, no hint with Reduce Motion) and ours built to match; the operator's "zoom out and in" traced to an animated gravity change (unproven on the phone). Gate 3 twice more (`9aa29157`, `b1adf82c`, `81fa39e3`): no HIGH left. Waiting on the operator: the phone (unavailable for the install) and the LIVE menu choice (Loop/Bounce/Off). **2026-12-17 night (Mac): the operator's reports fixed and Gate 3 run again** (`1b890d04`, `9aa29157`, on the phone): a 16:9 Live Photo played its uncropped 4:3 clip (now the edited clip, filling the frame); Gate 3 (two reviews) found a HIGH (a shifted library could write another photo's square under a photo's id) and MEDIUMs (grey cells for the session, a refused session wiping less than sign-out, the fill rerunning after a stop): all fixed (plan). The operator's "All lags ~30 fps on local photos" is not on our main thread (0 ms/s, 8 ms frames on the phone in the test); next is their own scroll in the log. The cloud shows the uncropped original of a cropped photo: open. **2026-12-17 evening (Mac): P3 on the phone, measured by the app itself (Takt, GPU, waits, Haupt max).** The operator: "the app overall looks good for now". Fixed today on evidence from the phone (profiles, the app's log, the operator's recording): copies never block a frame; tiles show squares at 5/3/1 columns; the phone's photos show at launch before any network; the core's cache is measured off the main thread (launch freeze); Years and Months are kept pages (switches only fade); the fill saves off the main thread. Left (measured, in the plan): 5-column tile squares read on the main thread, the bar switch's SwiftUI work, the zoom at the newest end, Photos-like zoom transitions. Gate 3 on `3eafae15..e7934793` running. Signing ends 2026-12-21. **2026-12-17 04:45 (Mac): P3 on the phone (`d3311927`): the packs fill (`leer` 17–244, was 11,308) and nothing freezes, but stutter is still 0–67 ms/s by gesture (years 51–67 at worst, a zoom out of 5 columns 110): not yet better than the old build. Next: a CPU profile on the phone (it was locked; the Simulator's profiler failed), then the fix (suspects in the plan).** **2026-12-17 (Mac): P3 reviewed and fixed, on the operator's phone** (`3eafae15`): Gate 3 on tasks 4–5 found a HIGH (a nightly repack could drop squares of photos not in the grid it read: an album, a search, unloaded months) and MEDIUMs; all fixed (see the plan). Simulator, 40,000 photos: scrolls 0–11, zooms 0–14 ms/s, `leer 0`. The phone's log 14–16 Dec (old build): the backup works with the app open (1–3 MB/s), night runs upload nothing (P4), a background launch froze 3–5 s (P4). Next: the operator's phone numbers with the GPU grid.** **2026-12-14 later (Mac): P3 built (tasks 1–5): the grid on the GPU from the phone's packs** (`802c928c`..`af0ba865`, `ios/k8-rewrite`, local). One Metal layer draws every level from 64 px raw squares; the CPU mosaics and the hold are gone; the packs fill while idle and at night and are repacked nightly; the log has a new number per gesture, `leer` (cells drawn without their square). Gate 3 on tasks 1–3: 2 HIGH + MEDIUMs fixed (`af0ba865`, also `455c16f5`: a malformed ThumbHash crashed the app). Simulator, 40,000 photos: scrolls 0–4 ms/s, zooms 11–22 ms/s, `leer 0`. Task 6 (cloud micros) deferred to B3 with evidence. Gate 3 on tasks 4–5 running; the phone install waits for the phone to be unlocked. ** **2026-12-14 (Mac): P3 planned: the grid on the GPU, drawn from packs on the phone** (the operator approved: *"yes approve the gpu plan, plan it with packs"*; `docs/mobile/plans/2026-12-14-gpu-grid-and-packs.md`, 6 tasks, Gate 3 per task). One Metal layer draws every level from 64 px squares; the CPU mosaics and the hold go; the packs fill on demand, while idle and at night, and are repacked in timeline order at night; cloud-only photos read micros from the cloud packs. Corrected: ~8,000 squares are in GPU memory (128 MiB), the rest on disk (16 KiB a photo). Also on the phone 2026-12-13: `b4c79285` (blocks draw only the squares that changed; the 15→5 zoom 12 ms/s on the Simulator). The app expired on the phone (free team, 7 days) and Xcode had lost the Apple ID; the operator signed in again. Gate 3 for `37ceb2b6` + `b4c79285` still to run.** **2026-12-13 night (Mac): Gate 3 round 2 on the fixes (no HIGH; 2 MEDIUM fixed in `b697310c`: the night task stops its tidy-up at iOS's deadline and completes once; the undrawn-block grey only until drawn). P2 step 1: the 15→5 zoom profiled (74 % of a 330 ms hang was blur placeholders decoded per tile on the main thread) and fixed (`37ceb2b6`): 104–287 → 24–25 ms/s on the Simulator. All on the operator's phone. Disk: 7 GB freed (core debug build, two unused Rust versions, package caches); the Flutter SDK (3.8 GB) waits for the operator.** **2026-12-13 late (Mac): Gate 3 run on the day's work (two reviews: 1 HIGH, 4 MEDIUM, all fixed in `8530de6b`, LOWs tracked in the plan); a second review round running on the fixes. The operator's asks done: the screen stays on while a backup uploads, no Dynamic Island progress, the run's library walk off the main thread (`52579ebe`). Research for P4 committed (`docs/research/2026-12-13-background-backup-ios.md`, questions for the operator in §8). On the phone: up to `76b0ea8b` plus `52579ebe`; `8530de6b` waits for the phone. Phone numbers with the meter: scroll 0–3 ms/s, zoom 3↔5 0–12 ms/s. Next: the 15→5 zoom stutter (Simulator 104–197 ms/s, older than today), P2.** **2026-12-13 evening (Mac): the operator: "smooth at 40k photos", backup stalls. Plan `docs/mobile/plans/2026-12-13-smooth-grid-and-backup.md`. Done: zoom flash causes found and partly fixed (year/month levels use the small copies kept on the phone, `bd5acb61`; the leaving level held until drawn); the grid measures its late frames again and pauses background work while the finger moves (`49ce1a86`); a 40,000-photo stutter check whose A/B showed the day's grid changes did not slow the grid: the phone's sloppiness came from the backup running beside it (main-thread freezes 0.1–2.6 s); the backup never stops to search the chat for lost sends' copies (it stalled 5–30 min; a tidy-up after the run and at night, `67228944`); "0 KB" (`76b0ea8b`). The last two wait for the phone (unreachable). Next: the backup's main-thread work, neighbour levels drawn ahead, packs (Photos' thumbnail tables) and the nightly tidy job; then the backup and settings study (B).** **2026-12-12 (Mac): K8 — the grid engine plan approved (`docs/mobile/plans/K8-grid-engine.md`); steps 1–2 built: the opened photo never waits behind the grid, the year and month levels drawn as mosaics. D50 (operator): delete removes a photo from both the phone and the cloud; phone photos can be selected, held, shared, favourited, hidden. Fixed: the backup crashed the app on its first photo (my slip, `44c592e`). All on the operator's phone, waiting for the operator's check. 2026-12-13: D50 checked on the Simulator (hold menu, Favorite through PhotoKit, Select), the mosaics checked at 33 and 15 columns, and a crash of the same class as the backup's fixed before the operator used it (`PhoneActions`, see the K8 grid engine plan).** **2026-12-13 later: black mosaic blocks while scrolling fixed (2a); the app compared with Apple's Photos screen by screen on the Simulator (`CompareWithPhotosTests`, K8-bugs.md D1–D10) and D1–D8 and D10 built: the tab bar's place, the header, select mode (its actions were missing in K8), the hold menu, the viewer's buttons, the Collections and Search titles, the bar folding into Years · Months · All with Years and Months pages, and the info panel (file, camera, exposure, map). On the operator's phone.** Asked of Linux: bring the worker's Trash (D30) forward, as cloud deletes are permanent until it exists. **2026-12-08 (Mac): K8 bug hunt, approved and under way** (`docs/mobile/plans/K8-bugs.md`). Fixed and confirmed on the operator's phone: the viewer stopping between photos (C1, `2bcd251`), originals loading and swapping in quietly, the phone photos' fade-in. In the code, waiting for checks: phone photos from the phone with a cloud fallback for iCloud-only ones, the old app's loader and original timing, the backup's cancellable iCloud downloads. Next: old and long videos, landscape closing the viewer, filmstrip haptics, the year level. **2026-12-07 (Mac): K8 bug hunt on the operator's iPhone — plan written, waiting for the operator's approval before more code** (`docs/mobile/plans/K8-bugs.md`). It covers the operator's 14 reports (R1–R14) and the phone walks' 11 findings (W1–W11). The worst so far: opening a video freezes the app for up to 6 s (W11), freezes of up to 5.7 s after a backup batch lands, and the backup stalling. Some code was drafted before the operator said "plan first"; it is uncommitted, listed in the plan, and not counted as done. **2026-12-07 (Mac): K8 — engine phase C (newest first, size-capped, pipelined, live byte progress from the core, iOS 26 continued processing), a Photos-like video player and Live Photos, the native scroll edge, the tab lens, the original's loader; research on Ente's ML and apps' settings** (`ios/k8-rewrite`, local; see the K8 plan). The phone install of the new engine waits for the phone (unavailable). **2026-12-07 (Mac): K8 — Gate 3 round 2 done and fixed** (`b4ab27e`; security 1 HIGH, spec 2 HIGH, all fixed; a few LOWs accepted and tracked; see the K8 plan). Also: Russian for the new screens, D49's overall progress card, D44 measured. Open: the launch hang (0.3–2 s, older than K8) for the phone, operator questions. **2026-12-07 (Mac): K8 Phase A — first Gate 3 round's findings fixed, a second round running** (branch `ios/k8-rewrite`, local): two reviews (security 1 HIGH, spec 3 HIGH; fixed, two partly — see the K8 plan — D48 now fails closed, months oldest first, a ~6 s re-sync loop from stale marks ended), plus Collections, Settings (D46 bar), the viewer's actions, D44 originals, the long-press menu. 32 app + 28 package tests; Gate 2 on the Simulator. Open: Russian strings, the device feel after D42, operator questions in the K8 plan. **2026-12-07 (Mac): K8 — the iPhone app rewrite (operator) started** on `ios/k8-rewrite` (plan `docs/mobile/plans/K8-app-rewrite.md`, SPEC D47–D49): the library on FluidMechanics (vendored, zoom fixed per the operator), every phone photo merged in with backup marks (D48), the backup line (D49), our glass tab bar (tabs left, search right), search, a dark header, videos in Apple's native player inside the viewer. Simulator only while D42 runs on the phone. **2026-12-07 (Mac): D42 under way** — the TEST account wiped (2,129 items, 0 left after a sync); D44 decided (2,048 px previews); the first-tile warm-up built; v2 now keeps "Wi-Fi only" and logs each batch's measurements. The operator's iPhone has the build; the upload starts when the operator switches v2 backup on, on Wi-Fi. K0–K5 done; next after D42: K6 (overnight engine), K8 with the operator's iOS app rewrite (repos to be named by the operator). **2026-12-06: pack reading passed Gate 3** (two reviews, no HIGH; the MEDIUMs fixed: a replaced master no longer disables packs, D36 for kept thumbnails, no full rescan per miss). Opening speed measured (K5 plan): v2 video plays in 0.13–3.5 s and seeks in 0.11 s (v1 from the worker: 3–5 s, seek 1–1.4 s); a v2 photo opened again is instant. A real 131 MB 1080p video was backed up in v2 (79 s). Next: D44 on the iPhone, then D42 (operator confirms). **2026-12-06: v2 thumbnails now come from packs** (operator chose this before D42): built (`a107867`), tested, checked on the Simulator (18 KB 270×360 instead of 2 MB previews); Gate 3 (two reviews) next, then D44 on the iPhone, then D42. **2026-12-06: K5b Gate 2 on the Simulator, against the test account (operator approved)** — 4 photos and a video backed up in v2 and read back through the v2 reader; the test account's library master now exists (`12f2150097507f11`). Found and fixed: videos failed (temp file without extension, `-11828`); the v2 switch is now strict (never a silent v1 run). Found, open: the core never reads packs, so v2 grid thumbnails are the 2 MB previews; before D42 (~10k photos) the operator decides whether pack reading comes first. A test now guards the FFI runtime trap. **2026-12-05: K5b Gate 3 done** — both reviews' findings fixed (correctness: a sealing outliving its call, test 1c deletes, the sweep's window and cost; plus a finished batch's answer kept so a cut-off call never re-sends). 313 core tests + all simulations pass; the batch simulation reads every created photo back in every seed. Next, with the operator: the D44 preview measurement on the iPhone, a small live Gate 2 (a few photos into the test account, which also creates its library master), then D42 (confirm before the wipe). **2026-12-05 (earlier): K5b built through the app, Gate 3 under way.** Core: the batch pipeline runs as one task on the core's runtime (the FFI trap found and fixed), the security review's HIGH and MEDIUMs fixed (master pin on every path; unclear answers delete nothing; crash-safe sweeps; best-effort clean-up; the pack index hashes sealed bytes, vectors rewritten before shipping), the simulation cuts calls off at random points. ThumbHash in the core (byte-identical to the reference). iPhone: image engine and a v2 backup path, behind a switch off by default; a D44 measuring row. The correctness review is running on the fixed code. Disk filled (27 GB of build output), cleared with the operator's OK. Next: its findings, Gate 2 on the Simulator, the D44 measurement on the phone, then D42 (confirm before the wipe). **2026-12-04: K5b started on `core/k5b-uploads`** (on K5a, PR #20 open, CI green): K5b.1 the thumbnail pack format, byte for byte, frozen by `compat/pack-vectors.json` (fuzzed clean); K5b.2 the master over `/api/v2/library` (created only by set-if-empty, pinned in the index; an upload refuses a replaced master); live test 6 on the test chat (a failing album is all or nothing; a send whose answer is lost is carried out, so the journal sweeps such messages; clean-up verified); K5b.3 the batch pipeline designed. Next: the pipeline's code on dc-sim first. Linux asked for a D1 daily-limit code (R11). **Earlier 2026-12-04: K5a Gate 3 done** (`5c8e0de`, records `711e4f8`): two reviews (2 HIGH, 7 MEDIUM, all fixed): purges now queued in the index with each removal and drained after every sync, finished or not; a feed page is at most 2 MiB and 2,000 items a list, read item by item (one page could take 1.3 GB); an old worker's `{}` no longer empties the library; a failed capabilities read is never cached and a phone on the feed stays on it; months count only `timeline` rows; schema 3. Two new simulation checks fail on the old code. Gate 2 on the Simulator (real test account): schema 3 in place, 2,122 shown as before, ~2 D1 rows. CONTRACT_V2 §9.8 amended for Linux (empty `hasMore` pages with a moved cursor are fine). Next: push, the K5a PR, then K5b. **Earlier 2026-12-04: K5a built on `core/k5-uploads`: the phone syncs from Linux's change feed (R9).**
- **Gate 2 on the real test account:** the first feed sync read ~3,600 D1 rows; an idle launch reads ~2 rows instead of ~5,200 with K2's months. The same 2,122 photos are shown, and albums now arrive too.
- **The simulation runs Linux's real feed SQL** and found one bug (fixed).
- **Gate 3 reviews are running;** K5b (uploads in v2) is next.
- **Open for the operator:** the daily backup cap (QUESTIONS).

**2026-12-02 night (Mac): K4 done (Gates 1–3), pushed as PR #19. K5 waits for Linux's v2 routes (operator: "we will continue after Linux's work").** Gate 3: two reviews, nothing HIGH; the MEDIUMs are fixed (a bounded fetch-ahead, v2 video routing, no repeated KDF, the Keychain master gone on reinstall, deleted previews never rewritten).
- **Ranged reads from Telegram.**
- **File paths fetched ahead:** the next cold screen goes from ~1.67 s to ~0.88 s on the real test account.
- **v2 reads** (previews, 1 MiB chunks, a video's start and `moov` at once).
- **The core decides video routing:** v2 videos play from the core, v1 from the worker for good.
- **The master is kept in the Keychain:** one tagged slot, erased on every sign-out.
- **Reader version 2.**
- **Mac Gate 2:** AVPlayer opened a real 54 MB video sealed as v2 in 4.5 s on a slow network, where v1 through the core timed out; the served bytes were identical.
- **Decisions D42 (the test library) and D43 (phone caches)** are recorded.

**2026-12-02 evening (Mac): K3 built, Gates 1–3 done (branch `core/k3-keys`).**
- **The v2 container** (`v2.rs`: 64 KiB checked blocks, keys bound to the photo and its place, a commitment checked first) and **the keys** (`keys.rs`: a random key per photo wrapped by a random master; the master created only by set-if-empty, never twice).
- **Gate 2:** a live 40 MB round trip on the test chat; Safari on the Mac and iOS Safari read the committed vectors with WebCrypto at 23–29 µs a block, so 64 KiB holds.
- **Gate 3:** two reviews plus fuzzing. One HIGH fixed: a password change could have dropped the v1 key. One overflow fixed; fuzzing found it as well.
- **D41 (operator):** the master key is wrapped by the library password as today; a private-password library comes later, opt-in.
- **Operator's ask:** keep phones cool. The iOS phase works on energy (K3 plan, "Heat and battery").
- **Next:** K4 (reads on v2, video in the core).

**2026-12-02 later (Mac): K2 Gate 2 done on the operator's iPhone.**
- **Phone:** 2,122 items from the index in 0.11–0.13 s (was 1.1–2.0 s from the worker); the whole library in airplane mode.
- **50,000 synthetic items:** 6 s → 0.55 s on the Simulator. The app's shared date formatter was the lock everyone queued on; the core reads them in 28 ms. The bulk manifest step now commits once per answer, not once per item.
- **Gate 3 of those two fixes:** two reviews, nothing HIGH or MEDIUM; the LOWs fixed. PR #17 ready.
- **Live tests:** 1b, 1c, 1d (batch deletes) and test 2 at 2.4 days, in RESEARCH §17.
- **FluidTimeline** (the operator's grid and viewer package): tried on the phone and liked; the candidate base for the iOS phase (DESIGN_NOTES).

**2026-12-02 (Mac):**
- **K2 Gate 3 done** (two reviews, nothing HIGH, MEDIUMs fixed).
- **Pushed:** PR #16 (K1, ready) and PR #17 (K2 + I6, draft until Gate 2 on the operator's phone).
- **Open operator question:** phone vs cloud deletes (`docs/plan/QUESTIONS.md`).

**2026-12-01 (newest, Mac): K1 done; K2 built; branches `core/k1-foundations` → `core/k2-index` (local).**
- **K1** (format gates, the clock/random seam, the `dc-sim` simulation): Gate 3 fixed. The simulation found real bugs:
  - a Telegram pause forgotten, or ended up to 1 s early, after a restart;
  - empty plain uploads (Telegram refuses 0-byte documents);
  - a manifest merge that could drop format bits;
  - an empty registry enabling features.
- **K2:**
  - the library index (SQLite per account) and the sync (the app's month rule, now in the core);
  - bulk manifests via Linux's R8;
  - the iPhone grid from the index (I6); hide/delete leave the index at once.
- **Tests:** core 243, app 18; `dc-sim` library_sync (a model, 1,000+ seeds) plus the upload simulation (12 seeds).
- **Simulator:** the whole 2,122-item library 0.52 s after launch.
- **Waiting:**
  - Gate 3 reviews (they hit the session limit; resumed);
  - Gate 2 on the operator's phone (not connected).
- **K0 is final with Linux.** CONTRACT_V2 §9 (with WORKER_V2.md on main) settles: no per-asset `thumbLoc`, the change counter, the corrected cursor, the Trash rules, object keys as a list of wraps.
- **Cost:** D1 free plan ≈ 11,600 new photos a day (8.6 rows each).

**2026-11-30 (newest): the core plan is APPROVED and started (SPEC D40).**
- **Order after the core:** iPhone → Android → Photos web → Drive app → Drive web; gates on every update.
- **I5 Gate 3 run:** two reviews; five MEDIUMs fixed (`8bdaca5`); unit tests 17/17.
- **K0 live tests, round 1** (RESEARCH §17):
  - Telegram refuses to delete a 13-day-old message even for an admin bot;
  - old messages can be edited, but old files still download by id;
  - getFile ≈ 0.45 s, no 429 at 120 at once;
  - an album of a pack + 2 × 19.93 MB works;
  - micro tier 64 px JPEG ≈ 2.4 KB.
- **Decisions 4 and 6 settled** by the tests.
- **Linux asks:** CONTRACT_V2 §8 and NOW.md.
- **Due:** re-checks of a deleted file and a >1 h file path.
- **Next:** K1 (determinism seams + the simulation harness).

**2026-11-30 (latest): the core plan is drafted** in `docs/plan/CORE_PLAN.md`, written from the deep research's combined report.
- **The core idea:** Telegram never forgets, so delete = destroy the photo's own key; speed comes from the phone's index, a whole-library micro tier, packed thumbnails and checked 64 KiB blocks.
- **The ceiling at 50k items** is D1's 100,000 writes a day, so there is one row per pack.
- **The charter:** frozen nouns, formats, invariants and keys, with version bits and a minimum-reader gate.
- **Deterministic simulation** with Telegram and D1 fakes.
- **Build order:** K0 (decisions and live tests) → K1 foundations → K2 index (I6) → K3 keys and v2 → K4 reads (video to the core) → K5 uploads → K6 overnight engine → K7 websites (Linux) → K8 the apps' feel → K9 faces, memories, search.
- **Decided:** D36 (delete is final, through wrapped keys), D37 (videos keep their bytes; the `moov` location is recorded), D38 (no mass conversion).
- **Added:** the upload algorithm (§6b) and the answers to the operator's questions (§6c).
- **Pushed to PR #15** with the operator's approval.
- **Waiting on the operator:** the remaining 8 decisions (§14).
- **The report and three research tracks** are in the private memory repo.

**2026-11-30 (latest):**
- **PRs open, stacked:** [#13](https://github.com/myrosama/Phosphor/pull/13) I2/I3 → [#14](https://github.com/myrosama/Phosphor/pull/14) the viewer and grid → [#15](https://github.com/myrosama/Phosphor/pull/15) I5 + the storage docs. The repo's remote is now `myrosama/Phosphor`.
- **Storage v2 research:** done on the Mac (RESEARCH §16). The operator asked for deeper research before approving P1–P6.
- **Six sourced research tracks running:**
  - packed storage and compaction;
  - thumbnail tiers;
  - overnight phone maintenance;
  - multi-device safety and Telegram's rules;
  - streaming encryption and video;
  - long-lived core design.
  - Notes and the report go into `docs/research/` when done.
- **The operator's goal is recorded** (`docs/plan/STORAGE_V2.md` §0; SPEC §1): blazing-fast opening, any part of a video at once, 50k+ items without limits, one stable self-optimizing core.
- **New:** `docs/HOME.md`, a map of all docs that opens as an Obsidian vault.

**2026-11-30:** **I5 started (branch `ios/i5-media-from-core`):** pictures now come from the core's media server — straight from Telegram, decrypted on the phone — with the worker as fallback; `no-store` and the Next class back in the core; security fixes (the worker's token only to its own origin). **Video stays on the worker**: measured, a v1 part must arrive whole before its first byte is checked (10.9 s through the core vs 1.3 s per request through the worker). Operator decisions D32–D35 (SPEC): **storage format v2** (checked blocks for every file, thumbnail packs to research, old videos re-encrypted in the background), **Imora's viewer code may be used**, **Apple-style morph pinch**, **order: finalize the core first, then the app's feel**. Design + research list: `docs/plan/STORAGE_V2.md`; asks for Linux: CONTRACT_V2 §7. Next: the STORAGE_V2 research (R-1…R-7) and the design with Linux, then I6. Unpushed: `ios/i2-i3-v1-scope` → `ios/viewer-feel` → `ios/i5-media-from-core`. **2026-11-20 (later):** the repo is regrouped by role (PR #8, `c4dbee0`): `apps/` (photos-web, drive-web, accounts-web, site, docs-web, app-redirect), `workers/` (user-worker, deployment, auth, telegram-proxy), `packages/schema`; worker names, sites and URLs unchanged; the worker bundle is byte-identical to R3, so nothing redeployed. Outdated docs removed or rewritten (docs index, roadmap). Self-host now needs Node 22.13+ (Node 20 broke its prompts; CI is green on 22.13). The HEIC processor removal (operator-confirmed) shipped as worker release R4 after Gate 3 (security + correctness). Deploy commands now run from `apps/*` and `workers/*`. **2026-11-20:** worker release R3 (the delete fix from the 2026-11-18 audit) released after Gate 3 twice (security + correctness, 440 worker tests). The MacBook cleanup (PR #6) built clean from a fresh worktree; merge waits for the operator. Operator decisions relayed by the MacBook: the repo regroups by role (`docs/plan/REPO_LAYOUT.md`, approved; Linux moves its folders after the Mac’s PR #7) and the HEIC processor is deprecated (Linux removes it). Next: the repo move, the processor removal, then the docs website, changelog and README. **2026-11-18, operator: the new Drive web app is stopped — both websites (Photos and Drive) get a full rewrite after the mobile apps (on the shared engine, D25). No phase 3/4, no `/next/` deploy.** History: the new Drive web app: **phase 1 done 2026-11-09** on local branch `feat/drive-web` (13 commits, `e5f96fa`..`60103f2`; not pushed, not live — awaits the operator's review). The File Browser shell is stripped, rebranded, built to `/next/` with a strict CSP and Trusted Types, and writes a third-party licences file; checked on a Firebase preview channel (expires 2026-11-16) and by three separate Gate 3 agents (security twice, spec conformance), findings fixed or tracked. Record: `docs/drive/PHASE1.md` (on that branch). Changed from the spec: the shared scheduler module moves to phase 3 (needs the operator's OK and a spec edit on PR #5). Once `/next/` is live, Drive deploys must use `npm run build:all` in `drive/` (`npm run build` drops `next/`). Phase 2 (worker release W1): built and reviewed on `feat/drive-w1` (Gate 3 twice, security and spec; 402 worker tests); canary-checked on a new account's real database 2026-11-15 (the test account's Cloudflare authorization no longer renews), released to every worker 2026-11-15. Record: `docs/drive/W1.md` there. Drive sign-in through the portal is live, awaiting the operator's browser test. Spec: draft PR #5. **2026-11-17:** W1 rollout reached 19 of the 42 out-of-date workers in two days; 23 can't update (their saved Cloudflare authorization no longer renews, and one worker's database is gone) and stay on the previous version. **2026-11-18:** worker release R2 released (the phone's preview id, EXIF and 720p playback copy on a client upload, SPEC D23 item 1 and P2-9; 424 worker tests; Gate 3 security and spec twice). The 23 stuck accounts: every user is treated as real (the operator can't tell test accounts apart), so nothing is deleted. The update service now records why a renewal fails and marks the account; the dashboard asks the owner to reconnect Cloudflare (same account only, keeps the cloud), shown on sign-in with the form. Likely cause, unconfirmed: sign-in, sync and the dashboard spent the same single-use refresh token at once; one update at a time now claims it. Photos-only users never see the dashboard: a Photos announcement awaits the operator's decision. |
| **Working on now (Linux)** | Linux's role (operator, 2026-11-21): help the MacBook and keep docs.daemonclient.uz correct and hosted; no worker or website work unless asked, because both websites are rewritten on the core after the mobile apps. **2026-11-30:** the worker's side of contract v2 (`docs/plan/WORKER_V2.md`) is agreed with the MacBook (v2 entries in `photos`, no thumbnail location on the asset row, one change counter, row-value cursor, server-mode secret rules, the Trash's rules); no v2 code yet. Live tests 9, 14 and 15 are done and recorded there: the real D1 rolls a failed batch back, a row value cursor reads 1,000 rows a page, a new photo costs 7 row writes today (8 with the `rev` index, about 11,600 new items a day on the free plan). The throwaway database and worker are deleted. **2026-12-01:** K0 is final on the MacBook's side; live test 17 (local simulator) changed the sync cursor (`rev` NULL on old rows, partial index, two-phase first sync, opaque cursor with `hasMore`), sent to the MacBook to confirm before R9 is built. Ente compared in `docs/research/2026-12-01-ente.md`. Open: test 16 (does an update drop a secret not on the list), R9 (`/api/v2/changes` on a trigger-filled change log) built on branch `r9-changes`, local: Gate 1 green (471 tests), the release bundle checked on local workerd, Gate 3 reviews running, Gate 2 on a real D1 waits for the operator. The server-mode key is decided (D41, 2026-12-02: wrapped by the library password as today; WORKER_V2 §7). **2026-12-03:** R10 (v2 uploads: library row, bulk create with packs, v2 manifest fields) built on `r10-v2-uploads` on top of R9; both releases passed Gate 3 (two reviews each, fixes verified by deliberate breakage) and **Gate 2 on a real D1, R9 then the same worker upgraded to R10** (19 checks, the phone's cursor carried across the upgrade). Pushed and released 2026-12-03 (operator). |
| **Next up** | Delete-account flow and a privacy policy page (App Store requirement for the mobile apps). Photos: the viewer's own metadata step before the preview, and stored previews for older photos (HEIC). A plan for one central release control (hosted workers, self-host, mobile). |
| **Blocked on** | *(self-host, on resume)* **Creating a real Firebase project has never been run.** Every read path is verified against the live CLI, but `projects:create` needs a Google account and burns project quota, so only the operator can prove it. That is the one thing standing between here and a release. |
| **Staging** | None exists yet. Phase 3 creates one — throwaway Telegram + Cloudflare + Firebase accounts. Until then no self-host change has been proven on real infrastructure. |

## iOS app — MacBook

**Built on the operator's MacBook since 2026-10-04**; production work stays on
the Linux laptop. The MacBook session owns this section — the shared top table
above is not edited from there, so the two machines never touch the same lines.

| | |
|---|---|
| **Start here** | **`docs/plan/ENGINE.md` Part 2** (the rebuild plan, D26); `docs/mobile/README.md` for P0/P1 (the core). |
| **Direction (2026-11-19, replaces 2026-10-04's Flutter apps)** | **SPEC D26, operator:** the Immich Flutter fork is dropped. Photos (then Drive) become **native apps — SwiftUI (iPhone first), Kotlin + Compose** — thin over the same **Rust core** (UniFFI). Order: research + one central plan with Linux → the core, bulletproof (differential harnesses) → iOS → Android → the websites on the engine (D25). **The Photos website stays an Immich fork, cleaned.** |
| **Shipped** | P0 (CI), P1 core 1.0–1.9, P2 2.1–2.2 (on the Flutter fork, now superseded). `27106eb`, `3479142`: D26 + the rebuild plan and its first research (sync, upload contract, bridge, grid, background, video copy, Liquid Glass). |
| **Working on now** | **2026-11-29:** third phone test (zoom buggy, phone hot, wants a loading ring). `8de7657`: zoom keeps the screen full and the photo under the fingers; densest level decodes tile-sized images, keeps them on disk, fetches nothing while moving (Simulator profile: image work 4.5 s → 1.8 s per 30 s of flicking); no background downloads on mobile data, when hot or in Low Power Mode; a Photos-style loading ring after 2 s. Release build ready; phone not connected. **2026-11-28 (later):** second phone test: "fake the smoothness". `5a7baec`: grid pinch keeps the screen full (next level laid out under the fingers), the closing photo keeps one fixed picture, a slow worker is no longer "offline", grid thumbnails stored on mobile data too (newest 5,000). `58543cf`: the open photo's tile stays empty until it lands back. Installed on the operator's iPhone 2026-11-29; no crash or memory-kill logs from the app. **Earlier, first phone test** (release build on the operator's iPhone): the operator recorded what felt wrong next to Apple Photos. Branch `ios/viewer-feel` (`8a754ec`, off I2/I3; plan `docs/mobile/plans/V1-viewer-feel.md`): the viewer flies the photo itself instead of the system zoom (library visible while dragging); no false "offline" from one slow request (full photos and videos had stopped); no grey page after a swipe; no photo shifted off-centre; videos show a spinner and keep their bars until they play; lighter top/bottom fades. Simulator recording checked frame by frame; unit tests 7/7. Gate 3 running; then onto the phone, then the operator picks a look of our own. I2/I3 builds now (Xcode back); its PR still to open. **2026-11-27:** **I2/I3 built** (branch `ios/i2-i3-v1-scope`): ~9,000 lines of HomeRoll features the worker does not serve taken out; backup sends originals only; hidden photos fixed (the worker ignores `visibility` on the month route — filtered on the phone); the "only two photos load" bug fixed (a video length sent as text blanked a whole month). Gate 3 (security + spec) done, fixes committed; the final build, Gate 2 and the PR wait for **Xcode, which was removed from the Mac** (the operator reinstalls it). Seven worker bugs sent to Linux in NOW.md. Then a release build on the operator's iPhone, then I5. **2026-11-26:** **I1 done** (PR #10, merged `dc02d11`): HomeRoll in `apps/ios` as **Phosphor Photos** (D31), our identity, no App Group, English + Russian, the identity check in CI. **I4 done** (this PR): the Rust core in the app through UniFFI (`core/dc-ffi`, DCCore.xcframework); sign-in, restore and sign-out go through it; the sign-in screen redesigned (I4c) with Create account; core tests 206; a Simulator UI test signs in on the real form against the Phosphor service. Next: I4b (sign in through Firebase and the user's own worker, waiting on Linux's answers in NOW.md), then I2/I3 (take out what the worker does not serve; Free Up hidden), then I5 (pictures from the core's local server). |
| **Blocked on** | Nothing. Disk: a cleanup on 2026-10-29 freed 22 GB; about 85 GB is used outside this account (likely the admin account) — the operator can check in System Settings → Storage as `macbookair`. |
| **Rules** | Plan first, approved by the operator. Every change through `GATES.md`. Message the Linux session before touching `workers/user-worker`, `deployment-service` or anything the per-user workers run — the app talks to them, and the native sync parser aborts all sync on one unexpected value. |

## Paused 2026-09-30 — how to resume

Paused after `883b132`, the last code commit. First, see what moved under the
installer while it was paused — bug fixes to the worker reach self-hosters too:

```
git log --oneline 883b132..HEAD -- selfhost/ install.sh workers/user-worker/
```

Then run the test baseline below. A lower count means tests were skipped.

### Where each part stood

In `BUILD_ORDER.md` wiring order. P7 is step 5, so it comes **before** P15.

| # | Part | State at the pause |
|---|---|---|
| 1 | **Gate 3 debt** | Close it before building anything new — see the gate record below. The owner claim (P0) first: it touches the owner gate, which `GATES.md` says always gets the full treatment. |
| 2 | **P7 Telegram** | Not finished. `api/telegram.mjs` already tells *chat not found* (`:45`) and *in the channel but cannot post* (`:58`) apart. It does not separately report *not an admin*, and `verifyChannelAccess`'s messages have no tests (only the module's timeout wiring is tested, in `status-command.test.mjs`). Gate 2 needs a real throwaway bot. |
| 3 | **P8 carry-forwards** | Three items, listed under P8 in `BUILD_ORDER.md`: the installer prints the plain token URL, the permission list says four in code and three in the docs, and `/workers/subdomain` is not probed at validation. |
| 4 | **P15 wizard rewrite** | Bigger than planned. `setup.mjs` is 852 lines (the plan said 627), and `ui.mjs` is still imported by six commands — setup, doctor, update, web, dashboard, processor — plus the entry point `bin/daemonclient.mjs` and `test/selfhost.test.mjs`. Retiring it means moving all of them. `withSpinner()` exists in the kit (`54c4e4c`), but no command uses it yet. |
| 5 | **P13 web apps** | Never run end to end; the Photos SvelteKit build is the heaviest step. `assertNoOperator` in `web.mjs` was widened in `42eebd5` and has had one review, not a second — re-review it here. |
| 6 | **P14 final URL** | Still the 10×2s poll, ending in three URLs rather than one that lands the user signed in. |
| 7 | **Release `v2.1.0`**, then P3 | Waits on the live proof below. |

**CI has been red since 2026-09-19 — found 2026-10-04, after the pause.** Only
`selfhost (20.12.0)` fails; every other job, including the new `secrets` job,
passes. Two causes, both on Node 20.12, the installer's own floor:

- **Ctrl-C at a prompt crashes** instead of cancelling: `util.styleText` rejects
  an array of formats (`['strikethrough', 'dim']`) on 20.12. A real user-facing
  bug — the cancellation path P5 exists to protect.
- `test/schema-replay.test.mjs` imports `node:sqlite`, which 20.12 does not have.

It went red with the 19 Sep push (P5 through P9/P10 landed together) and nobody
looked — Gate 4's "confirm CI is green" was skipped. Fix both before anything
else in self-host: either raise the Node floor to a version that has both, or
make the kit and the test work on 20.12. Decide on evidence from the Node
changelog, not from memory.

### Only the operator can unblock

- **Throwaway accounts** — a Telegram bot, a Cloudflare account, a Google
  account — for the Phase 3 staging install. Gate 2 for P7, P13 and the end-to-end
  run all need them.
- **One live run of `projects:create` and `accounts:signUp`** on the throwaway
  Google account. The last proof before a release.

### Gate record — what actually ran

`GATES.md` asks for all four gates, with Gate 3 as **two** separate reviewers,
security and spec conformance. An earlier version of this file said every part
went through all four. That was not true. From the design notes and the review
agents actually launched:

| Part | Gate 2 — real infrastructure | Gate 3 — independent review |
|---|---|---|
| P11 | Partial: the real comparator, no real worker | Security + spec, two agents |
| P8 | Not run | Security + spec, two agents |
| P6 | Checked against the real state file; no staging | **Never run** — "G3 pending" in the design note, never closed |
| P0 owner claim `8ddfc37` | Not run | **No dedicated review**, and no design-note entry at all. The P9/P10 reviewer traced `owner_uid` into `owner.mjs` in passing. |
| P1/P2/P4 `install.sh` | Partial: platform mapping, and the no-release path | **No dedicated review.** P5's review touched `install.sh` only for the Node floor. |
| P5 UI kit | Real pty, real `^C`, real network, `npm ci` from a clean checkout | One correctness+security agent; the test-adversary agent hit a session limit and its mutation run was redone by the author. No spec review — P5 is "light gates" in `BUILD_ORDER.md`, so this one is the mildest debt. |
| P9/P10 | Real CLI and a real project — **read paths only**; `projects:create` and `signUp` unproven | One correctness+security agent; no spec review, which full-gates parts (P7–P10) require |
| Secret scanner + wider leak guard `42eebd5` | Not run | One agent; its findings fixed; the fixes not re-reviewed |
| `image-size` bump `883b132` | n/a | None — a dependency bump |

`42eebd5` and `883b132` were unpushed at the pause; they went out on
2026-10-04 with the pause records (`2482165`). The new `secrets` CI job passed.
CI as a whole is red, but from the Node 20.12 failure above, not from them.

## The single most important fact

**Self-hosting has never been run end to end by anyone.** Every component has
unit tests and the CLI is well-built, but no human has cloned the repo, run
`daemonclient setup`, and ended with a working cloud. Until Phase 3 does that,
every claim about self-hosting working is inference, not evidence.

## Decisions locked in

All five open questions are answered — full reasoning in `docs/plan/QUESTIONS.md`.

| | |
|---|---|
| Auth | **Firebase stays**, but `setup` provisions the project itself. Making the user click through the Firebase console is not acceptable. Four of the five steps are confirmed available in `firebase-tools`; enabling the Email/Password provider has no CLI command and opens Phase 4 as a spike. |
| Tenancy | **One person per install.** Not a family product. The owner gate is not being opened. |
| Version | **`v2.1.0`**, continuing the existing tag rather than inventing a third numbering scheme. |
| Plan docs | **Public.** |
| Entry point | **`curl -fsSL https://raw.githubusercontent.com/myrosama/DaemonClient/main/install.sh \| sh`** — fetched from **GitHub, not from us**, so nothing of ours is in the install path. It checks git, installs a local no-sudo Node if missing (checksummed), clones the latest release tag, runs `npm ci`, hands over. |
| Firebase email sign-in | **The user flips the toggle themselves**; we open the console page and wait. Spike closed — no Identity Toolkit Admin API. |
| Credential order | **Email/password asked LAST**, after Firebase exists. Never touches disk. |
| Post-setup management | **Deferred to Phase 7.** Named later; cannot be `daemonclient`. |
| Interface | **`@clack/prompts`** (4 deps, built for wizards, real Ctrl-C handling) + **`listr2`** for the multi-minute deploy. Not Ink — 25 deps and built for persistent dynamic UIs, not linear wizards. |
| Dependencies in `selfhost/` | **No longer forbidden.** The rule existed because it ran from a bare clone; publishing to npm removes the reason. |
| `daemonclient` npm name | **Reserved for the Drive CLI.** The installer must not take it. |
| E2E testing | Operator will create throwaway accounts and do the console steps; I drive the rest. |

The principle everything is checked against, in the operator's words:
*"self-hosting means self-hosting — in no way tied to our central system. The
only thing that touches us is the update check."*

## Test baseline

Update these numbers when they change; a drop means silently skipped tests.
All four re-run and confirmed 2026-09-30.

| Suite | Count | Command |
|---|---|---|
| `workers/user-worker` | 297 | `npm test` |
| `selfhost` | 278 | `npm ci && npm test` |
| `deployment-service` | 8 | `npm test` |
| `processor` | 5 | `npm test` |

Typecheck clean: `workers/user-worker`, `deployment-service`.

## Where things live

| | |
|---|---|
| Public repo | `myrosama/DaemonClient` — the product |
| Private repo | `myrosama/daemonclient-ops` — managed-service code, audits, security findings |
| Open security findings | `daemonclient-ops/docs/AUDIT_FINDINGS_2026-08-06.md` — **not** in this repo, and deliberately not summarised here |

## Shipped since the plan was written

| Part | What it fixed |
|---|---|
| P11 | `BUILD_VERSION` — installs stopped seeing updates after one `update` |
| P8 | a fresh Cloudflare account finished setup with no address at all |
| P6 | the account password could reach disk in cleartext |
| P0 | a fresh install could not be signed into — `owner_uid` was written by nothing |
| P1/P2/P4 | `install.sh` — bootstrap, no sudo, checksummed Node, pinned source |
| P5 | the UI kit — Ctrl-C can no longer return a truthy symbol into state, nor report an abandoned install as a success; four hangs fixed; `curl \| sh` now gets a terminal to ask questions on |
| — | **Node floor 18 → 20.12**, which is what the prompt library actually needs. Node 18 installed cleanly and then died at import. Now enforced in three places and exercised by CI. |
| P9 | the Firebase project, created instead of clicked — four of the five console steps gone |
| P10 | the account, created and then proven by signing in — the fifth manual step was "Add user" |
| — | **`firebase login` could hang forever over SSH.** A VPS/NAS/Pi has a TTY but no local browser, so the OAuth redirect to localhost never arrives. Detected now; `--no-localhost` used instead. |
| — | **A test for dead code.** Three times this repo has shipped a function nobody calls. There is now a guard for the class; it found nine more on its first run. |
| — | **A secret scanner** (`scripts/scan-secrets.mjs`) in an opt-in pre-commit hook (`core.hooksPath scripts/hooks`) and in CI, and a wider self-host leak guard: every Google API key in a self-host bundle must be the user's own, and the build fails closed when that key is unknown. `42eebd5`, unpushed at the pause. |
| — | `image-size` 2.0.2 → 2.0.4 in the shim, a dependency bump. `883b132`, unpushed at the pause. |

**Not every one went through all four gates** — the gate record in the pause
section above says exactly which did. Where Gate 3 did run, it found real
defects in P8, P11, P5 and P9/P10 that green test suites had missed — more than once because a
test had been written to agree with the implementation rather than challenge
it. That pattern is the single most useful thing the gates have caught, and the
reason the missing reviews are listed as debt rather than waived; see
`DESIGN_NOTES.md`.

## Ordering correction — install.sh must come before the UI kit

`BUILD_ORDER.md`'s wiring table put **P5 (UI kit) at step 3** and
**P1–P4 (`install.sh`) at step 7**. That is backwards, and trying to start P5
is what surfaced it.

P5's whole premise is that dependencies are allowed (`@clack/prompts`,
`listr2`). What makes them allowed is `install.sh` running `npm ci` before any
of our code executes. Until that exists, `selfhost/` must still run from a bare
clone — and CI enforces it with a guard that fails the build if a dependency
appears. So P5 cannot be built first without either breaking that promise or
disabling the guard that protects it.

**Revised order:** P1, P2, P4 are buildable now. P3 clones a release tag and is
the one piece that genuinely waits on `v2.1.0`.

## Why `v2.1.0` is not cut yet — restated 2026-09-08

The reason has changed twice now, and both changes are worth keeping visible
because each one was a real correction rather than a rephrasing.

**First reason (expired).** "Nothing consumes a release." That stopped being
true when `install.sh` landed: it pins to the latest release tag and refuses to
install without one.

**Second reason (now fixed).** A tag would have opened a road ending at five
manual Firebase console steps — the thing the locked decision at the top of
this file calls not acceptable. P9 and P10 removed four of them and setup now
opens the page for the fifth.

**The reason today is narrower and factual: nobody has ever created a Firebase
project with this code.** Every read path is verified against the live CLI —
`projects:list`, `apps:list`, `apps:sdkconfig`, the error envelopes, the
resume path that reuses an existing app without duplicating it. But
`projects:create` and `accounts:signUp` write, need a real Google account, and
burn project quota. They are covered by unit tests against recorded shapes and
by nothing else.

That is a one-session job for the operator with a throwaway Google account, and
it is the last thing between here and a release worth cutting.

Both original release blockers remain closed:

## Release blockers — both CLOSED 2026-08-12

Raised by the Gate 3 spec review of P11. Both were latent, and cutting the tag
was what would have activated them.

| # | Problem | Resolution |
|---|---|---|
| A | The managed path set no `BUILD_VERSION`, and `repo = env.UPDATE_REPO \|\| DEFAULT_REPO` meant every hosted worker polled GitHub anyway while reporting `0.0.0`. The first release would have made `updateAvailable` **true, permanently, for every hosted user** — pointing at a CLI they do not have. | **Fixed.** `getUpdateStatus` now returns early unless `isSelfHost(env)`. The check exists so a self-hoster learns a fix shipped; managed users are pushed to. Also stops a daily request per hosted worker that could never produce a useful answer. shim 294 → 297 tests. |
| B | `VERSION` was bumped ahead of its tag with nothing enforcing the rule, so anyone cloning `main` in between stamps an unreleased number and never sees the release when it lands. | **Enforced.** `.github/workflows/release.yml` fails a tag push whose `VERSION` does not match, is not a plain three-part semver, or has no changelog entry. Rule and full procedure in `RELEASING.md`. |

`docs/PARITY.md:104` names "both flavours report the same version string, from
the same source" as an unbuilt gap. A is closed in the direction that matters —
managed users are no longer told something false. Reporting a *real* build
string on managed workers is still open: it needs the version threaded through
`deployment-service`, whose embed script (`workers/deployment/scripts/`) is
gitignored, so it is not a two-line change. Tracked below.

## Follow-ups, tracked not dropped

- **Managed workers still report `build: null`.** Harmless now that the update
  check is gated, but `/api/selfhost/status` cannot identify which bundle a
  hosted worker runs. Needs `BUILD_VERSION` threaded through
  `workers/deployment/src/index.ts:106` from the `VERSION` file at embed time;
  the embed script is gitignored, so this is tooling work, not a one-liner.

- ~~Delete `selfhost/src/deploy.mjs` and `selfhost/src/env.mjs`~~ — **done**
  `cd63f84`. Both had zero importers, and `deploy.mjs:32` held a third
  `BUILD_VERSION` writer that bypassed `version.mjs`.
- ~~`selfhost/package.json` declares `"version": "1.0.0"`~~ — **fixed**
  `8541f1f`. The field is gone (the package is `private`, so it needs none),
  and `test/dependencies.test.mjs` fails if it comes back.

- **Raw spinner sites** across `setup`, `doctor`, `update`, `web`,
  `dashboard` and `processor`, all still on `ui.mjs` — 28 when P5 counted them;
  `setup.mjs` has grown since, so recount on resume. Each is an instance of the
  hang class P5 found twice: a leaked spinner blocks process exit in BOTH
  implementations (verified under a pty). The kit now has `withSpinner()`,
  which stops in a `finally` (`54c4e4c`); no command uses it yet. P15 moves the
  raw sites onto it.

- **`firebase-tools` can never be a `selfhost` dependency** — 70 direct
  dependencies, 5.8 MB unpacked, against a package budget of 12. P9 must shell
  out, and `web.mjs:311` already has the function to reuse: `firebaseCli()`,
  which prefers a global `firebase` and falls back to `npx --yes
  firebase-tools`. Reuse it; do not write a second one.

## P0 — self-hosted bootstrap — FIXED 2026-08-17

Found by the Gate 3 review of Phase 0, from code, not from a doc. **Verified
independently.** This is a product bug, not a documentation bug.

**A fresh self-hosted install cannot be claimed by following the documented
path.** `daemonclient web` → open the dashboard → sign in returns
`Not authenticated`.

The chain:

| Step | Evidence |
|---|---|
| Nothing ever seeds `owner_uid` | it appears **once** in the whole repo, as a key constant — `owner-gate.ts:22`. `setup.mjs` writes only the schema and the ZKE keys. |
| An unclaimed install can only be claimed by a credential with `mayClaim` | `owner-gate.ts:89-98` — `if (!mayClaim) throw new Error('Not authenticated')` |
| A Firebase ID token never has it | `helpers.ts:119` — `requireOwner(env, session.uid, false)` |
| The dashboard only ever presents a Firebase ID token | `apps/accounts-web/src/App.jsx:411,617,876,1346,1720` — `getIdToken()`, never `POST /api/auth/login` |
| `/api/auth/exchange` does not help — it authenticates the same way | `auth.ts handleExchange` → `requireAuth` → the Firebase branch |

So the only thing that can claim a self-hosted install is `POST /api/auth/login`,
which Photos and the mobile app use and the dashboard does not. A user who signs
into Photos *first* gets a working install; a user who follows the documentation
gets a locked one.

**The gate itself is right** — `owner-gate.ts:16-20` explains why a Firebase ID
token must not claim, and that reasoning holds. The bug is that nothing else
claims either.

**Fixed** in `selfhost/src/owner.mjs` + `stepDeployWorker`. Setup now claims the
install for the account it just created, using the uid from the sign-in it
already performed (`state.adminUserId`). The gate was **not** loosened — that
would have handed any unowned install to the first stranger with a Firebase
token. Instead the claim happens where the person is demonstrably holding the
Cloudflare token for that database, which is far stronger proof of ownership
than "arrived first".

Reads before writing, refuses a blank uid (owner-gate trims `''` to null, so a
blank row would look unclaimed while existing), treats an unreadable result as
unknown rather than unowned, and exits rather than finishing if the database
belongs to a different account. 107 → 115 tests.

This is exactly the class of defect Phase 3 exists to catch, found earlier and
more cheaply by reading the code.

## Live-product bugs

### 1. New accounts could not use Photos or Drive for their first minutes — fixed 2026-10-04

**Status.** Shipped: `main` `6dacd43` (fix `cbc372c`), deployed 2026-10-04 to
Firebase Hosting `photos`, `drive`, `accounts` and checked on the live sites.
CI green on every job this touches. G2 done: the operator signed up a brand-new
account on 2026-10-05 and both apps worked.

**Symptom.** Every brand-new account, for 1–3 minutes after setup: Photos showed
`Error: 503` (from `loadServerConfig`), Drive "Configuration Error … Failed to
fetch". Both started working on their own a few minutes later.

**Cause, with evidence.** A first-time Cloudflare account gets a brand-new
`<name>.workers.dev` subdomain during provisioning (each is its own delegated
DNS zone). Cloudflare issues its TLS certificate (`*.<name>.workers.dev`,
Let's Encrypt) a minute or two **after** the deploy call returns. Until then the
browser's handshake fails — Chrome logged `ERR_SSL_VERSION_OR_CIPHER_MISMATCH`
against the test account's worker, and minutes later the same worker answered
200 with a certificate issued minutes earlier. The Photos service worker turned
the failed fetch into a synthesized 503. Ruled out on the way: the central API
(200), the worker bundle new users receive (ran it locally exactly as deployed:
200, CORS and preflight correct), CORS configuration.

**Fix.** No error for something that fixes itself; say so, estimate, re-check.
- accounts-portal dashboard: for accounts set up in the last 15 minutes
  (`setupTimestamp`), probe `<worker>/api/health` from the browser
  (`no-cors` — reachability, not CORS) and hold Photos/Drive links with "your
  private cloud is finishing setup — usually 1–3 minutes" until it answers.
  Established users are never probed. `src/utils/waitForWorker.js`,
  `src/utils/cloudStartup.js`.
- Photos: the service worker tags "the user's own worker could not be
  reached" (`DC_WORKER_UNREACHABLE`; never for the shared entry point, so an
  outage is not mislabelled); the root layout shows "isn't ready yet —
  usually 1–3 minutes" with a countdown and auto re-check instead of the error
  page; after login the app re-initialises against the user's worker
  (`resetInit`) so a first login lands there too, not on a stuck spinner.
- Drive: `driveApi` flags the same failure; the app shows the same screen.
- Both apps cap the wait at 5 minutes (as the dashboard does), then say plainly
  that the cloud can't be reached and stop reloading; countdowns pause in
  background tabs; Photos gained a Sign out that also ends the shared session.

**Gate evidence.** G1 — tests first: portal 25, Drive 11, Photos 13 (one through
the real SDK); 8/8 mutations caught. G2 — module run against real hosts
(reachable worker, unreachable host, route-off worker); builds of all three
apps; svelte-check: no errors in changed files. **Not yet:** a real new account
after deploy. G3 — four review rounds, separate security and spec agents;
every HIGH/MEDIUM fixed and re-reviewed. G4 — this commit.

**Known gaps, tracked:**
- No CI job runs the Photos (`immich/web`) unit tests yet.
- `deployment-service` `provisionWorker` ignores `enableWorkersDev`'s result
  (the same defect P8 fixed in self-host only) — a failed route enable would
  leave a new worker unreachable for good, and these screens would then show
  the 5-minute "can't reach" message rather than fix it.
- A dashboard click in the first instant before Firestore answers, or a
  middle-click, is not held.

### 2. Thumbnails take very long when scrolling far down — in progress 2026-10-05

**Symptom (operator).** With ~2,000 photos, scrolling down to an older period
means a long wait before thumbnails appear: loading starts at the top and works
through a queue. Opening a photo also waits behind thumbnail loads.

**Cause (read in code, `apps/photos-web/web/src/service-worker/index.ts`).** One
first-in-first-out queue of 6 (`thumbAcquire`/`thumbRelease`) serves
thumbnails and opened photos alike; queued requests are never dropped when the
page cancels them; each thumbnail's manifest is fetched from the user's worker
before it takes a slot, so a fast scroll fires dozens of worker calls at once;
video chunks bypass the queue and compete with it.

**Plan.** One scheduler: what the user opened (photo, viewer preview, video)
goes first and pauses new thumbnail work until it loads; thumbnails run newest
first, capped, and are dropped once the page cancels them; the manifest fetch
moves inside the slot. Built by a cloud session as a draft PR from
`feat/photos-media-scheduler`; then all four gates here before it ships.

## Security hardening — 2026-10-05

Operator-ordered after a review of the Drive redesign spec. Implemented
locally, every change through the gates, deployed, verified live, then pushed.

| Component | What it does now |
|---|---|
| Sign-in hub (`auth-worker`) | Sessions are created only from the accounts portal with a JSON body; logout only from our apps; a fresh ID token is readable only by the three apps (the landing page may only ask whether the browser is signed in); Turnstile results must come from our page and widget (hostname + action); after sign-in it returns only a path on our site or one of our https origins; `Vary: Origin`. Rules in `src/policy.ts`, `npm test`. |
| Accounts portal | `return_url` goes through `safeReturnUrl` — only our own pages. |
| Drive | Uploads never go out unencrypted by accident: they wait while the encryption settings load and pause while the key is locked (a banner explains, with Unlock / Cancel). Custom-password users can unlock again: the same password re-derives the key from the stored salt, after a test decrypt of their own files; Settings opens only once the settings are known, and a new key is saved before it is used. `/stream` serves only types that cannot run script as themselves; everything else is text, sandboxed, or a download, with `nosniff`. |
| Deployment service | Writes `config/cloudflare` with its own service account, field by field (update masks), so no save rewrites values it didn't change. A newly minted session secret is recorded as pending and goes live only after the worker runs with it; overlapping auto-updates can't split it (conditional write); a rotated refresh token is saved before the deploy and never written back over a newer record. A scheduled fleet update (every 10 minutes, one worker per run, rotating) runs the same steps for workers whose owners never sign in; it acts only on `users/{uid}/config/cloudflare` and reads only the fields an update needs. Tests: `deployment-service` `npx vitest run`. |
| Per-user workers (`9e7badce0e86`) and the central API | `/proxy` relays only requests for the worker's own bot; CORS origins match exactly (`Vary: Origin`); an explicit Bearer token wins over cookies; password sign-in is rate-limited per IP and every credential failure gets the same message; Drive's custom password has a stored key-check value; WebDAV uploads are refused in custom-password mode. Contract notes for the apps are in `docs/mobile/RESEARCH.md` §2. |
| Firestore rules | `config/cloudflare` is read-only for its owner (`scripts/test-firestore-rules.sh`, 14 cases via the Rules API). |

**Gate evidence.** G1: tests first — hub 9, portal 28, Drive 39, deployment
service 29, rules 14/14; deliberate-breakage check 12/13 caught (the 13th is
redundant). G2: each component checked live after deploy (hub status codes and
CORS headers, live bundles, live `sw.js`, the production log line
`[config-write] saved with the service account` on a real signup before the
rules went out, the live ruleset compared with the repo). G3: five rounds of
separate security and correctness agents; every HIGH/MEDIUM fixed and
re-reviewed. G4: code and docs in separate commits, no AI trailers.

