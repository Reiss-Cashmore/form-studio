"""Read-only result overlays for the HTTP API (the native iPad client's SceneKit renderer).

The desktop app reads result buffers from the design folder itself (form/app/resultgeo.py and
form/resultview.py). This module serves the same stored results over HTTP: it only reads files on disk, never
computes a result, never marks one current and never invents a number. An overlay is listed only when its result
file belongs to the head revision's keys (the engine's own keys decide what is current).

Overlay kinds served:
    stress       a strength field (form.fea.field/1): von Mises stress, temperature, or a mode shape
    dfm          a manufacturability overlay (form-dfm-overlay/1) with its colours and face ids
    thickness    an analysis thickness map already computed for the head (form/analysis.py)
    scan         a scan check's signed deviation (form-scan-view/1), and its wall thickness when present

Every payload carries its own mesh (positions and indices) beside the scalar values, so the client never has to
assume a vertex ordering it was not given; values[i] belongs to positions[i] (and colors[i], when colors are
present). All binary arrays are base64 of little-endian data as the engine stores them: Float32 values, Float32
xyz positions, UInt32 triangle indices, UInt8 RGBA colours.

Importable without OCCT: only the standard library is imported at module load; engines are imported inside the
functions that read their artifacts.
"""
from __future__ import annotations

import base64
import binascii
import json
import math
import re
from pathlib import Path

__all__ = ["listing", "get", "payload", "list_overlays", "get_overlay"]

# The ramps the desktop app's field shader draws (form/app/qml/Form/Results.qml, shaders/field.frag).
_RAMP_LOW, _RAMP_MID, _RAMP_HIGH = "#d8d3c8", "#3ee6ff", "#ffffff"
_SCAN_LOW, _SCAN_MID, _SCAN_HIGH = "#4f8fe8", "#d8d3c8", "#ff8a4c"
_STRENGTH_KIND = {"static": "von_mises", "thermal_stress": "von_mises", "thermal": "temperature",
                  "modal": "modes", "buckling": "modes"}


def _read(path) -> dict | None:
    try:
        got = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return got if isinstance(got, dict) else None


def _b64_bytes(text) -> bytes:
    if not isinstance(text, str) or not text:
        return b""
    try:
        return base64.b64decode(text, validate=True)
    except (binascii.Error, ValueError):
        return b""


def _mono(text, dtype):
    """A b64 array as numpy, or None when it is not valid base64 of whole elements."""
    import numpy as np
    raw = _b64_bytes(text)
    if not raw:
        return np.zeros(0, dtype=dtype)
    item = np.dtype(dtype).itemsize
    if len(raw) % item:
        return None
    return np.frombuffer(raw, dtype=dtype)


def _empty_or_array(text, dtype):
    """No text: an empty array; malformed text: None."""
    import numpy as np
    if not isinstance(text, str) or not text:
        return np.zeros(0, dtype=dtype)
    return _mono(text, dtype)


def _b64(arr) -> str:
    import numpy as np
    return base64.b64encode(np.ascontiguousarray(arr).tobytes()).decode()


def _finite_minmax(arr) -> tuple[float, float] | None:
    import numpy as np
    if arr is None or not len(arr):
        return None
    a = np.asarray(arr)
    if np.issubdtype(a.dtype, np.floating):
        a = a[np.isfinite(a)]
    if not len(a):
        return None
    return float(a.min()), float(a.max())


def _counts(positions, indices) -> tuple[int, int]:
    p, i = _b64_bytes(positions), _b64_bytes(indices)
    n = len(p) // 12 if len(p) % 12 == 0 else 0
    m = len(i) // 12 if len(i) % 12 == 0 else 0
    return n, m


def _pair(v) -> tuple[float, float] | None:
    if isinstance(v, (list, tuple)) and len(v) == 2:
        try:
            lo, hi = float(v[0]), float(v[1])
        except (TypeError, ValueError):
            return None
        if math.isfinite(lo) and math.isfinite(hi):
            return lo, hi
    return None


def _num(v):
    try:
        x = float(v)
    except (TypeError, ValueError):
        return None
    return x if math.isfinite(x) else None


_EVIDENCE_WORD = re.compile(r"\b(simulated|computed|specified|opened|measured|assumed)\b", re.I)


