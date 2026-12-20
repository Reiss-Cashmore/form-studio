# J · Agent runbook: building this plan on the Pi

For the agent that does the work, on the Raspberry Pi itself. Read `README.md` first, then the module documents in
the order below. Every "stop and ask" is binding: the owner pays for nothing, loses nothing and approves everything
that touches their data without being asked.

## 0. Before anything

- The Pi is provisioned (`packaging/pi/setup.sh` ran, phase 0): the engine answers `/healthz`, the slicer row in
  `form setup --check` is ok, `bench.json` exists (module E §2). If not, do phase 0 first and report the bench totals.
- Two checkouts, kept apart:
  - **the serving checkout** `~/form-studio` — what `form-studio.service` runs; touched only by `deploy.sh`;
  - **your worktree** `~/work/form-studio` (`git worktree add` of your fork, or a second clone) with its own
    `.venv` (`run.sh` makes one) — where you edit and test.
- Your own tools: the agent CLI of the owner's choice (Claude Code: `npm i -g @anthropic-ai/claude-code`, arm64
  Linux), `uv`, Rust (`scripts/build_native.py --require` must succeed in the worktree), `ruff` (`uvx ruff@0.17.6`),
  `tmux` for long runs.
- `git fetch origin --prune`; branch from `origin/dev` per `docs/WORKFLOW.md` (*Naming*): `pi-remote-mode`,
  `pi-edge`, `pi-web-client`, `pi-speed`, `pi-slicer`, `pi-deploy`, `pi-host`. One branch per module; a module
  that grows a second attempt takes `-2`.
