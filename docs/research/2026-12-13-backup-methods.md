# How professional photo apps run their backup, and what ours should do (Mac, 2026-12-13)

The operator, 2026-12-13: *"no actaully cancel this photosh shown only in backup thingy, I need like methody for how
backup works and like how we implement it from professional apps maybe also a little notice saying backup is paused
like iphone app? or smth idk research plsss"*. (The "phone photos only while backup is on" change was reverted, not
committed.)

Builds on D49 (the backup status line), E1 in `docs/mobile/plans/K8-bugs.md` (the status redesign) and the settings
survey in `2026-12-07-on-device-ml-and-settings.md`. Facts below were checked on 2026-12-13; each names its source.

## 1. What the professional apps do

### Apple Photos (iCloud Photos), the model

- **Where the status lives:** Photos → Collections → the profile button shows the library's status.
- **It names why it is paused** (Apple's support article), each with its own message:

  | Reason | What Apple says |
  |---|---|
  | Low Power Mode, Low Data Mode | paused to save battery or data; "Sync Now" forces it, or it resumes by itself after a few minutes |
  | Low Battery | below 20 % |
  | Needs to Cool Down | paused to protect the phone from overheating |
  | Optimizing Battery Power / System Performance | paused for power or performance |
  | Poor Network Connection | paused for the connection |

- **The pattern:** one short line saying *why*, one action (*Sync Now*), and it resumes by itself when the reason
  goes away.

### Google Photos

- Item states: "Backup complete", "Backing up", "Backup paused", "Waiting for Wi-Fi", "Waiting for connection"
  (Google's help).
- **Progress** is the number of items left. The status opens from the profile picture. Mobile data can be allowed.

### Ente (end-to-end encrypted, like us)

- **In the background on iOS:** its servers send silent pushes that wake the app for about 30 seconds. Videos
  wait for the app to be opened.
- **Large backups:** a foreground "backup mode" is offered when 50 or more files are waiting. Keep the app open
  on Wi-Fi and power.
- Wi-Fi only by default.
- **Status page:** backed up, pending, errors.

### Immich

- Backs up when the app opens or comes back, and "periodically in the background". iOS decides when; the more the
  app is opened, the more often it runs (its docs).

### What iOS offers (2026)

| Mechanism | What it does | For us |
|---|---|---|
| `BGProcessingTask` | runs when iOS chooses (e.g. overnight, on power) | **have it**; developers report it rarely runs in release builds |
| Background `URLSession` | iOS finishes file transfers while the app sleeps | **have it** (`BackgroundUploader`) |
| `BGContinuedProcessingTask` (iOS 26) | a task the person starts in the app keeps going after they leave it, with a system progress banner | **have it** ("Backing up photos"); reports of it ending when the phone locks |
| PhotoKit background upload extension (iOS 26.1; iOS 27 `PHBackgroundResourceUploadJobExtension`) | iOS uploads a photo's resource to a URL by itself, even with the app closed, up to `jobLimit` jobs | **cannot carry our backups.** A job is "upload this `PHAssetResource` to this `NSURLRequest`" (the SDK headers): iOS sends the file as it is, and nothing can encrypt it on the way. Our photos leave the phone encrypted, and the server never sees a photo. Reports: iCloud-optimised photos are skipped; uploads did not start on 26.2. |
| PhotoKit download-only jobs (iOS 26.4) | iOS downloads an iCloud-only original to the phone in the background | **useful:** photos kept only in iCloud (Optimize iPhone Storage) could be fetched ahead of the backup, which today waits for the app |
| `preventsExpensiveNetworkAccess` (iOS 27) | those jobs only on Wi-Fi | with the downloads above |

## 2. What ours does today (`BackupEngine`)

- **Have:**
  - Wi-Fi only (default on), charging only, and a pause the person sets ("until").
  - The consent per account; a daily limit (D46).
  - The continued task, the overnight task and the background session.
  - The status line in the library (D49) and the backup screen.
  - "Backup not started: <why>" in the log.
- **Missing, compared with Apple and Google:**
  1. **The phone's own reasons to wait:** Low Power Mode, battery under 20 % (not charging), the phone too warm,
     Low Data Mode or a constrained network, no connection. Today it runs, or fails, regardless.
  2. **One notice that says why** and gives the one action that helps. The status line says what it does, not
     why it is not doing it.
  3. **Resuming by itself** when the reason goes away (power plugged in, Wi-Fi back, the phone cooled down).

## 3. Proposal

### A. One state, everywhere

The core of the method is **one list of states**. The engine decides the state, and the status line, the backup
screen and the log all show that same state, so they can never disagree (E1).

| State | When | The notice (one line) | Its action |
|---|---|---|---|
| Up to date | nothing left | "Backed up · Updated just now" | — |
| Backing up | sending | "Backing up 120 of 4,310 · 2.1 MB/s · 25 min left" | Pause |
| Getting photos ready | downloading iCloud-only originals | "Getting photos from iCloud · 12 left" | — |
| Paused by you | "Pause for a day" | "Backup paused until 14:05" | Resume |
| Waiting for Wi-Fi | Wi-Fi only, on mobile data | "Waiting for Wi-Fi" | Use mobile data once |
| No connection | offline | "Waiting for a connection" | — |
| Low Power Mode | `ProcessInfo.isLowPowerModeEnabled` | "Paused: Low Power Mode" | Back up now |
| Low battery | under 20 % and not charging | "Paused: battery low" | Back up now |
| Too warm | thermal state serious or critical | "Paused: iPhone needs to cool down" | — (resumes by itself) |
| Low Data Mode | the network is constrained | "Paused: Low Data Mode" | Back up now |
| Waiting for the charger | "charging only" and unplugged | "Waits for the charger" | Back up now |
| Needs you | consent, a full account, a storage error | "Backup needs attention" | Open |
| Off | switched off | "Backup is off" | Turn on |

### B. The notice, like the iPhone's

- The library's status line (D49) shows the state's line, with the backup symbol tinted for "paused" states.
  It is one glass line under the title, as now.
- Tapping it opens the backup screen, where the same line has its action button.
- When the state is "Up to date", the line goes after a few seconds, as Photos' status does.

### C. Pausing and resuming by itself

- The engine listens for:
  - Low Power Mode changes;
  - the battery level and state;
  - thermal state changes;
  - the network path (`NWPathMonitor`: Wi-Fi, expensive, constrained).
- It pauses when a reason starts and resumes when it ends, with no new run needed.
- **"Back up now" overrides** Low Power Mode, low battery, Low Data Mode and waiting for the charger, for this run
  only, like Apple's "Sync Now". Heat is never overridden.

### D. The method in the background

1. **In the app:** batches through the core, as now.
2. **A big backup the person starts** ("Back up now", or the first backup): the continued task with iOS's progress
   banner, as now, plus the states above inside it.
3. **Overnight:** the processing task on power, as now.
4. **New, iOS 26.4+:** download-only PhotoKit jobs fetch iCloud-only originals ahead of time, on Wi-Fi, so the next
   run can send them at once. Today these wait for the app (`onlyInICloud`).
5. **Not used:** the PhotoKit upload extension, because it sends photos unencrypted.

### E. Order

1. States and the notice (A, B): engine and UI; a unit test for the state picked by each condition.
2. Pausing and resuming by itself (C).
3. Download-only jobs for iCloud-only photos (D4), on the operator's phone first, since the Simulator has no iCloud
   library.

## 4. For the operator — answered 2026-12-13 (D54): the device pauses on by default; "Up to date" hides after a few seconds. Built the same day (A, B, C).

- **Q1.** Do the device pauses (Low Power Mode, battery under 20 %, Low Data Mode) apply by default, as on the
  iPhone? Recommended: yes, each with "Back up now".
- **Q2.** Does "Up to date" hide itself after a few seconds, as Photos' status does? Recommended: yes.

## Sources

- Apple, "If your iCloud Photos aren't syncing or syncing with iCloud is paused": https://support.apple.com/en-gb/101559
- Google Photos, "My photos aren't backing up": https://support.google.com/photos/answer/6174018
- Ente, background sync and backup: https://help.ente.io/photos/features/background , https://help.ente.io/photos/features/backup-and-sync
- Immich, mobile backup: https://docs.immich.app/features/mobile-backup
- `BGContinuedProcessingTask`: https://developer.apple.com/forums/thread/796138 , https://developer.apple.com/forums/thread/796915
- PhotoKit background uploads: the iOS 27.2 SDK headers (`PHAssetResourceUploadJob.h`, `PHAssetResourceUploadJobChangeRequest.h`, `PHAssetResourceUploadJobOptions.h`, the Photos Swift interface); https://www.neowin.net/news/apple-quietly-opens-up-background-photo-backups-to-third-party-apps-with-ios-261/ ; https://github.com/jstdlee/hongyan ; https://github.com/immich-app/immich/discussions/23358
