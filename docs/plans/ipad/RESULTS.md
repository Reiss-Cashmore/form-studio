# RESULTS — the iPad plan, as measured (nothing invented; a missing number is written as missing)

Started 2026-12-18 on the spike (module K1, `11-native-shell.md` §0). Owner's hardware: Raspberry Pi 5 **8 GB**;
an iPad; Xcode 27.3 on a temporary Mac (macOS 26.6.1, Apple M3 Max) for the one-time setup.

## K1 · the spike: Xcode Cloud → TestFlight

| Line | Result | Evidence |
|---|---|---|
| 0 · Local proof on the Mac | **pass** | `swiftc -typecheck -warnings-as-errors` against the macOS SDK; `xcodebuild build` and `archive` for `generic/platform=iOS` unsigned against the iOS 27.3 SDK: `BUILD SUCCEEDED`, `ARCHIVE SUCCEEDED`; the bundle: arm64, `com.neurio.formstudio`, "Form Studio", both usage strings, `ITSAppUsesNonExemptEncryption` false, the icon in `Assets.car`. Two bugs found this way: the project's own version defaults outranked the script's xcconfig (`0.0.0 (1)` → fixed, `1.2.1 (457)`); see line 1 for the second |
| 1 · The cloud build | **pass** | Xcode Cloud run 1 failed in 36 s: "Project FormShell.xcodeproj does not exist at shell/FormShell.xcodeproj" — the script sat at the repository root; Apple's rule is a `ci_scripts` directory **beside the project**. Moved to `shell/ci_scripts/` (`f68d38c7`). Run 2 succeeded (plain build, no archive: the default workflow has Archive off). Run 3 succeeded with **Archive - iOS** enabled, Platform iOS, Distribution Preparation "TestFlight (Internal Testing Only)"; the artifacts list `FormShell.xcarchive`. Build number: from the run's artifacts page (not copied here yet) |
| 2 · Signing and upload | **signing pass**; upload: see line 3 | The archive action signed with the team's cloud-managed certificate (YFBXK6KCL6); the upload happens in the TestFlight post-action |
| 3 · TestFlight internal | **pass** | The TestFlight post-action uploaded the archive; the build installed on the iPad from the TestFlight app (internal tester: the Account Holder). Build number shown in TestFlight: to be copied from App Store Connect |
| 4 · On the iPad | **pass** (launch) | The app runs on the owner's iPad from TestFlight (2026-12-18). The Server sheet's URL and the Local Network prompt are checked against the Pi's engine once module C is up |
| 5 · ATS | pending | `https://formstudio.local:8443` with the private CA (module C not yet set up); until then the shell shows its own "not answering" page for that address, as designed |

Workflow facts learned (now in `11-native-shell.md` §3.4): the artifact dropdown of a distribution post-action lists
archives from **completed** builds, so the first archive run must precede adding the post-action; "Notarize" is a
macOS concept and does not apply; the editor defaults new actions to macOS — set Platform iOS on each. The 2026-12-18 TestFlight build expires after 90 days (2027-03-18): re-run the workflow before then (`11-native-shell.md` §3.5).

## The Pi, as found on 2026-12-20 (measured on this Pi)

