# Backup with the app closed: what iOS allows, what others do, a design for us (Mac, 2026-12-13)

The operator, 2026-12-13: new photos backed up "on the go" without opening the app, like Immich; photos sealed in
advance so uploads go on after the app closes; a daily wake-up; a nightly tidy-up. Constraints: the core encrypts,
the phone sends to Telegram, the worker keeps the books, a free Apple ID through SideStore.

**Labels.** **[V]** = verified in the cited source (fetched 2026-12-13); **[I]** = inferred from sources or our code;
**[U]** = unverified, to test on the phone (unattached from Xcode, release build).

## 1. Where we stand (code, 2026-12-13)

- **The v2 backup only runs while the app runs:** `backup_batch` (`batch.rs`) sends albums through the core's own
  HTTP client in the app process (log 18:43: "background time over, stopped").
- **The continued task is gone:** 52579ebe removed it (rarely granted, its progress of no use) and keeps the screen
  on during uploads; `2026-12-13-backup-methods.md` §1 ("have it") is out of date.
- **The hand-off to the system exists only on the v1 path:** the core's `upload.rs` `PartToSend` (a whole
  `sendDocument` body on disk) and `part_sent` (the answer checked by part name and size); the app's
  `BackgroundUploader` (a background `URLSession` via `ImmichClient`, bodies in `Caches/backup-uploads`).
- **Registered:** `BGProcessingTask` (network; power only with "charging only") and `BGAppRefreshTask` (a normal run
  for 22 s), both from +15 min.
- **Lessons in our code's comments:** background answers arrived empty (2xx, no body) for 3 photos (2026-11-07);
  over a VPN the background session crawled at ~0.1 Mbit/s against ~11 Mbit/s in the foreground (2026-11-20); a
  killed app left 141 GB of copies (2026-11-07).

## 2. Every way iOS lets work happen without the app open (iOS 26/27)

| Mechanism | What runs, and for how long | When it runs | Free ID | For us |
|---|---|---|---|---|
| `BGAppRefreshTask` | Our app, in the background, **up to 30 s** [V] | Before the times the person usually opens the app; rarely used apps run rarely [V WWDC19]. Off in Low Power Mode or with Background App Refresh off [V]. DTS, Dec 2026: 6–12 h gaps are "expected" [V]. | yes | find new photos, seal a few, record results |
| `BGProcessingTask` | Our app, **several minutes**, phone idle; ends when the person picks it up [V] | Typically locked, on the charger; `requiresExternalPower = true` turns the CPU monitor off [V WWDC19]. Rare in release builds (reports) [U]. | yes | night work |
| Background `URLSession` | `nsurlsessiond` sends while the app is suspended or killed, then relaunches it with the results [V]; **uploads from a file only**; a task may last `timeoutIntervalForResource`, 7 days by default (ours 3) [V]. | **Tasks started while the app is in the background are always discretionary** [V]. A resume rate limiter grows with each background relaunch, reset when the app comes to the foreground [V]. Energy and data budgets stalled uploads for days (DTS, Oct 2026) [V]. | yes | **the carrier** |
| `BGContinuedProcessingTask` (iOS 26) | Work the person started keeps going, shown in a Live Activity with a cancel button; it must report progress [V] | Must start in the foreground from the person's action; `.fail` refuses if there is no room, else queued; swiping the app away cancels it [V]. Ends on lock: DTS "I think" [U]. | yes (GPU needs an entitlement) | optional, for "Back up now" |
| PhotoKit upload extension (26.1; iOS 27 `PHBackgroundResourceUploadJobExtension`) | **Our code** runs in `processJobs()`. It creates jobs that upload a raw `PHAssetResource` to a `URLRequest` under `BackgroundUploadURLBase`. Only response **headers** come back. Jobs count against `jobLimit` [V]. | "When conditions allow"; after `.completed` it "enters monitoring mode for library changes" [V]. Runtime limit undocumented; own networking limited by the base URL ("network access validation") [U]; not run with iCloud Photos on (one report) [U]. | App Group + one more App ID [I] | **not an upload path**; maybe a wake on new photos |
| Silent push | About 30 s, at most ~3 an hour [V] | when our server pushes | **no**, push isn't available to free accounts [V] | impossible |
| Significant location / regions | Relaunch after a move of 500 m or more, at most every 5 min [V] | Needs "Always" location and shows the indicator. After a force-quit, an iOS 26.4 report says no relaunch [U]. | yes | not recommended |
| Shortcuts automation → App Intent | An intent with `supportedModes = .background` runs without opening the app (iOS 26) [V]. 30 s; iOS 27 `LongRunningIntent` extends that with a system Live Activity, but progress must be reported [V]. | Time of Day and **Charger** are among the automations that "can be run automatically" [V]. Whether it runs silently on 26/27 and after a force-quit [U]. | yes; App Intents need no Siri entitlement [I] | **opt-in daily wake** |
| `beginBackgroundTask` | A short time after leaving the app [V "limited"; ~30 s per Jottacloud/Proton, I] | when the app leaves the screen | yes | finish the current send; too late for a non-discretionary hand-off |

