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

Report `build-8`: app **1.2.1 (8)**, `device` iPad, model **iPad16,6** (iPad Pro 13-inch M4), **iPadOS 27.3**,
screen **1600×1200 points at 2×, max 120 fps**. Read from
`/home/pi/.local/share/ghostex/f/1797875425062-1797844222-build-8.json` (identical to
`/home/pi/FORM/probes/build-8/2026-12-21T09.10-iPad.json`). Evidence class: **measured on the device by the harness**
(`09-testing.md` §1); nothing here is a physical result, and hand observations still owed are named missing.

### The 39 experiments

| Experiment | Status (duration) | Measured / note |
|---|---|---|
| `report` | pass (8 ms) | JSON 318 bytes, summary 218 chars; `roundtrip-check` synthetic sample round-trips |
| `geometry` | pass (0 ms) | view sample 9353 bytes; JSONDecoder 0.073 ms, JSONSerialization 0.092 ms, geometry decode 0.022 ms; 150 vertices, 288 indices, 450 edge floats, 3 feature meshes, 96 triangles, `indices_in_range` true (bar 64 triangles/86 vertices, origin 2/4, slots 30/60) |
| `dns` | pass (1903 ms) | `formstudio.local` on `wifi`, port 8443 resolved to `192.168.105.125%en0:8443`; samples: waiting (`NWError 50 - Network is down`), then ready. Local Network prompt seen by owner: **missing** (needs hand) |
| `keychain` | pass (2 ms) | `add_and_read_ok` true; `bearer_token_in_keychain` false; `had_previous_marker` false; `written_at` 2026-12-21T09:10:24Z; cross-launch persistence not measured (relaunch) |
| `background` | skipped (61654 ms) | app did not enter background within 60 s (needs hand); no polling number |
| `pair` | skipped (0 ms) | no bearer token; no numbers |
| `tls`, `studio-decode`, `view-decode`, `download`, `approve-guard`, `long-job`, `render-scenekit-view`, `render-realitykit-view`, `render-metal-view`, `render-web`, `share`, `post-probe` (12 experiments) | fail, all `-1202` | One shared cause: the iPad does not trust the Pi's private CA (`NSURLErrorDomain -1202`, "The certificate for this server is invalid"); no engine-dependent number was measured. Durations (ms): tls 64, studio-decode 13, view-decode 10, download 9, approve-guard 14, long-job 102729, render-scenekit-view 211, render-realitykit-view 22, render-metal-view 22, render-web 18, share 33, post-probe 11. `long-job` recorded `notification_authorized: true` before failing |
| `render-scenekit-1m` | pass (5068 ms) | 1002528 triangles, 502681 vertices, geometry gen 17 ms, first frame 316.98 ms; **render callbacks** 559 = 111.67/s, display-link callbacks 564 = 112.67/s; baseline 32.08 MB → 286.03 MB, delta 253.95 MB |
| `render-scenekit-2m` | pass (5056 ms) | 2000000 triangles, 1002001 vertices, geometry gen 25 ms, first frame 21.65 ms; **render callbacks** 598 = 119.59/s, display-link callbacks 601 = 120.19/s; baseline 283.95 MB → 386.47 MB, delta 102.52 MB |
| `render-scenekit-5m` | pass (5086 ms) | 5005448 triangles, 2505889 vertices, geometry gen 53 ms, first frame 19.13 ms; **render callbacks** 597 = 119.36/s, display-link callbacks 600 = 119.96/s; baseline 384.38 MB → 648.86 MB, delta 264.48 MB |
| `render-realitykit-1m` | pass (5866 ms) | 1002528 triangles, 502681 vertices, geometry gen 12 ms, first update 1.26 ms; **`SceneEvents.Update` callbacks (not post-GPU frames)** 294 = 58.76/s, display-link callbacks 586 = 117.13/s; baseline 512.11 MB → 617.84 MB, delta 105.73 MB |
| `render-realitykit-2m` | pass (5127 ms) | 2000000 triangles, 1002001 vertices, geometry gen 19 ms, first update 1.24 ms; **scene update callbacks** 300 = 59.91/s, display-link callbacks 587 = 117.22/s; baseline 617.53 MB → 657.16 MB, delta 39.63 MB |
| `render-realitykit-5m` | pass (5267 ms) | 5005448 triangles, 2505889 vertices, geometry gen 42 ms, first update 0.7 ms; **scene update callbacks** 302 = 60.31/s, display-link callbacks 569 = 113.63/s; baseline 657 MB → 862.09 MB, delta 205.09 MB |
| `render-metal-1m` | pass (5094 ms) | 1002528 triangles, 502681 vertices, geometry gen 9 ms, first frame 2.02 ms, first GPU-completed 8.23 ms; **draw callbacks** 601 = 120.15/s, **GPU-completed frames** 600; baseline 861.81 MB → 961.83 MB, delta 100.02 MB |
| `render-metal-2m` | pass (5076 ms) | 2000000 triangles, 1002001 vertices, geometry gen 27 ms, first frame 2.82 ms, first GPU-completed 16.39 ms; **draw callbacks** 455 = 90.85/s, **GPU-completed frames** 454; baseline 904.36 MB → 656.89 MB, delta 0 MB (as reported) |
| `render-metal-5m` | pass (5084 ms) | 5005448 triangles, 2505889 vertices, geometry gen 42 ms, first frame 0.04 ms, first GPU-completed 14.5 ms; **draw callbacks** 601 = 120.19/s, **GPU-completed frames** 600; baseline 564.91 MB → 978.47 MB, delta 413.56 MB |
| `shader` | pass (77 ms) | per-vertex attribute changes the snapshot (`differs` true, channel delta 510): attribute 0 → RGBA (0, 0, 255, 255); attribute 1 → (255, 0, 0, 255) |
| `pick` | pass (51 ms) | `hitTest` at centre: `hit_count` 2, face index 0, world (5, −3, 12), local (0, 0, 10); unproject (5, −3, 59) (sample 59.000999450683594) |
| `pen-hover` | pass (6632 ms) | 261 hover events = 39.35/s; `region_enters` 2, `region_exits` 1; z offset 0–0.868; `hover_ended_before_touch` true, hand-off gap −2.42 ms; `preferredTapAction=switchEraser`, `prefersPencilOnlyDrawing=false` |
| `pen-sampling` | pass (5000 ms) | 553 callbacks = 110.6/s; 1102 coalesced touches = 220.4/s; mean 1.99 per callback (min 1, max 2); force 0–2.09 (maximum possible 4.17); azimuth −0.810 to 0.249 rad; altitude 0.854 to 1.008 rad |
| `pen-palm` | pass (5000 ms) | finger touches during pencil 0, total 0, ended 0, cancelled 0; finger duration and major radius min/max **missing** (`null` — no finger touches occurred) |
| `pen-latency` | pass (5000 ms) | **software pipeline latency** (touch timestamp to the frame that drew it; **not touch-to-photon**) median 13.98 ms, p95 14.12 ms, 1202 samples; `touch_to_photon_ms` **missing** (`null`; needs an external camera) |
| `list-scroll` | pass (5181 ms) | 5000 rich rows, 4.942 s scroll; display-link callbacks 178 = 36.02/s; dropped frames 418; max frame delta 76.08 ms, p95 71.14 ms; `phys_footprint` before 383.64 MB → after 327.91 MB, delta −55.73 MB |
| `collection-scroll` | pass (5117 ms) | same 5000 rich rows, 4.992 s scroll; display-link callbacks 159 = 31.85/s; dropped frames 445; max frame delta 128.92 ms, p95 43.43 ms; before 327.91 MB → after 363.88 MB, delta 35.97 MB; `prefetched_items` 0 |
| `markdown` | pass (164 ms) | 1000 blocks, 0 parse failures; parse 34.72 ms, layout 124.24 ms, combined 158.95 ms (~159 ms); p95 combined 0.179 ms; `phys_footprint` delta −5.81 MB |
| `layout` | pass (6462 ms) | one observation only: landscapeRight, scene 1600×1200, view 1600×1148, columns `all`, size class regular/regular, safe top 32, bottom 20, leading 0, trailing 0; the other three orientations and resizes **missing** |
| `display` | pass (2 ms) | `maximumFramesPerSecond` 120 (no gesture-performance API exists) |
| `keyboard` | pass (24236 ms) | on-screen keyboard height 566, animation 383.3 ms; bottom safe area 20 → 566 (delta 546); scroll bounce delta 938.5 pt; samples: 68.5 height/74 safe, then 566/566 |