Pi 5 Model B Rev 1.0, 4 cores, 7.9 GB RAM, 476 GB NVMe as root (not SD), 2 GB zram, Debian 13 trixie, kernel 6.18,
`throttled=0x0` at 62.6 °C idle. `formstudio.local` resolves through avahi to 192.168.105.125 on **Wi‑Fi** (`wlan0`,
−32 dBm, 72 Mbit/s). Python 3.12.16, OCP 8.0.1.1 + build123d 0.13.0 importable, **9/9 native ports built**, Caddy
2.6.2 active on :80/:8443 with the internal CA (`form-studio.caddy` installed by hand, not yet in the repository),
PrusaSlicer 2.9.2+dfsg-1. The engine boots on a scratch config: `/healthz` in about 4 s. The slicer resolves
`available: false`: the preset names in `studio.toml` are misspelled against the shipped bundle (`Prusa MK4S 0.4
nozzle` → `Original Prusa MK4S 0.4 nozzle`; `Prusament PLA @MK4S 0.4` → `Prusament PLA @MK4S`; and the MK4S has no
`0.20mm QUALITY` print profile at 0.4 — SPEED or STRUCTURAL, the owner's choice).

## F · Slicing on the Pi (measured 2026-12-21)

PrusaSlicer 2.9.2+dfsg-1 (Debian arm64) at `/usr/bin/prusa-slicer` sliced three designs on this Pi with no
`DISPLAY` and no Xvfb wrapper (the seeded wrapper `~/.local/bin/prusa-slicer-cli` was unused). Each line is the
slice step's wall time from the pipeline run's own `steps` and the layer count from the slice:

| Design | Command (serving config and data) | Slice wall time | Layers | Slicer / machine | Evidence |
|---|---|---|---|---|---|
| coupon | `form run coupon` | 0.734 s | 50 | PrusaSlicer 2.9.2, arm64 | simulation by the slicer (record: `slicer_name: PrusaSlicer`, `slicer_version: 2.9.2`, `evidence: simulated`) |
| 2×2 gridfinity bin | `form run --force bin` | 6.166 s | 230 | PrusaSlicer 2.9.2, arm64 | simulation by the slicer (same record fields; one warning: print stability issues) |
| vase | `form run --force vase` | 3.235 s | 750 | PrusaSlicer 2.9.2, arm64 | simulation by the slicer (same record fields) |

The slice record at commit 62422bb has no architecture field: arm64 is from the host and package (`uname -m` →
aarch64, `dpkg --print-architecture` → arm64, the `prusa-slicer` package Architecture arm64), not from
`artifacts/slice/<key>/meta.json`. The adapter now writes `slicer_arch` (`arm64`) into the slice record. The G-code
headers name `PrusaSlicer 2.9.2`; the record's `time_s` is the slicer's print estimate, not the slice wall time.

The first-slice `verify(project)` results: coupon `done: true`, vase `done: true`; the bin is **not done**
(`done: false`) — its open FAIL is `Thinnest wall: 1.20 mm (min 1.20 mm) [computed]` (1.20 mm equals the 1.20 mm
minimum), with a WARN `Fit outside its tolerance window: 90% modelled (min 95%) [model]` (a statistical model). The
bin was not changed; its slice and outputs still exist.

## L · the probe build — Probe build 8 (2026-12-21, iPad Pro 13-inch M4)

Report `build-8` (third and complete catalogue run, after the TLS fix): app **1.2.1 (8)**, `device` iPad, model
**iPad16,6** (iPad Pro 13-inch M4), **iPadOS 27.3**, screen **1600×1200 points at 2×, max 120 fps**. Read from
`/home/pi/FORM/probes/build-8/20261221T212052-958-a4786c-iPad.json` (received 2026-12-21 21:20:52 UTC; the document
the app posted itself). Evidence class: **measured on the device by the harness** (`09-testing.md` §1); nothing here
is a physical result, and hand observations still owed are named missing.

### The 39 experiments

| Experiment | Status (duration) | Measured / note |
|---|---|---|
| `report` | pass (6 ms) | JSON 318 bytes, summary 218 chars; `roundtrip-check` synthetic sample round-trips |
| `geometry` | pass (0 ms) | view sample 9353 bytes; JSONDecoder 0.43 ms, JSONSerialization 0.07 ms, geometry decode 0.02 ms; 150 vertices, 288 indices, 450 edge floats, 3 feature meshes, 96 triangles, `indices_in_range` true (bar 64 triangles/86 vertices, origin 2/4, slots 30/60) |
| `dns` | pass (2508 ms) | `formstudio.local` on `wifi`, port 8443 resolved to `192.168.105.125%en0:8443`; samples: waiting (`NWError 50 - Network is down`), then ready. Local Network prompt seen by owner: **missing** (needs hand) |
| `tls` | pass (56 ms) | `GET /healthz` status 200 over `h2`, TLSv1.3, TTFB 10.52 ms; engine version 1.2.1, `remote` true, uptime 8928 s, kernel size 2/started 1/busy 0/restarts 0 |
| `pair` | pass (402 ms) | `POST /api/pair` 200; `form_session` cookie present, HttpOnly true, Secure true, Max-Age expiry true, expires 2027-12-21T21:17:15Z; cookie-only `/api/studio` 200; unauthenticated `/api/studio` 401 |
| `keychain` | pass (8 ms) | `add_and_read_ok` true; `bearer_token_in_keychain` true; `had_previous_marker` false; `written_at` 2026-12-21T21:17:15Z; cross-launch persistence not measured (needs relaunch) |
| `studio-decode` | pass (46 ms) | 91405 bytes; JSONDecoder 11.81 ms, JSONSerialization 0.98 ms; 8 top-level keys (assistant 5, chat 11, env 14, feature_kinds 21, projects 3, recipe_titles 21, recipes 14, trash number/bool) |
| `view-decode` | pass (94 ms) | `bin` view 319688 bytes; 8 feature meshes, 7252 triangles, 7090 vertices, 21756 indices, `indices_in_range` true; geometry decode 0.24 ms, JSONDecoder 0.46 ms, JSONSerialization 1.04 ms |
| `download` | pass (695 ms) | `bin`: STEP 624693 bytes (625 KB) in 0.23 s at 2.59 MB/s; STL 1003384 bytes (1 MB) in 0.372 s at 2.57 MB/s; 2 files, both status 200 |
| `approve-guard` | pass (131 ms) | authenticated approve on an unknown project id → 404 from the route; unauthenticated → 401; nothing approved |
| `background` | skipped (61994 ms) | app did not enter background within 60 s (needs hand); no polling number |
| `long-job` | fail (5947 ms) | HTTP 501, `Unsupported method ('{}GET')` — the app sent HTTP method `{}GET` (a swapped argument in the client; fixed in build 9); `notification_authorized` true recorded before failing |
| `render-scenekit-1m` | pass (5068 ms) | 1002528 triangles, 502681 vertices; geometry gen 17 ms, first frame 447.75 ms; render callbacks 547 = 109.27/s, display-link 550 = 109.86/s; baseline 39.3 MB → 264.7 MB, delta 225.41 MB |
| `render-scenekit-2m` | pass (5054 ms) | 2000000 triangles, 1002001 vertices; geometry gen 19 ms, first frame 22.94 ms; render callbacks 598 = 119.56/s, display-link 599 = 119.76/s; baseline 262.61 MB → 361.25 MB, delta 98.64 MB |
| `render-scenekit-5m` | pass (5103 ms) | 5005448 triangles, 2505889 vertices; geometry gen 49 ms, first frame 38.27 ms; render callbacks 597 = 119.33/s, display-link 599 = 119.73/s; baseline 359.16 MB → 613.47 MB, delta 254.31 MB |
| `render-scenekit-view` | pass (5379 ms) | **SceneKit on `bin`**: 8 mesh parts, 7252 triangles, 7090 vertices, payload 319688 bytes, decode 2 ms; first frame 11.96 ms; render callbacks 577 = 115.38/s (~115/s), display-link 576 = 115.18/s; baseline 611.39 MB → 213.59 MB, delta 0 MB (as reported) |
| `render-realitykit-1m` | pass (6042 ms) | 1002528 triangles, 502681 vertices; geometry gen 15 ms, first update 1.95 ms; `SceneEvents.Update` callbacks 292 = 58.32/s (not post-GPU frames), display-link 476 = 95.07/s; baseline 211.5 MB → 527.11 MB, delta 315.61 MB |
| `render-realitykit-2m` | pass (5198 ms) | 2000000 triangles, 1002001 vertices; geometry gen 21 ms, first update 1.11 ms; scene update callbacks 300 = 59.91/s, display-link 598 = 119.43/s; baseline 526.86 MB → 579.38 MB, delta 52.52 MB |
| `render-realitykit-5m` | pass (5358 ms) | 5005448 triangles, 2505889 vertices; geometry gen 42 ms, first update 2.27 ms; scene update callbacks 300 = 59.99/s, display-link 410 = 81.99/s; baseline 579.02 MB → 796.31 MB, delta 217.3 MB |
| `render-realitykit-view` | pass (5291 ms) | **RealityKit on `bin`**: 8 mesh parts, 7252 triangles, 7090 vertices, payload 319688 bytes, decode 2 ms; first update 2.84 ms; scene update callbacks 294 = 58.76/s, display-link 585 = 116.93/s (~117/s); baseline 796.03 MB → 547.66 MB, delta 0 MB (as reported) |
| `render-metal-1m` | pass (5280 ms) | 1002528 triangles, 502681 vertices; geometry gen 11 ms, first frame 4.75 ms, first GPU-completed 15.63 ms; draw callbacks 407 = 81.3/s, GPU-completed frames 406; baseline 547.55 MB → 672.02 MB, delta 124.47 MB |
| `render-metal-2m` | pass (7492 ms) | 2000000 triangles, 1002001 vertices; geometry gen 19 ms, first frame 0.16 ms, first GPU-completed 7.2 ms; draw callbacks 242 = 32.53/s (dipped; ~33/s), GPU-completed frames 242; baseline 654.42 MB → 379.74 MB, delta 0 MB (as reported) |
| `render-metal-5m` | pass (5119 ms) | 5005448 triangles, 2505889 vertices; geometry gen 40 ms, first frame 2.71 ms, first GPU-completed 22.08 ms; draw callbacks 441 = 88.05/s, GPU-completed frames 440; baseline 332.97 MB → 721.63 MB, delta 388.66 MB |
| `render-metal-view` | pass (5285 ms) | **Metal on `bin`**: 8 mesh parts, 7252 triangles, 7090 vertices, payload 319688 bytes, decode 0 ms; first frame 1.87 ms, first GPU-completed 6.07 ms; draw callbacks 486 = 97.15/s (~97/s), GPU-completed frames 485; baseline 620.88 MB → 539.1 MB, delta 0 MB (as reported) |
| `render-web` | pass (8025 ms) | **WKWebView / three.js on `bin`**: first frame 1 ms; 172 `requestAnimationFrame` callbacks = 24.73/s (~25/s) over 6955 ms orbit; memory **missing** (`WebContent` is out of process; `phys_footprint` does not see it) |
| `shader` | pass (112 ms) | `differs` true, channel delta 510; attribute 0 → RGBA (0, 0, 255, 255), attribute 1 → (255, 0, 0, 255) |
| `pick` | pass (70 ms) | `hitTest` at centre: `hit_count` 2, face index 0, world (5, −3, 12), local (0, 0, 10); unproject (5, −3, 59) (sample 59.000999450683594) |
| `pen-hover` | pass (5341 ms) | 320 hover events = 59.91/s (~60/s); `region_enters` 2, `region_exits` 1; z offset 0–0.844; `hover_ended_before_touch` true, hand-off gap −2.06 ms; `preferredTapAction=switchEraser`, `prefersPencilOnlyDrawing=false` |
| `pen-sampling` | pass (5000 ms) | 601 callbacks = 120.2/s (~120/s); 1201 coalesced touches = 240.2/s; mean 1.998 per callback (min 1, max 2); force 0.016–1.275 (maximum possible 4.167); azimuth −0.530 to 0.418 rad; altitude 0.584 to 0.827 rad |
| `pen-palm` | pass (5000 ms) | finger touches during pencil 0, total 0, ended 0, cancelled 0; finger duration and major radius min/max **missing** (`null` — no finger touches occurred) |
| `pen-latency` | pass (5000 ms) | **software pipeline latency** (touch timestamp to the frame that drew it; **not touch-to-photon**) median 10.99 ms (~11 ms), p95 14.15 ms (~14 ms), 1178 samples; `touch_to_photon_ms` **missing** (`null`; needs an external camera) |
| `list-scroll` | pass (5224 ms) | 5000 rich rows, 4.947 s scroll; display-link callbacks 199 = 40.23/s (~40/s); dropped frames 393; max frame delta 76.45 ms, p95 64.95 ms; `phys_footprint` before 290.03 MB → after 262.08 MB, delta −27.95 MB |
| `collection-scroll` | pass (5112 ms) | same 5000 rich rows, 4.993 s scroll; display-link callbacks 236 = 47.27/s (~47/s); dropped frames 361; max frame delta 61.73 ms, p95 41.67 ms; before 262.13 MB → after 290.05 MB, delta 27.92 MB; `prefetched_items` 0 |
| `markdown` | pass (172 ms) | 1000 blocks, 0 parse failures; parse 37.76 ms, layout 129.75 ms, combined 167.52 ms (~168 ms); p95 combined 0.183 ms; `phys_footprint` delta −5.20 MB |
| `layout` | pass (11787 ms) | 11 observations across the rotations: columns `all`, size class regular/regular in all; scene/view 1369×1018.5 / 1369×998.5 (safe top/bottom 10/10), 1200×1045 / 1200×1025 (10/10), 1200×1600 / 1200×1548 (32/20) and 1600×1200 / 1600×1148 (32/20); leading/trailing 0 |
| `display` | pass (0 ms) | `maximumFramesPerSecond` 120 (no gesture-performance API exists) |
| `keyboard` | skipped (4199 ms) | missing: no on-screen keyboard appeared within 5 s (hardware keyboard attached) |
| `share` | pass (12347 ms) | downloaded STEP through `ShareLink` → Save to Files; 624693 bytes (625 KB) in 261 ms; `Saved via ShareLink` |
| `post-probe` | pass (HTTP 201; duration not in the stored document) | the report posted itself to the engine; stored at `/home/pi/FORM/probes/build-8/20261221T212052-958-a4786c-iPad.json` |

**Renderer labels and memory caveat.** SceneKit numbers are render callbacks/s while orbiting (not GPU FPS).
RealityKit's are `SceneEvents.Update` callbacks, which the report labels "not post-GPU frames". Metal's are draw
callbacks and GPU-completed frames. WKWebView's are `requestAnimationFrame` callbacks/s and its memory is missing
(`phys_footprint` does not see the out-of-process `WebContent`). All memory baselines are **cumulative across the
run** (one process, the renderers run back to back), so the **deltas** are the usable numbers and the absolute
totals are not isolated.

### Decisions from build 8 (D12 renderer, D10 pen)

- **D12 — the renderer is SceneKit.** SceneKit held 115.38 render callbacks/s (~115/s) on the real `bin` view (first
  frame 11.96 ms, 8 mesh parts) and 109.27/119.56/119.33 render callbacks/s at 1M/2M/5M synthetic triangles
  (display-link 109.86/119.76/119.73/s), while RealityKit's scene updates ran at 58.32/59.91/59.99/s (real view
  58.76/s against 116.93/s display-link), Metal was the floor and fallback at 81.3/32.53/88.05 draw callbacks/s
  synthetic and 97.15/s on the real view, the web viewer managed 24.73 `requestAnimationFrame` callbacks/s, the
  per-vertex shader field draws (`shader`: `differs` true, channel delta 510), and hit-testing and unprojection work
  (`pick`: face index 0, world (5, −3, 12), unproject (5, −3, 59)).
