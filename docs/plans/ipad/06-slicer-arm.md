# F · Slicing on arm64: PrusaSlicer on the Pi, the evidence, and the remote seam

Delivers: a design sliced on the Pi by a real slicer, with its evidence naming the version; Bambu Studio as an
optional second slicer; the `form.adapters.remote` seam specified. Depends on A. Unlocks H's smoke test.

## 1. Current code (as of `1a0ae20a`)

| Where | What |
|---|---|
| `form/adapters/__init__.py` | the contract every slicer adapter fulfils: `LABEL`, `find_app(cfg)`, `install_hint()`, `resolve(cfg)` → `{available, reason, app, presets: {kind: {name, sha, data}}, nozzle_mm, envelope_mm}`, `version(app)`, `public(resolved)`, `slice_stl(resolved, stl, out_dir, timeout)` → `{time_s, filament_g, layers, gcode, threemf, …}`, `parse_layers(gcode_path)`, the `SlicerBlocked` / `SlicerFailed` exceptions; registered in `SLICERS`, chosen by `[slicer] kind`; `auto` follows `AUTO_ORDER` |
| `form/adapters/common.py:68 shipped_dirs` | the vendor bundles beside a program: for `/usr/bin/prusa-slicer` → `/usr/share/PrusaSlicer/profiles` |
| `form/adapters/prusa.py:46 SECTION`, `:81 PRUSA`, `:160 Bundle`, `:212 settings`, `:243 resolve` | presets by name: `[slicer.prusa] machine/process/filament` map to PrusaSlicer's `printer/print/filament`; `Bundle` reads `<config_dir>/vendor/*.ini` first, then the shipped folder; `resolve` flattens each preset with inheritance and hashes it (`sha`) |
| `form/adapters/_bbl.py:337 cli_env` | the Bambu/Orca family's throwaway home for a CLI run |
| `form/adapters/bambu.py:103 install_hint` | "flatpak apps need `flatpak run`"; set `[slicer].app` to a wrapper |
| `form/setup.py:703` | the setup check's slicer rows: ok/warn/missing, with `version(app)` in the ok line |
| `.github/workflows/compat.yml` | the nightly matrix: official x86_64 Linux builds pinned by URL, or `apt: prusa-slicer` on `ubuntu-22.04` for PrusaSlicer; the record is the mirror's `compat.json` (`AGENTS.md`: *Modules move to the newest version that passes*) |
| `packaging/pi/` | `studio.toml.example` (`kind = "prusa"`, `/usr/bin/prusa-slicer`, the three names, `timeout_s = 1800`), `setup.sh` (apt `prusa-slicer`, the Xvfb wrapper, the vendor seed), `README.md` |

Facts verified for this plan (December 2026): Debian trixie's `prusa-slicer` is 2.9.2 for arm64 and ships
`/usr/share/PrusaSlicer/profiles` and `/usr/bin/prusa-slicer`; bookworm's is 2.5.0. Flathub's Bambu Studio is built
for aarch64. OrcaSlicer's official Linux build is x86_64 only; community arm64 AppImages exist. SuperSlicer,
QIDISlicer, ElegooSlicer and Snapmaker Orca have no arm64 build.

## 2. Changes

### 2.1 PrusaSlicer wired and verified (no code)

1. `packaging/pi/setup.sh` has installed `prusa-slicer`; `form setup --check` must print an ok row
   `Slicer (PrusaSlicer) 2.9.2 · <machine> · <process> / <filament>`. If it prints "preset … was not found", the
   names in `[slicer.prusa]` are wrong: list them from `/usr/share/PrusaSlicer/profiles/PrusaResearch.ini`
   (`grep -E '^\[(printer|print|filament):' … | grep -i <printer>`).
2. Slice the coupon on the Pi (`form run <coupon>` with `kind = "prusa"`, or `scripts/ci/bench.py run --only coupon`):
   the first run tells whether the CLI needs a display. If it fails with a display error, set `[slicer.prusa] app`
   to `~/.local/bin/prusa-slicer-cli` (the Xvfb wrapper); `setup.sh` has seeded `~/.config/PrusaSlicer/vendor` from
   the package's bundles, so the adapter finds presets through the wrapper (`Bundle` reads that folder first).
   Record which way worked in `packaging/pi/README.md` (it currently says "unverified").
3. Record the slice time and the layer count in the branch report; `bench.json` carries `slice_s` per recipe.

### 2.2 The evidence names the slicer (one check, maybe one line)