**Renderer labels and memory caveat.** SceneKit numbers are render callbacks/s while orbiting (not GPU FPS). RealityKit's
are `SceneEvents.Update` callbacks, which the report labels "not post-GPU frames". Metal's are draw callbacks and
GPU-completed frames. All memory baselines are **cumulative across the run** (one process, the renderers run back to
back), so the **deltas** are the usable numbers and the absolute totals are not isolated. `render-web` (WKWebView /
three.js) has no numbers: it failed `-1202`. The real-design-view rows (`render-scenekit-view`, `render-realitykit-view`,
`render-metal-view`) also failed `-1202`, so they are missing too.

### Decisions from build 8 (D12 renderer, D10 pen)

- **D12 — the renderer is SceneKit.** It held 111.67, 119.59 and 119.36 render callbacks/s at 1M, 2M and 5M
  synthetic triangles (display-link 112.67, 120.19, 119.96/s) while RealityKit's scene updates ran at about half
  the display rate (58.76–60.31/s against 113.63–117.22/s display-link callbacks), the per-vertex shader field draws
  (`shader`: `differs` true, channel delta 510), and hit-testing and unprojection work (`pick`: face index 0, world
  (5, −3, 12), unproject (5, −3, 59)) — the Mac app's overlays and its selection. **Metal is the floor and the
  fallback**: its 2M run dipped to 90.85 draw callbacks/s (455 callbacks; 454 GPU-completed frames); at 1M and 5M it
  was 120.15 and 120.19/s. WKWebView was not measured (`-1202`).
