# Insights: the contract between the apps and the central worker (D52, 2026-12-13)

Anonymous usage data, approved by the operator 2026-12-13 (D52; plan `NEXT_2026-12.md` §1–2). The apps' side (a
module of the core, `dc-core/src/insights.rs`, used by iOS, Android and the web) is built on the Mac. The central
worker is built on the Linux machine, on the operator's own Cloudflare account. **This file is the contract both
build to; a change to it is a new version (`v`).**

## Rules

- **Nothing about the photos or the person:**
  - no file or photo names, places, coordinates, emails, server addresses, photo ids, search text, or free-form
    text of any kind;
  - every `name`, `screen` and `code` comes from the lists below; the core drops anything else before sending.
- **Only the operator's central worker** receives insights, never a user's own worker or D1 (the D1 incident,
  2026-12-02).
- **On by default** with a Settings switch (D52, Q1). Turned off, the queue is dropped and nothing more is
  recorded.
- **The install id:** 128 random bits, kept by the core, made anew every 90 days and at sign-out. It is not tied to
  the account. **A new id starts with an empty queue.** Events queued under the old id are dropped, never sent
  under the new one, which would tie the two together (security review, 2026-12-13).

## The request

`POST https://<insights host>/v1/events` (the Linux machine names the host), `Content-Type: application/json`, at
most 64 KB.

```json
{
  "v": 1,
  "install": "9f2c…32 hex digits",
  "app": "ios",
  "version": "1.0.29 (30)",
  "os": "iOS 27.2.1",
  "device": "iPhone16,2",
  "events": [
    { "t": 1765612800000, "kind": "hang",  "name": "hang",       "screen": "library.33", "value": 303 },
    { "t": 1765612801000, "kind": "speed", "name": "open",       "screen": "viewer", "code": "phone", "value": 36 },
    { "t": 1765612802000, "kind": "error", "name": "core_error", "screen": "backup", "code": "telegram.rate_limited" }
  ]
}
```

- `app`: `ios`, `android` or `web`.
- `t`: milliseconds since 1970.
- `kind`: `error`, `hang`, `speed` or `use`. Crashes go to `/v1/crash`.
- `value`: a number (milliseconds, a count, or a size class), optional.
- At most **50 events** a request.

**Answers:**

| Status | Meaning |
|---|---|
| `204` | accepted |
| `400` | not this shape; the core drops the batch, so it never loops |
| `413` | too big |
| `429` | slow down; the core waits at least the `Retry-After` |

**No secret key**, since an app cannot keep one. Instead the worker:
- limits each IP and each install id (60 requests an hour);
- drops events whose `name`, `screen` or `code` are not on the lists.

## The lists (v1)

| `name` | `kind` | `code` | `value` |
|---|---|---|---|
| `hang` | hang | — | ms |
| `open` | speed | `phone`, `cloud`, `cloud_cached` | ms until sharp |
| `mosaic_fill` | speed | — | ms |
| `launch_grid` | speed | — | ms until the grid is full |
| `original` | speed | `wifi`, `cellular` | ms |
| `backup_run` | use | `done`, `stopped`, `no_network`, `background_time_over` | photos sent |
| `upload_failed` | error | the core's error code | — |
| `core_error` | error | the core's error code (its `ErrorCode`, never its message) | — |
| `worker_status` | error | `4xx`, `5xx`, `timeout` | — |
| `screen` | use | — | — |
| `feature` | use | `share`, `delete`, `favorite`, `hide`, `select`, `info`, `years`, `months`, `search`, `album_add`, `people` | — |

**`screen`:**
- `library.<columns>` (33, 15, 5, 3, 1);
- `viewer`, `info`, `years`, `months`, `collections`, `album`, `search`, `settings`, `backup`, `login`.

Adding a name, screen or code is a new version of this file, made on both sides.

## Crash reports

`POST https://<insights host>/v1/crash`, the same header fields, plus `report`: iOS's MetricKit diagnostic JSON or
Android's equivalent, at most 256 KB.
- The core removes file paths and anything not part of a stack (MetricKit's stacks hold binary names and
  addresses).
- The worker stores each report in R2 under `crash/<yyyy-mm-dd>/<random>.json`, deleted after 30 days.

## On the central worker (Linux)

- **Storage:** one Workers Analytics Engine dataset, `insights_v1`, one data point per event.
  - `indexes: [app]`;
  - `blobs: [app, version, os, device, kind, name, screen, code]`;
  - `doubles: [value or 0, 1]`.
- **Free allowance:** 100,000 data points a day, as read from Cloudflare's page; confirm on the live page.
  - At 50 events a batch, that is about 2,000 batches a day before sampling matters.
  - The worker can sample `use` events if it ever comes near the limit.
- **The weekly report** reads through the SQL API with a token that can only read analytics (D52, Q3:
  reports go to a new private repository).

## In the apps (Mac: the core and iOS first; Android and the web follow the core)

- **The core keeps the queue:**
  - in memory, and in a small file in the app's cache, so nothing is lost while offline;
  - at most 500 events, dropping the oldest.
- **It sends:** at 50 events, every 5 minutes while the app is open, and when it goes to the background. Batches
  are sent one at a time.
- **On failure:** a failed send keeps the batch, waiting 1, 2, 4 … up to 60 minutes. `400` drops it.
- **The iPhone app feeds:**
  - what `PerfLog` already measures (hangs, `open:`, `mosaic block`, backup runs);
  - `Diagnostics` (MetricKit) for crashes;
  - one line per screen and feature, at the places listed above.
