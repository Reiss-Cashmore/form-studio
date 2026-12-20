# TASK — build the iPad plan on the Pi

You are the agent doing the work described in this folder, on the Raspberry Pi itself. This page is the brief you
are given; the module documents are the specification; the code is the truth when a document disagrees (fix the
document in the same change and say so).

## Read, in this order

1. `README.md` — the shape, the eight decisions, the modules, the phases, the rules that bind.
2. `10-agent-runbook.md` — your environment, the order of work, every "stop and ask", what to report.
3. `09-testing.md` — what you run, what the owner checks by hand, what "done" means for each module.
4. The module document you are on (`01` … `08`), each with *Current code*, *Changes*, *Interfaces*, *Rules*,
   *Tests*, *Acceptance*, *Risks*.

## The work, in one paragraph

The engine (`form/server.py`) gains an opt-in remote mode (token, origin, body cap, pairing, `/healthz`, a probe
report channel, and approval by a paired person); Caddy in front gives the Pi a trusted `https://formstudio.local:8443`;
`form/web` becomes a touch-first, installable web app kept as the browser fallback; the kernel's time budgets scale by
a measured machine factor; PrusaSlicer from Debian slices on the Pi with its version in the evidence;
`packaging/pi/deploy.sh` deploys, smokes and rolls back. **The iPad app is native** (SwiftUI, Xcode Cloud,
TestFlight — `12-native-client.md`, amended 2026-12-20): because nobody who writes it can run it, its first builds are
a probe harness that measures the open questions (TLS on `.local`, the renderer, the pen, lists, the LAN) and posts
one report to the engine; the app itself is planned from those numbers, and the Pencil is implemented last. Nothing
about the kernel, the slicers or the evidence record moves. The Xcode Cloud route is already proved (`shell/`,
`RESULTS.md`). A later module (K2) turns the spike into the full native shell, on the owner's
word.

## Rules (binding; the runbook has the rest)

- Never point anything you run at `~/FORM`; never run `deploy.sh` from your worktree; never push to `main`.
- Never run a fix from `form setup` without the owner (`--check` is always fine); never `sudo` beyond what the
  module lists without asking; never add a dependency without asking.
- Never print, log or paste the token, the agent key or a pairing link anywhere but the owner's terminal.
- Never spend the owner's money without asking: the Apple programme, Xcode Cloud hours, a rented Mac, a workflow
  that stores an API key in GitHub.
- Every change lands as its own branch (`docs/WORKFLOW.md`); `dev` is gone from the remote (2026-12-20), so branch
  from `pi-shell-spike` until it is back, and only the integrator pushes `pi-shell-spike` (a push is an Xcode Cloud
  build). Tests named and green; measured numbers with the command that produced them and their evidence class.
- "Stop and ask" means stop. Write the question into the worktree as `BLOCKED.md` and end your turn.

## Done

Per module: the *Done* row in `09-testing.md` §4 — K1's five lines are in; next the probe build's (module L), then
the rest. Overall: the Pi running the merged result (`deploy.sh --status`), and `RESULTS.md` with the probe report's
lines (renderer, pen, TLS, LAN), the bench totals, the machine factor, the coupon's slice time, the iPad checklist
record and the open items — a missing number written as missing, nothing invented.

## Time

Estimates, to be corrected by the first module: B 1–2 days, C half a day, D 3–5 days, E 1 day after the bench,
F half a day, G/H/I 1 day together.