def _evidence_class(evidence: str) -> str:
    """The class an engine's own evidence sentence names (simulated, computed, measured, ...), else ""."""
    text = str(evidence or "")
    m = _EVIDENCE_WORD.search(text)
    if m:
        return m.group(1).lower()
    if text.strip().startswith("{"):
        try:
            from .cite import evidence_class
            return evidence_class(text)
        except Exception:                                   # noqa: BLE001 - an absent evidence word is not invented
            return ""
    return ""


def _fmt(x) -> str:
    if x is None:
        return ""
    return "%.4g" % float(x)


def _ramp_stops(lo, hi, low=_RAMP_LOW, mid=_RAMP_MID, high=_RAMP_HIGH, midpoint: float = 0.6) -> list:
    lo = 0.0 if lo is None else float(lo)
    hi = lo if hi is None else float(hi)
    m = lo + midpoint * (hi - lo)
    return [{"at": 0.0, "value": lo, "color": low, "label": _fmt(lo)},
            {"at": midpoint, "value": m, "color": mid, "label": _fmt(m)},
            {"at": 1.0, "value": hi, "color": high, "label": _fmt(hi)}]


def _scan_stops(lo, hi) -> list:
    """Diverging about zero on the field shader's 0.6 midpoint: 0 is the design's surface."""
    lo = -1.0 if lo is None else float(lo)
    hi = 1.0 if hi is None else float(hi)
    mid = 0.0 if lo <= 0.0 <= hi else lo + 0.6 * (hi - lo)
    return [{"at": 0.0, "value": lo, "color": _SCAN_LOW, "label": _fmt(lo)},
            {"at": 0.6, "value": mid, "color": _SCAN_MID, "label": _fmt(mid)},
            {"at": 1.0, "value": hi, "color": _SCAN_HIGH, "label": _fmt(hi)}]


def _legend(title: str, unit: str, evidence: str, stops: list, what: str = "", not_: str = "") -> dict:
    return {"title": title, "unit": unit, "evidence": evidence, "stops": list(stops or []),
            "what": what or "", "not": not_ or ""}


def _clean_legend(src, title: str, unit: str, evidence: str) -> dict:
    src = src if isinstance(src, dict) else {}
    stops = src.get("stops") if isinstance(src.get("stops"), list) else []
    out = {k: src[k] for k in ("hover", "none") if k in src}
    out.update({"title": str(src.get("title") or title), "unit": str(src.get("unit") or unit),
                "evidence": str(src.get("evidence") or evidence),
                "stops": [s for s in stops if isinstance(s, dict)],
                "what": str(src.get("what") or ""), "not": str(src.get("not") or "")})
    return out


def _summary(oid: str, kind: str, title: str, unit: str, lo, hi, evidence: str, n: int, m: int, **extra) -> dict:
    out = {"id": oid, "kind": kind, "title": title, "unit": unit or "",
           "min": _num(lo), "max": _num(hi), "evidence_class": _evidence_class(evidence),
           "evidence": evidence or "", "vertices": int(n), "triangles": int(m)}
    if out["min"] is not None and out["max"] is not None:
        out["range"] = [out["min"], out["max"]]
    out.update(extra)
    return out


def _payload(summary: dict, p: dict, values: str, positions: str, indices: str, colors: str = "",
             legend: dict | None = None, extra: dict | None = None) -> dict:
    n, m = _counts(positions, indices)
    lg = legend if isinstance(legend, dict) else {}
    out = dict(summary)
    out.update({"project": p["id"], "revision": int(p["head"]),
                "min": summary.get("min"), "max": summary.get("max"),
                "range": [summary.get("min"), summary.get("max")],
                "legend": lg, "stops": lg.get("stops") if isinstance(lg.get("stops"), list) else [],
                "values": values or "", "positions": positions or "", "indices": indices or "",
                "colors": colors or "", "vertex_count": n, "triangle_count": m, "order": "positions"})
    if extra:
        out.update(extra)
    return out


# ---- strength fields (form.fea.field/1) ---------------------------------------------------------------------------