- **D10 — pen as the pointer is viable** (implementation remains the last phase): hover ran at 59.91 events/s
  (~60/s) with a hover-to-touch hand-off (`hover_ended_before_touch` true, gap −2.06 ms), coalesced sampling at
  120.2 callbacks/s (~120/s; 240.2 coalesced touches/s, mean 1.998 per callback), software pipeline latency median
  10.99 ms (~11 ms), p95 14.15 ms (~14 ms) (labelled software pipeline latency, **not touch-to-photon**), no finger
  touch reached the app during the stroke (0 finger touches, 0 cancelled, palm 0), force range 0.016–1.275 of 4.167
  maximum with azimuth −0.530 to 0.418 rad and altitude 0.584 to 0.827 rad; **touch-to-photon is missing** (needs an
  external camera).
- **Constraints for the app:** 5000 rich rows scrolled at 40.23 display-link callbacks/s in a SwiftUI `List` (393
  dropped frames) and 47.27/s in a `UICollectionView` (361 dropped frames; about 380 each), so Talk and Bench lists
  paginate or virtualise. 1000 Markdown blocks parse and lay out in 167.52 ms (~168 ms). Layout was observed 11
  times across the rotations.

**Still missing from build 8:** touch-to-photon latency; `pen-palm` finger sizes/durations (no finger touches
occurred); `background` polling duration and hand-off (skipped: the app was not left within 60 s); `keyboard`
on-screen keyboard numbers (skipped: a hardware keyboard was attached); `render-web` memory (out of process);
cross-launch Keychain persistence (needs relaunch); the Local Network prompt observation (needs hand); `long-job`
completion time (failed HTTP 501 `{}GET`, fixed in build 9). Everything else in the 39-row catalogue has a status
and measured numbers. Force ranges are present in the report, not missing. The posted document carries the 38
experiment rows; the 39th row, `post-probe`, passed with HTTP 201 when the report arrived (the app appends that row
after posting, so it is not inside the stored JSON).

