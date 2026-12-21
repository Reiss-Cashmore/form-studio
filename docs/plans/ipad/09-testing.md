# I · Testing and acceptance

Delivers: what the agent runs on the Pi, what a person checks on the iPad, what counts as done for each module, and
how every result is labelled. Depends on all; read it with `10-agent-runbook.md`.

## 1. Three kinds of evidence, named as such

| Kind | In this plan | How it is said |
|---|---|---|
| **Measured** (a computation or a run on this hardware) | the bench on the Pi (`bench.json`), the machine factor, the slice time, a unit test's pass/fail, a curl's status code | "measured on this Pi on <date>" with the command |
| **Model / computed** | the deadlines after the factor, the body cap's suitability, the throughput estimates | "computed from …" / "a model from one recipe" |
| **A person's observation** | the iPad checklist (§3) | "checked by hand on iPadOS <version> on <date>"; never called a test result |

Nothing here is a physical result; `record_physical_result` is not used by this plan.

## 2. On the Pi

### 2.1 During the work (minutes)

```
export FORM_CONFIG=$PWD/packaging/pi/studio.toml.example     # or a test studio.toml; never the serving one
.venv/bin/python -m unittest -q tests.test_server_remote tests.test_web_client tests.test_speed tests.test_packaging_pi
.venv/bin/python -m unittest -q tests.test_neutral_names
uvx ruff@0.17.6 check form tests                              # the version CI uses (scripts/premerge.sh)
```

- Tests must never touch the serving checkout's data: `form/isolation.py` gives tests a stand-in home; a test that
  needs a `Studio` makes one in a temporary folder (as `tests/test_server_drops.py` does).