def _strength_entries(st, p: dict, gk: str | None) -> list:
    out = []
    try:
        from .fea import KIND_LABEL
        from .fea import study as S
        rows = S.listing(st, p)
    except Exception:                                       # noqa: BLE001 - no FEA engine or no studies: nothing to list
        return out
    base_root = st.dir(p["id"]) / "artifacts" / "studies"
    for row in rows:
        if not isinstance(row, dict) or row.get("state") != "current":
            continue
        sid = row.get("id")
        key = row.get("key")
        if not sid or not key:
            continue
        base = base_root / f"strength.{sid}"
        fp = base / f"{key}.field.json"
        f = _read(fp)
        if not f:
            continue
        fields = f.get("fields")
        if not isinstance(fields, dict):
            continue
        positions, indices = f.get("positions"), f.get("indices")
        n, m = _counts(positions, indices)
        if n <= 0 or m <= 0:
            continue
        res = _read(base / f"{key}.json") or {}
        rkind = row.get("kind") or f.get("kind") or ""
        fname = _STRENGTH_KIND.get(rkind)
        if rkind in ("modal", "buckling") and isinstance(fields.get("modes"), dict):
            src = fields["modes"]
            raw = _mono(src.get("data"), "<f4")
            if raw is None or not len(raw):
                continue
            cnt = int(src.get("count") or (len(raw) // max(1, 3 * n)))
            if cnt <= 0 or len(raw) != cnt * n * 3:
                continue
            import numpy as np
            shapes = raw.reshape(cnt, n, 3)
            evidence = str(row.get("evidence") or res.get("evidence") or f.get("evidence") or "")
            evclass = _evidence_class(evidence)
            try:
                d = S.get(p, sid)
            except Exception:                               # noqa: BLE001
                d = {}
            name = str(d.get("name") or row.get("name") or KIND_LABEL.get(rkind, rkind))
            title_base = f"{name} · {rkind}"
            for k in range(cnt):
                vals = np.linalg.norm(shapes[k], axis=1).astype("<f4")
                vtext = _b64(vals)
                mm = _finite_minmax(vals) or (0.0, 0.0)
                lo, hi = mm
                oid = f"stress:{sid}:mode{k + 1}"
                title = f"{title_base} {k + 1}"
                legend = _legend(title, "", evidence, _ramp_stops(lo, hi),
                                 what="Magnitude of the stored mode shape at each result vertex.")
                extra = {"study": sid, "result_kind": rkind, "field": "modes", "mode": k + 1,
                         "headline": res.get("headline") or row.get("headline") or ""}
                summary = _summary(oid, "mode", title, "", lo, hi, evidence, n, m, **extra)
                summary["evidence_class"] = evclass
                summary["legend"], summary["stops"] = legend, legend["stops"]

                def loader_mode(fp=fp, n=n, cnt=cnt, k=k, summary=summary, legend=legend, extra=extra, p=p):
                    import numpy as np
                    f2 = _read(fp)
                    if not f2:
                        return None
                    flds = f2.get("fields") or {}
                    s2 = flds.get("modes") if isinstance(flds, dict) else None
                    if not isinstance(s2, dict):
                        return None
                    arr = _mono(s2.get("data"), "<f4")
                    if arr is None or not len(arr) or len(arr) != cnt * n * 3:
                        return None
                    pos, idx = f2.get("positions"), f2.get("indices")
                    if _counts(pos, idx)[0] != n:
                        return None
                    vv = np.linalg.norm(arr.reshape(cnt, n, 3)[k], axis=1).astype("<f4")
                    return _payload(summary, p, _b64(vv), pos, idx, colors="", legend=legend, extra=extra)

                out.append((summary, loader_mode))
            continue
        if fname not in fields:
            fname = next((k for k, v in fields.items()
                          if isinstance(v, dict) and v.get("type") == "f4" and int(v.get("components") or 1) == 1
                          and len(_b64_bytes(v.get("data"))) == 4 * n), None)
            if fname is None:
                continue
        src = fields.get(fname)
        if not isinstance(src, dict) or int(src.get("components") or 1) != 1:
            continue
        if fname == "von_mises":
            kind, unit, quantity = "stress", "MPa", "von Mises stress"
        elif fname == "temperature":
            kind, unit, quantity = "temperature", "°C", "temperature"
        else:
            kind, unit, quantity = "field", str(f.get("units", {}).get(fname, "") if isinstance(f.get("units"), dict) else ""), fname
        vals = _empty_or_array(src.get("data"), "<f4")
        if vals is None or len(vals) != n:
            continue
        mm = _finite_minmax(vals)
        declared = _pair((f.get("ranges") or {}).get(fname)) if isinstance(f.get("ranges"), dict) else None
        if declared is not None:
            lo, hi = declared
        elif mm is not None:
            lo, hi = mm
        else:
            lo, hi = 0.0, 0.0
        evidence = str(row.get("evidence") or res.get("evidence") or f.get("evidence") or "")
        try:
            d = S.get(p, sid)
        except Exception:                                   # noqa: BLE001
            d = {}
        name = str(d.get("name") or row.get("name") or KIND_LABEL.get(rkind, rkind))
        title = f"{name} · {quantity}" if name else quantity.capitalize()
        not_told = ""
        try:
            from .resultview import NOT_TOLD
            not_told = NOT_TOLD.get(rkind, NOT_TOLD.get("static", ""))
        except Exception:                                   # noqa: BLE001
            pass
        legend = _legend(title, unit, evidence, _ramp_stops(lo, hi),
                         what="Per-vertex values of the strength result on its own surface mesh.",
                         not_=not_told)
        extra = {"study": sid, "result_kind": rkind, "field": fname,
                 "headline": res.get("headline") or row.get("headline") or "",
                 "converged": res.get("converged")}
        if f.get("face"):
            extra["face"] = f.get("face")
            extra["face_format"] = "uint32_le_per_triangle"
        oid = f"stress:{sid}"
        summary = _summary(oid, kind, title, unit, lo, hi, evidence, n, m, **extra)
        summary["legend"], summary["stops"] = legend, legend["stops"]

        def loader_field(fp=fp, fname=fname, n=n, summary=summary, legend=legend, extra=extra, p=p):
            f2 = _read(fp)
            if not f2:
                return None
            flds = f2.get("fields") or {}
            s2 = flds.get(fname) if isinstance(flds, dict) else None
            if not isinstance(s2, dict):
                return None
            pos, idx = f2.get("positions"), f2.get("indices")
            if _counts(pos, idx)[0] != n:
                return None
            vals2 = _empty_or_array(s2.get("data"), "<f4")
            if vals2 is None or len(vals2) != n:
                return None
            ex = dict(extra)
            if f2.get("face"):
                ex["face"] = f2["face"]
                ex["face_format"] = "uint32_le_per_triangle"
            return _payload(summary, p, s2.get("data") or "", pos, idx, colors="", legend=legend, extra=ex)

        out.append((summary, loader_field))
    return out


# ---- manufacturability overlays (form-dfm-overlay/1) -------------------------------------------------------------

def _dfm_entries(st, p: dict, gk: str | None) -> list:
    if not gk:
        return []
    base = st.dir(p["id"]) / "artifacts" / "dfm"
    if not base.is_dir():
        return []
    try:
        from . import dfm as dfm_mod
        files = sorted(base.glob("overlay-*.json"), key=lambda x: x.stat().st_mtime)
    except Exception:                                       # noqa: BLE001 - no DFM rules: nothing can be keyed here
        return []
    chosen = {}
    for fp in files:
        ov = _read(fp)
        if not ov or ov.get("format") != "form-dfm-overlay/1":
            continue
        if ov.get("geometry_key") != gk or ov.get("rev") != p["head"]:
            continue
        process = str(ov.get("process") or "")
        if not process or not fp.name.startswith("overlay-") or not fp.name.endswith(".json"):
            continue
        stem = fp.name[len("overlay-"):-len(".json")]
        try:
            want = dfm_mod.result_key(gk, process, dfm_mod.options_for(st, p, process, {}))
        except Exception:                                   # noqa: BLE001 - an unkeyable or unknown process is not current
            continue
        if fp.name != f"overlay-{want}.json":
            continue
        res = _read(base / f"{process}-{stem}.json")
        if res is None:
            res = {}
        elif not isinstance(res, dict):
            continue
        else:
            if res.get("geometry_key") not in (None, gk) or res.get("rev") not in (None, p["head"]):
                continue
            if res.get("process") not in (None, process) or res.get("key") not in (None, stem):
                continue
        chosen[f"dfm:{process}"] = (fp, ov, res)
    out = []
    for oid, (fp, ov, res) in sorted(chosen.items()):
        positions, indices = ov.get("positions"), ov.get("indices")
        n, m = _counts(positions, indices)
        if n <= 0 or m <= 0:
            continue
        vals_text = ov.get("values") if isinstance(ov.get("values"), str) else ""
        arr = _empty_or_array(vals_text, "<f4")
        if arr is None or len(arr) != n:
            arr = None
            st_arr = _empty_or_array(ov.get("status"), "u1")
            if st_arr is not None and len(st_arr) == n:
                arr = st_arr.astype("<f4")
                vals_text = _b64(arr)
            else:
                vals_text = ""
        mm = _finite_minmax(arr)
        lo, hi = mm if mm is not None else (0.0, 3.0)
        process = str(ov.get("process"))
        lg_src = ov.get("legend") if isinstance(ov.get("legend"), dict) else {}
        evidence = str(lg_src.get("evidence") or res.get("evidence") or "")
        unit = str(lg_src.get("unit") or {"draft": "°", "overhang": "°", "reach": "× D"}.get(ov.get("map"), ""))
        title = str(lg_src.get("title") or f"Manufacturability · {process}")
        legend = _clean_legend(lg_src, title, unit, evidence)
        extra = {"process": process, "map": ov.get("map"), "verdict": res.get("verdict"),
                 "headline": res.get("headline") or "", "faces": ov.get("faces") or []}
        summary = _summary(oid, "dfm", title, unit, lo, hi, evidence, n, m, **extra)
        summary["legend"], summary["stops"] = legend, legend["stops"]

        def loader_dfm(fp=fp, n=n, summary=summary, legend=legend, extra=extra, p=p, gk=gk):
            ov2 = _read(fp)
            if not ov2 or ov2.get("format") != "form-dfm-overlay/1":
                return None
            if ov2.get("geometry_key") != gk or ov2.get("rev") != p["head"]:
                return None
            pos, idx = ov2.get("positions"), ov2.get("indices")
            if _counts(pos, idx)[0] != n:
                return None
            vtext = ov2.get("values") if isinstance(ov2.get("values"), str) else ""
            arr2 = _empty_or_array(vtext, "<f4")
            if arr2 is None or len(arr2) != n:
                st_arr = _empty_or_array(ov2.get("status"), "u1")
                if st_arr is None or len(st_arr) != n:
                    vtext = ""
                else:
                    vtext = _b64(st_arr.astype("<f4"))
            ex = dict(extra)
            for k in ("status", "face", "markers", "lines"):
                if ov2.get(k):
                    ex[k] = ov2[k]
            if ov2.get("face"):
                ex["face_format"] = "uint32_le_per_triangle"
            for k in ("faces", "map", "process"):
                if k in ov2 and k not in ex:
                    ex[k] = ov2[k]
            if ov2.get("faces") is not None:
                ex["faces"] = ov2.get("faces") or []
            return _payload(summary, p, vtext, pos, idx, colors=ov2.get("colors") or "", legend=legend, extra=ex)

        out.append((summary, loader_dfm))
    return out


# ---- analysis wall-thickness map (form/analysis.py, cached on disk) ----------------------------------------------

def _thickness_entries(st, p: dict, gk: str | None) -> list:
    try:
        from . import analysis
        base = st.dir(p["id"]) / "artifacts" / "analysis"
        if not base.is_dir():
            return []
        key = analysis.map_key(st, p, "thickness")
    except Exception:                                       # noqa: BLE001 - cannot key it here: nothing is current
        return []
    fp = base / f"thickness-{key}.json"
    data = _read(fp)
    if not data:
        return []
    positions, indices = data.get("positions"), data.get("indices")
    n, m = _counts(positions, indices)
    if n <= 0 or m <= 0:
        return []
    vals = _empty_or_array(data.get("values"), "<f4")
    if vals is None or len(vals) != n:
        return []
    mm = _finite_minmax(vals)
    lo, hi = mm if mm is not None else (None, None)
    lg_src = data.get("legend") if isinstance(data.get("legend"), dict) else {}
    evidence = str(lg_src.get("evidence") or data.get("evidence") or "")
    title = str(lg_src.get("title") or data.get("label") or "Wall thickness")
    unit = str(lg_src.get("unit") or "mm")
    legend = _clean_legend(lg_src, title, unit, evidence)
    stats = data.get("stats") if isinstance(data.get("stats"), dict) else {}
    extra = {"map": "thickness", "stats": stats, "markers": data.get("markers") or [],
             "tessellation_mm": data.get("tessellation_mm"), "sample_spacing_mm": data.get("sample_spacing_mm")}
    summary = _summary("thickness", "thickness", title, unit, lo, hi, evidence, n, m,
                       source="analysis", **extra)
    summary["legend"], summary["stops"] = legend, legend["stops"]

    def loader_map(fp=fp, n=n, summary=summary, legend=legend, p=p):
        d2 = _read(fp)
        if not d2:
            return None
        pos, idx = d2.get("positions"), d2.get("indices")
        if _counts(pos, idx)[0] != n:
            return None
        v = _empty_or_array(d2.get("values"), "<f4")
        if v is None or len(v) != n:
            return None
        ex = {k: d2[k] for k in ("map", "stats", "markers", "tessellation_mm", "sample_spacing_mm")
              if k in d2 and d2.get(k) is not None}
        for k in ("classes", "normals"):
            if d2.get(k):
                ex[k] = d2[k]
        return _payload(summary, p, d2.get("values") or "", pos, idx,
                        colors=d2.get("colors") or "", legend=legend, extra=ex)

    return [(summary, loader_map)]


# ---- scan check (form-scan-view/1) -------------------------------------------------------------------------------

def _scan_entries(st, p: dict, gk: str | None) -> list:
    if not gk:
        return []
    base = st.dir(p["id"]) / "artifacts" / "scans"
    last_path = base / "last.json"
    try:
        base_real = base.resolve()
        if not last_path.resolve().is_relative_to(base_real):
            return []
    except OSError:
        return []
    last = _read(last_path)
    if not last:
        return []
    if last.get("rev") != p["head"] or last.get("geometry") != gk:
        return []
    name = str(last.get("view") or "")
    if not name or "/" in name or "\\" in name or name in (".", ".."):
        return []
    fp = base / name
    try:
        if not fp.resolve().is_relative_to(base_real):
            return []
    except OSError:
        return []
    view = _read(fp)
    if not view or (view.get("format") not in (None, "form-scan-view/1")):
        return []
    positions, indices = view.get("positions"), view.get("indices")
    n, m = _counts(positions, indices)
    if n <= 0 or m <= 0:
        return []
    evidence = str(last.get("evidence") or view.get("evidence") or "")
    evclass = _evidence_class(evidence)
    scan_name = (last.get("scan") or {}).get("name") if isinstance(last.get("scan"), dict) else ""
    title = "Scan deviation" + (f" · {scan_name}" if scan_name else "")
    out = []

    dev = _empty_or_array(view.get("deviation"), "<f4")
    if dev is not None and len(dev) == n:
        dmm = _finite_minmax(dev)
        declared = _pair(last.get("range")) or _pair(view.get("range"))
        lo, hi = declared or dmm or (None, None)
        legend = _legend(title, "mm", evidence, _scan_stops(lo, hi),
                         what="Signed deviation of the aligned scan from the design on the scan's own mesh.")
        extra = {"source": "scan", "scan": last.get("scan"), "tolerance_mm": last.get("tolerance_mm"),
                 "stats": last.get("deviation"), "regions": last.get("regions") or [],
                 "uncertainty": last.get("uncertainty"),
                 "deviation_range": list(dmm) if dmm else None,
                 "data_min": dmm[0] if dmm else None, "data_max": dmm[1] if dmm else None}
        summary = _summary("scan:deviation", "scan", title, "mm", lo, hi, evidence, n, m, **extra)
        summary["legend"], summary["stops"] = legend, legend["stops"]

        def loader_dev(fp=fp, n=n, summary=summary, legend=legend, last=last, p=p):
            v2 = _read(fp)
            if not v2:
                return None
            pos, idx = v2.get("positions"), v2.get("indices")
            if _counts(pos, idx)[0] != n:
                return None
            val = _empty_or_array(v2.get("deviation"), "<f4")
            if val is None or len(val) != n:
                return None
            ex = {k: last[k] for k in ("scan", "tolerance_mm", "deviation", "regions", "uncertainty")
                  if last.get(k) is not None}
            ex.update({"source": "scan", "map": "deviation"})
            return _payload(summary, p, v2.get("deviation") or "", pos, idx, colors="", legend=legend, extra=ex)

        out.append((summary, loader_dev))

    th = _empty_or_array(view.get("thickness"), "<f4")
    if th is not None and len(th) == n:
        import numpy as np
        good = th[np.isfinite(th) & (th >= 0)]
        dmm = _finite_minmax(good)
        stats = last.get("thickness") if isinstance(last.get("thickness"), dict) else {}
        declared = None
        if _num(stats.get("min_mm")) is not None or _num(stats.get("max_mm")) is not None:
            smin, smax = _num(stats.get("min_mm")), _num(stats.get("max_mm"))
            if smin is not None and smax is not None:
                declared = (smin, smax)
        lo, hi = declared or dmm or (None, None)
        t_title = "Scan wall thickness"
        t_legend = _legend(t_title, "mm", evidence, _ramp_stops(lo, hi),
                           what="Wall thickness at each scan vertex; a negative value marks a vertex with no opposing wall.")
        extra = {"source": "scan", "scan": last.get("scan"), "map": "thickness",
                 "stats": stats, "missing_value": -1.0,
                 "data_min": dmm[0] if dmm else None, "data_max": dmm[1] if dmm else None}
        summary = _summary("scan:thickness", "thickness", t_title, "mm", lo, hi, evidence, n, m, **extra)
        summary["evidence_class"] = evclass
        summary["legend"], summary["stops"] = t_legend, t_legend["stops"]

        def loader_th(fp=fp, n=n, summary=summary, t_legend=t_legend, last=last, p=p):
            v2 = _read(fp)
            if not v2:
                return None
            pos, idx = v2.get("positions"), v2.get("indices")
            if _counts(pos, idx)[0] != n:
                return None
            val = _empty_or_array(v2.get("thickness"), "<f4")
            if val is None or len(val) != n:
                return None
            ex = {"source": "scan", "map": "thickness", "missing_value": -1.0}
            if last.get("scan") is not None:
                ex["scan"] = last.get("scan")
            if isinstance(last.get("thickness"), dict):
                ex["stats"] = last.get("thickness")
            return _payload(summary, p, v2.get("thickness") or "", pos, idx, colors="", legend=t_legend, extra=ex)

        out.append((summary, loader_th))
    return out


# ---- the registry of what is on disk for the head revision -------------------------------------------------------

def _entries(st, p: dict) -> list:
    try:
        gk = st.keys(p)["geometry"]
    except Exception:                                       # noqa: BLE001
        gk = None
    out = []
    for collect in (_strength_entries, _dfm_entries, _thickness_entries, _scan_entries):
        try:
            out.extend(collect(st, p, gk))
        except Exception:                                   # noqa: BLE001 - one unreadable source never hides the rest
            continue
    seen = {}
    for summary, loader in out:
        oid = summary.get("id")
        if oid and oid not in seen:
            seen[oid] = (summary, loader)
    return list(seen.values())


def listing(st, p: dict) -> dict:
    """Every overlay current for the head revision, without its arrays. Cleanly empty when nothing ran yet."""
    items = _entries(st, p)
    return {"project": p["id"], "revision": int(p["head"]), "overlays": [s for s, _ in items]}


def _resolve(items: list, overlay_id: str) -> str | None:
    ids = [s.get("id") for s, _ in items]
    if overlay_id in ids:
        return overlay_id
    alias = {"scan": "scan:deviation", "scan_deviation": "scan:deviation",
             "wall_thickness": "thickness", "thickness_map": "thickness"}.get(overlay_id)
    if alias and alias in ids:
        return alias
    if overlay_id in ("stress", "strength"):
        cand = [i for i in ids if i and i.startswith("stress:") and ":mode" not in i]
        if len(cand) == 1:
            return cand[0]
    if overlay_id == "dfm":
        cand = [i for i in ids if i and i.startswith("dfm:")]
        if len(cand) == 1:
            return cand[0]
    cand = [i for i in ids if i and i.split(":", 1)[0] == overlay_id]
    if len(cand) == 1:
        return cand[0]
    return None


def get(st, p: dict, overlay_id: str) -> dict | None:
    """The payload of one current overlay, or None when it is absent (or its file disappeared)."""
    if not isinstance(overlay_id, str) or not overlay_id:
        return None
    items = _entries(st, p)
    target = _resolve(items, overlay_id)
    if target is None:
        return None
    for summary, loader in items:
        if summary.get("id") != target:
            continue
        try:
            got = loader()
        except Exception:                                   # noqa: BLE001 - a damaged file is absent, never a 500
            return None
        if not isinstance(got, dict):
            return None
        got["project"] = p["id"]
        got["revision"] = int(p["head"])
        got["id"] = target
        if target != overlay_id:
            got["requested_id"] = overlay_id
        return got
    return None


# Short aliases for callers that prefer these names.
list_overlays = listing
get_overlay = get
payload = get