## Build 10 (65-row complete run, 2026-12-23)

App **1.2.1 (10)**, commit `af4fe07`, `device` iPad, model **iPad16,6** (iPad Pro 13-inch M4), **iPadOS 27.3**, screen
**1600×1200 points at 2×, max 120 fps**. Evidence class: **measured on the device by the harness** and auto-posted to
`~/FORM/probes/build-10/20261223T234621-911-dd05ad-iPad.json` (`/home/pi/FORM/probes/build-10/20261223T234621-911-dd05ad-iPad.json`).

**Summary:** **65 rows — 59 pass, 3 fail, 3 skipped.** Zero TLS or network errors (`protocols_seen: ["h2"]`,
`caddy_root_trusted: true`, `addresses_seen: ["local:192.168.105.26", "remote:192.168.105.125"]`).

### Measured highlights (from `build-10`)

- **Diagnostics (5/5 pass):**
  - `trust-store` (78 ms): `challenge_trusted: true`, `caddy_root_in_chain: true`, `chain_count: 3`, `healthz_status: 200` (`sec_trust_copy_anchor_certificates_available: false`).
  - `tls-detail` (408 ms): **5/5** engine requests succeeded (`attempts: 5`, `engine_success_count: 5`, HTTP 200 over `h2`, TLSv1.3 / 772).
  - `h3` (102 ms): `used_h3: false`, `changed: false`, `protocols: ["h2", "h2"]`, `cached_alt_svc: null`.
  - `pair-detail` (111 ms): `pair_status: 200`, `studio_status: 200`, `cookie_count: 1`, `form_session` cookie `HttpOnly`, `Secure`, `SameSite=Strict`, `Max-Age=31536000`.
  - `resolve` (5204 ms): `getaddrinfo_count: 2` (`192.168.105.125`, `fd64:c58c:188f:0:bf1f:2a49:2194:13f4`); port `8443` `ready` in **8 ms** (`192.168.105.125%en0:8443`), port `4173` `timeout` after **5201 ms** (`Timed out after 5s`).
