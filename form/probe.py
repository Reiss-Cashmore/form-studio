"""Probe reports from a client (docs/plans/ipad/12-native-client.md, the probe build).

The native iPad app is built by Xcode Cloud only: nobody who writes it can run it. A probe build therefore carries
many independent experiments in one app, and the app posts what it measured back to the engine, where the agent
reads it. One report is one JSON document under ``<data>/probes/<name>/``: ``POST /api/probe/<name>`` writes one,
``GET /api/probe`` lists them, ``GET /api/probe/<name>/<file>`` returns one. The folder holds what a device sent
and nothing else; it is never keyed (it is not an artifact), never sent anywhere, and pruned to the newest
``KEEP`` reports per name so a device that reports on every launch cannot fill the data folder.

A report names itself: ``name`` is the app's word for the experiment set (letters, digits, dash, underscore, at most
40), the file name carries the UTC time, a short id and the device's own label. The body is JSON of at most
``MAX_BYTES``; anything else is refused, so the folder only ever holds documents a person can read.
"""
from __future__ import annotations

import json
import re
import secrets
import time
from pathlib import Path

NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,39}")
FILE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,119}")
MAX_BYTES = 4 << 20          # one report: text, numbers, small samples; never a mesh
KEEP = 50                    # reports kept per name


class ProbeError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


def _dir(root: Path, name: str) -> Path:
    return root / "probes" / name


def _sanitise_device(device: object) -> str:
    """Sanitise a device label into the file-name alphabet without dropping model identifiers."""
    if not isinstance(device, str):
        return "device"
    cleaned = re.sub(r"[^A-Za-z0-9_.-]+", "-", device).strip("-.")
    return cleaned[:60] or "device"


def _received_at(path: Path) -> float:
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(doc, dict) and isinstance(doc.get("received_at"), (int, float)):
            return float(doc["received_at"])
    except (OSError, ValueError):
        pass
    try:
        return path.stat().st_mtime
    except OSError:
        return 0.0


def save(root: Path, name: str, body: bytes, device: str = "") -> dict:
    """One report as sent. The JSON is parsed once here so a malformed document is refused, not stored; the parsed
    document gets ``received_at`` and ``from`` beside what the device wrote (preserving all fields), and the file
    is written whole (``.tmp`` then rename), never appended to a report that exists."""
    if not NAME.fullmatch(name or ""):
        raise ProbeError("A probe report is named with letters, digits, dash or underscore (at most 40 characters).")
    if not body:
        raise ProbeError("A probe report is a JSON document.", status=400)
    if len(body) > MAX_BYTES:
        raise ProbeError(f"A probe report is JSON of at most {MAX_BYTES >> 20} MiB.", status=413)
    try:
        doc = json.loads(body.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        raise ProbeError("A probe report is a JSON document.") from None
    if not isinstance(doc, dict):
        raise ProbeError("A probe report is a JSON object.")
    raw_device = device if device else doc.get("device", "")
    label = _sanitise_device(raw_device)
    now = time.time()
    doc = {**doc, "received_at": now, "from": label, "name": name}
    d = _dir(root, name)
    d.mkdir(parents=True, exist_ok=True)
    ts = time.strftime("%Y%m%dT%H%M%S", time.gmtime(now))
    ms = f"{int((now % 1) * 1000):03d}"
    uid = secrets.token_hex(3)
    f = d / f"{ts}-{ms}-{uid}-{label}.json"
    tmp = d / f".{f.name}.{uid}.tmp"
    tmp.write_text(json.dumps(doc, indent=1, ensure_ascii=False), encoding="utf-8")
    tmp.replace(f)
    prune(root, name)
    return {"ok": True, "file": str(f.relative_to(root)), "received_at": doc["received_at"]}


def prune(root: Path, name: str) -> int:
    """Keep the newest KEEP reports (by received_at) under a name; returns how many were removed."""
    if not NAME.fullmatch(name or ""):
        raise ProbeError("A probe report is named with letters, digits, dash or underscore (at most 40 characters).")
    d = _dir(root, name)
    if not d.is_dir():
        return 0
    files = sorted((p for p in d.glob("*.json") if p.is_file()), key=lambda p: (_received_at(p), p.name))
    gone = 0
    for p in files[:-KEEP] if len(files) > KEEP else []:
        p.unlink(missing_ok=True)
        gone += 1
    return gone


def list_reports(root: Path, name: str | None = None) -> list[dict]:
    """Every report, newest first: name, file, received_at, from, device, app, and the summary lines the device
    wrote (``results``: a list of objects with ``id``, ``status`` and the rest of its numbers)."""
    out: list[dict] = []
    base = (root / "probes").resolve()
    if name is not None:
        if not NAME.fullmatch(name):
            raise ProbeError("A probe report is named with letters, digits, dash or underscore (at most 40 characters).")
        target = _dir(root, name).resolve()
        if not target.is_relative_to(base):
            raise ProbeError("A probe report is named with letters, digits, dash or underscore (at most 40 characters).")
        dirs = [target]
    else:
        dirs = sorted(base.glob("*")) if base.is_dir() else []
    for d in dirs:
        if not d.is_dir() or not d.resolve().is_relative_to(base):
            continue
        for f in d.glob("*.json"):
            if not f.is_file() or not f.resolve().is_relative_to(base):
                continue
            try:
                doc = json.loads(f.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if not isinstance(doc, dict):
                continue
            results = [r for r in doc.get("results") or [] if isinstance(r, dict)]
            out.append({"name": doc.get("name") or d.name, "file": str(f.relative_to(root.resolve())),
                        "received_at": doc.get("received_at"), "from": doc.get("from"),
                        "device": doc.get("device"), "app": doc.get("app"),
                        "summary": {"pass": sum(1 for r in results if r.get("status") == "pass"),
                                    "fail": sum(1 for r in results if r.get("status") == "fail"),
                                    "skipped": sum(1 for r in results if r.get("status") == "skipped"),
                                    "total": len(results)}})
    out.sort(key=lambda r: r.get("received_at") or 0, reverse=True)
    return out


def read(root: Path, name: str, file: str) -> Path:
    """The path of one report, confined to its folder."""
    if not NAME.fullmatch(name or "") or not FILE.fullmatch(file or "") or not file.endswith(".json"):
        raise ProbeError("No such probe report.", status=404)
    d = _dir(root, name).resolve()
    f = (d / file).resolve()
    if not f.is_relative_to(d) or not f.is_file():
        raise ProbeError("No such probe report.", status=404)
    return f
