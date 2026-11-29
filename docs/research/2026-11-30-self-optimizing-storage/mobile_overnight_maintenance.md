# Running long maintenance overnight while charging: iOS 26/27 and Android 14/15/16

Scope: how a native iPhone app (SwiftUI/UIKit) and an Android app (Kotlin/Compose), both over a Rust core, can run resumable maintenance overnight while charging. The work is network transfers to Telegram, AES-GCM, image work, and later on-device ML. Researched 2026-11-30.

Version flags in short:
- `BGContinuedProcessingTask` is iOS/iPadOS 26+.
- Android: UIDT jobs are Android 14+ (API 34). The `dataSync`/`mediaProcessing` 6h/24h timeout applies to apps targeting Android 15+ (API 35). Android 16 (API 36) changed JobScheduler quotas for **all** apps.
- I found **nothing iOS 27-specific**. See Gaps.

---

## iOS: which scheduling APIs fit overnight maintenance, what are their constraints, and how much runtime do they give?

### Takeaway
The only iOS API built for *automatic* overnight maintenance is `BGProcessingTask`, with `requiresExternalPower = true` and `requiresNetworkConnectivity = true`:
- **Runtime:** Apple promises only "several minutes" per launch. On external power it switches off the CPU monitor.
- **Timing:** it runs only when the device is idle, typically locked overnight. It is killed the moment the user picks up the phone.
- **Scheduling:** the system, not the app, decides if and when it runs.

iOS 26's `BGContinuedProcessingTask` cannot be the overnight engine:
- Apple explicitly excludes "maintenance, backups, or photo syncing".
- It must start from a user tap.
- It must report progress about every 30 s or it is marked stalled.

Background `URLSession` transfers are always discretionary when started from the background, and can be held back by system energy/data budgets for days.

### Cited Findings

