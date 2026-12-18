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

The engine (`form/server.py`) gains an opt-in remote mode (token, origin, body cap, pairing, `/healthz`); Caddy in
front gives the Pi a trusted `https://formstudio.local:8443`; `form/web` becomes a touch-first, installable web app
with pairing, uploads, downloads and read-only panels; the kernel's time budgets scale by a measured machine factor;
PrusaSlicer from Debian slices on the Pi with its version in the evidence; `packaging/pi/deploy.sh` deploys, smokes
and rolls back. The iPad is a client; nothing about the kernel, the slicers or the evidence record moves. Before all
of it, the Xcode Cloud route is proved with a spike that already exists in the repository (`shell/`, with its `ci_scripts/` beside the project):
its one failing test names the two values only the owner has; the owner enrols, fills them in and pushes the branch;
you record the five pass/fail lines. A later module (K2) turns the spike into the full native shell, on the owner's
word.

## Rules (binding; the runbook has the rest)

- Never point anything you run at `~/FORM`; never run `deploy.sh` from your worktree; never push to `main`.
- Never run a fix from `form setup` without the owner (`--check` is always fine); never `sudo` beyond what the
  module lists without asking; never add a dependency without asking.
- Never print, log or paste the token, the agent key or a pairing link anywhere but the owner's terminal.
- Never spend the owner's money without asking: the Apple programme, Xcode Cloud hours, a rented Mac, a workflow
  that stores an API key in GitHub.
- Every change lands as its own branch from `origin/dev` (`docs/WORKFLOW.md`), its tests named and green, its
  measured numbers with the command that produced them and their evidence class.
- "Stop and ask" means stop. Write the question into the worktree as `BLOCKED.md` and end your turn.

## Done

Per module: the *Done* row in `09-testing.md` §4, starting with K1's five lines. Overall: every module's pull
request merged to `dev` per `docs/WORKFLOW.md`, the Pi running the merged result (`deploy.sh --status`), and
`RESULTS.md` in the last pull request with the bench totals, the machine factor, the coupon's slice time, the iPad
checklist record, the spike's five lines and the open items — a missing number written as missing, nothing invented.

## Time

Estimates, to be corrected by the first module: B 1–2 days, C half a day, D 3–5 days, E 1 day after the bench,
F half a day, G/H/I 1 day together.
