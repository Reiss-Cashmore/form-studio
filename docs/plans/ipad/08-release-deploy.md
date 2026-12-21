# H · Release and deploy: what a "test build" is, how it reaches the Pi, and the native-app question

Delivers: `packaging/pi/deploy.sh` (deploy, smoke, rollback), the version the iPad shows, and the recorded answer
to "can a native test build go on the iPad without macOS?". Depends on B. Uses C, D, F.

## 1. What "a test build of the iPad app" means here

The iPad app is the native SwiftUI client (D1, `12-native-client.md`), built by Xcode Cloud and installed through
TestFlight; `form/web` is the browser fallback served by the engine, with no build step and no bundle. A native build
is a push to `pi-shell-spike` (only the integrator pushes; one push is one Xcode Cloud build) and its TestFlight
install. A test build of the fallback is **an engine revision deployed on the Pi**: a release tag (`vX.Y.Z` from
`main`) or a development branch under test. Both clients show the engine's version from `/healthz` (module B §2.3) on
the pairing screen and in the inspector; the web fallback's service worker (module D §5) picks up new static files on
the next launch and offers a reload.

There is no update channel and no "test" channel in the product (`docs/RELEASING.md`: one release line, no
channels, the version shown plain `X.Y.Z`). Which revision the Pi runs is a deployment choice, made by the person
who runs `deploy.sh`, recorded in `<data>/deployed.json`, never surfaced as a channel.

## 2. Where the work lands

Per `docs/WORKFLOW.md`: branches are made from `pi-shell-spike` in a Ghostex worktree; only the integrator merges the
wave and pushes `pi-shell-spike` (one push is one Xcode Cloud build); `scripts/premerge.sh` runs before a merge. The
agent on the Pi works in its worktree; the Pi's *serving* checkout is separate (`~/form-studio` for the service, the
agent's worktree elsewhere) so a half-finished branch is never what the iPad talks to.

## 3. `packaging/pi/deploy.sh`

```
packaging/pi/deploy.sh <ref> [--dirty]        # ref: a tag, a sha, a branch (origin/<branch>)
packaging/pi/deploy.sh --status               # what is deployed, since when, its health
packaging/pi/deploy.sh --rollback             # the previous entry of deployed.json
```

Steps, each printed and each stoppable:

1. `git fetch --prune`; refuse a dirty tree unless `--dirty` (development only; the status line says so).
2. `git checkout --detach <ref>`; record the sha.
3. If `requirements.lock` changed since the last deploy: `uv pip install --python .venv/bin/python -r
   requirements.lock` (and `--no-deps -e .`). If `uv.lock`/`pyproject.toml` changed the Python requirement, stop and
   say so.
4. If `.fast/ports/` changed: `.venv/bin/python scripts/build_native.py --require` (Rust present: module A).
5. `systemctl --user restart form-studio`; wait up to 60 s for `GET http://127.0.0.1:4173/healthz` → 200 with the
   expected version.
6. Smoke with the token (`~/.config/form-studio/studio.toml` and `http_api.token_path`): `GET /api/studio` → 200;
   `.venv/bin/python -m form setup --check` → the slicer row is ok (module F); `GET /file/…` of the newest output
   with the cookie → 200.
7. Append `{"ref", "sha", "deployed_at", "by": "deploy.sh", "healthy": true}` to `<data>/deployed.json`
   (a list, the newest last); on any failure, roll back to the previous sha automatically and report.
8. Print the pairing link (`form serve --print-token`) and the version the iPad will show.

`--status` reads `deployed.json` and the live `/healthz`; `--rollback` re-runs steps 2–7 for the previous entry.
The script is POSIX sh like `setup.sh`, asks nothing (the person ran it), and never pushes to git.

## 4. Version and the start line

- `/healthz.version` is `form.__version__` as `form.shown_version()` shows it: plain `X.Y.Z`, no suffix
  (`form/__init__.py:7`, `:16`; `docs/RELEASING.md`: the version is shown plain). A development revision is told
  apart by the deploy record (`deployed.json`, `deploy.sh --status`), never by a suffix the iPad sees.
