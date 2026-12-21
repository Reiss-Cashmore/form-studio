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

## L · the probe build

Not started. Decided 2026-12-20 (`12-native-client.md`). Every experiment's line is written here from the report
under `~/FORM/probes/` once the owner has run it on the iPad Pro 13″ M4: TLS and ATS on `.local` (line 5 of K1
answers here too), the protocol (h2/h3), the LAN throughput, the four renderers' first frame / FPS / memory at
1M/2M/5M triangles, the shader and picking checks, the pen's hover rate, sampling rate, palm rejection and latency,
the list and Markdown numbers, the background polling duration. The renderer (D12) and the pen design (D10) are
decided from these lines. All missing until then.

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