**BGProcessingTask / BGProcessingTaskRequest (iOS 13+)**
- Apple's abstract: "A request to launch your app in the background to execute a processing task that can take minutes to complete." The page states no numeric runtime limit. — [Apple: BGProcessingTaskRequest](https://developer.apple.com/tutorials/data/documentation/backgroundtasks/bgprocessingtaskrequest.json)
- Use: "for long data updates, processing data, and app maintenance. Although processing tasks can run for minutes, the system can interrupt the process. Add an expiration handler..." It needs the `processing` value in `UIBackgroundModes`. — [Apple: BGProcessingTask](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask.md)
- **Idle-only, killed on use:** "Processing tasks run only when the device is idle. The system terminates any background processing tasks running when the user starts using the device. Background refresh tasks aren't affected." — [Apple: BGProcessingTask](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask.md)
- **Runtime budget (WWDC19):** "Background processing tasks give your apps several minutes of runtime at system friendly times so you can do that deferrable maintenance-level work ... such as on-device, Core ML, training and inference in the background." — [WWDC19 707 Advances in App Background Execution](https://developer.apple.com/videos/play/wwdc2019/707/)
- **Time is per launch, not per task:** "that time is allotted per launch, not per task, so you should be prepared to concurrently handle all the tasks you're given in the time allotted." — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **CPU monitor off on power:** Apple described CPU Monitor, which "automatically terminates apps that use too many CPU cycles in the background". It said: "we're giving you the ability to turn that off for the duration of your processing task so you can take full advantage of the hardware while the device is plugged in." `requiresExternalPower = true` "is also how you'll disable CPU monitor for CPU intensive tasks." — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **requiresExternalPower:** the system "may tend to launch apps while they're plugged in and on charger anyway". For intensive work "we highly recommend that you set this to true". — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **requiresNetworkConnectivity:** it "defaults to false". Set it to true if the task needs network, "because otherwise we may launch your task at a time where there is no network". — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **Runs while locked, after first unlock:** "make sure that any files you need to access during a processing task are accessible when the device is locked because that's the time when we'll typically launch your task. We do guarantee that we won't start your task until the user first unlocks their device." — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **earliestBeginDate:** "don't set it too far in the future. If you set it too far in the future and the user doesn't come back to your app in the meantime, we may choose to not launch your task at all ... keep earliest begin date ... down to a week or less." — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **Expiration:** "when your time is almost out, we'll warn you and give you a chance to quickly wrap everything up". "The system may also choose to terminate your task early in case the system decides the conditions are no longer sufficient". The app must still call `setTaskCompleted`, or "the system may actually terminate my app, and that will impact launch performance later". — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **submit() blocks:** `BGTaskScheduler.submit` "is a blocking, synchronous call". Call it off the main thread at launch. — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **Registration timing (WWDC25):** "You must register BackgroundTasks immediately during launch" (this applies to refresh and processing tasks). — [WWDC25 227 Finish tasks in the background](https://developer.apple.com/videos/play/wwdc2025/227/)
- **DTS on control and rescheduling:**
  - "You can tell the system when NOT to run the task, but you CANNOT control when the task is actually going to run ... this means you can create configurations that will NEVER fire."
  - On rescheduling a BGProcessingTask: "'active' rescheduling ends up reducing your tasks priority", and "'Old enough' task are eventually (silently) discarded".
  - Recommendation: "reschedule BGProcessingTask's which haven't fired after ~7 days".
  - Source: Kevin Elliott, Apple DTS. — [Apple Forums 777033](https://developer.apple.com/forums/thread/777033)
- **DTS on gaming earliestBeginDate:** setting it to 1–2 AM does not help. "the timing here is about when your app needs/wants the data, NOT when you think the system 'ought' to run it. Trying to 'game' the timing like this just ends up introducing odd edge cases and failures". — [Apple Forums 777033](https://developer.apple.com/forums/thread/777033)
- **Quinn (DTS):** "To request extended background execution time, typically delivered overnight when the user is asleep, use the `BGProcessingTaskRequest` class." — [Apple Forums 685525 iOS Background Execution Limits](https://developer.apple.com/forums/thread/685525)
- **Force-quit:** when the user swipes the app away, "iOS also sets a flag that prevents the app from being launched in the background. That flag gets cleared when the user next launches the app manually ... there's no documented way for your app to override the user's choice". However: "In some circumstances iOS will not honour this flag. The exact cases ... are not documented and have changed over time." A forum thread titled "BGProcessingTaskRequest executing even after force-quit from App Switcher" also exists. — [Apple Forums 685525](https://developer.apple.com/forums/thread/685525); [Apple Forums 793189](https://developer.apple.com/forums/thread/793189)

**BGAppRefreshTask**
- "your app will get 30 seconds of run time, each time it's launched". Frequency "depends on how the user has historically used your app", and "an app that isn't used as frequently may not launch as frequently". Each request covers one launch, so reschedule inside the handler. — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- "The system aligns these tasks with app usage history." — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- Quinn: "if you expect that the app refresh mechanism will grant you background execution time, say, every 15 minutes, you'll be disappointed. In fact, there are common scenarios where it won't grant you _any_ background execution time at all!" — [Apple Forums 685525](https://developer.apple.com/forums/thread/685525)

**beginBackgroundTask**
- This API is for work that "may be irrecoverable should it be interrupted and left incomplete", such as saving state or closing DB connections. It is a short bridge, not a long-running mode. — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- Quinn: it prevents suspension "for a short period of time". The post gives no number. — [Apple Forums 685525](https://developer.apple.com/forums/thread/685525)

**BGContinuedProcessingTask (iOS/iPadOS 26+)**
- **What it is:** it lets an app continue foreground-started work after backgrounding, with system UI showing progress. Journal's export is Apple's example. — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- **User-initiated only:** "Continue processing tasks always start with an explicit action that someone performs in your app, like a button tap or gesture." Automatic work such as "maintenance, backups, or photo syncing" is out of scope, and "Doing this unexpected work may lead to your app's task being canceled." — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- **Live Activity UI:** the request's `title` and `subtitle` are shown in a Live Activity, where the person can cancel. The app must run the task "only in response to someone's action, such as tapping a button". — [Apple: Performing long-running tasks on iOS and iPadOS](https://developer.apple.com/tutorials/data/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados.json)
- **Progress is mandatory:**
  - "tasks that do not report any progress will be expired".
  - If progress is slow, "the system will prompt the initiator, asking if they want the work to continue". — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
  - Under resource pressure, the system prioritizes terminating tasks that show minimal progress. — [Apple: Performing long-running tasks](https://developer.apple.com/tutorials/data/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados.json)
- **Progress cadence:** about 30 s, unpublished. A `dasd` log showed "Task has not reported progress within expected cadence, marking stalled". DTS: "We haven't published an actual number, but I believe it's ~30s", and "progress reporting here is also about telling the system you're still active". — [Apple Forums 805554](https://developer.apple.com/forums/thread/805554)
- **Real-world failure:** a developer downloading about 250 files (10–40 MB each, up to 10 GB) saw 10 GB jobs "usually expired within seconds of backgrounding". They concluded the API suits CPU-bound work with predictable progress, not network-bound work, and that it "doesn't distinguish between user cancellation and system cancellation". DTS said the team "is aware of and plans to address" the cancellation issue. — [Apple Forums 805554](https://developer.apple.com/forums/thread/805554)
- **Strategies:**
  - The default `.queue` puts the task "to the back of the queue" if it can't run now.
  - `.fail` rejects it immediately.
  - Registration can be deferred until intent is expressed, unlike other BG tasks.
  - Info.plist identifiers support a `.*` wildcard suffix. — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- **Background GPU:** this needs the `com.apple.developer.background-tasks.continued-processing.gpu` entitlement. Check `BGTaskScheduler.supportedResources.contains(.gpu)` before setting `requiredResources = .gpu`. "Any requests for unavailable resources will be rejected upon submission." — [Apple: Performing long-running tasks](https://developer.apple.com/tutorials/data/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados.json); [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- **Priority:** the task "may receive a lower quality of service" in the background, and gets boosted when the app returns to the foreground. — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- **Force-quit cancels it silently:** the system cancels running tasks if the person closes the app in the app switcher, "and the app receives no cancellation indication in that case". — [Apple: Performing long-running tasks](https://developer.apple.com/tutorials/data/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados.json)
- No explicit maximum runtime is published. — [Apple: Performing long-running tasks](https://developer.apple.com/tutorials/data/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados.json); [Apple Forums 805554](https://developer.apple.com/forums/thread/805554)

**Background URLSession**
- **isDiscretionary:**
  - "the system might delay transferring large files until the device is plugged in and connected to the network via Wi-Fi."
  - It applies only to transfers started in the foreground. "For transfers started while your app is in the background, the system always starts transfers at its discretion — in other words, the system assumes this property is `true`."
  - The default is `false`. — [Apple: isDiscretionary](https://developer.apple.com/tutorials/data/documentation/foundation/urlsessionconfiguration/isdiscretionary.json)
- WWDC19 suggests a discretionary background session with an expected workload size for large deferrable downloads, "at some point when the device is charging and idle". — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- **Uploads:**
  - "background sessions only support uploading from a file". For resumable uploads, "the only limit is the available disk space".
  - DTS cautions that "Resumable uploads are not exactly the well-trodden path".
  - Source: Apple DTS. — [Apple Forums 849761](https://developer.apple.com/forums/thread/849761)
- **Budget stalls (real-world):** a developer with 20 GB+ uploads saw `dasd` reject transfers under "Energy Budget Policy" (`Required:1.00, Observed:0.00`) and "Data Budget Policy", even with the app foregrounded at 68% battery and Low Power Mode off. Uploads succeeded on external power and were rejected again after unplugging. Recovery took "about 24 hours to several days". DTS: "iOS's power management policy is largely considered an implementation detail. It has changed in the past and it'll likely change in the future." — [Apple Forums 849761](https://developer.apple.com/forums/thread/849761)
- **Inside a BGProcessingTask:**
  - Use a standard session for transfers you want done "now". A discretionary background session inside a BGProcessingTask trickled about 140 kB per 15 s and timed out after about 4 min.
  - DTS rule of thumb: `timeoutIntervalForResource` "should generally be in 'days+', never minutes. That's particularly true in BGProcessingTask, since the background session is effectively deffering downloads into the same execution window you're running in."
  - Source: Kevin Elliott, DTS. — [Apple Forums 777033](https://developer.apple.com/forums/thread/777033)

**Low Power Mode, thermal state, user levers**
- People "influence scheduling by toggling settings like Low Power Mode, Background App Refresh, and Low Data Mode". Scheduling weighs "network availability, CPU load, device activity, thermal state, and battery level". Background execution is "opportunistic, often discretionary, and tightly managed". iOS 26's Battery Settings show "detailed app-specific breakdowns". — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- Apple's Foundation docs describe Low Power Mode as the system "Pausing discretionary and background activities". This comes from a search-result summary of the `isLowPowerModeEnabled` doc, which I did not fetch directly. — [Apple: isLowPowerModeEnabled](https://developer.apple.com/documentation/foundation/processinfo/islowpowermodeenabled.md)
- **Apple's thermal playbook** (also from a search-result summary, not fetched directly):
  - At *fair*: "Defer work for which a person doesn't immediately need the results".
  - At *serious*: "Reduce networking and location activity, screen updates, and animations".
  - At *critical*: reduce or stop all work. — [Apple: Responding to power notifications](https://developer.apple.com/documentation/xcode/responding-to-power-notifications.md)

**How Apple's own Photos does it**
- **Pet detection:** the "iPhone or iPad must be locked and connected to power during the detection process". This "could happen quickly or take up to a few days to complete". — [Apple Support 105081 People & Pets](https://support.apple.com/en-us/105081)
- **iCloud Photos:** Apple advises users to "connect your device to power and to Wi-Fi, then let the device sync uninterrupted overnight". — [Apple Support 101559 iCloud Photos syncing](https://support.apple.com/en-us/101559)
- **Anecdote (iOS 10):** a battery case did not count as power. On a direct charger, a full library took about 2 hours and the phone got hot. — [Apple Community 7666557](https://discussions.apple.com/thread/7666557)

### Inferences
- **Overnight engine:**
  - One `BGProcessingTaskRequest` identifier, with `requiresExternalPower = true` (needed to escape the CPU monitor for AES and image work) and `requiresNetworkConnectivity = true`.
  - Re-submit at every launch, and on completion if work remains.
  - Keep `earliestBeginDate` at or under a week, and don't churn reschedules.
  - Budget for "minutes per night, maybe zero some nights" rather than hours.
- **Data protection (inference, not stated by any source):** WWDC19 says the task typically launches while the device is locked, after first unlock. The core's SQLite DB, staging files and Keychain items holding AES keys must therefore use after-first-unlock classes (`NSFileProtectionCompleteUntilFirstUserAuthentication` / `kSecAttrAccessibleAfterFirstUnlock`). Otherwise the job cannot open its DB or decrypt.
- **User-tapped path:** `BGContinuedProcessingTask` fits a user-tapped "Optimize now" button, mainly for CPU-bound repack and verify with smooth progress. It is a poor fit for multi-GB network-bound Telegram transfers. If used, report byte-level progress at least every few seconds.
- **Rust core networking (inference):** a transfer done inside the core over its own sockets lives only as long as the BGProcessingTask window. Handing a file to a background `URLSession` lets `nsurlsessiond` carry it past the window, but only for plain HTTP(S) requests built as a file on disk (e.g. Telegram Bot API multipart upload). That conflicts with doing all networking inside the Rust core. Treat it as a design trade-off, and prototype it first: DTS warns resumable uploads are off the well-trodden path.
- **Foreground mode (inference):** iOS has a "bedside" option. The user leaves the app open on a "Night maintenance" screen while plugged in, with the idle timer disabled and a black screen. The app then runs in the foreground with no background budget. Google Photos' Android teardown (next section) shows Google using this exact pattern.

### Gaps
- **No primary measurement of nightly runtime:** I found no Apple- or developer-published measurement of how many minutes a `BGProcessingTask` actually gets per night, or how many nights out of N it fires. Apple says only "several minutes"/"minutes". One blog claims "up to a few minutes, rare" and "three to eight runs per day" for refresh, with no data basis ([alicinaroglu.dev](https://alicinaroglu.dev/bgtaskscheduler-in-the-wild-what-actually-works-in-production/)). Treat it as anecdotal.
- **iOS 27:** nothing iOS 27-specific about BackgroundTasks was found. Verify against WWDC26 sessions and the iOS 27 SDK diffs.
- **Unverified deprecation:** the doc metadata reportedly marks `BGTaskScheduler.submit(_:)` as deprecated. I did not confirm this, nor find what replaces it. Check the current Xcode SDK.
- **Low Power Mode thresholds:** whether Low Power Mode blocks `BGProcessingTask` outright, and at what thermal level the system expires it, is undocumented. DTS calls power policy "an implementation detail".
- **Photos people recognition:** only pet detection is documented as "locked and connected to power". The people-recognition gating is unconfirmed.
- **No maximum runtime for `BGContinuedProcessingTask`:** none is published, and estimate-based expiry was not confirmed.
- **Debugger launch command:** Apple's debugger command for forcing a BG task launch during development was not verified in this pass.

---

## Android: WorkManager constraints, execution limits, long-running/FGS workers, UIDT jobs, Doze/standby, and how Google Photos does it

### Takeaway
- **While charging, regular jobs (WorkManager/JobScheduler) have no cumulative standby-bucket quota**, except in the *restricted* bucket.
- **But each job run is still limited to about 10 minutes**, after which it is stopped and rescheduled.
- **The robust overnight design is chained or periodic WorkManager work** with `setRequiresCharging(true)` plus `NetworkType.UNMETERED` (optionally battery-not-low and storage-not-low), each run finishing well under 10 minutes.

The other options are traps for an automatic overnight job:
- **UIDT jobs (Android 14+):** user-initiated only, must be scheduled while the app is visible, and only for data transfer.
- **Long-running/FGS workers:** hit Android 12+ background-start restrictions, the Android 15 `dataSync` cap of 6h per 24h, and Android 16 job-quota accounting.

Even Google Photos' upcoming "Overnight backup" keeps the app in the **foreground** with the screen blacked out.

### Cited Findings

**WorkManager / JobScheduler basics**
- WorkManager is "For scheduling tasks with duration less than 10 minutes that should execute when the app is not visible". For non-urgent downloads, "specify that the job should run while the device is charging and connected to an unmetered network". "WorkManager is free to cancel and retry a job if necessary ... Make sure you design and test your workflow to make sure the cancel-and-retry cycle works properly." — [Android: Data transfer options](https://developer.android.com/develop/background-work/background-tasks/data-transfer-options)
- Long-running (FGS) workers "can support work that takes longer than 10 minutes by creating a foreground service". This "means that it is subject to the same restrictions as a foreground service and jobs, including restrictions on launching from the background and execution limits (jobs taking longer than 10 minutes will be rescheduled by the system)." — [Android: Data transfer options](https://developer.android.com/develop/background-work/background-tasks/data-transfer-options)
- Periodic work runs "*roughly*" at the requested interval, "but does not guarantee a specific time". — [Android: Data transfer options](https://developer.android.com/develop/background-work/background-tasks/data-transfer-options)
- **Constraints API:** `setRequiresCharging`, `setRequiresDeviceIdle` ("device should be idle"), `setRequiresBatteryNotLow`, `setRequiredNetworkType` (default `NOT_REQUIRED`), `setRequiresStorageNotLow`, and `setRequiredNetworkRequest` (WorkManager 2.10.0+, API 28+). All default to false. — [AndroidX: Constraints.Builder](https://developer.android.com/reference/androidx/work/Constraints.Builder)
- WorkManager uses JobScheduler when the app is not visible, "and workers are thus impacted by job resource limits". — [Android: Power management resource limits](https://developer.android.com/topic/performance/power/power-details)

**Device state: charging removes the cumulative job quota**
- Charging row of the device-state table:
  - Jobs: "No execution limits except for *restricted* standby bucket".
  - Network: "No restrictions". — [Android: Power management resource limits](https://developer.android.com/topic/performance/power/power-details)
- "if the device is charging, the system allows apps in the *rare* standby bucket to execute jobs for longer than 10 minutes in a rolling 24-hour period." — [Android: Power management resource limits](https://developer.android.com/topic/performance/power/power-details)
- "Screen off and doze is active" row: job execution "is deferred to doze maintenance window", and network is "Restricted during doze". — [Android: Power management resource limits](https://developer.android.com/topic/performance/power/power-details)

**App Standby buckets (regular jobs / expedited jobs)**

These figures are "approximate" and "not a guarantee", and "subject to change". — [Android: Power management resource limits](https://developer.android.com/topic/performance/power/power-details)

| Bucket | Regular jobs | Expedited jobs |
|---|---|---|
| Active | up to 20 min per rolling 60 min (*new in Android 16*; before that, no limit) | up to 30 min per 24 h |
| Working set | 10 min per 4 h | 15 min per 24 h |
| Frequent | 10 min per 12 h | 10 min per 24 h |
| Rare | 10 min per 24 h (network "Disabled") | 10 min per 24 h |
| Restricted | once per day for up to 10 min | 5 min per 24 h |

- If the user manually unrestricts app battery, the job "Execution limit is generous" on Android 16. Before Android 16 there was no limit. Running an FGS no longer lifts job limits in Android 16. — [Android: Power management resource limits](https://developer.android.com/topic/performance/power/power-details)

**Android 16 (API 36) JobScheduler quota changes, affecting all apps**
- **Factors:**
  - "active standby buckets will start being enforced by a generous runtime quota".
  - "Jobs started while the app is visible to the user and continues after the app becomes invisible, will adhere to the job runtime quota".
  - "jobs that are executing concurrently with a foreground service will adhere to the job runtime quota. If you're leveraging jobs for user initiated data transfer, consider using user initiated data transfer jobs instead."
  - Scope: this "impacts tasks scheduled using WorkManager, JobScheduler, and DownloadManager". — [Android 16 behavior changes (all apps)](https://developer.android.com/about/versions/16/behavior-changes-all)
- **Debugging:** use `WorkInfo.getStopReason()` / `JobParameters.getStopReason()`, and the new `JobScheduler#getPendingJobReasonsHistory`. adb overrides exist: `OVERRIDE_QUOTA_ENFORCEMENT_TO_TOP_STARTED_JOBS`, `OVERRIDE_QUOTA_ENFORCEMENT_TO_FGS_JOBS`, and `am set-standby-bucket` / `get-standby-bucket`. — [Android 16 behavior changes (all apps)](https://developer.android.com/about/versions/16/behavior-changes-all)
- WorkManager long-running worker docs: "Starting with Android 16, long running workers (which use foreground services) can exhaust your app's job quota. If this happens, you can try launching the foreground service directly instead of using WorkManager." — [Android: Long-running workers](https://developer.android.com/develop/background-work/background-tasks/persistent/how-to/long-running)

**Long-running workers / foreground services**
- Long-running workers "can run longer than 10 minutes". The examples include "bulk uploads or downloads (that cannot be chunked), crunching on an ML model locally". WorkManager runs an FGS with a notification, via `setForeground()` / `setForegroundAsync()`. Apps targeting Android 14+ "must specify a foreground service type for all long-running workers". — [Android: Long-running workers](https://developer.android.com/develop/background-work/background-tasks/persistent/how-to/long-running)
- **Background-start ban (Android 12+):** "Apps that target Android 12 (API level 31) or higher can't start foreground services while the app is running in the background, except for a few special cases". Violations throw `ForegroundServiceStartNotAllowedException`. — [Android: Restrictions on starting FGS from background](https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start)
  - Relevant exemptions:
    - "The user turns off battery optimizations for your app".
    - A high-priority FCM message (which can be downgraded).
    - An exact alarm "to complete an action that the user requests".
    - A user interaction with a notification or widget.
    - BOOT_COMPLETED, restricted for some types from Android 15.
    - `SYSTEM_ALERT_WINDOW`, which on Android 15+ also requires a visible overlay. — [Android: Restrictions on starting FGS from background](https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start)
- **dataSync / mediaProcessing timeout (apps targeting Android 15+):**
  - The system "permits `dataSync` and `mediaProcessing` foreground services to run for a total of 6 hours in a 24-hour period", then calls `Service.onTimeout(int, int)`.
  - The app has "a few seconds" to call `stopSelf()`, or gets `RemoteServiceException: "A foreground service of type [service type] did not stop within its timeout"`.
  - The limit is tracked separately per type and shared by all services of that type. "if the user brings the app to the foreground, the timer resets".
  - After exhaustion, starting another throws `ForegroundServiceStartNotAllowedException` ("Time limit already exhausted for foreground service type dataSync").
  - Test commands: `adb shell am compat enable FGS_INTRODUCE_TIME_LIMITS <pkg>` and `device_config put activity_manager data_sync_fgs_timeout_duration <ms>`.
  - `mediaProcessing` was added in Android 15. — [Android: FGS timeouts](https://developer.android.com/develop/background-work/services/fgs/timeout)
- `mediaProcessing` is for "Encoding or decoding a media file", and the system allows it "roughly 6 hours". `shortService` is "File processing under 3 minutes". — [Android: Data transfer options](https://developer.android.com/develop/background-work/background-tasks/data-transfer-options)

**User-initiated data transfer (UIDT) jobs (Android 14+, JobScheduler only)**
- **What they are:** "UIDT jobs are intended for longer-duration data transfers that are initiated by the device user". They "require a notification, start immediately, and may be able to run for an extended period of time as system conditions allow". — [Android: UIDT](https://developer.android.com/develop/background-work/background-tasks/uidt)
- **Scheduling:** they "must be scheduled while the application is visible to the user", or when the app may start activities from the background. If not, the job fails with `RESULT_FAILURE`. — [Android: UIDT](https://developer.android.com/develop/background-work/background-tasks/uidt)
- **Setup:**
  - Requires the `RUN_USER_INITIATED_JOBS` permission, `setUserInitiated(true)`, and `JobService.setNotification()`.
  - `setEstimatedNetworkBytes()` is recommended: "The system may also use the provided estimated payload size to determine how long the job executes."
  - Allowed constraints include `setRequiresCharging()`, `setRequiresBatteryNotLow()`, `setRequiredNetworkType()` and `setRequiresStorageNotLow()`.
  - "There is currently no Jetpack library that supports UIDT jobs" (no WorkManager wrapper). — [Android: UIDT](https://developer.android.com/develop/background-work/background-tasks/uidt)
- **Quotas and stops:** UIDT jobs "are unaffected by App Standby Buckets quotas". The system still stops one when:
  - a constraint is no longer met;
  - it "has run for longer than necessary to complete the data transfer task";
  - the thermal state rises;
  - memory is low.
  - A user Stop in Task Manager "Terminates your app's process immediately ... Doesn't call `onStopJob()`". "Make sure that your app can persist the data transfer state even if `onStopJob()` isn't called." — [Android: UIDT](https://developer.android.com/develop/background-work/background-tasks/uidt)
- **When to use:** only if "The user began the data transfer", progress must be shown, and interruption is detrimental. "If any of these conditions is not satisfied, you should use WorkManager instead." — [Android: Data transfer options](https://developer.android.com/develop/background-work/background-tasks/data-transfer-options)
- **Case study:** Google Maps improved download reliability by 10% with UIDT. — [Android Developers Blog (linked from UIDT doc)](https://android-developers.googleblog.com/2024/09/google-maps-improved-download-reliability-user-initiated-data-transfer-api.html)
- **Testing:** `adb shell cmd jobscheduler run -f <pkg> <jobId>` and `adb shell cmd jobscheduler timeout <pkg> <jobId>`. — [Android: UIDT](https://developer.android.com/develop/background-work/background-tasks/uidt)

**How Google Photos schedules backup**
- **Charging-only option removed:** Google Photos removed its "back up only while charging" option in 2017. — [9to5Google 2017](https://9to5google.com/2017/06/22/google-photos-2-17-back-up-charging-android-ios); [Android Authority](https://www.androidauthority.com/google-photos-removes-option-backup-charging-782204)
- **Upcoming "Overnight backup" (APK teardown of v8.0, Android Authority, 2026-11-04, not launched):**
  - Strings: "Keep your device awake overnight for faster backups" and "Start overnight backup".
  - It asks the user to keep the phone "unlocked, charged or plugged in, and with Google Photos running in the foreground". The screen goes fully black to save power.
  - It is opt-in, and can continue on mobile data if Wi-Fi is missing.
  - Its purpose is to work around Android's background process restrictions for large batches.
  - Source: [Android Authority teardown](https://www.androidauthority.com/google-photos-overnight-backup-preview-apk-teardown-3731603/)

### Inferences
- **Default overnight path:**
  - A unique periodic or chained `CoroutineWorker` with `setRequiresCharging(true)` + `NetworkType.UNMETERED` (+ `setRequiresBatteryNotLow`, `setRequiresStorageNotLow`).
  - Each run processes units until about 7–8 minutes have elapsed or `isStopped` fires, checkpoints, then returns `Result.success()`. If work remains, it re-enqueues itself (`ExistingWorkPolicy.APPEND_OR_REPLACE`, or a periodic request).
  - While charging the cumulative quota doesn't bite, so many 10-minute runs per night are plausible. This is not measured; see Gaps.
- **`setRequiresDeviceIdle(true)`:** it would mirror iOS's "idle and charging", but makes runs rarer. Use it only for heavy CPU or ML phases, and verify its interaction with backoff and expedited work first (Gaps).
- **Long-running/FGS workers:** a charging-triggered worker running in the background probably **cannot** promote itself to an FGS on Android 12+. None of the listed exemptions covers "constraint met while backgrounded", unless the user has turned off battery optimization for the app. Even then, on Android 15+ `dataSync` gets at most 6h per 24h, which resets when the user opens the app. Android 16 counts the job against quota anyway (though charging removes the quota). Net: don't build on it.
- **Mapping to the iOS paths:**
  - UIDT is the Android twin of iOS `BGContinuedProcessingTask`: for an explicit user tap ("Optimize now" / "Migrate my library"), for data transfer only.
  - A long CPU-only repack has no clean UIDT fit, since the system stops jobs that run "longer than necessary to complete the data transfer task". `mediaProcessing` FGS (Android 15+, started from the foreground) is the closer type for local media re-encoding.
- **Google Photos' foreground pattern:** this is the strongest signal that background-only bulk transfer is unreliable even for Google. A "Night mode" screen (app foreground, `FLAG_KEEP_SCREEN_ON`, black UI, plugged in) is a legitimate option on Android, as on iOS.

### Gaps
- **Doze and charging:** this pass did not verify against the Doze page that Doze never activates while plugged in. The power-details table implies charging bypasses job limits.
- **`setRequiresDeviceIdle` semantics:** what "idle" means in practice (screen off plus some minutes of inactivity), and its incompatibility with backoff criteria or expedited work, were not verified.
- **OEM behaviour:** OEM battery killers (Samsung, Xiaomi, etc.) that defer or kill WorkManager despite the AOSP rules were not researched. Real-world Android reliability varies by OEM.
- **Play policy:** Google Play policy for requesting `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` (the battery-optimization exemption) was not checked.
- **No published runs-per-night numbers:** no measurement of how many 10-minute WorkManager runs actually happen per night while charging was found.

---

## Real-world experience: runtime per night, checkpointing, chunking, and observability

### Takeaway
No platform publishes, and I found no credible measurement of, "minutes per night". Apple says "several minutes" per launch, gives no guarantees, and has DTS on record saying configurations can "NEVER fire". Android gives about 10 minutes per job run, with no cumulative limit while charging.

Developers repeatedly report:
- unpredictable iOS scheduling;
- budget stalls on background transfers that last days;
- `BGContinuedProcessingTask` expiring on network-bound jobs.

The design must therefore assume short, random, killable windows:
- idempotent per-file units;
- a durable ledger in the Rust core;
- a cooperative cancel flag;
- never deleting the old copy before the new one is verified;
- per-run telemetry so real budgets can be measured on the operator's own devices.

### Cited Findings
- iOS processing tasks run for "minutes", "the system can interrupt the process", and they're killed when the user starts using the device. — [Apple: BGProcessingTask](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask.md)
- Background execution should be "Efficient, Minimal, Resilient, Courteous, and Adaptive". Use the expiration handler to "quickly flip a variable so that the task can stop gracefully". — [WWDC25 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- Apple's demo cancels an `OperationQueue` in the expiration handler and still calls `setTaskCompleted`. — [WWDC19 707](https://developer.apple.com/videos/play/wwdc2019/707/)
- DTS: "There's no single set of best practices here ... it may require tweaking as you gain real world experience." — [Apple Forums 849761](https://developer.apple.com/forums/thread/849761)
- **TestFlight vs debug:** a Nov 2025 thread reports BGProcessingTask plus background upload working in Xcode debug but rarely triggering or marked "NO LONGER RUNNING" in TestFlight, worst for 30–60 min uploads. This comes from a search-result summary; the thread was not fetched in full. — [Apple Forums 807754](https://developer.apple.com/forums/thread/807754)
- **One real data point on iOS overnight windows:** a discretionary background upload inside a BGProcessingTask trickled about 140 kB per 15 s and timed out at about 4 min. Switching to a standard (non-background) session inside the task fixed it. — [Apple Forums 777033](https://developer.apple.com/forums/thread/777033)
- **Network-bound `BGContinuedProcessingTask`:** 3 GB jobs (10 MB files) worked. 10 GB jobs (40 MB files) expired within seconds. The stall detector fires after about 30 s without progress, so per-file progress on big files is too coarse. DTS suggests child `Progress` objects for byte-level progress. — [Apple Forums 805554](https://developer.apple.com/forums/thread/805554)
- **Android cancel-and-retry:** "WorkManager is free to cancel and retry a job if necessary ... Make sure you design and test your workflow to make sure the cancel-and-retry cycle works properly." — [Android: Data transfer options](https://developer.android.com/develop/background-work/background-tasks/data-transfer-options)
- **Android UIDT state:** "Make sure that your app can persist the data transfer state even if `onStopJob()` isn't called, and that your app can restore this state when `onStartJob()` is called again." — [Android: UIDT](https://developer.android.com/develop/background-work/background-tasks/uidt)
- **Android observability:**
  - `WorkInfo.getStopReason()` / `JobParameters.getStopReason()`.
  - Android 16 `JobScheduler#getPendingJobReasonsHistory` to learn why a job hasn't run.
  - `STOP_REASON_TIMEOUT_ABANDONED` (Android 16) for un-finished JobScheduler jobs. WorkManager users are unaffected. — [Android 16 behavior changes (all apps)](https://developer.android.com/about/versions/16/behavior-changes-all)
- **iOS observability:** `dasd` (Duet Activity Scheduler) console lines show scheduling decisions, e.g. "Energy Budget Policy ... Decision: MNP" and "marking stalled". — [Apple Forums 849761](https://developer.apple.com/forums/thread/849761); [Apple Forums 805554](https://developer.apple.com/forums/thread/805554)
- **Practitioner telemetry pattern:** log registration, scheduling, start and end time, duration and success, ship the logs to a backend, and chart run frequency per user. Anecdotal, from four shipped apps, no dataset. — [alicinaroglu.dev](https://alicinaroglu.dev/bgtaskscheduler-in-the-wild-what-actually-works-in-production/)
- **Apple Photos' own analysis** can take "up to a few days" under the locked-and-charging gate. Even a first-party process spreads work over several nights. — [Apple Support 105081](https://support.apple.com/en-us/105081)

### Inferences (design guidance for a resumable maintenance job)

**1. Unit of work = one stored object (file or thumbnail pack) with a state machine in the Rust core's SQLite**
- States: `pending → fetched → re-encrypted (new key/nonce, tmp file) → uploaded (new Telegram message id recorded) → verified (re-download hash or GCM tag check) → committed (index points to new) → old-deleted`.
- Each transition is one small transaction, so a kill at any point resumes at the last committed state.
- Uploads must be idempotent: record the intent with a client-generated id *before* the upload, then reconcile any orphan Telegram message after a crash.
- Never delete the old copy until the new one is verified and committed. A crash must never lose data.

**2. Chunk sizing to the shortest window**
- iOS: aim for units that finish in about 30–60 s, so most of a several-minute window is useful and the expiration loss is small.
- Android: loop units until about 7–8 min, then yield.
- Split large files: resumable chunked transfer with per-chunk checkpoints, rather than all-or-nothing uploads.

**3. One cooperative cancel path exposed over UniFFI**
- A Rust `AtomicBool` or cancellation token, checked between chunks and inside long loops (AES-GCM streaming, image resize).
- Swift sets it from `expirationHandler`. Kotlin sets it from `isStopped` / coroutine cancellation / `onStopJob`. Both then checkpoint and return within seconds.
- Android's Task Manager Stop and iOS force-quit kill without any callback, so the ledger must already be consistent at every step.

**4. Ordering**
- Do cheap, high-value work first (integrity verify, index rebuild, thumbnail repack), then bandwidth-heavy re-encrypt/re-upload.
- Do ML last, and only on charger with a good thermal state.
- Persist a cursor so each night continues where the last stopped, instead of rescanning.

**5. Adaptive throttling**
- Before each unit, check thermal state (iOS `ProcessInfo.thermalState`; on Android the PowerManager thermal status). Pause at serious, stop at critical.
- Also check Low Power Mode / battery saver, and that the network is still unmetered.
- Back off on Telegram flood-wait errors and persist the retry-after time.

**6. Two entry points per platform, sharing the same core job**
- (a) **Automatic nightly:** iOS `BGProcessingTask` (power + network); Android constrained WorkManager chain.
- (b) **User-initiated "Optimize now":** iOS `BGContinuedProcessingTask` (best for CPU-bound phases; report byte/unit progress at least every few seconds); Android UIDT for transfer-heavy phases.
- (c) **Optional foreground "Night mode" screen** on both platforms (plugged in, screen black, keep-awake). It is the only way to get hours of uninterrupted runtime. Google Photos' teardown suggests Google is shipping the same approach.

**7. Observability from day one**
- Per run, persist: start/end, trigger (BG processing / continued / WorkManager / UIDT / foreground), units done, bytes up/down, stop reason (expiration, `getStopReason`, thermal, network), battery and charging state. Ship it on the next foreground launch.
- That is the only way to learn the real nightly budget on the operator's devices, since no published number exists.
- Add a debug screen showing the last N runs and the ledger counts.

**8. Expectation-setting for the operator**
- On iOS, "runs every night while charging" cannot be promised. Expect minutes on some nights and nothing on others, more often for apps the user opens daily.
- On Android stock AOSP, nightly charging runs are much more dependable, OEM killers aside.
- A full library migration should be planned as a multi-night (or user-assisted foreground) process, and the UI should show "X of Y optimized".

### Gaps
- **No measurements:** no published numbers exist (Apple, Google, or independent) on actual nightly runtime or fire rate for `BGProcessingTask` or charging-constrained WorkManager. The operator's own telemetry has to fill this.
- **Telegram rate limits:** Telegram-specific rate limits and chunked-upload mechanics (part sizes, flood-wait behaviour) are out of scope here and were not researched. They will bound throughput independently of OS budgets.
- **ML policy:** whether on-device ML in a `BGProcessingTask` gets special treatment (e.g. Neural Engine access while locked) was not researched beyond WWDC19's mention of "Core ML, training and inference in the background".
