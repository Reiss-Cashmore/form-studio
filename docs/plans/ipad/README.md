# Form Studio on a Raspberry Pi, used from an iPad — the architectural plan

Status: plan, December 2026. Written against `dev-2` @ `1a0ae20a`; **amended 2026-12-20** on `pi-shell-spike` @
`7472e91`: the iPad client is a **native app** (D1, D9–D12; `12-native-client.md`), the work is dispatched by a
coordinator (`10-agent-runbook.md` §6), and the Pi is provisioned with modules B and D on the branch. The work is done
by agents **on the Pi itself**; `TASK.md` is the brief and `10-agent-runbook.md` the order of work. Phase 0
(`packaging/pi/`) exists; `RESULTS.md` says what is measured.

## 1. The shape

```
 ┌──────────────────────────────────┐              ┌────────────────────────────────────────────────────────┐
 │ Form Studio (native, SwiftUI;    │   LAN, TLS   │ Raspberry Pi 5, 8 GB, arm64 Debian trixie, headless    │
 │ built by Xcode Cloud, from       │ ───────────► │ Caddy :8443 (internal CA, formstudio.local)            │
 │ TestFlight): pair, view, talk,   │ ◄─────────── │   └─► form/server.py :4173 loopback, remote mode ON    │
 │ checks, outputs, uploads;        │   HTTPS      │         ├─ kernel workers (OCCT, 2 procs)              │
 │ Apple Pencil as the pointer      │              │         ├─ PrusaSlicer CLI (apt 2.9.2, arm64)          │
 └──────────────────────────────────┘              │         ├─ claude CLI (the agent; key on the Pi)       │
                                                   │         └─ ~/FORM (data, on NVMe/SSD)                  │
  laptop (form/web over the tunnel) ──────────►    │ systemd user units: form-studio, caddy (system)        │
                                                   └────────────────────────────────────────────────────────┘
                                                   ```

One process owns the designs: the engine on the Pi. The iPad app is a client of the engine's HTTP API — the same API
the desktop app talks to over loopback today (`form/app/bridge.py`) and the one `form/web` calls (`fetch('/api' +
path)`, `form/web/core.js:35`). Nothing about the kernel, the slicers or the evidence record moves; the native app's
own logic is interface and input (`12-native-client.md` §1).

## 2. Decisions (and why)