- **Real-design Viewer & Pen (6/6 pass):**
  - `viewer` (5129 ms): `bin` — **8 features**, **7252 triangles**, 7090 vertices, 319688 B payload, decode 0.8 ms, first frame **10.98 ms**, **119.81** render callbacks/s (600 callbacks; 120.01 display-link/s), `phys_footprint` 337.74 → 466.05 MB (delta 128.31 MB).
  - `viewer-coupon` (5119 ms): `coupon` — 3 features, 96 triangles, 150 vertices, 9353 B payload, decode 0.1 ms, first frame **11.27 ms**, **119.79** render callbacks/s (599 callbacks; 120.19 display-link/s), delta 1.81 MB.
  - `overlays` (103 ms): synthetic `z_gradient` (`bounds_min_z: 0`, `bounds_max_z: 46`) and `per_feature` fields tested on `bin` (8 features, 7252 triangles, `differs: true`, `channel_delta: 510`); engine still serves no result fields yet.
  - `pick-real` (76 ms): **5/5** hits on `bin`, **3** unique features hit (`dividers`, `cavity`, `label`).
  - `pen-pointer` (37214 ms): **534** hover events (`z_offset` 0–0.99), hover-to-highlight **median 7.77 ms** (p95 7.97 ms, **max 8.5 ms**, 500 samples); 4 pencil taps selecting `body`, `dividers`, `feet` (`selected_feature: "feet"`); **5** squeezes and **5** double-taps (10 tool switches); orbit 11.22 s (1342 events); `prefers_pencil_only_drawing: false`.
  - `camera` (541 ms): `bin` first frame — front **7.34 ms**, top **6.93 ms**, isometric **7.51 ms**.
