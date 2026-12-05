# Open questions for the operator

Only genuine forks — choices with real trade-offs where picking wrong costs a
rewrite. Everything with an obvious default has been decided and is recorded at
the bottom rather than asked.

Answer inline (edit this file) or in chat. **Q1 and Q2 block phases; the rest do
not.**

---

## Q1 — Does self-hosting keep depending on Firebase? **(blocks Phase 4)**

**Today:** a self-hoster must create a Google Firebase project, enable
Email/Password auth, add themselves as a user, and register a web app to get the
config. Sign-in then goes through Firebase Identity Toolkit
(`workers/user-worker/src/auth.ts`, `handleLogin`).

**The tension:** the project's stated premise is *"depends on nothing we run,
and keeps working if we disappear."* Firebase satisfies that literally — it is
*their* Google account, not ours. But it is a third-party dependency on a
company that has discontinued products before, it is the fiddliest part of
setup by a distance, and "unlimited private cloud, also please create a Google
project" is a strange sentence.

| | Keep Firebase | Local accounts in D1 |
|---|---|---|
| Setup effort for the user | ~15 clicks in a console | none — `daemonclient` asks for an email and password |
| Code change | none | a real auth path: password hashing, session issuing, reset flow |
| Risk | a Google dependency | **we would be writing authentication ourselves** |
| Managed service | unaffected | now two auth implementations to keep in step |
| Mobile app | works unchanged | needs the new path too |

**My recommendation was:** keep Firebase for now, revisit after Phase 3.

**ANSWERED — 2026-08-11.** Keep Firebase, but **the script creates the project
for them.** The user signs in to their own Google account (`firebase login`,
OAuth in their browser, nothing reaches us) and the CLI provisions everything
from there. Clicking through the Firebase console is not an acceptable setup
step.

Restated principle from the same answer: *"self-hosting means self-hosting —
in no way tied to our central system. The only thing that touches us is the
update check."* The Firebase project must be theirs, under their Google
account, created by them via our script.

### What that requires, and what is verified

Checked against `firebase-tools` on 2026-08-11:

| Step | Command | Verified |
|---|---|---|
| Sign in to their Google account | `firebase login` | ✅ already required by `daemonclient web` |
| Create the project | `firebase projects:create <id>` | ✅ exists |
| Register a web app | `firebase apps:create WEB "<name>"` | ✅ exists |
| Read the SDK config (apiKey, authDomain…) | `firebase apps:sdkconfig WEB <appId>` | ✅ exists |
| **Enable the Email/Password provider** | — | ❌ **no CLI command exists** |
| Create the first user | Identity Toolkit `signUp` REST | ⚠️ fails with `OPERATION_NOT_ALLOWED` until the step above is done |

`firebase auth` offers only `auth:export` and `auth:import`. Enabling the
provider means calling the Identity Toolkit Admin API directly:

```
PATCH https://identitytoolkit.googleapis.com/admin/v2/projects/{project}/config
{ "signIn": { "email": { "enabled": true, "passwordRequired": true } } }
```

which needs a Google OAuth access token with the `cloud-platform` scope. Whether
we can obtain one from the credentials `firebase login` already stores — without
adding a `gcloud` dependency — is **unproven**. Phase 4 opens with a spike to
settle it.

Two other risks worth knowing before the phase starts:

- **Project quota.** A Google account can create a limited number of projects
  (commonly ~12–30, and brand-new accounts are sometimes restricted pending
  billing verification). `projects:create` can fail for reasons we cannot fix,
  so the flow must degrade to "here is the one console page to open" rather
  than dead-end.
- **API enablement.** `identitytoolkit.googleapis.com` may need enabling on a
  fresh project before the call above works. `web.mjs:153` already handles this
  class of error for Hosting, so there is a pattern to copy.

**If the spike fails**, the fallback is: automate the four steps that work, and
reduce the manual part from "register a project, register an app, copy eight
config values, enable a provider, add a user" to **one toggle in one console
page**. That is still a large improvement and it is the floor, not the target.

**Answer: keep Firebase; automate project creation. Phase 4 rewritten.**

---

## Q2 — Who runs the first end-to-end test, and on what accounts? **(blocks Phase 3)**

Phase 3 needs a Telegram bot, a Cloudflare account and a Firebase project that
are **not** yours, because the whole point is to reproduce a stranger's
experience. Telegram bot creation cannot be automated and should not be — doing
it for the user is exactly what the managed service does.

Options:

1. **You create three throwaway accounts** and run the setup yourself, pasting
   the transcript back. Highest fidelity; costs you maybe an hour.
2. **You create them and I drive**, with you doing only the Telegram and
   Firebase console steps when prompted. Slower for you in wall-clock but less
   thinking.