- Slicing tests skip without a slicer on CI; on the Pi they will run (Debian's PrusaSlicer is installed) and are
  slow: run them deliberately (`tests.test_slicers`, `tests.test_slicer_open`), not in every loop.
- The desktop app's interface journeys (`tests/test_ui_journeys.py`, `scripts/ui_headless.sh`) are for the QML app
  and run in CI; they are not part of this plan and do not run on the Pi.

### 2.2 Before a merge (an hour on a Pi)

```
FORM_SKIP_UI=1 .venv/bin/python -m unittest discover -s tests      # the unit suite; expect the slicing tests to add minutes
scripts/premerge.sh <branch>                                       # at merge time, on the merge result (docs/WORKFLOW.md)
```

If the suite is too slow to finish on the Pi in one sitting, run it in `tmux` and record the wall time; the
`test_run()` guard in `form/speed.py` (module E) keeps the machine factor from being measured during tests.

### 2.3 Bench (module E)

`scripts/ci/bench.py run --out bench.json --skip-app`, twice (with and without `FAST_ANYTHING_DISABLE=1`), after a
reboot with the cooler on; `vcgencmd measure_clock arm` and `vcgencmd measure_temp` before and after, pasted with
the totals.

## 3. On the iPad (by hand, each deploy)

Record iPadOS version, Safari or Home Screen app, and the engine's `/healthz.version`. Each line is pass / fail /
not checked, with a note.

| # | Check | Pass when |
|---|---|---|
| 1 | `http://formstudio.local/ca.cer` downloads; the profile installs; full trust is on | Safari shows no "Not Secure" on `https://formstudio.local:8443/` (site file proved by `tests/test_packaging_pi.py`) |
| 2 | Open the pairing link | the fragment disappears from the address bar; "Paired with formstudio.local · Form Studio <version>" (cookie attributes proved by `tests/test_security_headers.py`) |
| 3 | "Open Form Studio" | the studio loads: the project list or the last project (`form.project` in `localStorage`) |
| 4 | Add to Home Screen; open from the icon | standalone (no Safari chrome); safe areas respected in portrait and landscape |
| 5 | Viewer: one finger orbits, two fingers pinch and pan; tap a feature | selection shows; no accidental page scroll or zoom |
| 6 | Talk: send a message from the on-screen keyboard | the reply streams (the `from=` poll); the "reconnecting" chip never shows while the Pi is up |
| 7 | An `ask_user` card | the buttons are touch-sized; answering continues the job |
| 8 | Upload: take a photo (`capture`) | the attachment shows with its preflight result |
| 9 | Upload: a file from the Files app (an STL) | the preflight and the display proxy render |
| 10 | Outputs sheet: tap a STEP | Safari downloads it to Files; the file opens in another app from there |
| 11 | Checks panel | `done`/`open` match `GET /api/projects/<id>` verbatim (compare on the laptop over the tunnel) |
| 12 | Airplane mode, open the app | the shell opens with "the engine on formstudio.local is not answering" |
| 13 | Unpair, then reload | the pairing screen; `/api/*` is 401 on the laptop with the old cookie (proved by `tests/test_security_headers.py`) |
| 14 | Rotate the token on the Pi (`rm ~/FORM/http_api_token`, restart) | the iPad routes to pairing; the new link pairs it |
| 15 | Deploy a new revision (`deploy.sh`), reopen the app | the new version on the pairing/inspector; a reload is offered once |
| 16 | (module L, the app) TestFlight build installed; the native app launched | the settings sheet on first launch; pairing from a pasted link; the Local Network prompt appears once with the explanation |
| 17 | (module L, the app) In the app: camera photo upload, a file from Files, a STEP download into Files, an external link | each works through the native picker/Share sheet; external links open Safari |
| 18 | (module L, the app) Airplane mode, launch the app | "engine not answering", no crash |
| 19 | (module L) The probe build from TestFlight; "Run all" | one report under `<data>/probes/` on the Pi; every experiment of `12-native-client.md` §4 has a status; a missing number is written as missing |
| 20 | (module L) The pen experiments (`pen-hover`, `pen-sampling`, `pen-palm`, `pen-latency`) | the numbers are in the report with the iPadOS version and the pencil model |
| 21 | (module L) `approve-guard` | 404 from the route on an unknown design; 401 without credentials; nothing approved (401 proved by `tests/test_security_headers.py`) |

## 4. Done, per module

| Module | Done when (measured unless said) |
|---|---|
| A | `setup.sh --check` exits 0 with nothing missing; after a reboot `/healthz` answers within 30 s and `formstudio.local` resolves from the iPad; the data folder is not on `mmcblk*` (or the warning was overridden on purpose) |
| B | `tests.test_server_remote` green; the curl lines of its §6 reproduced and pasted |
| C | `curl -sI https://formstudio.local:8443/healthz` → 200; checklist #1 |
| D | `tests.test_web_client` green; checklist #2–#12 pass |
| E | `bench.json` + the factor in the branch report; three recipes build with `FORM_MACHINE_FACTOR` unset; `build_native.py --check` shows nine ports; the `[kernel]` test green |
| F | `form setup --check` slicer row ok; a sliced coupon whose evidence names `PrusaSlicer 2.9.2` and arm64; whether the Xvfb wrapper was needed is written in `packaging/pi/README.md` |
| G | `tests.test_security_headers` green; the unit names the three switches; the README has the rotation lines |
| H | `deploy.sh --status` shows the deployed sha; `--rollback` returns to a healthy previous sha; checklist #15 |
| I | the checklist recorded with iPadOS version and date; every "not checked" named |
| J | every branch merged into the integration branch by the integrator from a Ghostex worktree; the Pi runs the merged result |
| K1 (the spike, exists) | the five lines of `11-native-shell.md` §0 recorded in `RESULTS.md` with date and build number: cloud build, signing and upload, TestFlight install, launch on the iPad, ATS verdict |
| L · probe build | `tests.test_probe`, `tests.test_server_remote` green; the harness installed from TestFlight with the version and build number from the repository; Xcode Cloud's Test action green on the iPad Pro 13″ M4 simulator; checklist #19–#21 pass; `RESULTS.md` carries every experiment's line |
| L · the app (phase 6) | written after the probe: the features of the Mac app, each with its checklist row |

## 5. What is deliberately not tested here

- The QML desktop app (unchanged; its journeys run in CI).
- The engine's numerics (unchanged; the unit suite covers them).
- iOS versions other than the owner's iPad; the plan records the one it ran on.

## 6. Risks

- The hand checklist is the only touch verification; a missed gesture is a person's bug report, not a regression
  the suite catches. If a Playwright-from-pip smoke under Xvfb proves cheap on the Pi, add it for the pairing flow
  only (module D §7).
- Long unit runs on the Pi tempt skipping them; the runbook says when the full suite is required (before a merge).