- **Engine Flows (5/7 pass, 2 fail):**
  - `checks` (254 ms): `coupon` (12711 B, decode 0.65 ms, **8 checks**, `gate_ready: true`), `bin` (21706 B, decode 0.44 ms, **10 checks**, `gate_ready: false`).
  - `outputs` (6038 ms): **11 files** downloaded (6 `coupon` + 5 `bin`) and `coupon_r01.stl` (4884 B) shared via `ShareLink` (`share_confirmed: true`).
  - `run` (414 ms): `vase` (`job_id: f4634eeb53`), **0.414 s** (0.41 s), 1 poll, `states_seen: ["done"]`, `outputs` 5→5, `revision` 1→1.
  - `revisions` (104 ms): `coupon` (215 B, decode 0.23 ms, `count: 1`, `head: 1`).
  - `approve-release` (3806 ms): `coupon` HTTP **200** in **70 ms** (`r01-50fc6f`), `bin` HTTP **409** in **53 ms** (`Check failed: Thinnest wall (1.20 mm).`).
  - (`talk` and `upload` failed; see below.)
- **Platform Proofs (7/9 pass, 2 skipped):**
  - `key-shortcuts` (81885 ms): **40** key commands fired (36 responder, 4 controller; `cmd+k` 11, `ctrl+k` 6, `opt+k` 8, `shift+k` 15), **26** SwiftUI shortcut fires (`cmd+j` 14, `cmd+opt+j` 12), **4** key commands while text field focused (47 presses while focused out of 127 total presses), `caps_lock_seen: true`, `gc_keyboard_attached: true`, `clock_mismatch_presses: 0`; software pipeline latency: press-to-key-command median **1.21 ms**, press-to-handler median **6.61 ms** (max 85.53 ms), press-to-next-frame median **4.90 ms**.
  - `split-view` (9354 ms): **98** resize events, 40 observations, `uisplitviewcontroller_found: true`, `supports_multiple_scenes: false`, `compact_width_seen: false`, scene width 1600 pt.
  - `files-in` (19390 ms): `coupon_r01.stl` (**4884 B**), `security_scope_started: true`, **99.37 MB/s** (`read_ms: 0.047`), UTI `public.standard-tesselated-geometry-format`, `read_ok: 1`, `read_errors: 0` (uploader hand-off not attempted: no `EngineUploader` on this branch).
  - `notifications` (13982 ms): foreground banner measured (`foreground_post_to_willPresent_ms: 29.31 ms`, badge 1, sound `true`) and background tap measured (`background_post_to_delivered_ms: 5002.05 ms`, `background_delivered_to_didReceive_ms: 3557.30 ms`, total 8559.35 ms, `com.apple.UNNotificationDefaultActionIdentifier`).
  - `relaunch` (26 ms): **500/500** values restored from store (`written_at: 2026-12-22T21:51:44Z`, `defaults_match_store: true`, `reports_loaded: 4`, `load_all_ms: 23.43 ms`).
  - `promotion` (12381 ms): `maximum_frames_per_second: 120`, `low_power_mode: false`; idle **120.33/s** at 120 Hz (median 8.33 ms), 60.47/s at 60 Hz (median 16.67 ms), **30.34/s** at 30 Hz (median 33.33 ms); `scroll_120_callbacks_per_s: 57.86/s` (`scroll_120_held_at_120: false`, max 51.11 ms).
  - `pencil-squeeze` (24791 ms): **19** double-taps (`duplicate_tap_callbacks: 0`), **15** squeezes (began/ended, `preferred_squeeze_actions: [rawValue: 5]`, `preferred_tap_action: rawValue: 1`), 144 events (140 with pose), altitude **0.909–1.006 rad**, azimuth **0.059–0.559 rad**, `roll_readable: true`, `callback_to_next_frame_median_ms: -0.15 ms`.
  - (`pasteboard` and `text-input` skipped; see below.)
