# Form Studio on a Raspberry Pi, used from an iPad — the architectural plan

Status: plan, December 2026. Written against `dev-2` @ `1a0ae20a`. The work is done by an agent **on the Pi
itself**; `TASK.md` is the brief it is given and `10-agent-runbook.md` is its order of work. Phase 0
(`packaging/pi/`) already exists.

## 1. The shape

```
 iPad (Safari / home-screen web app)                 Raspberry Pi 5, 8 GB, arm64 Debian trixie, headless
 ┌──────────────────────────────────┐   LAN, TLS   ┌────────────────────────────────────────────────────────┐
 │ form/web: pairing page, viewer,  │ ───────────► │ Caddy :8443 (internal CA, formstudio.local)            │
 │ chat, checks, outputs, uploads   │ ◄─────────── │   └─► form/server.py :4173 loopback, remote mode ON    │
 │ downloads from outputs/          │   HTTPS      │         ├─ kernel workers (OCCT, 2 procs)               │
 └──────────────────────────────────┘              │         ├─ PrusaSlicer CLI (apt 2.9.2, arm64)           │
                                                   │         ├─ claude CLI (the agent; key on the Pi)         │
 laptop (browser) ── ssh -L 4173 ─────────────────► │         └─ ~/FORM (data, on NVMe/SSD)                   │
                                                   │ systemd user units: form-studio, caddy (system)         │
                                                   └────────────────────────────────────────────────────────┘
```

One process owns the designs: the engine on the Pi. The iPad is a client of the engine's HTTP API — the same API the
desktop app talks to over loopback today (`form/app/bridge.py`) and the same one `form/web` already calls
(`fetch('/api' + path)`, `form/web/core.js:35`). Nothing about the kernel, the slicers or the evidence record moves.

## 2. Decisions (and why)

| # | Decision | Why | Where |
|---|---|---|---|
| D1 | **The iPad app is a web app** (`form/web`, installable to the Home Screen). Not a native app. | No Apple toolchain or account; the engine is already HTTP; a native build without macOS is a grey, fragile path (`08-release-deploy.md` §5). The iPad's strength, talk-and-look, is what the page already does. | `04-web-client.md` |
| D2 | **Remote mode lives in `form/server.py`, opt-in, loopback unchanged by default.** | `_guard` (`form/server.py:134`) hard-refuses any non-loopback `Host`/`Origin`; `serve()` refuses the bind. The security model to copy already exists in the twin API (`form/http_api.py`: `--allow-remote`, bearer token, Host check, one CORS origin, body cap). | `02-engine-remote.md` |
| D3 | **TLS at the edge: Caddy with an internal CA; the Pi is `formstudio.local` (avahi).** Plain HTTP on the LAN is allowed for bring-up only. | A Home Screen web app needs a trusted secure context on iOS. Caddy's root is installed once on the iPad. Tailscale is an alternative, not the default (a third party in the loop). | `03-edge-tls.md` |
| D4 | **Pairing by link:** `form serve --print-token` prints `https://formstudio.local:8443/pair#token=…`; the page stores the token, calls `POST /api/pair`, the engine answers with a session cookie. | The token is in the URL fragment, which browsers never send; the cookie makes navigational downloads work (Safari cannot attach an `Authorization` header to a link); `SameSite=Strict` plus the Origin check cover CSRF. | `02`, `04`, `07` |
| D5 | **Time budgets scale by a measured machine factor**, not by hand-picked env vars. First the env vars (`FORM_BUILD_TIMEOUT`, `FORM_FEATURE_BUDGET`), then a startup micro-benchmark cached in `<data>/machine.json`. | Every budget is a "quiet machine" number (`form/studio.py:151`, `form/featureprog.py:371`, `form/worker.py:460`) with no machine-class term. | `05-kernel-performance.md` |
| D6 | **Slicing on the Pi with PrusaSlicer from Debian trixie apt (2.9.2).** Bambu Studio through Flatpak is optional; `form.adapters.remote` is a specified seam, built only if the bench says so. | The only official-grade arm64 build with vendor bundles beside the binary that `shipped_dirs()` finds. | `06-slicer-arm.md` |
| D7 | **Privacy: the Pi runs with the three senders off** until a consent path exists in the page. | Consent today is the QML app's card; `form/web` has none. "Never send anything before the yes." | `07-security-privacy.md` |
| D8 | **Deploy = a git checkout on the Pi** (a release tag, or the branch under test), `systemctl --user restart form-studio`, a smoke call, the iPad reloads. No update channel. | `docs/RELEASING.md`: one release line, no channels. "A test build" is a deployment choice, not a product channel. | `08-release-deploy.md` |
| D9 | **A native shell is optional and thin, but its pipeline is proved first.** A WKWebView app built by Xcode Cloud, installed through TestFlight; the rented Mac is for the one-time setup only. | The web client is the product; the shell adds the Files picker, Share sheet, Keychain and no browser chrome. The cloud route has the most external unknowns and needs none of the engine work, so the spike (phase 0.5) runs before everything else. Paid programme required. | `11-native-shell.md` |

## 3. Modules