Every slice's record must carry the slicer's version string as `version(app)` reads it ("2.9.2+dfsg-1" is what the
Debian build reports; `version_re` is `PrusaSlicer[-_ ]v?(\d[\d.]*\d)`). Check where `slice_stl`'s result lands in
the design's evidence (`form/studio.py`'s slice step and the `run_pipeline` result): if the version is not in the
record, add it from `resolved` (the adapter's `resolve()` already has it in `app`; `version(app)` is one call). The
page (module D) and `verify` show it. Rule 5: "A slice is a simulation by the slicer" — say which slicer.

### 2.3 The compat matrix gains the Debian build

`.github/workflows/compat.yml` runs PrusaSlicer from `apt` on `ubuntu-22.04` (2.6-ish) and the official AppImage on
24.04. Add a row for the Debian-packaged build the Pi uses — `{ slicer: "PrusaSlicer (Debian trixie apt)", kind:
prusa, os: <an arm64 or trixie-based runner>, apt: prusa-slicer }` — so the pairing the Pi relies on is in the nightly
record (`compat.json`), not only on this Pi. If GitHub's arm64 runners are not available to the project, record
the Pi's own slice results under `docs/plans/ipad/results/` with the version string and the date, and say that is
what they are.

### 2.4 Bambu Studio, optional

For a Bambu printer: `flatpak install flathub com.bambulab.BambuStudio` (aarch64), a wrapper
`~/.local/bin/bambu-studio-cli` → `exec xvfb-run -a flatpak run com.bambulab.BambuStudio "$@"`, and in
`studio.toml`: `[slicer] kind = "bambu"`, `app = "~/.local/bin/bambu-studio-cli"`,
`config_dir = "~/.var/app/com.bambulab.BambuStudio/config/BambuStudio"`. Two things the adapter's own note and the
sandbox impose: run the program once (under Xvfb) so it writes its system presets into `<config_dir>/system`
(`bambu.py:57`: until then they are the only ones there are); and keep `~/FORM` visible to the sandbox (a
non-hidden folder under `$HOME`, or `flatpak override --user --filesystem=<data> com.bambulab.BambuStudio`). The
adapter's Linux candidates do not include the Flatpak config dir for Bambu (`config.py` `_BAMBU_CONF` is
`~/.config/BambuStudio` on Linux): set `config_dir` explicitly, and consider adding the Flatpak path to the
candidates as a small follow-up (Orca and Prusa already list theirs).

### 2.5 The remote seam: `form.adapters.remote` (specified; build only if the bench says so)

If `slice_s` on the Pi is unusable (the acceptance says what "unusable" is: a plate over 20 minutes), the slicer
runs on another machine and the Pi calls it. The adapter contract makes this a module like any other:

```python
# form/adapters/remote.py — the same six functions, over HTTPS, to a machine that has the slicer
LABEL = "Remote slicer"
# [slicer.remote] url = "https://mac.local:8765"   (a `form serve-api --allow-remote --max-body 512` on that machine,
#                                                 behind the same kind of TLS edge; it shares no token with the Pi)
#                kind = "bambu"                    (the slicer that machine runs: its adapter resolves and slices)
#                token_file = "~/.config/form-studio/remote-token"
def find_app(cfg): return the url when it answers /healthz
def resolve(cfg):   GET  <url>/v1/slicer/resolve?kind=<kind>  → the remote adapter's public(resolved) + the preset names
def version(app):   the remote's version string, from resolve
def slice_stl(resolved, stl, out_dir, timeout):
                    POST <url>/v1/slice  (octet-stream: the STL; query: kind, machine, process, filament)
                    → {time_s, filament_g, layers, gcode (text), threemf (bytes)} written into out_dir as the local adapters do
def parse_layers(path): unchanged (local)
```

On the remote machine, `form/http_api.py` gains two aliases in its route table: `GET /v1/slicer/resolve` → the
chosen adapter's `resolve` + `public`, and `POST /v1/slice` → `slice_stl` into a temporary folder, the result
streamed back and the temporary folder removed. Bodies up to `--max-body` (set it to 512 MiB there). The evidence
on the Pi then reads: sliced by Bambu Studio 2.9.1 on `mac.local` at 14:02, G-code received 14:06 — a simulation by
that slicer, named. Register `"remote": "form.adapters.remote"` in `SLICERS`; `tests/test_no_silent_keys.py` does
not apply (not an MCP tool), but `tests/test_remote_adapter.py` exercises the two functions against a local
`http_api` instance with `kind = "prusa"` (a real slice if the test machine has the slicer, else skipped like the
other slicing tests).

## 3. Rules that bind

- "Software Form Studio drives sits behind adapters": the remote slicer is an adapter, nothing in `form/studio.py`
  learns about HTTP.
- Rule 5 and the `common.py` docstring: "A slice is a simulation by the slicer. It is not a print." The version and
  the machine are part of saying which slicer.
- Rule 7: the remote seam sends an STL to the person's own machine on their LAN; it is not an upload to a service,
  and it is off unless `[slicer] kind = "remote"` says so. Document it in `packaging/pi/README.md`.
- "Modules move to the newest version that passes our real tests": the Pi does not upgrade its slicer by hand;
  Debian's package version is the version, and the compat row (§2.3) is where a newer one is proven.

## 4. Tests and acceptance

- `form setup --check`: the slicer row is ok with the version and the three preset names.
- A coupon sliced on the Pi: `layers` from `parse_layers` is a list, `time_s` recorded, the G-code in the design's
  `artifacts/` under its key, the evidence row names `PrusaSlicer 2.9.2` and `arm64`.
- The other slicing tests (`tests/test_slicers.py`, `tests/test_slicer_open.py`; they skip without a slicer) run
  on the Pi with the Debian build instead of skipping: list which passed in the branch report.
- If §2.5 is built: `tests/test_remote_adapter.py` green on a machine with a slicer; a design sliced "remotely"
  from the Pi to a laptop shows the remote's version and machine in its evidence.

## 5. Risks and open questions

- Whether PrusaSlicer's CLI needs a display is unverified until the first slice (§2.1); the wrapper is the fallback.
- Debian's `+dfsg` build may omit or alter vendor bundles compared with Prusa's own; `PrusaResearch.ini` is in the
  package's file list, third-party bundles (`PrusaResearch.zip`? no) — if a printer is missing, copy its bundle
  into `~/.config/PrusaSlicer/vendor/` from a desktop PrusaSlicer.
- Slicing time on the Pi decides §2.5; the decision is the bench's, not a guess.
