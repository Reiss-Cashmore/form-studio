# A · The host: a Raspberry Pi 5 as the engine

Delivers: the Pi provisioned and kept (OS, packages, units, storage, logs, backups, updates), the engine running as a
service, the agent's own environment on the Pi. Phase 0 exists in `packaging/pi/`; this module completes it.
Depends on nothing. Unblocks every other module.

After a power cycle: `packaging/pi/after-boot.sh --check` (or `--up`; `--up --sudo` for the system services) shows
what came back and starts what can be started; `systemctl --user enable form-studio` is the one-time enable step
that brings the engine back at boot.

## 1. Current state (as of `1a0ae20a`)

- `packaging/pi/setup.sh` — apt packages (git, curl, build-essential, xvfb, prusa-slicer, OCP's system libraries),
  uv, the checkout's `.venv`, the native ports, PrusaSlicer's bundles seeded into `~/.config/PrusaSlicer/vendor`,
  `~/.config/form-studio/studio.toml` from `studio.toml.example`, a systemd **user** unit, `form setup --check`.
- `packaging/pi/form-studio.service` — the user unit template (`@HOME@`, `@SRC@` filled by `setup.sh`):
  `FORM_CONFIG`, `FORM_NO_BROWSER=1`, `FORM_BUILD_TIMEOUT=900`, `FORM_FEATURE_BUDGET=450`, `FORM_KERNEL_TRACE`.
- `packaging/pi/README.md` — the runbook; facts marked verified or estimated.
- `form/config.py:159 _find_config` — `$FORM_CONFIG`, then `studio.toml` in the checkout, then
  `~/.config/form-studio/studio.toml`. **From a checkout the checkout's file wins**, so the Pi names `FORM_CONFIG`
  everywhere. `form/config.py:194 load()` drops sections that are not in `DEFAULTS` (there is no `[kernel]`
  section: see `05-kernel-performance.md` §4).
- `form/__main__.py:436` — `form serve` is the entry; `form/server.py:1358 serve()` is foreground, binds loopback,
  tries ports `port..port+9`, exits "already running" when `_is_form` answers on one of them.
- `form/server.py:1351 _open` opens a browser unless `[bench] auto_open` is false or `FORM_NO_BROWSER` is set.
- `form/updates.py:314 check` — the update check reads GitHub's latest release; `asset_name()` maps `aarch64` to
  `FORM-linux-x64.tar.gz`, which does not exist: on the Pi, updates are git, not `form update --install`.
- `form/backup.py` — `backup.start_scheduler(st)` runs from `serve()` when `[backup] enabled`.

## 2. Changes

1. **`packaging/pi/setup.sh`** (extend, keep the `--check` / ask-before-install discipline):
   - Add `FORM_NO_TELEMETRY=1`, `FORM_NO_TUNING=1`, `FORM_NO_METRICS=1` to the unit (see `07-security-privacy.md`
     §4; crash records stay on, they are local). Remove the hand-picked `FORM_BUILD_TIMEOUT`/`FORM_FEATURE_BUDGET`
     once `05-kernel-performance.md` §3 lands (the machine factor replaces them); until then keep them.
   - Install the Caddy unit from `03-edge-tls.md` (`/etc/systemd/system/caddy.service` is the package's own; the
     site file goes to `/etc/caddy/Caddyfile.d/form-studio.caddy` only with the person's yes).
   - Enable `zram` or a swap file on the SSD (`zram-tools` from apt, 2 GB) for OCCT's spikes; say so in the output.
   - Print the pairing link at the end (`form serve --print-token`, `02-engine-remote.md` §3) when remote mode is on.
2. **Storage check**: refuse to put `data/` on the SD card without an explicit `FORM_DATA_ON_SD=1`: read
   `findmnt -T "$FORM_DATA" -n -o SOURCE` and warn when it is `mmcblk*`.
3. **Log rotation**: the unit writes `FORM_KERNEL_TRACE` to `~/form-kernel.log`; add a logrotate-ish prune in
   `setup.sh` (`find … -size +50M -delete` is enough) or send the trace to `journald` instead (`ExecStart` pipes
   stderr already; the trace is a file by design, `form/worker.py:66 _trace`). Keep the file; prune weekly with a
   user timer `form-studio-prune.timer`.
4. **Backups**: `[backup] enabled = true` in `studio.toml.example` with `dir` on the SSD; `form backup status` in the
   smoke test. (Read `form/backup.py` for the keys before writing the example; do not guess them.)
5. **The agent on the Pi**: Node.js 20+ (apt `nodejs` on trixie is 20; or the NodeSource build), `npm i -g
   @anthropic-ai/claude-code` (arm64 Linux is supported), `[chat] cli = "claude"` already in the example. The key
   is the Pi user's own `~/.claude` / env; never in `studio.toml`, never in a unit file. If the agent is run as a
   systemd service (`form-studio.service`), the CLI inherits the service's environment: put the key in a
   `EnvironmentFile=` the service reads (`~/.config/form-studio/agent.env`, 0600), never inline in the unit.
6. **Time**: `timedatectl set-ntp true`; the evidence carries times.

## 3. Interfaces

- Config (all in `DEFAULTS`, `form/config.py`): `[server]`, `[data] dir`, `[backup]`, `[chat] cli`, `[bench] auto_open`.
- Env in the unit: `FORM_CONFIG`, `FORM_NO_BROWSER`, `FORM_NO_TELEMETRY`, `FORM_NO_TUNING`, `FORM_NO_METRICS`,
  `FORM_KERNEL_TRACE`; interim: `FORM_BUILD_TIMEOUT`, `FORM_FEATURE_BUDGET`.
- Units: `~/.config/systemd/user/form-studio.service` (the engine), `caddy.service` (system, module C).

## 4. Rules that bind

- "No test window is ever seen on the owner's desktop" does not apply (no desktop); `FORM_NO_BROWSER=1` keeps
  `serve()` from trying.
- Privacy (`AGENTS.md`): nothing is sent before the yes; the kill switches are never weakened.
- "Software Form Studio drives sits behind adapters": nothing to change here; the slicer stays an adapter.

## 5. Tests

- `setup.sh --check` on the Pi prints every missing piece and exits 0; `sh -n` in `tests/test_packaging_pi.py`
  (new, pure-Python: parse the shell with `sh -n`, check the unit has no `@…@` left after the fills, check the
  example parses with `tomllib` and that every section is in `config.DEFAULTS`).
- After `systemctl --user start form-studio`: `GET /healthz` (module B) answers within 30 s; `journalctl --user -u
  form-studio` shows `Form Studio → http://127.0.0.1:4173`.

## 6. Acceptance

- A reboot brings the engine back (linger enabled) and the Caddy site up; `formstudio.local` resolves on the LAN.
- `~/FORM` is on the SSD; a 2 GB swap exists; the kernel trace is pruned weekly.
- `form backup status` reports a backup from today.

## 7. Risks and open questions

- SD-card wear if the person insists on SD; the check in §2 (Storage check) only warns.
- The Debian `nodejs` on trixie may lag the agent CLI's minimum; use the NodeSource 22.x build if `claude --version`
  refuses to start.
- Memory: 8 GB. Two workers with a 1536 MB budget (the unit sets `FORM_KERNEL_WORKER_MB`), 2 GB of zram; one worker
  if the kernel trace shows pressure; the whole test suite runs with the service stopped.
