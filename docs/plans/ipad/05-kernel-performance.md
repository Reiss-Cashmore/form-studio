# E · Kernel performance on the Pi: measure, then scale the budgets

Delivers: the Pi's numbers (`bench.json`), budgets that follow from them, the worker/memory settings for 8 GB, the
native ports built, and one small engine fix. Depends on A. Unblocks the "designs build without a timeout"
acceptance of every other module.

## 1. Current code (as of `1a0ae20a`)

| Where | What |
|---|---|
| `form/studio.py:151 BUILD_TIMEOUT` | `FORM_BUILD_TIMEOUT`, default 180 s: "seconds for a new design's build (quiet machine)" |
| `form/studio.py:154 DEADLINE_MIN, DEADLINE_MAX` | 60 s, 1200 s: a kernel call's time limit is clamped here |
| `form/studio.py:161 DEADLINE_FACTOR, DEADLINE_PAD` | 3.0, 45.0: limit = factor × predicted build + pad |
| `form/studio.py:166 DEADLINE_PRIOR_S, DEADLINE_PER_FEATURE` | 2.0, 1.0: the prior "above every build_s in the owner's 97 geometry records" |
| `form/studio.py:1608 predicted_build_s` | the longest of the design's recent builds (this process, else the newest solids on disk), else the per-feature prior |
| `form/studio.py:1684 deadline` | the larger of the build-based and the size-based limit (`form/metrics.py estimate`: the 90th percentile per face equivalent **measured on this computer**, a prior until two samples), clamped to `[DEADLINE_MIN, DEADLINE_MAX]`, then × load |
| `form/featureprog.py:371 FEATURE_BUDGET` | `FORM_FEATURE_BUDGET`, default 90 s per feature on a quiet machine; `:376 STRETCH` set per call; `BUDGET_SOLIDS`, `BUDGET_MAX_STRETCH = 4` |
| `form/worker.py:438 default_workers` | `FORM_KERNEL_WORKERS`, else `[kernel] workers` in studio.toml, else one per performance core up to 4 (a 4-core Pi: 2) |
| `form/worker.py:460 LOAD_STRETCH`, `:464 scaled_timeout` | +35 % per other busy worker, up to 3, from the one-minute load; no machine-class term |
| `form/worker.py:480 KernelPool` | long-lived workers, one call each, a key for single-flight builds |
| `form/kernel.py:734 WORKER_MB`, `:752 trim_if_large` | 3072 MB budget per worker before the caches are dropped |
| `form/config.py:194 load` | `for section, values in user.items(): if section in cfg …` — a section not in `DEFAULTS` is **dropped**; there is no `kernel` section in `DEFAULTS` |
| `scripts/ci/bench.py` | `run --out bench.json [--skip-app] [--only a,b]`: per recipe `load_s, geometry_s, exports_s, checks_s, slice_s, pipeline_s`; `append --entry --history`; the CI publishes `history.json` on the `ci-assets` branch (`.github/workflows/bench.yml`, runner `ubuntu-latest`) |
| `.fast/ports/`, `scripts/build_native.py` | nine Rust ports with Python fallbacks; `--check` says which are in use |

Two findings that matter more than any estimate:

1. **The size-based deadline already adapts to this computer** after two samples (`metrics.estimate`). What does
   not adapt: the first build of a design (the per-feature prior), `BUILD_TIMEOUT`, `FEATURE_BUDGET`, the
   `DEADLINE_MAX` clamp and `scaled_timeout`.
2. **`[kernel] workers` in studio.toml is silently ignored**: `default_workers` reads it, `load()` can never
   deliver it. Only `FORM_KERNEL_WORKERS` works today.

## 2. Measure first (no engine change)

```sh
export FORM_CONFIG=~/.config/form-studio/studio.toml
.venv/bin/python scripts/ci/bench.py run --out bench.json --skip-app
.venv/bin/python scripts/ci/bench.py run --out bench-noports.json --skip-app   # with FAST_ANYTHING_DISABLE=1
curl -sO https://raw.githubusercontent.com/kaizensx/form-studio/ci-assets/bench/history.json   # the reference
```

From these: `factor = median over recipes of geometry_s(Pi) / geometry_s(CI runner)`, the same for `checks_s` and
`slice_s`, and the ports' share (`geometry_s` with and without). Put the summary in the branch report; the raw
`bench.json` goes to `bench.py append` in the Pi's data folder (not to `docs/`). Expect, as an estimate to be
replaced by these numbers, a factor of 3–8 for geometry and 5–10 for slicing.

## 3. Changes

### 3.1 A machine factor, one place (`form/speed.py`, new)

```python
"""How fast this computer is, relative to the one the kernel budgets were written for. FORM_MACHINE_FACTOR sets it
by hand; otherwise it is measured once per engine version (measure) and kept in <data>/machine.json."""
FACTOR_ENV = "FORM_MACHINE_FACTOR"
REFERENCE = {"coupon": <s>}        # geometry_s of the reference recipe on the CI runner, from bench history at a named commit

def factor(root: Path) -> float: ...
def measure(st) -> dict | None: ...   # builds the `coupon` recipe at its defaults through st.kernel, times it, writes machine.json
def scale(seconds: float, root: Path) -> float: return seconds * factor(root)
```

