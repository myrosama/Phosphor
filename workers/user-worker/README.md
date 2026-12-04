# workers/user-worker — the per-user API worker

This is the product. Everything else provisions it, deploys it, or talks to it.

One Cloudflare Worker holds the entire API for Photos, Drive, WebDAV and the
mobile app: uploads, chunking, encryption, Telegram I/O, the D1 index, the
timeline, albums, search, the sync stream, and a set of background repair jobs.
It impersonates an Immich server closely enough that a stock Immich client works
against it, while storing every byte in the user's own Telegram channel.

## The same tree is deployed twice

| Deployment | `env.DB` | What it does |
|---|---|---|
| `dc-<id>` — one per user | bound | the complete API for exactly one person |
| `immich-api` — one, shared | **absent** | validates a login against Firebase and returns that user's `workerUrl`. Holds no data. |

`env.DB` is the only switch, and it changes behaviour in roughly forty places.
When you add a code path, decide which deployment it belongs to; a route that
touches user data and does not check for `env.DB` is a bug on the shared worker.

A self-hosted install is this same worker a third time, with `SELF_HOST=1` and
the user's own Firebase project.

## Layout

| File | Responsibility |
|---|---|
| `index.ts` | env interface, routing by path prefix, `/api/health`, `/proxy`, self-host status |
| `helpers.ts` | `requireAuth` — the single authentication chokepoint — plus Firestore reads and caches |
| `owner-gate.ts` | one install, one owner. Enforced inside `requireAuth`, not per route |
| `firebase-token.ts` | RS256 verification of Firebase ID tokens against Google's certs |
| `auth.ts` | login, logout, status, and `/api/auth/exchange` (the cross-app sign-in) |
| `assets.ts` | the big one. Upload, chunking, encryption, thumbnails, EXIF, media serving |
| `asset-manifest.ts` | the tiny JSON the service worker uses to read bytes straight from Telegram |
| `timeline.ts` | month buckets, and the round-robin dispatch of background repair jobs |
| `sync.ts` | the mobile sync stream. The most fragile contract in the product |
| `albums.ts`, `search.ts`, `user.ts` | the Immich surface those clients expect |
| `drive.ts`, `webdav.ts` | Drive's metadata API and its WebDAV mount |
| `stubs.ts` | shaped empty responses for the Immich features this product does not implement |
| `selfhost-auth.ts` | `isSelfHost`, `sessionScope` — the five places behaviour diverges |
| `update-check.ts` | compares the running build against public GitHub releases |

## Running it

```bash
npm install
npm test           # vitest — 294 tests
npx tsc --noEmit   # types
```

Both are what CI runs. Please run both before opening a PR.

## Things that will bite you

**Cloudflare free tier: 10 ms CPU, 128 MB, 50 external subrequests.** Exceeding
any of them does not degrade — the invocation is killed with error 1102 and the
error page carries no CORS headers, so the browser reports a CORS failure.
Background jobs share the budget with the request that spawned them, which is
why `timeline.ts` dispatches exactly one job per request.

**Telegram caps bot downloads at 20 MB.** Files are stored in 19 MB chunks and
stitched on read. Never merge chunks into a larger file — you will not be able
to fetch it back.

**The mobile sync stream is parsed in a strict Dart isolate.** An integer where
a boolean belongs, or a string outside an enum, throws; that aborts *all* sync,
permanently, because the next attempt replays the same batch. Anything `sync.ts`
emits needs a test.

**Module scope survives between requests.** Cloudflare reuses isolates. On a
per-user worker that is useful caching; on the shared `immich-api` worker it
means one user's data can outlive their request.

**Tests run on Node, the worker runs on workerd.** They are not the same
runtime. `importKey('spki')` with trailing bytes passes in Node and fails live —
that shipped once. When you touch WebCrypto or streams, verify against a real
deploy.

## Running the release bundle locally (no account, no daily limit)

Loops, benchmarks and app tests that hit the worker many times run here, never
against a live account: D1's free plan allows 5M rows read a day **per
account**, and one bad day stops every database in it (2026-12-02).

1. Build the bundle: `npx wrangler deploy --dry-run --outdir <dir>/bundle`.
2. In `<dir>`, a `wrapper.js` that exports only the handler (newer local
   runtimes refuse the bundle's other named exports, which Cloudflare's upload
   accepts):

   ```js
   import w from './bundle/index.js';
   export default w;
   ```

3. A `wrangler.toml` beside it:

   ```toml
   name = "local"
   main = "wrapper.js"
   compatibility_date = "2024-09-23"
   compatibility_flags = ["nodejs_compat"]

   [vars]
   APP_IDENTIFIER = "local"
   FIREBASE_API_KEY = ""
   FIREBASE_PROJECT_ID = "local"
   ALLOWED_ORIGINS = "http://localhost"
   SESSION_SECRET = "<any 32+ characters>"

   [[d1_databases]]
   binding = "DB"
   database_name = "local"
   database_id = "00000000-0000-0000-0000-000000000001"
   ```

4. Seed it: write `MIGRATION_SQL` from `packages/schema/schema.mjs` to
   `seed.sql`, add `INSERT OR REPLACE INTO config (key, value) VALUES
   ('owner_uid', 'u1');` and your test rows, then
   `npx wrangler d1 execute DB --local --file seed.sql`.
5. `npx wrangler dev --local --port 8793`.

- A session is `base64(JSON {uid, email, idToken, refreshToken, exp})`, a `.`,
  then the base64 HMAC-SHA256 of that string under the key
  `session:<SESSION_SECRET>`. Give `idToken` a far-future `exp` so the worker
  never calls Firebase; `src/test-session.ts` builds one.
- `npx wrangler d1 execute DB --local --json --command "…"` reports `rows_read`
  and `rows_written`, so a change's cost can be measured before it ships.

## Deploying

Four steps, and missing one ships nothing:

```bash
npx wrangler deploy --dry-run --outdir dist        # build the bundle
node ../deployment/scripts/embed-shim.mjs          # embed it for the fleet
cd ../deployment && npx wrangler deploy            # ship the provisioner
cd ../user-worker && npx wrangler deploy           # ship the shared worker
```

Then grep the regenerated `workers/deployment/src/shim-bundle.ts` to confirm
your change actually reached the artefact users run. Wait ~30 seconds before
checking anything live; deploys propagate, and a too-fast check has produced a
false result more than once.

See [docs/ARCHITECTURE.md](../../docs/ARCHITECTURE.md) for how this fits
together and [docs/API.md](../../docs/API.md) for the route-by-route contract.