- Environment for every command you run by hand: `FORM_CONFIG=$PWD/packaging/pi/studio.toml.example` (or a
  `studio.toml` you keep under `~/work/`), `FORM_DATA=$PWD/.dev-FORM` (never `~/FORM`: that is the owner's data),
  a port that is not 4173 (`--port 4173` is the service's; use `form serve-api --port 4174` for API experiments
  and `[server] port = 4180` for a second engine). `FORM_NO_TELEMETRY=1 FORM_NO_TUNING=1 FORM_NO_METRICS=1` in your
  shell too.

## 1. Order of work

```
K1 spike (exists) ──► the owner enrols, fills two values, pushes pi-shell-spike, proves the five lines   (no engine work)
   │
A (done) ──► E §2 bench (background, 1–2 h) ──► E §3 (after the numbers)
   │
   ├──► B remote mode ──► G tests (headers, switches) ──► C edge ──► D web client ──► H deploy.sh ──► I sign-off
   │                                                                    ▲
   └──────────────────────────► F PrusaSlicer verified ─────────────────┘ (D's outputs sheet needs a slice)

K2 (the shell's features) last, if at all.
```

**Amended 2026-12-20 (README D1, D9; `12-native-client.md`)**: the client is the native app, module L. The order is
now: E1, E2, E3, D1 and the scaffold A0 in parallel → the gate (A0 green in Xcode Cloud) → E4 and A1–A6 in parallel →
I1, I2. §6 says how a coordinator dispatches that. `dev` no longer exists on the remote (2026-12-20): branches are
made from `pi-shell-spike` until it is re-established; only the integrator pushes `pi-shell-spike`.

Do B before C (the edge forwards to a remote-mode engine); do F's first slice before D's outputs sheet (it needs a
file to download); E's engine change last, after its numbers are in. K (the native shell) only on the owner's word,
after D has been used for a while.

### K · `pi-shell` (optional) — `11-native-shell.md`

1. `shell/project.yml`, the Swift sources, `shell/ci_scripts/ci_post_clone.sh` (beside the project: Xcode Cloud's rule); `tests/test_shell_project.py` first.
2. The owner's rented-Mac session (module K §3.7) creates the app record, links Xcode Cloud, runs the workflow
   once; **stop and ask** before anything that spends money: the programme fee, Xcode Cloud hours beyond the 25
   included, and the monthly refresh workflow with an API key in GitHub Actions (§3.5).
3. Every later build is a push to `dev` that touches `shell/`; the owner checks the TestFlight build against
   `09-testing.md` #16–#18.
4. The shell stays thin: a feature that needs more than the web client gives goes into `form/web` first, or it does
   not go in.

## 2. Per module: commands, commits, checkpoints

### K1 · `pi-shell-spike` — first, before B — `11-native-shell.md` §0

The spike exists in the repository. The agent's part: fill nothing (the Team ID and the bundle id prefix are the
owner's), push the branch, keep `tests.test_shell_project` green except its one deliberate failure, and record the
five pass/fail lines in `RESULTS.md` as the owner reports them. **Stop and ask** before anything that costs money
(the programme, Xcode Cloud hours beyond the included 25, the rented Mac). The owner's enrolment takes up to a
couple of days: start it on day one, do B meanwhile.

### B · `pi-remote-mode` — `02-engine-remote.md`

1. Write `tests/test_server_remote.py` first (the table in §5); run it; it fails.
2. Implement `Remote`, `make_handler(st, remote=None)`, the guard, `/healthz`, `/api/pair`, `/api/unpair`, the body
   cap, the rate limit, the config keys in `DEFAULTS`, the CLI flags (`--allow-remote`, `--public-url`,
   `--print-token`), the access line, the two security headers (module G §8).
3. `tests.test_server_remote`, `tests.test_http_api`, `tests.test_server_drops`, `tests.test_neutral_names`, ruff.
4. Commit per step ("server: remote mode, the guard", "server: pairing and the cookie", …); push after the first.
5. **Stop and ask** if the desktop app's tests (`tests/test_app*.py` that exercise `form/app/main.py`) change
   behaviour: the app must never see a 401 (§5, last row).
6. Update `docs/HTTP_API.md` *Security model* with the same words for `form serve`, and `packaging/pi/README.md`.

### C · `pi-edge` — `03-edge-tls.md`

1. The site file under `packaging/pi/caddy/form-studio.caddy`; `setup.sh` installs it to
   `/etc/caddy/Caddyfile.d/` **with a yes**, converts the root to DER, writes the logrotate file.
2. Test from the Pi: `curl -sI http://formstudio.local/ca.cer` (200), `curl -skI https://formstudio.local:8443/healthz`
   (200 once B is deployed). Then the owner does the iPad's two trust steps (checklist #1).
3. **Stop and ask** before `sudo` anything not listed in the module, and before changing the hostname.

### D · `pi-web-client` — `04-web-client.md`

1. `tests/test_web_client.py` first (§6), then `pair.js` + the `api()` changes; then the touch pass in `style.css`
   and the modules; then uploads/downloads; then the read-only panels; then the manifest and `sw.js` + the
   `Cache-Control` lines in `_static`.
2. Check the page on the Pi itself with a laptop over the tunnel (`ssh -N -L 4173:127.0.0.1:4173`) before the iPad:
   the desktop layout must still work.
3. The iPad checklist (§3 of `09-testing.md`) is the owner's; hand them the list with the pairing link.
4. **Stop and ask** before adding any dependency to `form/web/vendor/` or `requirements.lock`.

### E · `pi-speed` — `05-kernel-performance.md`

1. The bench (two runs), the reference history, the factor table: open the PR with the numbers before writing code.
2. `form/speed.py` + the four applications + `limit_text`; `[kernel]` in `DEFAULTS` with its test; the unit file's
   hand-picked envs removed once the factor is in.
3. **Stop and ask** the owner for one `bench.py run` on their own machine if the CI history is missing or
   inconsistent; the reference is otherwise the CI runner, recorded as such.

### F · `pi-slicer` — `06-slicer-arm.md`

1. First slice on the Pi; write which `app` worked into `packaging/pi/README.md`; the version in the evidence
   (check, and add the one line if missing).
2. The compat row (§2.3) is a CI change: **stop and ask** before adding a workflow job (it spends CI minutes).
3. §2.4 (Bambu) and §2.5 (remote) only on the owner's word; §2.5 is a day or two when asked for.

### G · `pi-security` — `07-security-privacy.md`

Mostly tests and policy text: `tests/test_security_headers.py`, `tests/test_packaging_pi.py` (the unit names the
switches), the rotation lines in the README. Open with B or right after it.

### H · `pi-deploy` — `08-release-deploy.md`

1. `packaging/pi/deploy.sh` with the Python helper in `form/deploy.py` if the logic grows (the JSON list, the
   comparisons of `requirements.lock` and `.fast/ports`), tested.
2. Deploy `origin/dev` of the merged modules to the serving checkout; the owner runs the checklist.
3. **Stop and ask** before any `--rollback` that would cross a data migration (`form/capabilities.py migrate_safely`
   runs at start: a newer engine may have migrated the owner's data; going back is not always possible).

### I · Sign-off — `09-testing.md`

The checklist record (iPadOS version, date, pass/fail/not checked per line) goes into the pull request of the last
module, with the bench totals and the factor. "Not checked" lines are listed, never omitted.

## 3. Working rules (binding)

- Never run `form setup` fixes without the owner; `--check` is always fine.
- Never point anything you run at `~/FORM`; never run `deploy.sh` from the worktree; never `git push` to `main`.
- Never print, log or paste the token, the agent key or a pairing link into a commit, a PR or a report; `--print-token`
  is for the owner's terminal.
- Unit tests that need a slicer or a kernel run for minutes on the Pi: run them in `tmux`, paste the summary.
- Every module's PR: what changed (files), the tests by name and their result, the measured numbers with the command
  that produced them, what was not done and why. Numbers come with their evidence class (`09-testing.md` §1).
- When a tool or document here disagrees with the code, the code wins: fix the document in the same PR and say so.

## 4. What to report back, at the end

A single file, `docs/plans/ipad/RESULTS.md` in the last PR: the bench totals (Pi, with/without ports), the factor,
the slice time of the coupon, the checklist record, the deployed sha, the open items; for K, the TestFlight build
number and its install date. Nothing else is invented; a missing number is written as missing.

## 5. Time, as an estimate to be corrected by the first module

| Module | Estimate |
|---|---|
| B | 1–2 days of agent work |
| C | half a day (the owner's two trust steps aside) |
| D | 3–5 days; the touch pass is the bulk |
| E | 1 day after the bench |
| F | half a day for §2.1–2.2; §2.5 is 1–2 days if asked |
| G, H, I | 1 day together |
| K1 (exists) | the owner's hours: enrolment (days of waiting), the two values, the workflow; the agent records the result |
| K2 (if asked) | 1 day of agent work; the owner's Mac session about an hour; the first cloud build the same day |

## 6. Dispatching by a coordinator (module L)

The native client is written by several agents at once, none of whom can compile Swift. The units are
`12-native-client.md` §5; what a coordinator holds:

- **One unit, one owner, its files alone.** The registry (`shell/Sources/Core/Registry.swift`) and `project.yml`
  belong to the integrator; a unit that needs a row there asks for it in its report.
- **The gate.** A0 is pushed alone and built before any other Swift unit branches from it. Units that touch only
  Python (E1–E4, D1) do not wait for it.
- **One build, many experiments.** Merge a wave into the integration branch, push `pi-shell-spike` once, and read
  the cloud build's result before the next wave. Every push is a build against the 25 hours a month.
- **The brief to each Swift unit carries §6's rules verbatim** (iOS 17 APIs only, fail soft, raw samples, no
  third-party code, no `http://`, no ATS exception) and the experiment's row of §4.
- **A failed build is read, not retried blind.** The log names the file; the owner of that file fixes it.
- **The report is the evidence.** Nothing on the iPad is claimed until `~/FORM/probes/` holds the report; the
  agent writes `RESULTS.md` from it, a missing number as missing.
- A draft of E1 and E2 is in the Pi's `git stash` (`probe-wip`, 2026-12-20): usable, but its remote-mode tests
  need the failure-counter reset that E1's row names.
