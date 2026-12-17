# Phosphor (DaemonClient) — the map

The front page of the project's knowledge. Open the `docs/` folder as an
**Obsidian vault** to browse it with backlinks and the graph; everything is
plain Markdown, so it reads the same on GitHub. Updated 2026-11-30.

## Start here

- [Mobile apps — start here](mobile/README.md): where things stand, what to
  read in what order, the rules that do not bend.
- `EXECUTION_STATUS.md` (repo root): what is live and what is being worked
  on now.
- [The gates](plan/GATES.md): how every change is accepted (four gates).

## Decisions and the plan

- [Mobile spec + decision log (D1–D35)](mobile/SPEC.md): what we build and
  why; every operator decision, dated.
- [The engine plan](plan/ENGINE.md): the layers, the order of work (tasks C,
  I, later A for Android), the research questions.
- [**THE PIVOT of 2026-11-30**](plan/PIVOT_2026-11-30.md): one page with what changed in our thinking (stream every block as soon as it arrives instead of waiting for 19 MB; delete = destroy a key; thumbnail packs; D1 is the ceiling; a core charter; the core before the animations), the evidence, and where each part lives.
- [**THE CORE PLAN**](plan/CORE_PLAN.md): one core the whole ecosystem is
  built around: the charter, formats and keys, tiers, video, the overnight
  engine, coordination and deletion, verification, the build order (K0–K9),
  and the decisions for the operator. Draft, 2026-11-30.
- [**Storage format v2**](plan/STORAGE_V2.md): checked blocks for every file,
  thumbnail packs, converting old files. Research done; proposed decisions
  P1–P6 await approval.
- [Worker contract v2](plan/CONTRACT_V2.md): what the worker serves to the
  apps next (sync, bulk create, the Trash, storage v2 in §7). Agreed with the
  Linux machine.
- [Master plan](plan/MASTER_PLAN.md) · [Product spec](plan/PRODUCT_SPEC.md) ·
  [Roadmap](ROADMAP.md) · [Open questions](plan/QUESTIONS.md)

## Evidence

- [Research log](mobile/RESEARCH.md): dated findings with sources —
  Telegram's limits, the storage format, measurements (§15–16: reading
  straight from Telegram, storage v2).
- [Mobile design notes](mobile/DESIGN_NOTES.md): one entry per task —
  decisions, deviations, gate evidence.
- [Plan design notes](plan/DESIGN_NOTES.md)

## Task plans (iPhone app)

- [I1 identity](mobile/plans/I1-identity.md) · [I2/I3 v1 scope](mobile/plans/I2-I3-v1-scope.md) ·
  [I4 the core bridge](mobile/plans/I4-core-bridge.md) ·
  [I5 media from the core](mobile/plans/I5-media-from-core.md) ·
  [V1 the viewer and grid](mobile/plans/V1-viewer-feel.md) ·
  [K8 the app rewrite](mobile/plans/K8-app-rewrite.md) · [K8 bugs](mobile/plans/K8-bugs.md) ·
  [K8 grid engine](mobile/plans/K8-grid-engine.md) ·
  [P3 the GPU grid and packs](mobile/plans/2026-12-14-gpu-grid-and-packs.md) ·
  [Live Photos as Photos plays them](mobile/plans/2026-12-17-live-photos-like-photos.md) ·
  [Years · Months · All transitions](mobile/plans/2026-12-18-level-transitions.md)

## Products

| Product | Where | State |
|---|---|---|
| Rust core | `core/` | sign-in, reads, media server, uploads, scheduler; storage v2 next |
| Photos for iPhone ("Phosphor Photos") | `apps/ios` | from HomeRoll (D27); I1–I5 |
| Photos for Android | `apps/android` | from ReFra (D29); after iOS |
| Photos website | `apps/photos-web` | Immich fork, live; on the engine later (D25) |
| Drive website | `apps/drive-web` | live; rewrite after the apps |
| Workers | `workers/` | Linux machine's; per-user worker + D1 |

## Reference

- [Architecture](ARCHITECTURE.md) · [API](API.md) · [Parity](PARITY.md) ·
  [Self-hosting](SELF_HOSTING.md) · [Repo layout](plan/REPO_LAYOUT.md)
- [App Store rules](mobile/APP_STORE.md)
