"""How fast this computer is, relative to the one the kernel budgets were written for. FORM_MACHINE_FACTOR sets it
by hand; otherwise it is measured once per engine version (measure) and kept in <data>/machine.json."""
from __future__ import annotations

import datetime as dt
import json
import os
import time
from pathlib import Path

FACTOR_ENV = "FORM_MACHINE_FACTOR"
SKIP_ENV = "FORM_NO_SPEED_CHECK"
REFERENCE_RECIPE = "coupon"
# geometry_s of the reference recipe on the baseline machine (CI bench/history.json was not in the repo when this
# was calibrated, so 0.05 s is the fast-desktop/CI estimate against the Pi 5's 0.205 s bench geometry_s).
REFERENCE = {REFERENCE_RECIPE: 0.05}
MAX_AGE_S = 30 * 86400
FILE = "machine.json"


def _env_factor() -> float | None:
    raw = os.environ.get(FACTOR_ENV)
    if raw is None or not str(raw).strip():
        return None
    try:
        v = float(raw)
        return v if v > 0 else None
    except (TypeError, ValueError):
        return None


def read_record(root: Path | str | None) -> dict | None:
    if not root:
        return None
    p = Path(root) / FILE
    if not p.is_file():
        return None
    try:
        d = json.loads(p.read_text(encoding="utf-8"))
        return d if isinstance(d, dict) else None
    except (OSError, ValueError):
        return None


def is_stale(rec: dict | None, version: str, now: float | None = None) -> bool:
    if not isinstance(rec, dict):
        return True
    if rec.get("version") != version:
        return True
    ts = rec.get("timestamp")
    if not isinstance(ts, (int, float)):
        return True
    t_now = time.time() if now is None else float(now)
    return (t_now - float(ts)) > MAX_AGE_S


def factor(root: Path | str | None = None) -> float:
    """Multiplier for quiet-machine kernel budgets on this computer (>= 1.0 unless overridden by FORM_MACHINE_FACTOR)."""
    env = _env_factor()
    if env is not None:
        return env
    rec = read_record(root)
    if rec is not None:
        v = rec.get("factor")
        if isinstance(v, (int, float)) and float(v) > 0:
            return float(v)
    return 1.0


def scale(seconds: float, root: Path | str | None = None) -> float:
    return float(seconds) * factor(root)


def measure(st, force: bool = False) -> dict | None:
    """Build the reference recipe at its defaults through st.kernel, time it, and cache <data>/machine.json."""
    from . import __version__, test_run

    if not force and (test_run() or os.environ.get(SKIP_ENV)):
        return None
    if not force and _env_factor() is not None:
        return None
    root = Path(st.root)
    rec = read_record(root)
    if not force and not is_stale(rec, __version__):
        return rec
    r = st.recipes[REFERENCE_RECIPE]
    vals = r.defaults()
    key = f"speed-{REFERENCE_RECIPE}-{st.recipe_sha(REFERENCE_RECIPE)}"
    t0 = time.perf_counter()
    st.kernel.call("summary", key=key, recipe_id=REFERENCE_RECIPE, values=vals, timeout=120)
    elapsed = max(0.001, time.perf_counter() - t0)
    ref_s = float(REFERENCE[REFERENCE_RECIPE])
    fac = max(1.0, round(elapsed / ref_s, 1))
    now = time.time()
    out = {
        "schema": 1,
        "version": __version__,
        "date": dt.date.fromtimestamp(now).isoformat(),
        "timestamp": now,
        "recipe": REFERENCE_RECIPE,
        "seconds": round(elapsed, 3),
        "reference_s": ref_s,
        "factor": fac,
    }
    root.mkdir(parents=True, exist_ok=True)
    dest = root / FILE
    tmp = dest.with_name(f"{FILE}.tmp")
    tmp.write_text(json.dumps(out, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, dest)
    return out


def start_line(root: Path | str | None = None) -> str | None:
    """One-line summary of the active machine factor for the server's startup output."""
    env = _env_factor()
    if env is not None:
        return f"machine factor {env:g} (from {FACTOR_ENV})"
    rec = read_record(root)
    if rec is None:
        return None
    fac = float(rec.get("factor") or 1.0)
    date = rec.get("date") or "unknown"
    sec = rec.get("seconds")
    ref = rec.get("reference_s")
    recipe = rec.get("recipe") or REFERENCE_RECIPE
    if isinstance(sec, (int, float)) and isinstance(ref, (int, float)):
        return f"machine factor {fac:g} (measured {date}, {recipe} {float(sec):.1f} s here, {float(ref):.1f} s reference)"
    return f"machine factor {fac:g} (measured {date})"
