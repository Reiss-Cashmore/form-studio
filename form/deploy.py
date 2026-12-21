"""Helpers for packaging/pi/deploy.sh: dependency/port checks and rollback migration guard.

This module must stay importable without OCCT (build123d/OCP).
"""
from __future__ import annotations

import argparse
import importlib.metadata
import importlib.util
import json
import os
import platform
import re
import subprocess
import sys
import tomllib
from pathlib import Path

if __package__:
    from . import capabilities
else:
    _root = str(Path(__file__).resolve().parents[1])
    if _root not in sys.path:
        sys.path.insert(0, _root)
    from form import capabilities


def _parse_lock(lock_path: Path) -> list[tuple[str, str]]:
    """Parse pinned `name==version` entries from requirements.lock."""
    entries: list[tuple[str, str]] = []
    if not lock_path.is_file():
        return entries
    for raw in lock_path.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line or line.startswith("-"):
            continue
        # Strip environment markers (`pkg==1.0 ; python_version >= "3.10"`)
        req = line.split(";", 1)[0].strip()
        if "==" in req:
            name, ver = req.split("==", 1)
            # Strip extras (`pkg[extra]`)
            name = name.split("[", 1)[0].strip()
            entries.append((name, ver.strip()))
    return entries


def check_requirements(repo_dir: Path) -> list[str]:
    """Compare requirements.lock against installed distributions in the current Python."""
    lock_path = repo_dir / "requirements.lock"
    if not lock_path.is_file():
        return []
    issues: list[str] = []
    is_aarch64 = platform.machine().lower() in ("aarch64", "arm64")
    for name, want_ver in _parse_lock(lock_path):
        if is_aarch64 and name.lower() == "lib3mf":
            # setup.sh installs a stand-in module for lib3mf on aarch64 where no wheel exists.
            if importlib.util.find_spec("lib3mf") is None:
                issues.append("lib3mf: missing (setup.sh installs the aarch64 stand-in)")
            continue
        try:
            have_ver = importlib.metadata.version(name)
        except importlib.metadata.PackageNotFoundError:
            issues.append(f"{name}: not installed (lock requires {want_ver})")
            continue
        if have_ver != want_ver:
            issues.append(f"{name}: installed {have_ver}, lock requires {want_ver}")
    return issues


def _port_artifact_name(ext_name: str) -> str:
    if sys.platform == "win32":
        return f"{ext_name}.pyd"
    return f"{ext_name}.abi3.so"


def _crate_ext_name(cargo_toml: Path) -> str | None:
    data = tomllib.loads(cargo_toml.read_text(encoding="utf-8"))
    lib = data.get("lib")
    if isinstance(lib, dict) and isinstance(lib.get("name"), str):
        return lib["name"]
    return None


def check_ports(repo_dir: Path) -> list[str]:
    """Compare .fast/ports/* against built native libraries in .fast/lib."""
    ports_dir = repo_dir / ".fast" / "ports"
    if not ports_dir.is_dir():
        return []
    lib_dir = repo_dir / ".fast" / "lib"
    issues: list[str] = []
    for cargo_toml in sorted(ports_dir.glob("*/Cargo.toml")):
        crate_dir = cargo_toml.parent
        ext = _crate_ext_name(cargo_toml)
        if not ext:
            continue
        art_path = lib_dir / _port_artifact_name(ext)
        if not art_path.is_file():
            issues.append(f"{crate_dir.name}: native port not built ({art_path.name} missing)")
            continue
        art_mtime = art_path.stat().st_mtime
        sources = [cargo_toml]
        cargo_lock = crate_dir / "Cargo.lock"
        if cargo_lock.is_file():
            sources.append(cargo_lock)
        src_dir = crate_dir / "src"
        if src_dir.is_dir():
            sources.extend(src_dir.rglob("*.rs"))
        if any(p.stat().st_mtime > art_mtime for p in sources):
            issues.append(f"{crate_dir.name}: source newer than {art_path.name}")
    return issues


def check_env(repo_dir: Path) -> dict:
    """Check both requirements.lock and .fast/ports."""
    req_issues = check_requirements(repo_dir)
    port_issues = check_ports(repo_dir)
    return {
        "needs_setup": bool(req_issues or port_issues),
        "requirements": req_issues,
        "ports": port_issues,
    }