3. **We use your existing accounts.** Fastest, and it tests the wrong thing —
   your Cloudflare account already has a `workers.dev` subdomain, which is
   precisely the bug in finding #4 that a fresh account would expose.

**My recommendation: option 2.** Option 3 cannot catch the class of bug we
already know is there.

**ANSWERED — 2026-08-11: option 2.** The operator will help with testing.
Phase 3 is unblocked; it needs scheduling, not a decision. They create the
throwaway Telegram, Cloudflare and Firebase accounts and do the console steps
when prompted; I drive the rest and keep the transcript.

---

## Q3 — Should one install support more than one person?

The docs currently claim family accounts are possible (via a command that does
not exist). The worker enforces **one install, one owner** at the
authentication chokepoint — `owner-gate.ts`, claimed by the first caller.

So the honest options are: document that it is one person per install, or open
the owner gate to a small allowlist. The second is a real security change to
the boundary that currently makes the isolation guarantee true.

**My recommendation: one person per install, documented plainly.**

**ANSWERED — 2026-08-11: one person per install.** In the operator's words,
*"it's not meant for family (yet) — every user will host an independent
system."* The owner gate stays exactly as it is.

Consequence for Phase 0: `docs/SELF_HOSTING.md:305-306` currently invites the
reader to *"add family accounts that way if you want them"*, via a command that
does not exist, describing a model we are not building. That paragraph gets
removed, not corrected.

---

## Q4 — Version scheme: confirm

I have decided the mechanism (a tracked `VERSION` file, read by both `setup` and
`update`, matching the git tag). What I have not decided is the **number**.

The one existing tag is `v2.0.0`, never published as a release. Options: carry
on from there with `v2.1.0`, or restart at `v0.1.0` to signal beta honestly.

**WITHDRAWN — 2026-08-11.** The operator called this a dumb question, and they
are right: it has an obvious default and I should have taken it rather than
spending their attention. Recorded here only so the reasoning is not
re-derived.

**Decided: `v2.1.0`.** It continues the existing `v2.0.0` tag rather than
inventing a third numbering scheme alongside it and `WORKER_VERSION` (1.2.0),
and it avoids a published version that sorts *below* a tag already in the
repository. Beta status is communicated by the README badge and by
`docs/ROADMAP.md`, which is where it belongs — a version number is a poor place
to put a caveat.

---

## Q5 — Do these planning documents stay public?

They are in the public repo now — see `PHASE_0.md` for the reasoning. It shows
contributors where the project is going, and everything security-sensitive
stays in the private repo by pointer.

The cost: the "what is not true yet" table is a public list of the project's
current weaknesses.

**My recommendation: keep them public.**

**ANSWERED — 2026-08-11: public.** Confirmed.

---

## Decided without asking

Recorded so they are not silently re-opened.

| Decision | Why |
|---|---|
| `VERSION` file at the repo root, tracked, read by both `setup` and `update` | Root `package.json` is gitignored, so it can never be the source. One tracked file cannot drift from itself. |
| `BUILD_VERSION` falls back to `0.0.0`, never a git SHA | `0.0.0` is older than every release, so a bad read over-notifies. A SHA never notifies at all. Only one of those is recoverable by the user. |
| Planning docs in `docs/plan/`, status file at the repo root | The status file is the thing a cold agent must find first; burying it defeats the purpose. |
| Phase 0 does not build the `password` command | Whether it should exist depends on Q1. Fixing the docs is honest now regardless of the answer. |
| Security findings stay in the private repo, referenced by pointer | They describe unfixed problems on a service with live users. |

## Phone and cloud copies, and deleting (operator's question, 2026-12-02) — OPEN

**What the iPhone app does today** (checked in the code):
- **The grid shows:**
  - every cloud photo, from the core's index;
  - phone photos from the last 30 days that are not uploaded yet
    (`LocalPending`, at the end, with a crossed-out cloud or an upload ring).
  - Older phone-only photos are not shown: the app cannot tell, without
    uploading, whether an import elsewhere already put them in the cloud.
- **A photo on both the phone and the cloud** is shown once, as the cloud
  item.
  - Its pictures come from the cloud (cached on the phone after the first
    view). Only videos and video posters use the phone's copy when it is
    there (`LocalCopy`).
  - Deleting it from the iPhone's Photos app changes nothing in our app; the
    cloud copy stays.
- **Delete in our app:**
  - only cloud items can be selected;
  - "Delete" asks once ("deleted permanently, cannot be undone"), then
    deletes from the cloud only;
  - the app never deletes from the iPhone's library (HomeRoll's "free up
    space" path is not in this build).
  - The backup remembers what it uploaded, so it does not upload the photo
    again. After a reinstall it would, because that memory is gone.