| Module | Document | Delivers | Depends on |
|---|---|---|---|
| A · The host | `01-host-pi.md` | the Pi provisioned, units, storage, logs, backups, updates | — |
| B · Engine remote mode | `02-engine-remote.md` | `form/server.py` answers the LAN with a token; `/healthz`; tests | A (to run on) |
| C · The TLS edge | `03-edge-tls.md` | Caddy, `formstudio.local`, iPad trust | A |
| D · The web client | `04-web-client.md` | pairing page, touch pass, uploads, downloads, read-only panels, PWA | B, C |
| E · Kernel performance | `05-kernel-performance.md` | the bench numbers, the machine factor, the `[kernel]` fix | A |
| F · Slicing on arm64 | `06-slicer-arm.md` | PrusaSlicer wired and verified; the evidence; the remote-slicer seam | A |
| G · Security and privacy | `07-security-privacy.md` | threat model, token lifecycle, limits, switches, audit | B, C |
| H · Release and deploy | `08-release-deploy.md` | the deploy script, smoke test, rollback, the native-app answer | B |
| I · Testing and acceptance | `09-testing.md` | what to run on the Pi, what to check from the iPad, evidence labels | all |
| J · Agent runbook | `10-agent-runbook.md` | the order of work, branches, checkpoints, what to report | all |
| K · Native shell | `11-native-shell.md` | **K1 the spike (exists): the app, the spec, the cloud script, the tests**; K2: pairing, Keychain, downloads, the smoke test, the refresh | B, C, D (K2 only; K1 needs nothing of the engine) |

`TASK.md` is the one-page brief to hand the agent; everything else is reference.

## 4. Phases (what the agent does, in order)

| Phase | Modules | Done when |
|---|---|---|
| 0 · Provision (exists) | A | `packaging/pi/setup.sh` ran; `form setup --check` lists the slicer; `scripts/ci/bench.py run --skip-app` wrote `bench.json` |
| 0.5 · Prove the pipeline (spike, exists) | K1 | the five lines of `11-native-shell.md` §0: a push to `pi-shell-spike` builds in Xcode Cloud, signs, uploads, installs through TestFlight on the iPad, and opens a page — **before any engine change**; it needs only the owner's enrolment and two values in `shell/project.yml` |
| 1 · Remote mode | B, G | a token-bearing request from another machine on the LAN is answered; without one it is 401; loopback behaviour unchanged; `tests/test_server_remote.py` green |
| 2 · Edge | C | `https://formstudio.local:8443` opens on the iPad with no certificate warning |
| 3 · Client | D | the iPad pairs by link, talks to the agent, uploads a photo, reads checks, downloads a STEP, installs to the Home Screen |
| 4 · Performance | E | budgets derive from `machine.json`; three recipes from `bench.json` build without a timeout on the Pi |
| 5 · Slicing | F | a design sliced on the Pi with PrusaSlicer 2.9.2, its evidence naming the version; the first slice's time recorded |
| 6 · Deploy | H, I, J | `packaging/pi/deploy.sh <ref>` deploys, smokes and rolls back; the iPad shows the new version |
| 7 · Shell (optional) | K | a TestFlight build installs on the iPad from the rented-Mac session; the shell pairs by link |

Phases 0.5, 1 and 2 can proceed while E's bench runs; D needs B and C; F needs A only. The shell's *features*
(K2) come last, if at all, after D has been used for a while: every feature goes into the web client first.

## 5. Non-goals

- A native iPad app with logic of its own. The optional shell (module K) holds the web client and nothing more.
- The desktop QML app against a remote engine (its bridge starts the engine in-process). The ssh tunnel serves a laptop today.
- Sending files to a printer or a service from the Pi (`AGENTS.md` rule 7). Nothing in this plan does.
- Approving a release over HTTP (rule 6). The guard refuses any route whose name carries `approve`, as `http_api` does.

## 6. Rules that bind every module

From `AGENTS.md`: the kernel runs only in worker processes; software Form Studio drives sits behind adapters (`form/adapters/`); an artifact is current only under its key; nothing given is dropped (strict keys, `form/strict.py`, `form/argcheck/`); files a person takes away go through `form/outputs.py` and `outputs/` at head; provenance is evidence (measured only when the person measured it); never invent physical results; a slice is a simulation; no printing, no uploads; project mutations take `Studio.lock`; done is the server's answer (`verify`). Every module names the rules it touches.

## 7. The deployment question, answered now

**Yes, for this architecture: a test build of the iPad app is deployed without any macOS machine, Apple account or
signing**, because the app is the engine's own web page. "Deploy" is `packaging/pi/deploy.sh <ref>` on the Pi; the
iPad reloads, and the service worker picks up the new build on the next launch.

**And yes through TestFlight, if the owner wants the native shell (module K)**: with the paid programme and a
rented Mac for a one-hour setup, Xcode Cloud builds every later revision from a push and TestFlight installs it on
the iPad; no Mac is involved after the setup. The other no-Mac routes (xtool, AltLinux, ideviceinstaller) stay
recorded in `08-release-deploy.md` §5 as what they are.