| # | Decision | Why | Where |
|---|---|---|---|
| D1 | **The iPad app is native**: SwiftUI, built by Xcode Cloud, installed through TestFlight. `form/web` stays as the browser fallback (a laptop over the tunnel). | Decided by the owner, 2026-12-20: the Mac app's whole experience and Apple Pencil as a first-class pointer need UIKit and SwiftUI; a web page cannot deliver them. The engine is already HTTP, so the native app is a client like any other, and `LICENSE-EXCEPTION.md` §2 makes it a separate work. | `12-native-client.md` |
| D2 | **Remote mode lives in `form/server.py`, opt-in, loopback unchanged by default.** | `_guard` (`form/server.py:134`) hard-refuses any non-loopback `Host`/`Origin`; `serve()` refuses the bind. The security model to copy already exists in the twin API (`form/http_api.py`: `--allow-remote`, bearer token, Host check, one CORS origin, body cap). | `02-engine-remote.md` |
| D3 | **TLS at the edge: Caddy with an internal CA; the Pi is `formstudio.local` (avahi).** Plain HTTP on the LAN is allowed for bring-up only. | A Home Screen web app needs a trusted secure context on iOS. Caddy's root is installed once on the iPad. Tailscale is an alternative, not the default (a third party in the loop). | `03-edge-tls.md` |
| D4 | **Pairing by link:** `form serve --print-token` prints `https://formstudio.local:8443/pair#token=…`; the page stores the token, calls `POST /api/pair`, the engine answers with a session cookie. | The token is in the URL fragment, which browsers never send; the cookie makes navigational downloads work (Safari cannot attach an `Authorization` header to a link); `SameSite=Strict` plus the Origin check cover CSRF. | `02`, `04`, `07` |
| D5 | **Time budgets scale by a measured machine factor**, not by hand-picked env vars. First the env vars (`FORM_BUILD_TIMEOUT`, `FORM_FEATURE_BUDGET`), then a startup micro-benchmark cached in `<data>/machine.json`. | Every budget is a "quiet machine" number (`form/studio.py:151`, `form/featureprog.py:371`, `form/worker.py:460`) with no machine-class term. | `05-kernel-performance.md` |
| D6 | **Slicing on the Pi with PrusaSlicer from Debian trixie apt (2.9.2).** Bambu Studio through Flatpak is optional; `form.adapters.remote` is a specified seam, built only if the bench says so. | The only official-grade arm64 build with vendor bundles beside the binary that `shipped_dirs()` finds. | `06-slicer-arm.md` |
| D7 | **Privacy: the Pi runs with the three senders off** until a consent path exists in the page. | Consent today is the QML app's card; `form/web` has none. "Never send anything before the yes." | `07-security-privacy.md` |
| D8 | **Deploy = a git checkout on the Pi** (a release tag, or the branch under test), `systemctl --user restart form-studio`, a smoke call, the iPad reloads. No update channel. | `docs/RELEASING.md`: one release line, no channels. "A test build" is a deployment choice, not a product channel. | `08-release-deploy.md` |
| D9 | **Xcode Cloud is the build loop, and it is proved** (K1: build, signing, TestFlight, launch). Nobody who writes the Swift can run it, so **one build carries many experiments**: the first builds are a probe harness whose results are posted back to the engine. | The owner's choice (no Mac for now). About 15 minutes a build inside the 25 hours a month; every push to `pi-shell-spike` is a build, so only the integrator pushes it. | `12-native-client.md` §2 |
| D10 | **Apple Pencil is the pointer, not a drawing tool, for now — viable by build 8, confirmed on real designs in build 10.** Hover, tap-to-select, gizmo drag, squeeze = tool. Sketch-to-feature, annotation and markup come later; nothing Pencil is *implemented* before the last phase — the probe build only measures. | The owner's choice. Build 8 (2026-12-21, iPad Pro 13-inch M4) measured hover 59.91 events/s with a hover-to-touch hand-off, coalesced sampling 120.2 callbacks/s (240.2 touches/s), software pipeline latency median 10.99 ms and no finger touch during the stroke; build 10 (2026-12-23) confirmed `pen-pointer` (534 hover events, hover-to-highlight median 7.77 ms, taps selecting features, 5 squeezes + 5 double-taps switching tools), `pencil-squeeze` (19 double-taps, 15 squeezes, pose/roll), and `pen-palm` (1 finger touch cancelled, 0 during pencil). Touch-to-photon remains missing (needs an external camera). | `12-native-client.md` §1, §4; `RESULTS.md` (build 8, build 10) |
| D11 | **D11 (approved by the owner 2026-12-20):** a paired, authenticated client on `form serve` may approve a release, with every gate of `Studio.approve` holding (`override_failures` included); unauthenticated requests get 401, while `form serve-api`'s `/v1` keeps its 403 refusal of any `approve` path (AGENTS.md rule 6 is about agents). | Rule 6 is about agents; the person approves in the app, and on the iPad the app is native. | `02-engine-remote.md` §4, `07-security-privacy.md` §6 |
| D12 | **The renderer is SceneKit, chosen by build 8 (2026-12-21) and confirmed in build 10 (2026-12-23).** Build 10 held 119.74 render callbacks/s (12.91 ms first frame) on real `bin` and 119.26/119.51/119.70/s at 1M/2M/5M synthetic triangles, with `viewer`, `viewer-coupon`, `overlays`, `pick-real` (5/5 hits) and `camera` (6.93–7.51 ms) all passing; RealityKit stayed near 60/s (59.56–60.12/s), Metal held 114.98–120.15/s, and WKWebView reached 59.72 `requestAnimationFrame` callbacks/s (`h2`, zero TLS errors). | The Mac app's overlays (stress fields, DFM, scan deviation) are custom shaders over per-vertex data (`form/app/resultgeo.py`); build 8 and build 10 numbers decide which framework carries them on an M4. | `12-native-client.md` §1, §4; `RESULTS.md` (build 8, build 10) |

## 3. Modules

| Module | Document | Delivers | Depends on |
|---|---|---|---|
| A · The host | `01-host-pi.md` | the Pi provisioned, units, storage, logs, backups, updates | — |
| B · Engine remote mode | `02-engine-remote.md` | `form/server.py` answers the LAN with a token; `/healthz`; tests | A (to run on) |
| C · The TLS edge | `03-edge-tls.md` | Caddy, `formstudio.local`, iPad trust | A |
| D · The browser fallback | `04-web-client.md` | pairing page, touch pass, uploads, downloads, read-only panels, PWA — kept for laptops and any browser (partly on the branch) | B, C |
| E · Kernel performance | `05-kernel-performance.md` | the bench numbers, the machine factor, the `[kernel]` fix | A |
| F · Slicing on arm64 | `06-slicer-arm.md` | PrusaSlicer wired and verified; the evidence; the remote-slicer seam | A |
| G · Security and privacy | `07-security-privacy.md` | threat model, token lifecycle, limits, switches, audit | B, C |
| H · Release and deploy | `08-release-deploy.md` | the deploy script, smoke test, rollback, the native-app answer | B |
| I · Testing and acceptance | `09-testing.md` | what to run on the Pi, what to check from the iPad, evidence labels | all |
| J · Agent runbook | `10-agent-runbook.md` | the order of work, branches, checkpoints, what to report | all |
| K · The shell spike | `11-native-shell.md` | **K1 (done): the pipeline proved** — XcodeGen spec, the cloud script beside the project, cloud signing, TestFlight. Superseded as the client by L; kept as the record of the route |
| L · The native client | `12-native-client.md` | **the probe harness** (experiments, the report channel), then the app: pairing, viewer, talk, checks, outputs, uploads, Make mode, pen as the pointer | B, C, the engine units E1–E2 of `12-native-client.md` §5; K1's pipeline |