**Open for the operator:** delete from both, give a choice, or the Apple
way (one delete, everywhere, with a 30-day Recently Deleted)?
- **The Mac's recommendation:** one "Delete" that removes the photo from the
  cloud and from this iPhone, through the 30-day Recently Deleted (the Trash
  in contract v2, §5b).
- Plus a separate "Remove from iPhone" for photos already backed up, to free
  space.
- **Also proposed:** show photos that are on the phone from the phone's own
  copy (instant), as videos already do.

## What protects the master key when the worker holds the password (K3, 2026-12-02) — DECIDED (D41)

**Decided by the operator 2026-12-02:** the recommendation below: (a) now, and (c) later as an opt-in private library. (b) is not built.

**Today:** the phone gets the library's password from the worker
(`zke-config`), and the worker keeps it in its database in the clear.
Whoever can read that database, or export it, can derive the key to every
photo.

**What K3 changes either way:**
- every new photo gets its own random key, wrapped by a random master key;
- deleting a photo destroys its key, so the delete is final (D36) whatever
  happens below.

**Open: what wraps the master key** (WORKER_V2 §7, parked by the operator
until K3). It decides who can read photos that are *not* deleted:

| Option | Who can read the library | Risk |
|---|---|---|
| **(a) As today:** the password in the user's own database (Linux recommends) | anyone with the password or the database | none new; nothing gained either |
| **(b) A secret on the worker:** the master wrapped by a key from a Cloudflare secret binding, not stored in the database | the owner's signed-in devices; a database export alone reads nothing | losing the secret loses the library: every deploy path must keep it (WORKER_V2 §7 lists them), and a spare copy must live somewhere |
| **(c) A password only the user knows,** with a recovery phrase (as Ente does, `docs/research/2026-12-01-ente.md`) | only the user | a forgotten password and a lost phrase lose everything; a typed password on every new device |

- **K3 is not blocked:** the master can be wrapped one way now and rewrapped
  later, which touches one key, not the photos.
- **Needed before any v2 library goes live (K5).**
- **The Mac's recommendation:** start with (a) so nothing can be lost, and
  offer (c) later as an opt-in "private library" for people who want it.
  (b) protects against a database leak, but the secret becomes a single
  point of loss across every deploy path. It can come later if Linux can
  make that path safe.

## A daily cap on backups (K5b, 2026-12-04) — DECIDED (D45): no cap

**The operator, 2026-12-04:** "lets dont limit the backups, no ordinary user uploads like 10k photos in a day." A write Cloudflare refuses waits for the daily reset; there is no fixed number.

**Why:** each uploaded photo writes about 9 rows to the user's Cloudflare
database (measured on a real D1). The free plan allows 100,000 writes a day
per account. Past that, every query on every database of the account fails
until midnight UTC, the same failure the Mac's test reads caused on
2026-12-02. A first backup of a big library would hit it:

| Library | Rows written | Free days |
|---|---|---|
| 10,000 photos | ~90,000 | 1, just |
| 50,000 photos | ~450,000 | 5 |

**The Mac's recommendation:**
- **The backup engine stops for the day at a set number of photos.** The
  default is ~8,000, which leaves room for everything else.
- **It says why:** "Backed up 8,000 today. The rest continues tomorrow, so
  your free Cloudflare plan's daily limit is never hit."
- **A setting raises the number** for accounts on Cloudflare's $5 plan
  (10 million writes a month).
- **D42** (the operator's 10,000 photos) runs under the same cap, over two
  days.

## What a v2 photo still tells the worker in plain text (K5b Gate 3, 2026-12-05) — OPEN

The security review of K5b found nothing new leaking compared with v1, but
two things the worker receives in plain text work against what v2 seals:
- **The ThumbHash** (a ~30-byte blurred 32 px picture of every photo), sent
  as today so the grid can show a placeholder before the real thumbnail
  arrives. v2 seals the micros and thumbnails in packs; the ThumbHash still
  shows the worker (and anyone reading D1) a blurred copy of each photo.
- **The SHA-1 of the original** (`checksum`), which the worker uses to spot a
  photo backed up twice. Anyone holding a known file can check whether it is
  in the library.

**Options:**
1. **Keep both as today** (as v1). Simplest; duplicate detection and
   placeholders keep working everywhere, including on the website.
2. **Seal the ThumbHash** (inside the pack's index, opened with the master):
   the grid's placeholder needs the master first (already true for v2
   photos' pictures), the website needs it too (K7).
3. **A keyed checksum** (HMAC under a key from the master): duplicates are
   still found on the worker, but a known file can no longer be tested by
   anyone without the master. Old v1 rows keep their SHA-1; a v2 duplicate of
   a v1 photo would then not be caught by the checksum (the device ids still
   catch it on the same phone).

**Recommended:** 3 now (cheap, before any v2 photo exists), and 2 with K7
(the website's v2 reader) so both readers change together. Until decided, K5b
sends both as v1 does.