- The engine's start line (module B §3) carries the version, the checkout's short sha (operator-facing, in the
  journal), the machine factor (module E) and the slicer version (module F): one line to paste into a bug report.

## 5. A native iPad app without macOS — the recorded answer

**A native iPad app without macOS was the question; the answer is Xcode Cloud + TestFlight.** The options, with what
was verified in December 2026:

| Route | Needs | Gives | Verdict |
|---|---|---|---|
| **Web app / Home Screen (`form/web`)** | nothing from Apple | the browser fallback; "deploy" is `deploy.sh` | **Not the product.** Kept as the browser fallback (D1) |
| **Xcode Cloud + TestFlight (module L)** | the paid programme ($99/yr; 25 compute hours/month included), a GitHub repository, a rented Mac for about an hour of one-time setup | Apple builds, signs and distributes from a push; the iPad installs from TestFlight; builds expire after 90 days | **Chosen (D1): the native app is the client.** Apple-sanctioned, no Mac after setup, and the developer never compiles locally |
| **AltLinux / AltStore on Linux, Sideloadly** | a built `.ipa`, an Apple ID (free: 7-day expiry, 3 sideloaded apps, 10 App IDs/week) | installs and re-signs an existing IPA | Install-only; the IPA still has to be built somewhere |
| **ideviceinstaller 1.2.0 (libimobiledevice)** | a signed IPA with an ad-hoc or development profile (the paid programme) | USB install from Linux | Works for older iOS; its tracker has open iOS 17 install failures; fragile for a dev iPad on a current iOS |
| **Swift Playgrounds 4 on the iPad** | nothing | SwiftUI apps built and run on the iPad itself | Possible for a tiny SwiftUI shell; the app's support status is uncertain and the project types are limited; not a path for this codebase |
| **Expo Go / EAS** | a React Native project | a JS app on the iPad from a LAN server; cloud builds | A WebView shell around the same page, with a new toolchain |

The recommendation is the native app (D1): built by Xcode Cloud and installed through TestFlight with the paid
programme and one rented-Mac session (module L, `12-native-client.md`). The engine's HTTP API (`/v1`, OpenAPI
generated) is the contract either way. The routes below are kept for the record:

| Route | Needs | Gives | Verdict |
|---|---|---|---|
| **xtool** (xtool-org/xtool; SwiftPM on Linux/Windows) | the Swift toolchain for Linux, Apple's iOS SDK (xtool fetches Xcode's), an Apple ID (free works) | build, sign and run a SwiftPM-based app on a connected device; 7-day signing with a free ID; "doesn't let you deploy builds to App Store Connect yet" (its announcement) | The only no-Mac, no-paid-account native route. It uses Apple's SDK off Apple hardware, which Apple's Xcode licence does not permit (noted on its own launch thread). Check the release assets for `linux-aarch64` before assuming it runs on the Pi. |

## 6. Rules that bind

- `docs/RELEASING.md`: no channels, no dev builds in the product; `deploy.sh` deploys revisions, it does not
  invent versions.
- Rule 9: outputs the iPad downloads are the head's `output_files` under `outputs/`; a deploy that changes the head
  is a revision change, never a file swap.
- Rule 6: no deploy step approves anything.

## 7. Tests and acceptance

- `tests/test_packaging_pi.py`: `deploy.sh` passes `sh -n`; `--status` on a non-deployed tree says so without
  failing; `deployed.json` is append-only (a unit test on the helper, if the logic moves into `form/deploy.py` —
  preferable: keep the deploy script thin and test the Python).
- On the Pi: `deploy.sh <branch-or-sha> --dirty` for development, `deploy.sh v1.2.1` for a release; the iPad's pairing
  screen shows the new version within one launch; `--rollback` returns to the previous sha with a healthy smoke.

## 8. Risks and open questions

- A deploy while the iPad is mid-conversation: the restart cancels running jobs (`serve()`'s `finally`: "running
  jobs end as cancelled"); `deploy.sh` should refuse while a job is running unless `--force`, reading the activity
  feed (`/api/activity`) for a running job first.
- Keeping the agent's worktree and the serving checkout apart needs no second `.venv`: the worktree uses the serving
  checkout's `.venv` (about 1.5 GB on the SSD).
