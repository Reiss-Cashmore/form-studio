# L · The native client: a SwiftUI app on the iPad, built by Xcode Cloud

Status: **decided 2026-12-20** (README D1, D9–D12); the scaffold (A0) is on `pi-shell-spike`, and E1 and E2 are on
their branches. This document is what the coordinator dispatches from: §2 the method, §3 the build loop, §4 the
experiments, §5 the units, §6 the rules, §7 the owner's part.

## 1. What is decided

| Question (asked 2026-12-20) | Answer |
|---|---|
| Native or web | **Native SwiftUI app is the product.** `form/web` stays as the browser fallback (laptop over the tunnel). |
| Build loop | **Xcode Cloud only** for now. Nobody who writes the Swift can run it. |
| Apple Pencil | **Pen as the pointer only** for now: hover, tap-to-select, gizmo drag, squeeze = tool. **Experiments now, implementation in the last phase.** Viable by build 8 and confirmed on real designs in build 10 (`pen-pointer` 534 hover events, hover-to-highlight median 7.77 ms, pencil taps selecting features, 5 squeezes + 5 double-taps switching tools; `pencil-squeeze` 19 double-taps, 15 squeezes, pose/roll; `pen-palm` 1 finger touch cancelled); touch-to-photon missing (`RESULTS.md`). |
| Approve from the iPad | **Yes.** A paired, authenticated client may approve, with every gate of `Studio.approve` holding (unit E2). |
| Target | **iPad Pro 13″ M4, iPadOS 27.** |
| Renderer | **SceneKit**, chosen by build 8 (D12) and confirmed in build 10: 119.74 render callbacks/s (12.91 ms first frame) on real `bin` and 119.26/119.51/119.70/s at 1M/2M/5M synthetic triangles, with `viewer`, `viewer-coupon`, `overlays`, `pick-real` (5/5 hits) and `camera` (6.93–7.51 ms) all passing; RealityKit stayed near 60/s (59.56–60.12/s), Metal held 114.98–120.15/s, and WKWebView reached 59.72 `requestAnimationFrame` callbacks/s (`RESULTS.md`). |

What the Mac app is, in numbers, so "the same experience" has a size: 37,868 lines of QML in 287 components (Home,
Workspace, Bench, the sketch editor on the part, the gizmo, print simulation, Release, eight Settings pages, Talk)
plus 4,932 lines of Python, drawn with Qt Quick 3D. The native client is a from-scratch client at that scale, built
without a local compiler. That fact shapes everything below.

The engine is already the contract: `/healthz`, `/api/pair`, `/api/studio`, `/api/projects` and
`/api/projects/<id>` (`state`, `view`, `outputs`, `run`, `approve`, `revisions`, `layers`, `annotations`), the
`/file/…` downloads, `/api/chat` and its polls. What the native client will need that the engine does not serve yet
(after the probe, not before): the result overlays the Mac app reads from disk (`form/app/resultgeo.py`: stress
fields, DFM, scan deviation) as downloads, and face ids on the view payload for picking.

## 2. The method: one build, many experiments

A build is a quarter of an hour and has no debugger, so the first builds are not the app: they are a **probe
harness**, an app that is a list of independent experiments. Each one:

- asks one question and reports `pass`, `fail` or `skipped` (with the reason), the numbers it measured, how long it
  took, and its **raw samples** — so a decode that was wrong still teaches the payload's shape;
- fails soft: it catches and reports; nothing it does takes the app down;
- names what it needs: the engine, a sample design, the owner's hand (a tap, a pen stroke), or nothing.

"Run all" assembles one report, keeps it in the app, posts it to the engine, and offers it through the Share sheet.
The agent reads it on the Pi. Nothing is invented: a number that could not be measured is written as missing.

### 2.1 The report

```json
{"name": "build-7472", "device": "iPad Pro 13-inch (M4)", "model": "iPad18,3", "os": "iPadOS 27.0",
 "app": "1.2.1 (7473)", "screen": {"points": [1032, 1376], "scale": 2, "max_fps": 120},
 "results": [{"id": "tls", "question": "…", "status": "pass", "duration_ms": 412, "metrics": {"protocol": "h3"},
              "samples": [], "notes": ""}]}
```

### 2.2 The report channel (unit E1, `form/probe.py`)

