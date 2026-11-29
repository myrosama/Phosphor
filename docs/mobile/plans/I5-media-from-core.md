# I5 — photos and video from the core, not the worker

**Task I5 of `docs/plan/ENGINE.md` §9.** Written before the code (GATES.md,
Gate 1). The operator, 2026-11-29: the whole plan was to read straight from
Telegram; the app still downloads every picture and video through the
worker's byte routes (HomeRoll's server layer), and that is why loading is slow
and videos wait before they play.

## What is wrong today (measured 2026-11-29, test account)

- **The worker does the byte work:** for every request it fetches a whole
  19 MB Telegram part and decrypts it. `Range: bytes=0-1` on a 30 MB video
  (two parts, encrypted by the server) took 2.1 s. A player sends several such
  requests before the first frame.
- **Grid thumbnails** go through the same route, one at a time per tile.

## What changes

- **Every picture and video URL** points at the core's local media server
  (`Core.mediaServer()` → `gridBase`, `viewerBase`; ENGINE.md §5.7) instead of
  the worker:
  - grid thumbnails on the grid listener;
  - previews, originals and video on the viewer listener.
- **The core reads straight from Telegram:**
  - it gets the bot token and the encryption key from the worker once per
    session, and each asset's manifest per asset;
  - it decrypts on the phone and keeps parts on disk (500 MB cache);
  - it reads a part ahead.
  - The worker then only keeps the books (D23).
- **The app side of the media server:**
  - no `Authorization` header and no cookies (the secret is in the path);
  - no URL cache: the core keeps the bytes, and decrypted pictures must not
    pile up in iOS's cache;
  - 24 connections per host for the grid's session;
  - addresses fetched off the main thread at start and on every resume (a
    listener the phone closed reopens on a new port), and a failed request
    asks again once.
- **Neighbour preloads** in the viewer ask with `next=1`, so they never
  delay the photo on screen.
- **Back from `archive/p2-flutter-2.3` (C5), into `core/dc-core`:**
  - `Cache-Control: no-store` on every media reply;
  - `next=1` lowers a request's class to Next (never raises it);
  - a per-class line in the core's log (counts and time, no paths: the secret
    is in them).
- **Unchanged:**
  - the app's memory and offline stores (the offline store goes at I6);
  - HomeRoll's server layer for everything that is not bytes (I6–I8 move it).
  - If the core cannot start, the app falls back to the worker routes, so a
    broken core never means a blank library.

## Tests first

- **Core:**
  - every media reply carries `no-store`;
  - `next=1` lowers Opened to Next and never raises Visible;
  - the existing media-server tests stay green.
- **App (`Tests/MediaURLTests`):**
  - with media addresses set, thumbnails use the grid base, previews,
    originals and video use the viewer base, and none carries the worker's
    host;
  - `next=1` only on preloads;
  - without addresses, the worker URLs as before.

## Gate 2 (natural conditions)

On the operator's iPhone, release build, test account:
- the library scrolls and fills;
- a photo opens sharp;
- a 30 MB video starts. The first frame is timed before and after, with the
  app's log and the core's per-class line.
- Signing out empties the core's disk cache (already the core's behaviour;
  checked).

## As built (2026-11-30)

- **Done:**
  - pictures (thumbnails, previews, originals) through the core's media
    server, with the worker routes as the fallback;
  - the three media-server fixes back from the archive;
  - `MediaURLTests` (8 tests after Gate 3);
  - core media-server tests 20/20, logging tests 7/7.
- **Measured through the core** (`dc-cli bench scroll`, from the Mac, cache
  empty), against the worker:

  | | worker | core |
  |---|---|---|
  | 60 grid thumbnails | 6.7 s (8 at a time, p50 0.8 s) | 4.2 s (24 at a time, p50 2.2 s) |
  | a preview opened | — | 1.8 s |
  | a video's first bytes | 1.3–2.1 s per request | **10.9 s** |

  - Each thumbnail through the core still costs one worker call for its
    manifest. I6 (the timeline from the core's index) knows the file ids up
    front and drops that call.
  - **Video stays on the worker:** through the core, the first frame waits
    for a whole encrypted 19 MB part on the phone's own link. In Cloudflare's
    data centre the worker downloads that part in about a second. How to start
    video before a whole part is in is the operator's decision:
    - (a) decrypt a part as it arrives and check it when it ends — the player
      sees bytes before they are verified;
    - (b) new uploads in small encrypted segments — a format change with
      Linux (contract v2).

## Gate 3 (2026-11-30) — two reviews, findings fixed

**Security review:** no HIGH; the token never leaves the worker's origin; no
secret is logged.

**Spec review:** five MEDIUMs, all fixed. Commit "I5 Gate 3 fixes", with
`MediaURLTests` covering the role, the video and the redaction cases:
- **Reconnect by role:** a reopened listener's address is chosen by the old
  address's role (grid or viewer), so thumbnails never retry on the viewer
  listener at Opened. A 403 (another secret on the old port) also triggers
  the one retry.
- **The opened photo is never sent as a `next=1` preload:** the viewer
  passes it as `keeping:` instead of queueing it.
- **Video stays on the worker for real:** `playableFallback` and the poster
  frame's fallback use `workerOriginalURL`.
- **One refresh at a time:** concurrent callers share one task. Addresses
  are set only while the core holds the session (none on the debug token
  path, and none after sign-out).
- **The offline fill** asks with `next=1`.

**Also fixed:**
- addresses dropped when the app goes to the background (another app could
  take a closed port);
- the media session is ephemeral with no cookies;
- redaction fails closed;
- the idle timeout is 120 s for slow links;
- `testWithoutTheCore…` no longer races the host app.

**Recorded, not changed:**
- `size=fullsize` maps to the preview in the core, as in the worker.
- The per-class log line is info level, so it shows in debug builds; Gate 2
  reads it from a debug build.

## Not in I5

- The timeline from the core's index (I6).
- Details, favourites, albums through the core (I7, I8).
- Starting a video before a whole 19 MB part is in: an encrypted part can only
  be checked once all of it has arrived (AES-GCM). Reading part of one would
  mean playing bytes that are not yet verified. That is a security trade-off
  for the operator, not part of this task.