def _git_show(repo_dir: Path, ref: str, rel_path: str) -> str | None:
    res = subprocess.run(
        ["git", "-C", str(repo_dir), "show", f"{ref}:{rel_path}"],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if res.returncode != 0:
        return None
    return res.stdout


def check_rollback(repo_dir: Path, target_ref: str, data_dir: Path) -> dict:
    """Refuse rollback if applied data migrations in <data>/.form-migrations.json would be crossed."""
    mark_path = data_dir / capabilities.MIGRATION_FILE
    if not mark_path.is_file():
        return {"allowed": True, "why": "no data migration marker found"}
    try:
        done = json.loads(mark_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return {"allowed": False, "why": f"could not read {mark_path}: {exc}"}
    if not isinstance(done, dict) or not done:
        return {"allowed": True, "why": "no applied data migrations recorded"}

    applied: list[tuple[str, str]] = []
    for key, val in done.items():
        if isinstance(val, dict) and val.get("migrated") is True:
            applied.append((key, str(val.get("why") or "migrated")))
        elif val is True:
            applied.append((key, "migrated"))

    if not applied:
        return {"allowed": True, "why": "no applied data migrations recorded"}

    target_caps = _git_show(repo_dir, target_ref, "form/capabilities.py")
    if target_caps is None or capabilities.MIGRATION_FILE not in target_caps:
        reasons = "; ".join(f"{k} ({w})" for k, w in applied)
        return {
            "allowed": False,
            "why": f"target {target_ref} predates data migration(s): {reasons}",
        }

    # Check for any migration key not known to the target's capabilities.py
    unknown = [
        (k, w) for k, w in applied
        if k != "capabilities" and f'"{k}"' not in target_caps and f"'{k}'" not in target_caps
    ]
    if unknown:
        reasons = "; ".join(f"{k} ({w})" for k, w in unknown)
        return {
            "allowed": False,
            "why": f"target {target_ref} does not support data migration(s): {reasons}",
        }

    return {"allowed": True, "why": "target revision supports recorded migrations"}


def redact_tokens(text: str, extra_token: str = "") -> str:
    """Redact bearer tokens, query/fragment tokens, and an explicit token value."""
    if extra_token:
        text = text.replace(extra_token, "[REDACTED]")
    text = re.sub(r"(?i)(Bearer\s+)[A-Za-z0-9._~+/-]+=*", r"\1[REDACTED]", text)
    text = re.sub(r"(?i)([#?&]token=)[^&\s\"']+", r"\1[REDACTED]", text)
    return text


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="form.deploy")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_env = sub.add_parser("check-env")
    p_env.add_argument("--repo", type=Path, required=True)

    p_rb = sub.add_parser("check-rollback")
    p_rb.add_argument("--repo", type=Path, required=True)
    p_rb.add_argument("--ref", required=True)
    p_rb.add_argument("--data", type=Path, required=True)

    sub.add_parser("redact")

    p_status = sub.add_parser("status-json")
    p_status.add_argument("--checkout", required=True)
    p_status.add_argument("--ref", required=True)
    p_status.add_argument("--sha", required=True)
    p_status.add_argument("--unit", required=True)
    p_status.add_argument("--healthz-code", required=True)
    p_status.add_argument("--healthz-body", default="")
    p_status.add_argument("--version", default="unknown")

    args = parser.parse_args(argv)

    if args.cmd == "check-env":
        res = check_env(args.repo)
        for msg in res["requirements"]:
            print(f"setup.sh required (requirements.lock): {msg}")
        for msg in res["ports"]:
            print(f"setup.sh required (.fast/ports): {msg}")
        return 0

    if args.cmd == "check-rollback":
        res = check_rollback(args.repo, args.ref, args.data)
        print(res["why"])
        return 0 if res["allowed"] else 2

    if args.cmd == "redact":
        extra = os.environ.get("FORM_REDACT_TOKEN", "")
        sys.stdout.write(redact_tokens(sys.stdin.read(), extra_token=extra))
        return 0

    if args.cmd == "status-json":
        hz_ok = args.healthz_code == "200"
        hz_obj: dict = {"ok": hz_ok, "http_status": int(args.healthz_code) if args.healthz_code.isdigit() else 0}
        version = args.version
        if args.healthz_body:
            try:
                parsed = json.loads(args.healthz_body)
                if isinstance(parsed, dict):
                    hz_obj.update(parsed)
                    if isinstance(parsed.get("version"), str) and parsed["version"]:
                        version = parsed["version"]
            except ValueError:
                pass
        out = {
            "checkout": args.checkout,
            "ref": args.ref,
            "sha": args.sha,
            "unit": args.unit,
            "healthz": hz_obj,
            "version": version,
        }
        print(json.dumps(out))
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