`TASK.md` is the one-page brief to hand the agent; everything else is reference.

## 4. Phases (what the agents do, in order)

| Phase | Modules | Done when |
|---|---|---|
| 0 · Provision (exists) | A | `packaging/pi/setup.sh` ran; `form setup --check` lists the slicer; `scripts/ci/bench.py run --skip-app` wrote `bench.json` (the bench is still to run) |
| 0.5 · Prove the pipeline (done) | K1 | the five lines of `11-native-shell.md` §0 in `RESULTS.md` (ATS on `.local` is line 5, pending module C) |
| 1 · Remote mode (B, E2 on their branches; G open) | B, G, E2 | a token-bearing request from another machine is answered; without one it is 401; loopback unchanged; an authenticated client may approve; `tests.test_server_remote` green |
| 2 · Edge (running on the Pi; C on its branch) | C | `https://formstudio.local:8443/healthz` answers; the site file and its install step are in `packaging/pi/`; the iPad trusts the CA |
| 3 · Browser fallback (partly on the branch) | D | the laptop over the tunnel pairs, talks, uploads, downloads; `tests.test_web_client` green |
| 4 · Probe builds | L §2–§4, E1, E4 | the harness app installs from TestFlight; "Run all" posts a report under `<data>/probes/`; every experiment has a status (build 10 completed 65 rows: 59 pass, 3 fail, 3 skipped; missing written as missing) |
| 5 · Decide | L §4 | the renderer and the pen design are written from the numbers into `RESULTS.md` and this plan |
| 6 · The app | L | the Mac app's features on the iPad in the chosen renderer; Make mode; pen as the pointer (Phase 1 vertical slice & parallel dispatch spec: `13-native-client-phase1.md`) |
| 7 · Performance, slicing, deploy | E, F, H | `machine.json`; a coupon sliced on the Pi with its evidence; `deploy.sh` |
| 8 · Pencil, implemented | L | the pen features the numbers justified, last (Phase 8 Apple Pencil, face picking & 3D gizmo spec: `14-native-client-phase3-pencil.md`) |

Phases 1, 2, 3 and 4 run together: E1 needs nothing but the engine, the Pi already runs C, and the probe build is
gated only on its skeleton building green in Xcode Cloud (`12-native-client.md` §5). E's bench can run in the
background throughout. The pen is implemented last, after its experiments.

## 5. Non-goals

- CAD logic in the iPad app: the kernel, the slicers and the evidence record stay on the Pi (one process owns the
  designs). The native app is a client; its own logic is interface and input.
- The desktop QML app against a remote engine (its bridge starts the engine in-process). The ssh tunnel serves a laptop today.
- Sending files to a printer or a service from the Pi (`AGENTS.md` rule 7). Nothing in this plan does.
- **D11 (approved by the owner 2026-12-20):** a paired, authenticated client on `form serve` may approve a release, with every gate of `Studio.approve` holding (`override_failures` included); unauthenticated requests get 401, while `form serve-api`'s `/v1` keeps its 403 refusal of any `approve` path (AGENTS.md rule 6 is about agents).
- Pencil drawing features (sketch-to-feature, annotation, markup) before phase 8 (D10).

## 6. Rules that bind every module

From `AGENTS.md`: the kernel runs only in worker processes; software Form Studio drives sits behind adapters (`form/adapters/`); an artifact is current only under its key; nothing given is dropped (strict keys, `form/strict.py`, `form/argcheck/`); files a person takes away go through `form/outputs.py` and `outputs/` at head; provenance is evidence (measured only when the person measured it); never invent physical results; a slice is a simulation; no printing, no uploads; project mutations take `Studio.lock`; done is the server's answer (`verify`). Every module names the rules it touches.

## 7. The deployment question, answered now

**Yes for the browser fallback: a test build of `form/web` is deployed without any macOS machine, Apple account or
signing.** The iPad app is native (D1), built by Xcode Cloud (module L); `form/web` is the browser fallback. "Deploy"
of the fallback is `packaging/pi/deploy.sh <ref>` on the Pi; the browser reloads, and the service worker picks up the
new build on the next launch.

**And yes for the native app (module L)**: the paid programme is the owner's, the one-time setup is done, and
Xcode Cloud builds every push to `pi-shell-spike` and TestFlight installs it on the iPad (proved 2026-12-18,
`RESULTS.md`). A TestFlight build expires after 90 days (`11-native-shell.md` §3.5). The other no-Mac routes
(xtool, AltLinux, ideviceinstaller) stay recorded in `08-release-deploy.md` §5 as what they are.