- **D10 — pen as the pointer is viable** (implementation remains the last phase): hover 39.35 events/s with a
  hover-to-touch hand-off (`hover_ended_before_touch` true, gap −2.42 ms); coalesced sampling at 110.6 callbacks/s
  (220.4 coalesced touches/s, mean 1.99 per callback); software pipeline latency median 13.98 ms, p95 14.12 ms
  (labelled software pipeline latency, **not touch-to-photon**); no finger touch reached the app during the stroke
  (0 finger touches, 0 cancelled). **Touch-to-photon is missing** (needs an external camera). Force range was
  measured: 0–2.09 of 4.17 maximum, with azimuth −0.810 to 0.249 rad and altitude 0.854 to 1.008 rad.
- **Constraints for the app:** 5000 rich rows scrolled at 36.02 display-link callbacks/s in a SwiftUI `List`
  (418 dropped frames) and 31.85/s in a `UICollectionView` (445 dropped frames), so Talk and Bench lists paginate or
  virtualise. 1000 Markdown blocks parse and lay out in 158.95 ms (~159 ms). The on-screen keyboard moves the safe
  area by 546 pt over 383.3 ms.

**Still missing from build 8:** touch-to-photon latency; every real-design-view renderer row; `download` throughput;
`long-job` completion time; `share`; `background` polling duration and the background hand-off; `layout` beyond one
observation; `pen-palm` finger sizes/durations (no finger touches occurred); `pair`; and all tls/protocol numbers
(they failed on the untrusted private CA, `-1202`). The report itself was not posted to the engine (`post-probe`
failed `-1202`) and was read from the shared file above. Force ranges are present in the report, not missing.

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