- **Finding new photos.** A `PHPhotoLibrary` change observer only gets changes while the app runs [I]. Persistent
  change history (`fetchPersistentChanges(since:)` with a saved `PHPersistentChangeToken`) tells any wake what changed;
  an expired token means a full rescan [V].
- **Why the PhotoKit extension cannot carry our uploads**, beyond encryption: a job sends the photo's bytes as they
  are, Telegram needs a multipart form, and Telegram's ids come in the answer's body, which jobs don't return.
  **But `processJobs()` is our code**: sealing there is plausible within its limits [U]; a background session from an
  extension needs `sharedContainerIdentifier`, i.e. the App Group [V], and is discretionary [I]. So it could seal and
  enqueue new photos, not only wake us.
- **Also ruled out:** widgets (their own process, 40–70 reloads a day [V], our queue only via an App Group); staying
  alive with silent audio or continuous location (passes outside App Review [I], battery-hungry, a hack).

## 3. What a free Apple ID / SideStore allows

| Capability (Apple's table, "Apple Developer" column) | Free |
|---|---|
| Background modes, App groups, Keychain sharing, Data protection | ✓ [V] |
| Push notifications, Siri, iCloud, Access Wi-Fi info | ✗ [V] |

- An App Group needs a new ID: ours (`group.uz.daemonclient.photos`) did not sign on the personal team (2026-11-19)
  [I]. Each extension needs its own App ID; a free account has 10, each lasting a week [V AltStore FAQ]. Whether
  SideStore keeps an App Group when re-signing [U]; one README says a free ID "may drop" it.
- The session, BG tasks, App Intents and `beginBackgroundTask` need no paid capability [I].

## 4. How other apps do it

| App | E2E | What wakes it | How bytes leave | What it tells people |
|---|---|---|---|---|
| **Ente** | yes | Silent push from its servers, ~30 s; **videos never in the background** [V] | in-app | Keep it open for a big first backup (an option disables auto-lock); force-quit stops it [V] |
| **MEGA** (open source, `master` Dec 2026) | yes | `BGAppRefreshTask` every ≥ 3 h [V code] | **Encrypts each file into chunk files on disk**, each chunk a background `NSURLSession` task (4 sessions: photo/video × mobile data), `discretionary = NO` [V code] | Reviews say it pauses when the phone idles |
| **Proton Drive** | yes | Background time iOS grants, "30 seconds to 4 minutes" [V] | — | Open it regularly; force-closing stops the backup; Wi-Fi [V] |
| **Cryptomator** | yes | none: no automatic camera upload on iOS; a Shortcuts workaround [V] | — | — |
| **Immich** | no | Refresh (+5 min, its own 20 s cap) and processing (network, +15 min, no power rule), running Dart [V code] | through `background_downloader`, a background `URLSession` [I] | The more you open it, the more it runs [V] |
| **Koofr** | no | iOS 26.4+, full photo access [V]; probably the PhotoKit extension [I] | system | iOS decides when [V] |
| **PhotoSync** | no | Geofence arrivals, a charger run at a set time (2 am default), Shortcuts [V] | — | Don't swipe it away [V] |
| **OneDrive** | no | "Bedtime Backup" on Wi-Fi + charger; location recommended to trigger background activity [V] | — | Keep it running; closing it stops uploads [V] |
| **Dropbox** | no | Used significant-location wakes, then dropped them as "not a good way" [V] | — | Background App Refresh [V] |
| **Synology, Google Photos** | no | Old DS photo used geofences [V]; users say Synology Photos must stay open [U]; Google is a reported adopter of the 26.1 extension (press) [U] | — | — |

**The pattern.** No encrypted app gets unattended backup on iOS without push. MEGA **encrypts ahead into files and
lets the system's session carry them** (our plan); Ente fits small photos into 30 s windows, videos wait for the app.

## 5. Telegram Bot API in the background

- **Size.** `sendDocument` takes up to 50 MB as `multipart/form-data` [V]; we measured a 47.1 MB album passing and
  52.4 MB refused, so 45 MB (CORE_PLAN §6b).
- **One album body per task.** A prepared body is the exact multipart bytes on disk. The core builds `sendDocument`
  bodies (`document_request`); it needs the **album** version (`sendMediaGroup`, a `media` field and `attach://`
  parts, ≤ 10 documents): fewer, larger transfers, as Apple asks [V Quinn].
- **Pace.** Telegram: one message a second per chat, 20 a minute in a group [V]; our core: one per 3.5 s, bursts
  of 2. `nsurlsessiond` ignores our pacer, so: one connection per host, `earliestBeginDate` staggered 3.5 s, at most
  15 tasks per wake (D24(5) today; see Q3). A 429 is a normal answer with `retry_after` [V]; we re-queue at the next wake, which
  costs a relaunch.
- **The answer** is a JSON `Message` (or an array) with `message_id` and `document.file_id` [V]. The session spools
  it and delivers it in one piece on relaunch, in `didReceive data` [I: Quinn recalls this working, and our v1 code
  receives it], but it is sometimes missing (Quinn called that a bug) [V thread; our log]. Rules:
  - The delegate writes the raw bytes to disk at once, before parsing.
  - With no body, a bot cannot look the message up (it can't read its channel; v1 asked the server by checksum,
    there is no equivalent). So it is "sent, ids unknown": sent again under new names; `tidy_lost_sends` deletes the
    old copies within Telegram's 48 h delete window [V].
  - Matching answers by part name and size (`part_sent`, D24(2)) makes this safe.
- **Duplicates.** No idempotency key in the Bot API [I]; failed background uploads are not resumed [U, forum]. Every
  lost answer is a possible duplicate, removed by the tidy-up.
- **The token.** The URL holds the bot token, which only `nsurlsessiond` gets (D22's exception). Never put it in
  `taskDescription` or the logs.

## 6. Recommended design: seal ahead, let the system carry, record later

1. **Core API (the main build item):** `backup_prepare(items)` seals a batch, writes its album bodies (≤ 10
   documents, ≤ 45 MB, the thumbnail pack included), journals "handed to the system" and returns path, content type
   and address; `backup_answered(body)` records ids by name and size; `backup_create_ready()` bulk-creates every batch
   whose parts are known. Journal before each step, as `batch.rs`; v1's `PartToSend`/`part_sent` is the pattern.
2. **The queue on disk.** `Application Support/backup-queue` (Caches may be purged), excluded from device backups,
   protection `completeUntilFirstUserAuthentication` so the system can read it while locked [I]. Cap: the smaller of
   2 GB and 10 % of free space (proposal). Newest photos first; videos only at night and if they fit. A sweeper at
   each launch deletes files in neither the journal nor an active task (the 141 GB lesson).
3. **The carrier.** One background session: `isDiscretionary = false`, `sessionSendsLaunchEvents = true`, one
   connection per host, `allowsExpensiveNetworkAccess = !wifiOnly`, `allowsConstrainedNetworkAccess = false` (Low
   Data Mode, D54), `countOfBytesClientExpectsToSend` per task. Everything ready is enqueued in one go, never one task
   per relaunch (the rate limiter).
   - **Hand over while the app is active:** only foreground-created tasks escape the discretionary rule [V], so every
     prepared album goes to the session while the app is in front, except the batch the core is sending. A hand-off
     at scene `.inactive` (the swipe home) counting as foreground: [U].
   - Today's `BackgroundUploader` uses the session only when the app is **not** active, the discretionary case; that
     may explain the 0.1 Mbit/s crawl [I]. To measure: a foreground-created session task against the in-process send.
   - One sender at a time: the in-process path waits while session tasks are pending; session answers count as sends
     (D24(5)).
4. **Which wake does what:**

| Wake | Time | Does |
|---|---|---|
| App open | unlimited | fills the queue; hands it to the session (not discretionary); sends the current batch; records answers; creates on the worker |
| Session relaunch | seconds | saves answer bodies, records them, creates on the worker if quick; starts nothing new |
| Refresh | ≤ 30 s (stop at 20) | records, creates, reads persistent changes, seals 1–5 small photos, enqueues (discretionary) |
| Night processing | minutes, on power | seals videos and the rest up to the cap, enqueues (discretionary, but on power), then the tidy-up (`backup_tidy`), thumbnail packs, offline sync |
| Shortcuts intent (opt-in) | 30 s; longer on iOS 27 | the same as refresh; on 27 it sends whole batches itself, with a Live Activity [U] |
| PhotoKit extension (spike only) | unknown | a wake on new photos; no jobs |

5. **D54 at every wake.** No sealing when the phone is hot (serious or critical), the battery is under 20 % and not
   charging, or Low Power Mode is on; data in flight follows the session's flags. The night job always sets
   `requiresExternalPower = true` (today the "charging only" switch decides it; that switch should govern uploads).
6. **Force-quit.** Transfers are cancelled and nothing wakes the app until it is opened [V]. At the next launch,
   `NSURLErrorBackgroundTaskCancelledReasonKey` says why (force-quit, background updates off, no resources) [V key;
   values I]; the app re-enqueues the files it kept and shows the reason once.
7. **What the person sees.** The D54 line gains "Backing up in the background · 42 ready"; the backup screen, the
   last background activity; a one-time tip (Background App Refresh on, don't swipe Phosphor away, plug in at night);
   an optional Shortcuts guide.

## 7. Risks and what we cannot do

- **Cannot:** silent push; a guaranteed daily time; uploads after a force-quit; PhotoKit jobs for our photos;
  encrypting inside the system's transfer.
- **"On the go" has a limit.** What was prepared and handed over while the app was open keeps going after it closes.
  Photos found at a background wake are queued as discretionary [V], so iOS sends them when it chooses, likely on
  Wi-Fi and power [I]. Only an in-process send (an iOS 27 long-running intent) could beat that [U].
- **Timing is iOS's:** budgets can stall a session for days; test release builds unattached, over days.
- **Disk:** each queued photo is stored twice until it is sent.
- **iCloud-only originals** need downloading before sealing; that only fits the night job [I].
- **Privacy unchanged:** only sealed bytes leave; the bot token reaches `nsurlsessiond` (D22).

## 8. Questions for the operator

1. **The queue's size:** 2 GB or 10 % of free space, whichever is smaller, as proposed?
2. **Mobile data:** allow it (with "Wi-Fi only" off) for albums handed over while the app is open? Background-queued
   ones rarely get it anyway.
3. **D24(5):** amend its 15 tasks a wake to "everything ready, one connection, starts 3.5 s apart"? A 2 GB queue is
   ~45 albums, and each extra relaunch grows the delay.
4. **Shortcuts:** offer the one-time Shortcuts setup as an opt-in?
5. **Location:** "Always" location as a wake-up? Not recommended (Dropbox dropped it; a privacy product).
6. **The PhotoKit extension:** spend an App ID and a new App Group on a spike that tests it as a wake-up and sealer?
7. **"Back up now":** bring back the continued task, only for this button?

## Sources

- Apple, Choosing background strategies: https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app
- Apple, BGProcessingTask: https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask
- Apple, Performing long-running tasks (BGContinuedProcessingTask): https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados
- Apple, Downloading files in the background (rate limiter, file-only uploads): https://developer.apple.com/documentation/foundation/downloading-files-in-the-background
- Apple, `URLSessionConfiguration.background` (force-quit): https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)
- Apple, timeoutIntervalForResource (7 days): https://developer.apple.com/documentation/foundation/urlsessionconfiguration/timeoutintervalforresource
- Apple, sharedContainerIdentifier (extensions): https://developer.apple.com/documentation/foundation/urlsessionconfiguration/sharedcontaineridentifier
- Apple, NSURLErrorBackgroundTaskCancelledReasonKey: https://developer.apple.com/documentation/foundation/nsurlerrorbackgroundtaskcancelledreasonkey
- Apple, Uploading asset resources in the background: https://developer.apple.com/documentation/photokit/uploading-asset-resources-in-the-background
- Apple, PHBackgroundResourceUploadExtension: https://developer.apple.com/documentation/photos/phbackgroundresourceuploadextension
- Apple, PHAssetResourceUploadJobChangeRequest: https://developer.apple.com/documentation/photos/phassetresourceuploadjobchangerequest
- Apple, startMonitoringSignificantLocationChanges: https://developer.apple.com/documentation/corelocation/cllocationmanager/startmonitoringsignificantlocationchanges()
- Apple, AppIntent.supportedModes: https://developer.apple.com/documentation/appintents/appintent/supportedmodes
- Apple, LongRunningIntent (iOS 27): https://developer.apple.com/documentation/appintents/longrunningintent
- Apple, Keeping a widget up to date: https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date
- Apple, Supported capabilities (iOS): https://developer.apple.com/help/account/reference/supported-capabilities-ios/
- Apple, Shortcuts automations: https://support.apple.com/guide/shortcuts/apdfbdbd7123/ios
- Apple, Low Power Mode: https://support.apple.com/en-us/101604
- WWDC19 707, Advances in App Background Execution: https://developer.apple.com/videos/play/wwdc2019/707/
- WWDC25 227, Finish tasks in the background: https://developer.apple.com/videos/play/wwdc2025/227/
- WWDC26 345, App Intents (LongRunningIntent): https://developer.apple.com/videos/play/wwdc2026/345/
- Forums (Quinn, DTS), iOS Background Execution Limits: https://developer.apple.com/forums/thread/685525
- Forums, BGAppRefreshTask gaps (DTS, Dec 2026): https://developer.apple.com/forums/thread/862563
- Forums, scheduler budget stalls (DTS, Oct 2026): https://developer.apple.com/forums/thread/849761
- Forums, Moving to Fewer, Larger Transfers: https://developer.apple.com/forums/thread/14853
- Forums, background upload response body: https://developer.apple.com/forums/thread/756283
- Forums, BGProcessingTask on TestFlight (DTS): https://developer.apple.com/forums/thread/807754
- Forums, BGContinuedProcessingTask expiry (DTS): https://developer.apple.com/forums/thread/804919
- Forums, PhotoKit extension never called: https://developer.apple.com/forums/thread/806834
- Forums, iOS 26 location relaunch after force-quit: https://developer.apple.com/forums/thread/826964
- Forums, background session uploads not resumed: https://developer.apple.com/forums/thread/10239
- Telegram Bot API (10.5, 2026-11-22): https://core.telegram.org/bots/api ; FAQ limits: https://core.telegram.org/bots/faq
- AltStore FAQ, App IDs: https://faq.altstore.io/altstore-classic/app-ids
- Shoebox (PhotoKit extension project): https://github.com/jstdlee/shoebox
- Ente: https://help.ente.io/photos/features/background ; https://help.ente.io/photos/faq/backup-and-sync
- MEGA iOS source: https://github.com/meganz/iOS (`iMEGA/Camera uploads/…TransferSessionManager.m`, `CameraUploadOperation.m`, `CameraUploadBGRefreshManager.swift`)
- Proton Drive: https://proton.me/support/drive-ios-background-uploads
- Cryptomator: https://community.cryptomator.org/t/camera-upload-in-ios-app/9469
- Immich: https://docs.immich.app/features/mobile-backup ; https://github.com/immich-app/immich (`mobile/ios/Runner/Background/`, `mobile/pubspec.yaml`)
- Koofr: https://koofr.eu/blog/posts/understanding-background-auto-upload-on-ios
- PhotoSync: https://www.photosync-app.com/support/ios/answers/how-do-i-automatically-transfer-photos-once-a-day ; https://www.photosync-app.com/support/ios/answers/how-does-the-autotransfer-feature-work-in-photosync
- OneDrive: https://support.microsoft.com/en-gb/office/automatically-save-photos-and-videos-with-onedrive-on-ios-74d406bb-71d0-47c0-8ab8-98679fa1b72e ; https://support.microsoft.com/en-us/onedrive/troubleshoot-onedrive-mobile-app-problems
- Dropbox: https://help.dropbox.com/installs-integrations/mobile/location-data ; https://www.dropboxforum.com/discussions/101001014/no-iphone-background-photo-upload/573056
- Synology DS photo: https://kb.synology.com/en-au/DSM/help/DSphoto/iPhone
- Google Photos (press): https://www.bgr.com/2008006/ios-26-1-background-upload-update/