- **Baseline updates (core 39-row suite re-run in build 10):**
  - `keyboard` now **PASS** (1292 ms): animation **383.3 ms**, height **68.5 pt**, safe-area bottom 20 → 74 pt (delta **54 pt**, `scroll_bounce_delta_pt: 0`).
  - `keychain` (7 ms): `persisted_from_previous_launch: true` (`previous_written_at: 2026-12-22T21:11:58Z`).
  - `pen-palm` (5000 ms): `finger_touches_total: 1`, `finger_touches_cancelled: 1`, `finger_touches_during_pencil: 0`, duration 20.17 ms, major radius 83.39.
  - `list-scroll` (5142 ms): **34.49/s** (168 display-link callbacks), **416** dropped frames, max 76.97 ms, p95 71.64 ms, delta −9.56 MB — remains slow.
  - `collection-scroll` (5148 ms): **31.31/s** (156 display-link callbacks), **445** dropped frames, max 152.37 ms, p95 42.99 ms, delta +22.16 MB, `prefetched_items: 0` — remains slow.
  - `render-scenekit-view` on real `bin` (5427 ms): **119.74** render callbacks/s (599 callbacks; 120.14 display-link/s), **12.91 ms** first frame (synthetic 1M/2M/5M: 119.26/119.51/119.70 callbacks/s).
  - `render-metal-view` (5223 ms): 114.98 draw callbacks/s (575 draw, 574 GPU-completed), 0.04 ms first frame / 4.08 ms first GPU-completed (synthetic 1M/2M/5M: 120.15/120.15/119.97 callbacks/s).
  - `render-realitykit-view` (5278 ms): 60.12 scene update callbacks/s (108.46 display-link/s).
  - `render-web` (5583 ms): **59.72** `requestAnimationFrame` callbacks/s (299 callbacks, first frame 0 ms).
  - `pen-hover`: 58.24/s (336 events); `pen-sampling`: 119.2/s (237.6 coalesced/s); `pen-latency`: median 12.38 ms, p95 15.01 ms, 1202 samples (`touch_to_photon_ms` still `null`); `markdown`: 161.72 ms combined; `layout`: 9 observations; `share`: 624693 B in 290 ms.