| Route | Body | Answer |
|---|---|---|
| `POST /api/probe/<name>` | the report, JSON, at most 4 MiB; `<name>` letters, digits, `-`, `_`, ≤ 40 | `201 {"ok", "file", "received_at"}` |
| `GET /api/probe[?name=]` | — | `{"reports": [{name, file, received_at, from, device, app, summary: {pass, fail, skipped, total}}]}` |
| `GET /api/probe/<name>/<file>.json` | — | the document |

Stored under `<data>/probes/<name>/<utc time>-<device>.json`, the newest 50 per name kept; a path is confined to its
folder; a malformed or non-object document is refused, never stored. It is an `/api` route like any other: in
remote mode it needs the bearer or the cookie. It is never keyed (not an artifact), never sent anywhere.

Read it on the Pi: `ls ~/FORM/probes/*/`, or `curl -s -H "Authorization: Bearer $(cat ~/FORM/http_api_token)" http://127.0.0.1:4173/api/probe`.

## 3. The build loop

- `shell/` is the app; `shell/project.yml` is the whole project (XcodeGen; `shell/ci_scripts/ci_post_clone.sh` sits
  beside it and runs in Xcode Cloud). Targets: `FormShell` (the app), `FormShellTests` (XCTest, hosted),
  `FormShellUITests` (XCUITest). The name `FormShell` stays: the workflow is bound to it.
- Deployment target **17.0**, so the cloud Xcode's version never matters; the device is the M4 on iPadOS 27. APIs
  newer than iOS 17 are used only under `#available`, and only when their existence is certain.
- One workflow, `shell-spike`: a push to `pi-shell-spike` builds, archives, signs and uploads; TestFlight installs.
  **Only the integrator pushes `pi-shell-spike`** — every push is a build against the 25 hours a month.
- The workflow's **Test** action (the owner enables it once, on the iPad Pro 13″ M4 simulator) runs §4's cloud tests
  without the owner; the start condition is set to manual so merges do not burn builds.
- The TestFlight build expires after 90 days (`11-native-shell.md` §3.5): the owner's reminder.
- Local verification on the Pi is Python only: `tests.test_shell_project` (the spec, the usage strings, the
  script), `sh -n`, ruff. A Linux Swift toolchain on the Pi to type-check the Core files is optional and unverified
  on trixie; never block on it.

## 4. The experiment catalogue