- Applied to: `BUILD_TIMEOUT` (`studio.py:151`), `FEATURE_BUDGET` (`featureprog.py:371`), `DEADLINE_PER_FEATURE`
  and the `DEADLINE_MAX` clamp (`form/studio.py:154`, `:166`), and the base of `scaled_timeout` (`form/worker.py:464`). Not to
  `metrics.estimate` (it measures this computer already).
- `measure` runs after the kernel has warmed (`serve()` already warms it: `threading.Thread(target=lambda:
  _quiet(st.kernel_id))` at `form/server.py:1381`), never in a test or CI process (`form.test_run()`), skipped with
  `FORM_NO_SPEED_CHECK=1`. Re-measured when `machine.json.version` differs from the engine's or it is older than 30
  days. The start line prints: `machine factor 4.6 (measured 2026-12-14, coupon 7.1 s here, 1.5 s reference)`.
- The reference number is a judgement: the budgets were written on the owner's machine, the CI runner is another.
  Record both in `REFERENCE` when known; validate by the acceptance below rather than by arithmetic.

### 3.2 Worker and memory settings for 8 GB

Two workers (the default on four cores), each trimmed to a 1536 MB budget instead of 3072: the unit file sets
`FORM_KERNEL_WORKER_MB=1536`, which leaves room for a slice (1–2 GB) and the agent process (about 1 GB). 2 GB of
zram is the cushion (module A). The kernel trace (`FORM_KERNEL_TRACE`, §3.5) is the instrument: a worker parked at
its budget while a slice runs says `FORM_KERNEL_WORKERS=1`; the whole test suite runs with the service stopped. The
one engine fix:

### 3.3 `[kernel]` is a real section (`form/config.py`)

Add `"kernel": {"workers": "auto"}` to `DEFAULTS` so `default_workers`'s read works and the key is not dropped
(`AGENTS.md`: nothing given is dropped), with a test: a toml with `[kernel] workers = 1` comes back from
`config.read_file()`, and `worker.default_workers(cfg)` returns 1. One line of defaults, one test. If the owner
prefers env-only, the alternative is to delete the read in `default_workers` — either closes the gap; do not leave
both paths half-working.

### 3.4 The native ports on the Pi

`packaging/pi/setup.sh` builds them when Rust is present. `build_native.py --check` must report all nine in use;
`scripts/build_native.py --require` is the CI form. The bench with `FAST_ANYTHING_DISABLE=1` says what they buy.

### 3.5 The kernel trace as the instrument

`FORM_KERNEL_TRACE` (the unit sets it): one line per op with the worker's RSS (`form/worker.py:66 _trace`) and one
per pool assignment (`:88 _trace_pick`). The acceptance run reads it: the slowest three ops per recipe, the peak RSS.

## 4. Rules that bind

- "OCCT runs only in the worker process": `measure` goes through `st.kernel`, never imports OCCT in the server.
- "Never mark anything current by hand": `machine.json` is a measurement record, not an artifact key.
- Evidence (rule 5): the factor is a model from one recipe; the page that shows a limit says "(×4.6 for this
  machine)" the way `worker.limit_text` says "(limit 243 s: …)" today — extend `limit_text`, do not invent a new
  wording.

## 5. Tests

- `tests/test_speed.py`: `FACTOR_ENV` overrides; `machine.json` is read back; `measure` is skipped under
  `test_run()`; `scale` is applied to each named constant (assert the start line's numbers with and without the env).
- In the same module: `[kernel] workers = 1` in a toml survives `config.read_file()` and reaches
  `worker.default_workers`; `worker.scaled_timeout(…, load=0)` with `FORM_MACHINE_FACTOR=5` is 5× the base.

## 6. Acceptance

- `bench.json` from the Pi exists; its `totals` are in the branch report.
- Three recipes from the bench (one small, one medium, the heaviest that completed on the CI runner) build on the
  Pi with `FORM_MACHINE_FACTOR` unset and no timeout: the measured factor carried them.
- `machine.json` in the data folder; the start line names the factor.
- `build_native.py --check`: nine ports in use.
- `form/[kernel] workers` in a toml is honoured (the §3.3 test).

## 7. Risks and open questions

- The `coupon` reference may not represent heavy booleans; a second reference recipe (`gridfinity_bin` or the
  gearbox the comments cite) sharpens the factor at the cost of a longer measure (tens of seconds on the Pi).
- Throttling: a Pi 5 without its active cooler halves under load; the bench must run with the cooler on, and the
  measurement should note the CPU frequency (`vcgencmd measure_clock arm`) next to the factor.
- `DEADLINE_MAX × factor` can reach hours for the largest designs; the pipeline's own step budgets
  (`EXPORT_MIN_S`, `CHECKS_MIN_S`, `form/meshclose.py`'s 35 s) may need the same factor — the trace shows which.