### The 3 failures (`build-10`)

- `long-job` (37 ms): HTTP **501** `Unsupported method ('{}GET')` — still present in build 10 (note `run` passed without a body in 0.414 s on `vase`).
- `talk` (22718 ms): turn 1 failed (`Claude Code is not signed in, so it cannot answer.`, 0 chunks, 9808 ms); turn 2 passed (`done`, 1 chunk, 12909 ms, `ttfc_ms: 12182`).
- `upload` (2953 ms): `POST /api/conversations/ba091f4c2fe7/attach?name=coupon_r01.stl` returned HTTP 200 (78 ms, 189 B) and `GET /api/conversations/ba091f4c2fe7` returned HTTP 200 (777 B), then Swift JSON decoding failed (`The data couldn’t be read because it isn’t in the correct format.`).

### The 3 skipped rows (`build-10`)

- `background` (63810 ms): `app did not enter background within 60s (needs hand)`.
- `pasteboard` (9224 ms): `needs hand: the clipboard had no string at launch (copy the pairing link before launching Form Studio)` (`UIPasteboard.general.string is empty`).
- `text-input` (6780 ms): `needs hand: no text was entered in 180 s (type with the on-screen keyboard, switch to Chinese Pinyin and to Emoji, then the hardware keyboard)`.

## E · Kernel performance on the Pi (measured 2026-12-21)

Machine: Raspberry Pi 5 Model B Rev 1.0, 4 cores, 7.9 GB RAM, 476.9 GB NVMe (`nvme0n1`), kernel `6.18.65+rpt-rpi-2712`,
`2.40 GHz` (`throttled=0x0`), quiet Pi (nothing else running during the two runs; load average 1.26 before Run 1, 2.52
immediately after Run 1, 2.27 immediately after Run 2).

Command (from the worktree, using the serving venv and scratch data):

```sh
FORM_DATA=$PWD/.dev-FORM FORM_CONFIG=$PWD/packaging/pi/studio.toml.example \
FORM_NO_TELEMETRY=1 FORM_NO_TUNING=1 FORM_NO_METRICS=1 \
/home/pi/form-studio/.venv/bin/python scripts/ci/bench.py run --out $PWD/.dev-FORM/bench.json --skip-app
```

(Run 2 added `FAST_ANYTHING_DISABLE=1` and `--out $PWD/.dev-FORM/bench-noports.json`.) Both runs completed all 21
recipes with `state: "done"` (`new_designs = "model"` by default in `studio.toml.example`, so `slice_s` is omitted;
coupon/bin/vase slice times are in F above).

| Run | `pipeline_s` | `geometry_s` | `checks_s` | `slice_s` | Evidence |
|---|---|---|---|---|---|
| Pi 5, 9/9 native ports (`.dev-FORM/bench.json`) | 412.383 s | 63.084 s | 229.294 s | — | measured (`bench.py run --skip-app`, quiet Pi, `throttled=0x0`) |
| Pi 5, `FAST_ANYTHING_DISABLE=1` (`.dev-FORM/bench-noports.json`) | 457.596 s | 63.114 s | 273.748 s | — | measured (`bench.py run --skip-app`, quiet Pi, `throttled=0x0`) |
| CI runner reference (`bench/history.json`) | missing | missing | missing | missing | not in repository (`origin/ci-assets` holds only `README.md`, `compat`, `status`; sandbox has no network) |

Native ports saved 45.213 s total (9.9 % of `pipeline_s`), almost all in `checks_s` (−44.454 s, −16.2 %; e.g. `hinged_box`
`checks_s` 33.519 s → 7.950 s), while `geometry_s` is unchanged (63.084 s vs 63.114 s). `form/speed.py` uses
`REFERENCE = {"coupon": 0.05}` as an estimated fast-desktop/CI baseline against the Pi 5's `coupon` `geometry_s` of
0.205 s (a model until a CI or owner `bench.json` is recorded).

## Later modules

Not started. The iPad checklist for the web client: missing; the coupon's slice time is measured in F above.