"Needs" says what must be true for the experiment to run: **engine** (paired, on the LAN), **design** (a sample design
with a view and outputs on the Pi, unit E4), **hand** (the owner does something), **pen**, **cloud** (runs in Xcode
Cloud's simulator with no network), or nothing.

| Id | Question | Measures | Decides | Needs |
|---|---|---|---|---|
| `report` | Does the harness assemble and round-trip a report? | JSON encode → decode equality; the Markdown summary | the contract (A0) | nothing |
| `geometry` | Does the engine's view payload decode? | base64 → Float32/UInt32 counts; indices in range; triangle count | the geometry model | nothing (a recorded sample) / engine |
| `dns` | Does a native app resolve `formstudio.local`? | `NWConnection` to the name: resolved address, error; the Local Network prompt seen once (hand) | the name in the settings; whether the prompt needs copy | engine, hand |
| `tls` | Is the private CA trusted, and does ATS accept it? | `GET /healthz`: status or `NSURLErrorDomain` code (−1202 = untrusted); `URLSessionTaskTransactionMetrics`: protocol h2/h3, TLS version; time to first byte | D3's open line 5; the Tailscale fallback or not | engine |
| `pair` | Does pairing work end to end? | `POST /api/pair` → `HTTPCookieStorage` has `form_session` (HttpOnly, Secure, Max-Age); a cookie-only `/api/studio` → 200; no credentials → 401 | the client's auth model | engine, hand (the link) |
| `keychain` | Is the token kept? | Keychain add → read → persist across relaunch (the next launch reports it) | the pairing design | engine |
| `studio-decode` | How heavy is the studio state? | `/api/studio` bytes, `JSONDecoder` and `JSONSerialization` ms | the decode strategy | engine |
| `view-decode` | How heavy is a design's view? | `GET /api/projects/<id>/view`: bytes, decode ms, triangle count, per-feature mesh count | the first-screen budget | engine, design |
| `download` | How fast is the LAN? | `GET /api/projects/<id>/file/outputs/<file>` of the STEP and the STL: bytes, s, MB/s | the 64 MiB cap; the laptop route for scans | engine, design |
| `approve-guard` | Does the engine answer an authenticated approve? | `POST …/approve` on a design id that does not exist: 404 from the route (not the guard's 403); 401 without credentials. Never a real approve | that E2 is deployed | engine |
| `background` | How long does polling continue in the background? | successful `/healthz` polls per second after the owner leaves the app, flushed incrementally to the report file; ends in the `expirationHandler` (iOS suspends after about 30 s, not three minutes) | the "reconnecting" design; notifications | engine, hand |
| `long-job` | A pipeline run from the iPad, to a notification | `POST /api/projects/<id>/run` → poll `GET /api/projects/<id>/job/<id>`; a local notification on completion; total time | the job model on the client | engine, design, hand |
| `render-scenekit` | SceneKit: first frame, frame rate, memory | time to the first render callback, render callbacks/s while orbiting (not GPU FPS), `phys_footprint`; at 1M/2M/5M triangles and the real view | D12 | nothing / engine |
| `render-realitykit` | RealityKit: the same | `ModelEntity` from `MeshDescriptor`; first-frame and frame-time numbers as the API measures them (presentation timestamps/callbacks, labelled as what is counted), `phys_footprint` | D12 | nothing |
| `render-metal` | A bare `MTKView`: the same | one draw call, depth-tested; render callbacks/s and `phys_footprint` at 1M/2M/5M | the floor for the others; the fallback | nothing |
| `render-web` | WKWebView with the engine's own three.js viewer | time to the page's first rendered frame (a `webkit.messageHandlers` post), requestAnimationFrame callbacks/s while orbiting; memory written as missing (`phys_footprint` does not see WebContent's process) | the web fallback's ceiling on this device | engine |
| `shader` | A per-vertex field on a custom shader | SceneKit `SCNShaderModifier` with a float attribute per vertex; a snapshot's pixel read differs across the attribute | whether the Mac app's overlays can be drawn | nothing |
| `pick` | Picking and unprojection | `hitTest` at the view's centre → face index, world point, local coordinates; `unprojectPoint` | the selection and sketch planes | nothing |
| `pen-hover` | Does the pen hover, and how often? | `UIHoverGestureRecognizer` region changes and pencil hover touches per second (not `UIPointerInteraction`); hover → touch hand-off | the pointer design | pen, hand |
| `pen-sampling` | How fast is the pen sampled? | `coalescedTouches` per `touchesMoved`, per second; force, azimuth, altitude ranges seen | ink smoothing, the latency budget | pen, hand |
| `pen-palm` | What does palm rejection look like to the app? | finger touches seen during a pencil stroke, their areas and durations, and every `touchesCancelled` | finger = navigate, pen = act | pen, hand |
| `pen-latency` | What is the pen's software pipeline latency? | a `CADisplayLink` ink trace: each coalesced touch's timestamp against the `targetTimestamp` of the first frame that drew it, labelled software pipeline latency (not touch-to-photon) | the ink pipeline's budget | pen, hand |
| `list-scroll` | A long feed in SwiftUI `List` | 5 000 rich rows, a 5 s programmatic scroll: FPS, dropped frames, memory | Talk and Bench lists | nothing |
| `collection-scroll` | The same rows in `UICollectionView` | the same numbers | List vs. a representable | nothing |
| `markdown` | Reply text | 1 000 Markdown blocks: `AttributedString` parse + layout ms | the transcript renderer | nothing |
| `layout` | The window at every width | `NavigationSplitView` columns at the current width, size classes, safe areas, scene sizes on resize; four orientations | the iPad layout | nothing, hand (rotate) |
| `display` | The display | `maximumFramesPerSecond` only (no gesture-performance API exists) | ProMotion for the viewer | nothing |
| `keyboard` | The composer | a growing `textarea` with the on-screen keyboard: the safe-area change, the scroll view's bounce | the talk composer | hand |
| `share` | A file out of the app | the downloaded STEP through `ShareLink` → Save to Files (observed) | outputs to Files | engine, design, hand |

Cloud tests (A6) cover `report`, `geometry` (with a recorded sample) and the harness UI on the simulator; everything
with "engine", "design", "hand" or "pen" runs only on the owner's iPad.

Build 8 (2026-12-21, iPad Pro 13-inch M4, iPadOS 27.3) ran the complete catalogue in its third run (39 rows: 36
pass, 2 skipped, 1 fail): the renderer rows at 1M/2M/5M synthetic triangles and the real `bin` view, `shader`,
`pick`, the four `pen-*` rows, `list-scroll`, `collection-scroll`, `markdown`, `layout` (11 observations), `display`,
`report`, `geometry`, `dns`, `tls`, `pair`, `keychain`, `studio-decode`, `view-decode`, `download`, `approve-guard`,
`share` and `post-probe` passed; the earlier `-1202` failures were HTTP/3 advertised by Caddy and cached by the app
(every QUIC connection failed the trust check while Safari passed), not an untrusted trust store; `long-job` failed
because the client sent HTTP method `{}GET` (a swapped argument, fixed in build 9), and `background` (app not left
within 60 s) and `keyboard` (hardware keyboard attached) were skipped — see `RESULTS.md`.

Build 10 (2026-12-23, app `1.2.1 (10)`, commit `af4fe07`, 65 rows: 59 pass, 3 fail, 3 skipped) added and passed
Diagnostics (5/5: `trust-store`, `tls-detail`, `h3`, `pair-detail`, `resolve`), Real-design Viewer & Pen (6/6:
`viewer`, `viewer-coupon`, `overlays`, `pick-real`, `pen-pointer`, `camera`), Platform Proofs (7/9 pass:
`key-shortcuts`, `split-view`, `files-in`, `notifications`, `relaunch`, `promotion`, `pencil-squeeze`; 2 skipped:
`pasteboard`, `text-input`), Engine Flows (5/7 pass: `checks`, `outputs`, `run`, `revisions`, `approve-release`),
plus `keyboard` (now pass) and `keychain` cross-launch persistence; the 3 failures were `long-job` (HTTP 501
`{}GET`, while `run` passed without a body in 0.414 s), `talk` (turn 1 failed: Claude Code not signed in; turn 2
done), and `upload` (HTTP 200 then Swift JSON decode error), and `background` remained skipped — see `RESULTS.md`.

## 5. The units (what the coordinator dispatches)

Each unit owns its files and edits no other unit's. The registry (`Sources/Core/Registry.swift`) and `project.yml`
are the integrator's.

| Id | Unit | Owns | Depends on | Done when |
|---|---|---|---|---|
| **E1** | The report channel | `form/probe.py`, the routes in `form/server.py`, `tests/test_probe.py`, the probe cases of `tests/test_server_remote.py` | — | green. Known trap: the test server allows 3 auth failures a minute per peer, and an unauthenticated call in one test spends the budget of every test after it — give every unauthenticated test its own `X-Forwarded-For` value, or run the probe tests on their own server. |
| **E2** | Approve over remote mode | `_guard` in `form/server.py`, the approve case, `02-engine-remote.md` §4, `07-security-privacy.md` §6, `docs/HTTP_API.md`'s note | — | authenticated approve on an unknown design → 404 from the route; unauthenticated → 401; the three documents say the same words and name D11 |
| **E3** | Pi deployment, module C in the repo | `~/.config/form-studio/studio.toml`, `packaging/pi/studio.toml.example`, `packaging/pi/caddy/`, `packaging/pi/setup.sh`, `packaging/pi/README.md` | — | `allow_remote = true`, `public_url = "https://formstudio.local:8443"`; presets `Original Prusa MK4S 0.4 nozzle`, `Prusament PLA @MK4S`, process `0.20mm STRUCTURAL @MK4S 0.4` (owner's choice); the Caddy site file (as it runs on the Pi) committed and installed by `setup.sh` with a yes; `systemctl --user start form-studio` and `curl -sk https://formstudio.local:8443/healthz` → 200; `http_api_token` 0600 |
| **E4** | Sample designs | `~/FORM` through the CLI | E3 | coupon, gridfinity bin and vase created and pipelined with a slice; `output_files` to download |
| **A0** | **The scaffold — the gate** | `shell/project.yml`, `shell/Sources/Core/*` (Experiment, ExperimentResult, Report, ReportStore, the Engine protocol, Registry), `shell/Sources/App/*` (the list, a detail, Run all, the report), `ServerSettings.swift`, the smoke test's skeleton | — | **built alone and green in Xcode Cloud before anything lands on it.** A broken skeleton fails every later unit's build; one cycle buys isolation. |
| **A1** | Networking and pairing | `Core/Engine.swift` (the implementation), `Core/Keychain.swift`, `Experiments/Network.swift` | A0 | `dns`, `tls`, `pair`, `keychain` report; the server sheet takes a pasted pairing link |
| **A2** | Data experiments | `Experiments/Data.swift` | A0, E1, E2 | `studio-decode`, `view-decode`, `download`, `approve-guard`, `background`, `long-job` report |
| **A3** | The renderer bake-off | `Sources/Rendering/*`, `Experiments/Renderer.swift` | A0 | the four `render-*` rows, `shader`, `pick`, each at 1M/2M/5M triangles and the real view. Splittable four ways, one file each. The most compile-fragile unit: the most conservative writer, or four. |
| **A4** | Pen as the pointer, experiments only | `Sources/Pen/InkCanvas.swift`, `Experiments/Pen.swift` | A0 | `pen-hover`, `pen-sampling`, `pen-palm`, `pen-latency` report. No product feature. |
| **A5** | Interface performance | `Experiments/Interface.swift` | A0 | `list-scroll`, `collection-scroll`, `markdown`, `layout`, `display`, `keyboard`, `share` report |
| **A6** | Cloud tests | `shell/FormShellTests/*`, `shell/FormShellUITests/Smoke.swift` | A0 | XCTest: `report`, `geometry`; XCUITest: launch with `-probe-smoke`, the list renders, the logic-only experiments run, the results view appears |
| **D1** | These documents | this plan folder, `packaging/pi/README.md`, `tests/test_shell_project.py` | — | README amended; this file; 02/07/09/10/11/TASK/RESULTS updated; `test_shell_project` covers the test targets, the usage strings and the smoke file |
| **I1** | Integrate and ship | the registry, one push | all | one push to `pi-shell-spike`; a green build; TestFlight |
| **I2** | Run and decide | `RESULTS.md` | I1, E4 | the owner runs the catalogue on the iPad; the agent reads `<data>/probes/`, records every line, and writes the renderer and pen decisions |

**Wave 1, in parallel:** E1, E2, E3, D1, A0. **Gate:** A0 green in Xcode Cloud. **Wave 2, in parallel:** E4, A1–A6,
each on its own branch from the A0 result. **Wave 3:** I1, I2 — then the app's own plan is written from the numbers.

## 6. Rules for every Swift unit

1. Only APIs you are certain exist on iOS 17; nothing newer unless wrapped in `#available`. No third-party dependency.
2. Each experiment fails soft and reports; raw samples go in the report; a number that could not be measured is
   missing, never estimated.
3. Edit only your files; the registry and `project.yml` are the integrator's; `Sources/` carries no `http://`
   literal and no ATS exception (`tests/test_shell_project.py`).
4. The app makes no request except to the engine the person named (`11-native-shell.md` §5): no analytics, no
   crash SDK, nothing third-party.
5. Only the integrator pushes `pi-shell-spike`.

## 7. Only the owner can

- Xcode Cloud: enable the **Test** action on the iPad Pro 13″ M4 simulator; set the start condition to manual.
- Install `http://formstudio.local/ca.cer` on the iPad and enable full trust for the root under Settings > General >
  About > Certificate Trust Settings, before the first engine experiment.
- Install from TestFlight; put the pairing link on the iPad (`form serve --print-token` on the owner's terminal).
- Run "Run all"; the pen strokes; leave the app for the background experiments; rotate the iPad; observe the Local
  Network prompt once.

## 8. Rules that bind

- Rule 6: no *agent* approves; a paired person may, from the app (D11, unit E2). Rule 7: the app sends files to
  nowhere; outputs are downloads the person shares. Rule 9: downloads are the head's `output_files`, whole paths.
- Rule 8: the app says "done" only as `verify` does; the Make mode shows the checks before it approves.
- "Nothing given is dropped": the report channel refuses by name, it never ignores a field (it stores the document
  as sent).
- `LICENSE-EXCEPTION.md` §2: the app talks to Form Studio only through its HTTP API, so it is a separate work.
- Privacy (D7): the Pi's three senders stay off; the app itself has no telemetry to switch off.

## 9. Risks

- Compile blindness: a typo is a build. The scaffold gate, the file ownership and the conservative-API rule are the
  mitigation; so is the cloud Test action, which compiles the test bundles too.
- The 25 hours a month: one integrator, manual start, and a build that carries many experiments at once.
- Wi‑Fi only on the Pi (`wlan0`, about 72 Mbit/s measured 2026-12-20): fine for talk and a STEP, slow for a scan;
  `download` measures it.
- Overlays: the Mac app reads result buffers from disk; the engine serves none yet. Recorded in §1, not in this
  build.
