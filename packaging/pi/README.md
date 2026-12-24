# Form Studio on a Raspberry Pi 5, used from an iPad on the LAN

The engine runs headless on the Pi (arm64 Linux): the CAD kernel, the checks, the slicer (PrusaSlicer from Debian),
the agent. The iPad is a client over the local network. This folder is **phase 0** of that plan: the Pi set up,
measured, and reachable through an ssh tunnel, with no change to the engine.

```
iPad (native app or browser) ── LAN, TLS ──► Caddy :8443 ─► Pi 5: form serve ─► kernel workers (OCCT) ─┐
laptop (browser) ─ ssh ─► 127.0.0.1:4173 on the Pi       │                                              ├► ~/FORM (data, on the SSD)
                                                         └► PrusaSlicer CLI (apt, arm64) ───────────────┘
```

What was checked when this was written (December 2026) and what is an estimate:

| Fact | Status |
|---|---|
| Every native package in `requirements.lock` has a Linux aarch64 wheel at the pinned version (OCP, numpy, scipy, scikit-learn, manifold3d, pypdfium2, pydantic-core, cryptography, pillow) | verified on PyPI |
| `lib3mf` has no aarch64 wheel (build123d's 3MF writer) | verified; build it from source, or no 3MF |
| Debian trixie's `prusa-slicer` is 2.9.2 for arm64 and ships `/usr/share/PrusaSlicer/profiles`, which `shipped_dirs()` finds from `/usr/bin/prusa-slicer` | verified (Debian file list, `form/adapters/common.py`) |
| A Pi 5 is several times slower single-threaded than the machines the kernel budgets were tuned on | estimate: `scripts/ci/bench.py` on the Pi is the measurement |
| PrusaSlicer's CLI slices on this Pi without a display | **measured (2026-12-21, Pi 5 arm64)**: PrusaSlicer 2.9.2+dfsg-1 at `/usr/bin/prusa-slicer`, no `DISPLAY` and no Xvfb wrapper needed (`~/.local/bin/prusa-slicer-cli` unused); slice step wall times: coupon `form run coupon` **0.734 s** (50 layers), 2×2 gridfinity bin `form run --force bin` **6.166 s** (230 layers), vase `form run --force vase` **3.235 s** (750 layers). The slice record names `slicer_name: PrusaSlicer`, `slicer_version: 2.9.2`, `evidence: simulated`; **a slice is a simulation by the slicer, not a print** |

## The Pi

- Raspberry Pi 5, **8 GB**, active cooler, 27 W PSU. Two kernel workers on four cores (the engine's default) with a
  1536 MB budget each instead of 3072 (`FORM_KERNEL_WORKER_MB`, `form/kernel.py:734`; the unit file sets it), which
  leaves room for the slicer (1–2 GB) and the agent (about 1 GB). Add 2 GB of zram (`apt install zram-tools`) as a
  cushion; set `FORM_KERNEL_WORKERS=1` if the kernel trace shows a worker near its budget while a slice runs; stop
  the service while the whole test suite runs. (Environment variables: `load()` keeps no `[kernel]` section.)
- Raspberry Pi OS **64-bit trixie** (PrusaSlicer 2.9.2; bookworm has 2.5.0). Boot from NVMe or a USB SSD if you can;
  otherwise keep `data/` on one. `~/FORM` fills with STEP, STL, renders and slices, and the SD card is slow and wears.
- A fixed address or a name: a DHCP reservation, or avahi (`formstudio.local`, Raspberry Pi OS has it on by default).

## 1. Set up

```sh
git clone <your fork> && cd form-studio
packaging/pi/setup.sh --check        # what is missing; installs nothing
packaging/pi/setup.sh --edge-only    # install only the Caddy TLS edge and export the CA root
packaging/pi/setup.sh                # asks before each step that installs something (--yes for no prompts)
```

`setup.sh` installs the apt packages (git, curl, build-essential, xvfb, prusa-slicer, caddy, openssl, the system libraries OCP links),
uv, the checkout's `.venv` (`run.sh` does the same), the native ports when Rust is there, the config file from
`studio.toml.example` (never over an existing one), PrusaSlicer's shipped bundles in `~/.config/PrusaSlicer/vendor`
(so the adapter finds presets without the program ever being opened), an optional systemd **user** unit, the Caddy
site file (`/etc/caddy/Caddyfile.d/form-studio.caddy` with a yes) with the CA root exported to
`/var/lib/form-studio/ca.cer`, and ends with `form setup --check`. `--edge-only` runs just the Caddy step. It never
runs a fix from `form setup`, never uses sudo without saying so, and is for aarch64 only (`install.sh` is for the
other machines).

## 2. The config file

`~/.config/form-studio/studio.toml`, from `studio.toml.example`. Two things to know:

- **From a source checkout, name it.** `form/config.py` reads `$FORM_CONFIG`, then `studio.toml` in the checkout,
  then `~/.config/form-studio/studio.toml`. The checkout's own file would win, so every command on the Pi sets
  `FORM_CONFIG=~/.config/form-studio/studio.toml` (the unit file does; so should your shell).
- **The three presets are names from PrusaSlicer's bundle.** `"auto"` follows PrusaSlicer's own selection, which
  lives in a `PrusaSlicer.ini` that only the program writes. List the names with:

  ```sh
  grep -E '^\[(printer|print|filament):' /usr/share/PrusaSlicer/profiles/PrusaResearch.ini | grep -i mk4s
  ```

`[printer] name` and `envelope_mm` are what the checks use; `form setup --check` says when they differ from the
slicer's machine preset, and offers the fix.

Under `[chat]`, `agent = "antigravity"` selects the signed-in `agy` CLI instead of Claude Code (useful on a
headless Pi where Claude is not signed in):

```toml
[chat]
agent = "antigravity"
```

## 3. Run it, and reach it without any engine change

```sh
export FORM_CONFIG=~/.config/form-studio/studio.toml
.venv/bin/python -m form serve                 # http://127.0.0.1:4173 on the Pi
```

or, in the background from login (at boot after `sudo loginctl enable-linger $USER`):

```sh
systemctl --user start form-studio && journalctl --user -u form-studio -f
```

The engine binds loopback by default (`form/server.py` refuses anything else unless `[server] allow_remote = true`);
the Pi keeps it on `127.0.0.1` behind Caddy. From a laptop on the LAN, a tunnel is enough
to use the web page or the desktop app against the Pi today:

```sh
ssh -N -L 4173:127.0.0.1:4173 pi@formstudio.local      # then http://127.0.0.1:4173 on the laptop
```

The iPad reaches the Pi over the LAN through remote mode and the Caddy TLS edge; an ssh app with port forwarding
works as a fallback.

### Token and log rotation

- **If an iPad is lost (rotate the token):** `rm ~/FORM/http_api_token && systemctl --user restart form-studio`, then
  `form serve --print-token` for each device (`docs/plans/ipad/07-security-privacy.md` §2).
- **Caddy access log rotation:** `packaging/pi/caddy/form-studio.caddy` already rolls `/var/log/caddy/form-studio.log`
  inside Caddy (`roll_size 20MiB`, `roll_keep 3`). Do not install a `logrotate` config for that file; two rotators
  would fight.

### Token and log rotation

- **If an iPad is lost (rotate the token):** `rm ~/FORM/http_api_token && systemctl --user restart form-studio`, then
  `form serve --print-token` for each device (`docs/plans/ipad/07-security-privacy.md` §2).
- **Caddy access log rotation:** `packaging/pi/caddy/form-studio.caddy` already rolls `/var/log/caddy/form-studio.log`
  inside Caddy (`roll_size 20MiB`, `roll_keep 3`). Do not install a `logrotate` config for that file; two rotators
  would fight.

### Deploy, status, and rollback

Run from the serving checkout (`~/form-studio`), clean and on `pi-shell-spike` for deploys:

```sh
packaging/pi/deploy.sh deploy origin/pi-shell-spike   # targeted fetch, ff-merge (or detach on a tag), restart, smoke /healthz (30 s)
packaging/pi/deploy.sh deploy --local <ref>            # skip fetch; deploy a local-only branch/commit and report local vs remote
packaging/pi/deploy.sh --status                      # deployed sha, unit state, /healthz, version (--json for JSON)
packaging/pi/deploy.sh --rollback <ref>              # refused (exit 2) if crossing data migrations, unless --force
```

`deploy` compares `requirements.lock` and `.fast/ports` against `.venv` and `.fast/lib` and notes when `setup.sh`
must run before restarting. On smoke failure it prints the last 40 journal lines with any token redacted and never
prints the bearer token or pairing link.

### After a power cycle

```sh
packaging/pi/after-boot.sh --check        # one line per component; exit 0 when all are up, 1 otherwise (--json for JSON)
packaging/pi/after-boot.sh --up           # enable/start form-studio (user unit), poll /healthz 30 s, print what needs sudo
packaging/pi/after-boot.sh --up --sudo    # also run sudo systemctl start caddy avahi-daemon
```

It checks caddy, avahi-daemon and form-studio (active and enabled), `deploy.sh --status` (deployed sha and
/healthz), the TLS `/healthz`, the CA root and the token file's mode (0600, never its content), resolution of
`formstudio.local`, `caddy validate --config /etc/caddy/Caddyfile` and the global servers block with
`protocols h1 h2`, the serving checkout (clean, on `pi-shell-spike`), the Ghostex processes (with a hint to open
Ghostex on the desktop), and free space under `~/FORM` (default floor `FORM_MIN_FREE_MB=1024`). Failing lines
print last. `--up` starts only what needs no sudo; the system services' `sudo systemctl start caddy avahi-daemon`
runs only when `--sudo` is also given. `systemctl --user enable form-studio` is the one-time enable step so the
engine comes back at boot (with Linger on); `--up` runs it when the unit is not enabled.

## 4. Measure

The one number that shapes everything else:

```sh
.venv/bin/python scripts/ci/bench.py run --out bench.json --skip-app
```

Per recipe: `geometry_s`, `checks_s`, `slice_s`; and `totals`. Against a dev machine's run of the same command they
give the multiplier for `FORM_BUILD_TIMEOUT` and `FORM_FEATURE_BUDGET` (the unit file starts at five times the
quiet-machine numbers), and they say whether slicing stays on the Pi or moves behind a `form.adapters.remote`
(a day or two: the five adapter functions over HTTP to a machine with Orca/Prusa on x86).

## 5. Beyond phase 0

The plan for everything below, with a deep dive per module and the agent's order of work, is `docs/plans/ipad/`
(start with its `README.md`).

- **Remote mode and the TLS edge** are in the repository: `form/server.py` reads `[server] allow_remote`,
  `public_url` and `max_body_mb`; the Caddy site file is `packaging/pi/caddy/form-studio.caddy`, installed by
  `setup.sh` (or `setup.sh --edge-only`), which exports the CA root to `/var/lib/form-studio/ca.cer`. The iPad trusts
  that root before using `https://formstudio.local:8443`.
- **The browser fallback `form/web`** (pairing, touch pass, uploads, downloads, read-only panels, installable app)
  is kept as the browser fallback (a laptop over the tunnel).
- **The iPad app is native** (decided 2026-12-20, `docs/plans/ipad/12-native-client.md`): a SwiftUI client built by
  Xcode Cloud, installed through TestFlight, paired by the same link. Its first builds are a probe harness that posts
  one report per run to the engine; the reports are kept under `<data>/probes/<name>/` (the engine routes
  `POST /api/probe/<name>` and `GET /api/probe`; nothing else writes there, the newest 50 per name are kept). Read
  them with `ls ~/FORM/probes/*/`.
- The compat watch's slicer matrix is for official x86_64 builds; Debian's 2.9.2 is a version it has never sliced.
  Each slice's evidence already carries the version string the adapter reads (`version(app)`): say it.

## Troubleshooting

- **A slice fails for want of a display** (`couldn't connect to display`, `DISPLAY`): set `[slicer.prusa] app` to
  `~/.local/bin/prusa-slicer-cli` (the Xvfb wrapper `setup.sh` installs). From a wrapper the adapter cannot see the
  bundles beside the real binary, which is why `setup.sh` seeds `~/.config/PrusaSlicer/vendor` from the package's.
- **"preset … was not found under ~/.config/PrusaSlicer"**: the names in `[slicer.prusa]` are not the bundle's
  (list them as above), or the vendor folder is empty and `app` is not `/usr/bin/prusa-slicer`.
- **Designs time out**: raise `FORM_BUILD_TIMEOUT` / `FORM_FEATURE_BUDGET` (the unit file sets them); read
  `FORM_KERNEL_TRACE` (`form/worker.py`) for per-op times and memory.
- **Bambu Studio later**: Flathub's `com.bambulab.BambuStudio` is built for aarch64; `flatpak run` through a wrapper,
  `config_dir = "~/.var/app/com.bambulab.BambuStudio/config/BambuStudio"`, run it once (under Xvfb) so it writes its
  system presets, and keep `data/` where the sandbox sees it (a non-hidden folder under `$HOME`, or
  `flatpak override --user --filesystem=…`).
