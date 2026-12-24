"""Loopback HTTP server: JSON API plus the static studio UI."""
from __future__ import annotations

import base64
import dataclasses
import hmac
import json
import os
import mimetypes
import re
import socket
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, unquote, urlparse

from . import advisor, config
from .cad_bridges import open_output
from .studio import NODES, Studio, StudioError

WEB = Path(__file__).resolve().parent / "web"


# ---- remote mode (docs/plans/ipad/02-engine-remote.md) ---------------------------------------------------------
# The engine answers a network behind a TLS edge (or on it) only when `serve()` was started with [server]
# allow_remote: a bearer token is then required on every /api request, the Host and Origin may name the public
# address and bodies are capped. A paired, authenticated client is the person (the native iPad app's Make mode,
# docs/plans/ipad/12-native-client.md): the approve routes answer it as the desktop app's own screen does, with
# every gate of Studio.approve holding (warnings acknowledged, failures blocking); an unauthenticated asker is 401
# like any other route (AGENTS.md rule 6 is about agents, and no tool approves). The desktop app
# (form/app/main.py) never passes a Remote: its engine is loopback, whatever studio.toml says.
_LOOPBACK_HOSTS = ("127.0.0.1", "localhost", "::1")
_COOKIE = "form_session"
_STARTED = time.time()


@dataclasses.dataclass(frozen=True)
class Remote:
    """What remote mode needs: the token (form/http_api.py's: one per install, <data>/http_api_token), the origin the
    iPad is opened with ("" = any Host that reaches the bind, bring-up only), the body cap, the failure limit."""
    token: str
    public_url: str = ""
    max_body: int = 64 << 20
    failures_per_minute: int = 10

    @property
    def public_host(self) -> str:
        return (urlparse(self.public_url).hostname or "") if self.public_url else ""

    @property
    def secure_cookie(self) -> bool:
        return self.public_url.startswith("https://")

    @property
    def public_origin(self) -> str:
        """scheme://host[:port], for the Origin check: an Origin never has a path."""
        if not self.public_url:
            return ""
        u = urlparse(self.public_url)
        return f"{u.scheme}://{u.netloc}"


def remote_from_config(cfg: dict) -> Remote | None:
    """None unless [server] allow_remote is true: then the token is made on first use (form/http_api.py) beside the
    data folder, so `form serve-api` on the same machine shares it."""
    s = cfg.get("server") or {}
    if not s.get("allow_remote"):
        return None
    from . import http_api
    token = http_api.load_or_create_token(Path(str(cfg["data"]["dir"])))
    mb = float(s.get("max_body_mb") or 64)
    return Remote(token=token, public_url=str(s.get("public_url") or "").rstrip("/"), max_body=int(mb * (1 << 20)))


def pairing_link(remote: Remote) -> str:
    """What the iPad opens once: the token in the fragment, which browsers never send to any server."""
    base = remote.public_url or "http://127.0.0.1"
    return f"{base}/pair#token={remote.token}"


def _host_name(header: str) -> str:
    """The host of a Host header, with or without a port, IPv6 in brackets ("[::1]:4173" -> "::1")."""
    return (urlparse("//" + (header or "")).hostname or "").strip("[]").lower()


_HEADER_CTL = re.compile(r"[\x00-\x1f\x7f]")
# a reference being read and rebuilt (form/recon): its latest progress per project, as the pipeline reports it
# ({stage, text, fraction}); the app reads it while its request runs (GET /recon_progress) and draws it on the mesh
_RECON_PROGRESS: dict = {}
_RECON_LOCK = threading.Lock()


def _recon_say(pid: str):
    def say(d: dict):
        if not isinstance(d, dict):
            return
        with _RECON_LOCK:
            was = _RECON_PROGRESS.get(pid) or {}
            f = d.get("fraction")
            _RECON_PROGRESS[pid] = {"stage": d.get("stage") or was.get("stage") or "", "text": d.get("text") or was.get("text") or "",
                                    "fraction": max(float(was.get("fraction") or 0.0), float(f)) if f is not None else float(was.get("fraction") or 0.0),
                                    "t": time.time()}
    return say


def start_purposes() -> tuple:
    """The purposes a new conversation or design may ask for (form/start.py: print, model, game)."""
    from .start import PURPOSES
    return PURPOSES


def _feature_kinds() -> list:
    """Every feature kind the engine can add by hand (form/modelling.py): picked features and sketch features."""
    from . import modelling
    return list(dict.fromkeys(list(modelling.KINDS) + list(getattr(modelling, "EXTRA_KINDS", ()))))


def _healthz(st, remote) -> dict:
    """GET /healthz: what deploy.sh and the pairing screen read (docs/plans/ipad/02-engine-remote.md §2.3)."""
    from . import shown_version
    out = {"ok": True, "version": shown_version(), "remote": bool(remote), "uptime_s": round(time.time() - _STARTED)}
    try:
        out["kernel"] = st.kernel.status()
    except Exception:  # noqa: BLE001 - a Studio without a kernel pool (a test stand-in)
        pass
    return out


def _attachment(name: str) -> str:
    """A Content-Disposition value for a download: an ASCII fallback name plus the exact name, percent-encoded."""
    name = _HEADER_CTL.sub("", str(name))
    plain = re.sub(r'[^A-Za-z0-9._ -]', "_", name) or "download"
    return f'attachment; filename="{plain}"; filename*=UTF-8\'\'{quote(name, safe="")}'


def _log_error(root, method: str, path: str, exc: BaseException) -> None:
    """An unexpected error, with its traceback, appended to <data>/.logs/engine-errors.log (kept under ~1 MB). The
    packaged app has no console, so this is where a report's details come from. Never raises."""
    try:
        import datetime
        d = Path(root) / ".logs"
        d.mkdir(parents=True, exist_ok=True)
        f = d / "engine-errors.log"
        if f.exists() and f.stat().st_size > 1_000_000:
            f.replace(d / "engine-errors.old.log")
        q = path.split("?", 1)[0]                     # the query can carry text the person typed; it is not needed
        tb = "".join(traceback.format_exception(type(exc), exc, exc.__traceback__))
        with f.open("a", encoding="utf-8") as out:
            out.write(f"--- {datetime.datetime.now().isoformat(timespec='seconds')} {method} {q}\n{tb}\n")
    except Exception:
        pass


def make_handler(st: Studio, remote: Remote | None = None):
    from . import chat as chat_mod
    from .setup import mcp_command
    # remote mode's rate limit: failed authentications per peer (X-Forwarded-For's first address when a TLS edge
    # sets it, else the socket peer), kept for a minute
    auth_failures: dict[str, list[float]] = {}
    auth_lock = threading.Lock()
    if not hasattr(st, "chat"):
        st.chat = chat_mod.Chat(st.cfg, st.root, mcp_command())
        from .conversations import migrate_once           # once per data folder: designs for older conversations
        from .alternatives import settle_once             # then concepts never picked become alternatives (once)
        threading.Thread(target=lambda: (_quiet(lambda: migrate_once(st.root)), _quiet(lambda: settle_once(st.root))),
                         daemon=True,
                         name="form-migrate-conversations").start()
    if getattr(st.chat, "studio", None) is None:      # names the printer in the agent's "Purpose:" line
        try:
            st.chat.studio = st
        except AttributeError:                      # a stand-in chat (tests) that takes no attributes
            pass
    from . import setup_app, updates           # first-run setup and update notices (desktop app)
    if not hasattr(st, "setup_app"):
        st.setup_app = setup_app.Setup(st.cfg, st)

    class Handler(BaseHTTPRequestHandler):
        server_version = "FORM"
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            pass

        # -- plumbing ------------------------------------------------------
        def _send(self, code, body: bytes, ctype="application/json", extra=None):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            if not (extra and "Cache-Control" in extra):
                self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, _HEADER_CTL.sub("", str(v)))     # no CR/LF: a value can never start a new header
            self.end_headers()
            self._status = code
            self.wfile.write(body)

        def _json(self, obj, code=200):
            self._send(code, json.dumps(obj, allow_nan=False, default=str).encode())

        def _read_raw_body(self, cap: int, too_large_msg) -> bytes:
            if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
                self.close_connection = True
                raise StudioError("Chunked request bodies are not supported.", status=411)
            try:
                n = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                self.close_connection = True
                raise StudioError("Malformed Content-Length.", status=400) from None
            if n < 0:
                self.close_connection = True
                raise StudioError("Malformed Content-Length.", status=400)
            if n > cap:
                self.close_connection = True
                raise StudioError(too_large_msg(n) if callable(too_large_msg) else too_large_msg, status=413)
            self._body_consumed = True
            raw = self.rfile.read(n) if n else b""
            if len(raw) < n:
                self.close_connection = True
            return raw

        def _drain_body(self):
            """Consume any unread request body (within cap) before writing an error response,
            or close the keep-alive connection if it cannot be drained safely."""
            if getattr(self, "_body_consumed", False):
                return
            self._body_consumed = True
            if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
                self.close_connection = True
                return
            raw_cl = self.headers.get("Content-Length")
            if not raw_cl:
                return
            try:
                n = int(raw_cl)
            except ValueError:
                self.close_connection = True
                return
            if n <= 0:
                return
            cap = remote.max_body if remote else 300_000_000
            if n > cap:
                self.close_connection = True
                return
            got = self.rfile.read(n)
            if len(got) < n:
                self.close_connection = True

        def _body(self):
            cap = remote.max_body if remote else 300_000_000
            raw = self._read_raw_body(
                cap,
                lambda n: f"Upload too large: {n / (1 << 20):.0f} MB; the limit here is {cap / (1 << 20):.0f} MB.",
            )
            if self.headers.get("Content-Type", "").startswith("application/json"):
                try:
                    return json.loads(raw or b"{}")
                except ValueError:
                    raise StudioError("Malformed request.")
            return raw

        # -- remote mode: who is asking (docs/plans/ipad/02-engine-remote.md §2.2) --------------------------
        def _peer(self) -> str:
            fwd = (self.headers.get("X-Forwarded-For") or "").split(",")[0].strip()
            return fwd or (self.client_address[0] if self.client_address else "?")

        def _bearer(self, cookie_too=True) -> str:
            """The token a request carries: Authorization: Bearer, else the session cookie."""
            h = self.headers.get("Authorization") or ""
            if h[:7].lower() == "bearer ":
                return h[7:].strip()
            if cookie_too:
                for part in (self.headers.get("Cookie") or "").split(";"):
                    k, _, v = part.strip().partition("=")
                    if k == _COOKIE:
                        return v.strip()
            return ""

        def _refuse(self, code, error_code, message, hint="", extra=None):
            self._drain_body()
            error = {"code": error_code, "message": message}
            if hint:
                error["hint"] = hint
            self._send(code, json.dumps({"error": error}).encode(), "application/json", extra)

        def _too_many_failures(self) -> bool:
            now = time.time()
            with auth_lock:
                recent = [t for t in auth_failures.get(self._peer(), []) if now - t < 60]
                auth_failures[self._peer()] = recent
                return len(recent) >= (remote.failures_per_minute if remote else 10)

        def _note_failure(self):
            with auth_lock:
                auth_failures.setdefault(self._peer(), []).append(time.time())

        def _authenticate(self) -> bool:
            """True to go on; False when the request was answered (401, 429). Static files, /healthz and the two
            pairing routes carry no design data and need none."""
            path = urlparse(self.path).path
            if not remote or path == "/healthz" or not path.startswith("/api/") \
                    or path in ("/api/pair", "/api/unpair"):
                return True
            if self._too_many_failures():
                self._refuse(429, "too_many_failures", "Too many failed pairings from this address; try again in a minute.")
                return False
            given = self._bearer()
            if not given or not hmac.compare_digest(given.encode(), remote.token.encode()):
                self._note_failure()
                self._refuse(401, "unauthorized", "A bearer token is required: pair this device first.",
                             "Open the engine's pairing link (form serve --print-token prints it).",
                             extra={"WWW-Authenticate": 'Bearer realm="form"'})
                return False
            return True

        def _check_host_origin(self) -> bool:
            """True to go on. The engine answers loopback always; in remote mode also its own public origin, and
            nothing else: another website must never drive it, and a rebound name must never reach it (as http_api)."""
            host = _host_name(self.headers.get("Host") or "")
            allowed = set(_LOOPBACK_HOSTS)
            if remote and remote.public_host:
                allowed.add(remote.public_host.lower())
            if host not in allowed and not (remote and not remote.public_url):
                if not remote:
                    self._refuse(403, "bad_host", "Form Studio only answers on loopback.")    # today's words
                    return False
                where = remote.public_origin if remote and remote.public_origin else "http://127.0.0.1"
                self._refuse(403, "bad_host", "Form Studio does not answer this address.", f"Open it at {where}")
                return False
            origin = self.headers.get("Origin")
            if origin and origin != "null":
                oname = _host_name(urlparse(origin).netloc)
                ok = oname in _LOOPBACK_HOSTS or (remote and (origin.rstrip("/") == remote.public_origin
                                                                or (not remote.public_url and oname == host)))
                if not ok:
                    # a web page in a browser can reach loopback too; only Form Studio's own pages may call the engine
                    self._refuse(403, "bad_origin", "Form Studio does not answer other websites.")
                    return False
            return True

        def _access(self, t0):
            """Remote mode's one line per request: peer, method, path without its query (queries carry names), status, ms.
            FORM_ACCESS_LOG=0 silences it (tests)."""
            if not remote or os.environ.get("FORM_ACCESS_LOG", "1") == "0":
                return
            print(f"{self._peer()} {self.command} {urlparse(self.path).path} {getattr(self, '_status', '?')} "
                  f"{(time.perf_counter() - t0) * 1000:.0f} ms", file=sys.stderr, flush=True)

        def _guard(self, fn):
            t0 = time.perf_counter()
            self._body_consumed = False
            try:
                if not self._check_host_origin():
                    return
                if not self._authenticate():
                    return
                fn()
                self._access(t0)
            except StudioError as e:
                self._drain_body()
                self._json({"error": e.public()}, e.status)
                self._access(t0)
            except ConnectionError:              # the page went away mid-answer (a broken pipe, a reset; on Windows
                pass                             # also WinError 10053, ConnectionAbortedError): nobody to answer
            except Exception as e:
                self._drain_body()
                traceback.print_exc()
                _log_error(st.root, self.command, self.path, e)
                from . import crash                  # a problem report: the class and Form Studio's own frames only
                crash.record_exception(e, "engine", st.root)
                self._json({"error": {"message": f"Unexpected {type(e).__name__}: {e}",
                                      "hint": "Your project state is unchanged. If this repeats, export the project and report it."}}, 500)

        def do_GET(self):
            self._guard(self._get)

        def do_POST(self):
            self._guard(self._post)

        # -- GET -----------------------------------------------------------
        def _get(self):
            u = urlparse(self.path)
            q = {k: v[0] for k, v in parse_qs(u.query).items()}
            path = u.path
            if path == "/healthz":                         # liveness and version, no token (as form/http_api.py)
                return self._json(_healthz(st, remote))
            if not path.startswith("/api/"):
                return self._static(path)
            if path == "/api/activity":
                return self._json({"events": st.activity_since(float(q.get("since") or 0)), "now": time.time()})
            if path == "/api/probe":                          # probe reports a client posted (form/probe.py)
                from . import probe
                try:
                    return self._json({"reports": probe.list_reports(st.root, str(q.get("name") or "") or None)})
                except probe.ProbeError as e:
                    raise StudioError(str(e), status=e.status) from None
            mpr = re.fullmatch(r"/api/probe/([A-Za-z0-9][A-Za-z0-9_-]{0,39})/([A-Za-z0-9][A-Za-z0-9_.-]{0,119}\.json)",
                               path)
            if mpr:
                from . import probe
                try:
                    f = probe.read(st.root, mpr.group(1), mpr.group(2))
                except probe.ProbeError as e:
                    raise StudioError(str(e), status=e.status) from None
                return self._send(200, f.read_bytes(), "application/json; charset=utf-8")
            md = re.fullmatch(r"/api/drafts/(draft-[0-9a-f]{1,32})", path)
            if md:                                      # the last stage a build made (Studio._draft_sink)
                d = st.draft(md.group(1))
                return self._json(d) if d else self._json({"error": "No such draft."}, 404)
            if path == "/api/chat":
                if q.get("refresh"):                        # agents workstream: look for providers and local servers again
                    from .agents import providers as _prov
                    _prov.forget()
                    from .agents import base as _agent_base     # and each agent app: installed or removed since
                    _agent_base.forget_leftovers()
                    from .agents.claude import Claude as _Claude
                    _Claude._AUTH.clear()
                    from . import userpath as _userpath         # a program installed since: its folder on the PATH
                    try:
                        _userpath.widen_process_path(force=True)
                    except Exception:                          # noqa: BLE001 (looking again never fails on this)
                        pass
                return self._json(st.chat.status())
            if path.startswith("/api/conversations"):       # saved conversations (chat workstream)
                return self._conv_get(path, q)
            mc = re.fullmatch(r"/api/chat/([0-9a-f]{10})", path)
            if mc:
                job = st.chat.jobs.get(mc.group(1))
                if not job:
                    raise StudioError("Unknown chat job.", status=404)
                return self._json(job.public(int(q.get("from") or 0)))
            # -- setup and updates (app setup workstream) --
            if path == "/api/setup":
                return self._json(st.setup_app.report())
            if path == "/api/setup/state":                  # instant: no checks run
                return self._json({"first_run": setup_app.first_run(st.cfg), "fresh": st.setup_app.fresh,
                                   "onboarding": setup_app.onboarding(st.cfg)})
            ms = re.fullmatch(r"/api/setup/job/([0-9a-f]{10})", path)
            if ms:
                return self._json(st.setup_app.job(ms.group(1)).public())
            if path == "/api/updates":
                return self._json(updates.check(st.cfg, force=q.get("force") == "1"))
            # -- installer, sign-in, settings, examples (setup workstream; routes live in form/setup_app.py) --
            owned = setup_app.route_get(st, path, q)
            if owned is not None:
                return self._json(owned)
            if path.startswith("/api/backup"):               # backups and Recently deleted (form/backup.py)
                from . import backup
                got = backup.route_get(st, path, q)
                if got is not None:
                    return self._json(got)
            # -- Home and new design: starters, recipe library, archives, What's New (home workstream; form/home_api.py) --
            from . import home_api
            got = home_api.route_get(st, path, q)
            if isinstance(got, tuple):
                return self._send(200, got[0], got[1], {"Content-Disposition": _attachment(got[2])})
            if got is not None:
                return self._json(got)
            # -- brief templates (presets) --
            if path == "/api/presets":
                from . import presets
                return self._json({"presets": presets.all_presets()})
            if path == "/api/boot":                      # the opening screen's status line; answers at once
                return self._json(st.boot_state())
            if path == "/api/studio":
                return self._json({"env": st.environment(), "projects": st.list(), "chat": chat_mod.status(st.cfg),
                                   "trash": st.trash_count(),             # Recently deleted, counted (Home's link)
                                   "recipes": [r.public() for r in st.recipes.builtins().values()],
                                   # every built-in's title, legacy ones too: older designs still name them
                                   "recipe_titles": {k: r.title for k, r in st.recipes.all_builtins().items()},
                                   "assistant": advisor.cli_status(st.cfg),
                                   # the feature kinds the engine builds by hand: the app's ribbon shows a tool
                                   # only once its kind is listed (form/modelling.py KINDS)
                                   "feature_kinds": _feature_kinds()})
            # -- slicer picker: every slicer FORM knows, installed or not --
            if path == "/api/studio/slicers":
                from . import slicer as slicer_mod
                return self._json({"chosen": st.cfg["slicer"].get("kind", "auto"), "config": str(slicer_mod.config_target(st.cfg)).replace(str(Path.home()), "~"),
                                   "slicers": slicer_mod.detect_all(st.cfg)})
            # -- printers: every printer in every installed slicer, per-design choice (form/printers.py) --
            if path.startswith("/api/printers"):
                from . import printers as printers_mod
                owned = printers_mod.route_get(st, path, q)
                if owned is not None:
                    return self._json(owned)
            if path == "/api/cost/rates":                  # the cost models' rates and your shops (form/costing/rates.py)
                from .costing import rates as cost_rates
                return self._json(cost_rates.listing(st.cfg, q.get("shop") or None))
            if path == "/api/materials":                   # colours and materials (form/materials.py)
                from . import materials
                return self._json(materials.catalogue())
            if path.startswith("/api/materials/"):         # one material's sourced record (form/material_library.py)
                from . import material_library as ml
                try:
                    return self._json(ml.record(unquote(path[len("/api/materials/"):])))
                except KeyError as e:
                    raise StudioError(str(e).strip("'\""), status=404)
            if path == "/api/refine/host":                 # which process runs refinement jobs (form/refine/jobs.py)
                return self._json({"data_dir": str(st.root), "pid": os.getpid()})
            if path == "/api/photos":                      # Blender renders: newest current one per project
                from . import photo
                return self._json({"latest": photo.latest_all(st)})
            m = re.fullmatch(r"/api/projects/([a-z0-9-]+)(/.*)?", path)
            if not m:
                raise StudioError("Not found.", status=404)
            pid, rest = m.group(1), m.group(2) or ""
            if rest == "":
                return self._json(st.state(pid))
            p = st.load(pid)
            from . import modelling_api                    # the feature tree and the rollback view (form/modelling.py)
            got = modelling_api.route_get(st, p, rest, q)
            if got is not None:
                return self._json(got)
            from . import proapi                           # the compare sheet and the tree's PMI (form/proapi.py)
            got = proapi.route_get(st, p, rest, q)
            if got is not None:
                return self._json(got)
            if rest == "/refine":                          # the refinement job and the head's refine changes
                from .refine import jobs as refine_jobs
                return self._json(refine_jobs.status(st, pid))
            if rest == "/stamp":
                last = p["revisions"][-1]
                return self._json({"head": p["head"], "updated": p.get("updated"),
                                   "last": {"n": last["n"], "origin": last.get("origin"), "note": last["note"]}})
            # -- selections, annotations, colours and materials (form/selection.py, form/materials.py) --
            if rest == "/annotations":
                return self._json({"annotations": p.get("annotations") or []})
            if rest == "/colour.3mf":
                from . import materials
                return self._send(200, materials.threemf(st, p), "model/3mf")
            if rest == "/mass":                            # mass properties (form/massprops.py); pose is JSON
                from . import massprops
                pose = json.loads(q["pose"]) if q.get("pose") else None
                r = massprops.compute(st, p, part=q.get("part") or "", pose=pose, frame=q.get("frame") or None,
                                      material=q.get("material") or None)
                return self._json({**r, "headline": massprops.headline(r)})
            # -- analysis on the model (form/analysis.py): maps, orientations --
            if rest == "/analysis":
                from . import analysis
                return self._json(analysis.run_map(st, p, q.get("map") or "thickness", int(q["rev"]) if q.get("rev") else None,
                                                   pull=q.get("pull") or "+z", min_draft=q.get("min_draft") or 1.0))
            if rest == "/analysis_preview.png":             # a hover preview of a map (RowPreview): only what is cached
                from . import analysis
                from . import render as rendering
                n = int(q["rev"]) if q.get("rev") else None
                name, rev = q.get("map") or "thickness", st.rev(p, n)["n"]
                key = analysis.map_key(st, p, name, rev, q.get("pull") or "+z", float(q.get("min_draft") or 1.0))
                src = st.dir(p["id"]) / "artifacts" / "analysis" / f"{name}-{key}.json"
                if not src.exists():                       # never computed by a hover: the row says when it is current
                    raise StudioError("This map is not computed for that revision.", status=404)
                f = src.with_name(f"{name}-{key}-preview2-v{rendering.VERSION}.png")
                if not f.exists():
                    r = {**json.loads(src.read_text(encoding="utf-8")), "rev": rev, "project": p["id"]}
                    # the map's own picture without its legend panel (the row says the number): the part, coloured
                    import io
                    from PIL import Image
                    full = Image.open(io.BytesIO(analysis.render_map_png(r, "", "iso", size=(1100, 760), edges=st.view(p, rev).get("edges"))))
                    buf = io.BytesIO()
                    full.crop((0, 103, 770, 657)).save(buf, "PNG")      # the card's own shape (0.72), no side bars
                    png = buf.getvalue()
                    tmp = f.with_name(f.name + ".tmp")
                    tmp.write_bytes(png)
                    tmp.replace(f)
                return self._send(200, f.read_bytes(), "image/png")
            if rest == "/analysis.png":
                from . import analysis
                r = analysis.run_map(st, p, q.get("map") or "thickness", int(q["rev"]) if q.get("rev") else None,
                                     pull=q.get("pull") or "+z", min_draft=q.get("min_draft") or 1.0)
                return self._send(200, analysis.render_map_png(r, f"{p['name']} - r{r['rev']:02d}", q.get("view") or "iso",
                                                               edges=st.view(p, r["rev"]).get("edges")), "image/png")
            # -- a small still picture of a revision, for the hover previews of lists (RowPreview.qml): the headless
            #    renderer, no overlay, kept on disk per revision, geometry key and renderer version --
            if rest == "/thumb.png":
                from . import render as rendering
                n = int(q["rev"]) if q.get("rev") else None
                style = q.get("style") or "shaded"
                w = max(120, min(1600, int(q.get("w") or 360)))     # an illustration asks for a large one
                if style not in ("shaded", "hatched"):
                    raise StudioError("Unknown style.", "shaded or hatched")
                r = st.rev(p, n)
                d = st.dir(p["id"]) / "artifacts" / "thumbs"
                f = d / f"r{r['n']:02d}-{st.keys(p, r['n'])['geometry'][:12]}-v{rendering.VERSION}-{style}-{w}.png"
                if not f.exists():
                    d.mkdir(parents=True, exist_ok=True)
                    png = rendering.render_png(st.view(p, r["n"]), [], "iso", size=(w, int(w * 0.72)), overlay=False, ss=2, style=style)
                    tmp = f.with_suffix(".tmp")
                    tmp.write_bytes(png)
                    tmp.replace(f)
                return self._send(200, f.read_bytes(), "image/png")
            if rest == "/recon_progress":                  # the reference being read: the pipeline's own stages
                with _RECON_LOCK:
                    return self._json({"progress": _RECON_PROGRESS.get(pid)})
            if rest == "/orient":
                from . import analysis
                return self._json(analysis.orientations(st, p))
            if rest == "/view":
                from . import view_picking
                n = int(q["rev"]) if q.get("rev") else None
                try:
                    pick = view_picking.parse_pick(q.get("pick"))
                except ValueError as e:
                    raise StudioError(str(e), status=400) from None
                return self._json(st.view(p, n, pick=pick))
            plate = int(q["plate"]) if str(q.get("plate") or "").isdigit() else None      # several plates (form/plates.py)
            if rest == "/plates":
                from . import plates
                return self._json(plates.for_project(st, p))
            if rest == "/layers":
                layers = st.layers(p, plate)
                if "n" in q:
                    i = max(0, min(len(layers) - 1, int(q["n"])))
                    return self._json({"index": i, "count": len(layers), **layers[i]})
                return self._json({"count": len(layers), "z": [l["z"] for l in layers],
                                   "types": sorted({pp["t"] for l in layers for pp in l["paths"]})})
            # -- print simulation, cost, plate packing (form/toolpath.py, simulate.py, cost.py, packing.py) --
            if rest == "/toolpath":
                from . import toolpath
                return self._json(toolpath.for_project(st, p, plate).public())
            if rest == "/simulation.png":
                from . import simulate, toolpath
                tp = toolpath.for_project(st, p, plate)
                pr = float(q["progress"]) if q.get("progress") else float(int(q.get("layer") or tp.layers))
                return self._send(200, simulate.png_at(tp, pr, title=f"{p['name']}  r{p['head']:02d}"), "image/png")
            if rest == "/cost":
                from . import cost
                return self._json(cost.project(st, p, int(q.get("copies") or 1)))
            if rest == "/pack":
                from . import packing
                return self._json(packing.project(st, p, int(q.get("copies") or 1),
                                                  float(q["spacing"]) if q.get("spacing") else None))
            if rest == "/diff":
                a, b = int(q["a"]), int(q["b"])
                cand = st.head_summary(p, b)
                return self._json({"a": a, "b": b, "impact": st.impact(p, st.rev(p, b)["values"], cand, base_rev=a),
                                   "note_a": st.rev(p, a)["note"], "note_b": st.rev(p, b)["note"]})
            # -- maker tools: geometric diff, text on faces, assembly instructions (form/geomdiff.py, engrave.py, instructions.py) --
            if rest == "/geomdiff":
                from . import geomdiff
                return self._json(geomdiff.compute(st, p, int(q["a"]), int(q["b"]) if q.get("b") else None))
            if rest == "/text":
                from . import engrave
                return self._json({"marks": engrave.list_marks(st, p)})
            # -- standard features at a face, comparing slicers, turntables (form/feature_helpers.py, slicecompare.py, animate.py) --
            if rest == "/features":
                from . import feature_helpers
                return self._json({"features": feature_helpers.list_features(st, p)})
            if rest == "/features/check":
                from . import feature_helpers
                o = {k: q[k] for k in ("size", "hole", "height", "outer_d", "hole_d", "hole_depth", "length", "thickness",
                                       "width", "lip", "lip_height") if q.get(k) not in (None, "")}
                return self._json(feature_helpers.preview(q.get("kind") or "boss", nozzle=st.slicer_info(p=p).get("nozzle_mm"),
                                                          allow_strain=float(q["allow_strain"]) if q.get("allow_strain") else None, **o))
            # -- standard parts and the parts list (form/catalog.py, form/placement.py, form/bom.py) --
            if rest == "/parts":
                from . import placement
                return self._json({"placements": placement.list_parts(st, p)})
            if rest == "/parts/search":
                from . import catalog
                return self._json({"results": catalog.search(q.get("q") or "")})
            if rest.startswith("/catalogue") or rest.startswith("/service"):   # form/parts_api.py: catalogue, preflight
                from . import parts_api
                got = parts_api.get(st, p, rest, q)
                return self._send(200, got, "image/png") if isinstance(got, bytes) else self._json(got)
            if rest == "/parts/fit":
                from . import placement
                return self._json(placement.fit(st, p))
            if rest == "/bom":
                from . import bom
                return self._json(bom.build(st, p, made=q.get("made") != "0"))
            if rest == "/result":                          # what the window draws of a Bench entry's result (form/resultview.py)
                from . import resultview
                return self._json(resultview.describe(st, p, q.get("id") or "", {k: q[k] for k in ("study", "setup") if q.get(k)}))
            if rest == "/overlays":                        # read-only result overlays for the native client (form/overlays_api.py)
                from . import overlays_api
                return self._json(overlays_api.listing(st, p))
            mo = re.fullmatch(r"/overlays/([A-Za-z0-9_.:%-]+)", rest)
            if mo:
                from . import overlays_api
                got = overlays_api.get(st, p, unquote(mo.group(1)))
                if got is None:
                    raise StudioError("No such overlay for the head revision.",
                                      f"GET /api/projects/{pid}/overlays lists the overlays available now.", status=404)
                return self._json(got)
            if rest == "/bench" or rest.startswith("/bench/"):     # the Bench: every study, route and document (form/studies.py)
                from . import studies
                sid = rest[len("/bench/"):] if rest.startswith("/bench/") else ""
                return self._json(studies.show(st, p, sid) if sid else studies.listing(st, p, q.get("group") or None))
            if rest == "/slicecompare":
                from . import slicecompare
                return self._json(slicecompare.cached(st, p) or {"rows": [], "cached": False})
            if rest == "/lighten":                       # the last "Make it lighter" search for this revision (form/lighten.py)
                from . import lighten
                return self._json(lighten.cached(st, p) or {"candidates": [], "cached": False, "none": True})
            if rest == "/text/check":
                from . import engrave
                return self._json(engrave.printability(q.get("text") or "", float(q.get("height") or 6), float(q.get("depth") or 0.6),
                                                       q.get("sunk") == "1", st.slicer_info(p=p).get("nozzle_mm")))
            if rest.startswith("/job/"):
                job = st.jobs.get(rest[5:])
                if not job:
                    raise StudioError("Unknown job.", status=404)
                return self._json(job)
            if rest == "/archive":                    # the .formstudio bundle: the project, its conversations and its code
                from . import bundle
                import tempfile
                with tempfile.TemporaryDirectory() as td:   # served, not kept beside the designs
                    f = bundle.export_project(st, p["id"], Path(td) / f"{p['id']}{bundle.EXT}",
                                              conversations=q.get("conversations") != "0")
                    data = f.read_bytes()
                return self._send(200, data, "application/zip", {"Content-Disposition": _attachment(f.name)})
            # -- design tools: revision timeline, variants board, share card (form/share.py, form/variants.py) --
            if rest == "/revisions":
                from . import share
                return self._json({"head": p["head"], "revisions": share.revisions(st, p)})
            if rest == "/variants":
                from . import variants
                return self._json(variants.board(st, p))
            mv = re.fullmatch(r"/variants/(@head|[a-z0-9-]+)/view", rest)
            if mv:
                from . import variants
                return self._json(variants.view(st, p, mv.group(1)))
            if rest in ("/share", "/share.png"):
                from . import share
                c = share.card(st, p, picture=q.get("picture") if q.get("picture") in ("photo", "hatched") else "model")
                if rest == "/share":
                    return self._json(c)
                return self._send(200, Path(c["file"]).read_bytes(), "image/png")
            if rest == "/outputs":                         # the head's delivered files in outputs/ (form/outputs.py): AGENTS.md rule 9
                from . import outputs as outputs_mod
                ol = outputs_mod.listing(st, p)
                files = []
                for r in ol["files"]:
                    fp = Path(r["path"])
                    files.append({"file": r["file"], "kind": r["kind"], "bytes": fp.stat().st_size if fp.is_file() else None,
                                  "url": f"/api/projects/{pid}/file/outputs/{r['file']}"})
                return self._json({"folder": ol["folder"], "revision": ol["revision"], "files": files,
                                   **({"history": ol["history"]} if ol.get("history") else {})})
            mo = re.fullmatch(r"/file/outputs/((?:[A-Za-z0-9_.\-]+/)*[A-Za-z0-9_.\-]+)", rest)
            if mo:                                          # a delivered file, by its path under outputs/, whole and by name
                from . import outputs as outputs_mod
                base = outputs_mod.folder(st, pid).resolve()
                f = (base / mo.group(1)).resolve()
                if not f.is_relative_to(base) or not f.is_file():
                    raise StudioError("That file does not exist for this revision.", status=404)
                ctype = mimetypes.guess_type(f.name)[0] or "application/octet-stream"
                extra = {} if ctype.startswith("image/") else {"Content-Disposition": _attachment(f.name)}
                return self._send(200, f.read_bytes(), ctype, extra)
            m2 = re.fullmatch(r"/file/(exports|slice|side|motion|releases|references|share)/([A-Za-z0-9_.\-]+)(?:/([A-Za-z0-9_.\-]+))?", rest)
            if m2:
                node, a, b = m2.groups()
                base = st.dir(pid) / (node if node in ("releases", "references", "share") else f"artifacts/{node}")
                if node in ("exports", "slice") and a == "current":
                    a = st.keys(p)[node]
                f = (base / a / b) if b else (base / a)
                f = f.resolve()
                if not f.is_relative_to(base.resolve()) or not f.is_file():
                    raise StudioError("That file does not exist (it may be stale and regenerated under a new key).", status=404)
                ctype = mimetypes.guess_type(f.name)[0] or "application/octet-stream"
                extra = {} if ctype.startswith("image/") else {"Content-Disposition": _attachment(f.name)}
                return self._send(200, f.read_bytes(), ctype, extra)
            if rest == "/freecad_macro":                         # CAD bridges: FreeCAD macro download
                name, text = st.freecad_macro(p)
                return self._send(200, text.encode("utf-8"), "text/x-python; charset=utf-8",
                                  {"Content-Disposition": _attachment(name)})

            # ---- maker documents (BOM, ASSEMBLY, PRINT_REPORT, MEASUREMENT_PLAN): working files, or a release's as .zip ----
            md = re.fullmatch(r"/docs/([A-Za-z0-9_.\-]+)", rest)
            if md:
                from . import maker_docs
                rel = q.get("release")
                if rel and not re.fullmatch(r"r\d+-[0-9a-f]+", rel):
                    raise StudioError("Unknown release.", status=404)
                if rel and md.group(1) == "files.zip":
                    f = maker_docs.release_files_zip(st, p, rel)
                else:
                    f = maker_docs.release_zip(st, p, rel) if rel else maker_docs.working(st, p, md.group(1))
                ctype = mimetypes.guess_type(f.name)[0] or "application/octet-stream"
                extra = {} if ctype.startswith("image/") else {"Content-Disposition": _attachment(f.name)}
                return self._send(200, f.read_bytes(), ctype, extra)
            m3 = re.fullmatch(r"/release/(r\d+-[0-9a-f]+)", rest)
            if m3:
                return self._json(st.verify_release(p, m3.group(1)))
            # -- Blender renders (form/photo.py) --
            if rest == "/photo":
                from . import photo
                return self._json(photo.state(st, p))
            m4 = re.fullmatch(r"/photo/([0-9a-f]{16}|latest)\.png", rest)
            if m4:
                from . import photo
                return self._send(200, photo.file(st, p, m4.group(1)).read_bytes(), "image/png")
            # -- the game asset (form/game/app.py): state, LODs for the viewport, baked maps, the files as a zip --
            if rest == "/game":
                from .game import app as game_app
                return self._json(game_app.state(st, p))
            mg = re.fullmatch(r"/game/([0-9a-f]{16})(?:/lod/([0-3])|/tex/([a-z_]+)\.png|(\.zip))", rest)
            if mg:
                from .game import app as game_app
                if mg.group(2) is not None:
                    return self._json(game_app.lod(st, mg.group(1), int(mg.group(2))))
                if mg.group(3):
                    return self._send(200, game_app.texture(st, mg.group(1), mg.group(3)), "image/png")
                data, name = game_app.archive(st, mg.group(1))
                return self._send(200, data, "application/zip", {"Content-Disposition": _attachment(name)})
            raise StudioError("Not found.", status=404)

        # -- conversations: saved chats, attachments, the agent/model choice (chat workstream) ----------------
        def _conv(self, fn):
            from .conversations import ConversationError
            try:
                return fn()
            except ConversationError as e:
                raise StudioError(str(e), status=404 if "Unknown conversation" in str(e) else 400)
            except RuntimeError as e:
                raise StudioError(str(e), status=409)

        def _conv_get(self, path, q):
            if path == "/api/conversations":
                proj = q.get("project")
                if q.get("thread"):
                    return self._json({"conversations": st.chat.list(None, q.get("q"), thread=q["thread"]),
                                       "running": len(st.chat.running())})
                if q.get("involving"):                      # every conversation that made or touched this design
                    return self._json({"conversations": st.chat.list(None, q.get("q"), involving=q["involving"]),
                                       "running": len(st.chat.running())})
                return self._json({"conversations": st.chat.list(proj if proj else None, q.get("q")),
                                   "running": len(st.chat.running())})
            mr = re.fullmatch(r"/api/conversations/render/([a-z0-9-]+)/([A-Za-z0-9_.\-]+\.png)", path)
            if mr:                                          # a render the agent looked at, for the inline thumbnail
                base = (st.root / mr.group(1) / "artifacts" / "renders").resolve()
                f = (base / mr.group(2)).resolve()
                if not f.is_relative_to(base) or not f.is_file():
                    raise StudioError("That render is no longer on disk.", status=404)
                return self._send(200, f.read_bytes(), "image/png")
            if path == "/api/conversations/fetches":       # downloads running now, for a progress toast
                from . import start as start_mod
                return self._json({"fetches": start_mod.progress()})
            mp = re.fullmatch(r"/api/conversations/([0-9a-f]{12})/preflight/([A-Za-z0-9_.\-]+)", path)
            if mp:                                          # a mesh attachment's preflight and display proxy
                from . import meshprep
                f = self._conv(lambda: st.chat.store.attachment(mp.group(1), mp.group(2)))
                try:
                    return self._json(meshprep.preflight(f, cache=st.root / ".cache" / "meshprep"))
                except ValueError as e:
                    raise StudioError(f"{mp.group(2)[7:]} could not be read as a mesh: {e}")
            mf = re.fullmatch(r"/api/conversations/([0-9a-f]{12})/file/([A-Za-z0-9_.\-]+)", path)
            if mf:
                f = self._conv(lambda: st.chat.store.attachment(mf.group(1), mf.group(2)))
                return self._send(200, f.read_bytes(), mimetypes.guess_type(f.name)[0] or "application/octet-stream")
            md = re.fullmatch(r"/api/conversations/([0-9a-f]{12})/designs", path)
            if md:                                          # the designs it made or touched, in order, state now
                cid = md.group(1)
                return self._json(self._conv(lambda: {"conversation": cid, "project": st.chat.store.meta(cid).get("project"),
                                                      "designs": st.chat.store.designs(cid)}))
            mi = re.fullmatch(r"/api/conversations/([0-9a-f]{12})/ask/([0-9a-f]{10})/image", path)
            if mi:                                          # the picture of a measurement question (ask_measurement)
                f = self._conv(lambda: st.chat.ask_image(mi.group(1), mi.group(2)))
                return self._send(200, f.read_bytes(), mimetypes.guess_type(f.name)[0] or "image/png")
            m = re.fullmatch(r"/api/conversations/([0-9a-f]{12})", path)
            if m:
                return self._json(self._conv(lambda: st.chat.conversation(m.group(1), int(q.get("from") or 0))))
            raise StudioError("Not found.", status=404)

        def _conv_post(self, path, body):
            from . import chat as chat_mod2
            u = urlparse(self.path)
            q = {k: v[0] for k, v in parse_qs(u.query).items()}
            if path == "/api/chat/defaults":
                try:
                    return self._json(chat_mod2.set_defaults(st.cfg, body.get("agent"), body.get("model"), body.get("effort")))
                except ValueError as e:
                    raise StudioError(str(e))
            if path == "/api/conversations":
                # draft: files, sketches or links attached before the first message; it becomes a conversation (and
                # is listed) when that message is sent, and is cleared if it never is
                d = st.chat.status()["default"]
                return self._json(st.chat.store.create(body.get("project") or None, body.get("agent") or d["agent"],
                                                       body.get("model") or d["model"],
                                                       body.get("effort") if body.get("effort") is not None else d["effort"],
                                                       str(body.get("title") or ""), draft=bool(body.get("draft"))))
            if path == "/api/conversations/send":           # first message of a new conversation
                cid = None
            else:
                m = re.fullmatch(r"/api/conversations/([0-9a-f]{12})/(send|stop|rename|pin|delete|attach|settings|note|answer|fetch|sketch|fork|link|select|retry|resume)", path)
                if not m:
                    raise StudioError("Not found.", status=404)
                cid, verb = m.group(1), m.group(2)
                if verb == "stop":
                    return self._json({"stopped": st.chat.stop(cid)})
                if verb == "retry":                         # one tool call again, with the arguments it had
                    return self._json(self._conv(lambda: st.chat.retry_call(cid, str(body.get("call") or ""))))
                if verb == "resume":                        # Retry: continue the last request from its last step
                    job = self._conv(lambda: st.chat.resume(cid, body.get("agent") or None, body.get("model") or None,
                                                            body.get("effort")))
                    return self._json({"id": job.id, "conversation": job.conversation, "resumed": bool(job.bare),
                                       "meta": st.chat.store.meta(job.conversation)})
                if verb == "rename":
                    return self._json(self._conv(lambda: st.chat.store.rename(cid, str(body.get("title", "")))))
                if verb == "fork":                          # a branch of this conversation, in the same thread
                    at = body.get("at_event")
                    return self._json(self._conv(lambda: st.chat.store.fork(
                        cid, None if at is None else at, body.get("project") or None, str(body.get("reason") or ""))))
                if verb == "link":                          # the conversation follows its design to another project
                    proj = body.get("project") or None
                    if proj:
                        st.load(proj)                       # 404 for a design that does not exist
                    return self._json(self._conv(lambda: st.chat.store.link(cid, proj)))
                if verb == "select":                        # the person chose one of its designs (the ‹ › switcher)
                    from . import alternatives
                    proj = str(body.get("project") or "")
                    st.load(proj)                           # 404 for a design that does not exist
                    return self._json(self._conv(lambda: alternatives.select(st.root, cid, proj)))
                if verb == "pin":
                    return self._json(self._conv(lambda: st.chat.store.pin(cid, bool(body.get("on", True)))))
                if verb == "delete":
                    self._conv(lambda: st.chat.delete(cid))
                    return self._json({"deleted": cid})
                if verb == "answer":                        # the person's answer to ask_user / ask_measurement
                    from . import start as start_mod      # a measurement is committed first (form/start.py)
                    return self._json(self._conv(lambda: start_mod.answer(
                        st, cid, str(body.get("id", "")), str(body.get("text") or ""),
                        [str(c) for c in (body.get("choices") or [])], body.get("measure"))))
                if verb == "fetch":                         # a pasted link: a file or a model's files attached, a page passed on
                    from . import start as start_mod
                    return self._json(start_mod.fetch(st, cid, str(body.get("url") or "")))
                if verb == "sketch":                        # a sketch drawn in Form Studio, as structured geometry
                    from . import sketch as sketch_mod
                    try:
                        sk = sketch_mod.validate(body.get("sketch"))
                        summary = sketch_mod.summarize(sk)
                    except ValueError as e:
                        raise StudioError(f"The sketch could not be read: {e}", "Draw it again, or send the picture instead.")
                    name = re.sub(r"\.sketch\.json$|\.json$", "", str(body.get("name") or "sketch"), flags=re.I) or "sketch"
                    data = json.dumps(sk, ensure_ascii=False).encode("utf-8")
                    rec = self._conv(lambda: st.chat.store.attach(cid, name=name + ".sketch.json", data=data))
                    return self._json({"attachments": [rec], "summary": summary})
                if verb == "note":
                    return self._json(self._conv(lambda: st.chat.note(cid, body.get("by", "agent"), body.get("text", ""))))
                if verb == "settings":
                    keep = {k: str(body[k]) for k in ("agent", "model", "effort") if body.get(k) is not None}
                    if "project" in body:
                        keep["project"] = body["project"] or None
                    return self._json(self._conv(lambda: st.chat.store.update(cid, **keep)))
                if verb == "attach":
                    if isinstance(body, bytes):             # raw upload: ?name=file.png
                        rec = self._conv(lambda: st.chat.store.attach(cid, name=q.get("name") or "file", data=body))
                        return self._json({"attachments": [rec]})
                    paths, names = list(body.get("paths") or []), list(body.get("names") or [])
                    names += [""] * (len(paths) - len(names))
                    recs = self._conv(lambda: [st.chat.store.attach(cid, Path(str(p)), name=str(n) or None)    # by path:
                                               for p, n in zip(paths, names)])                            # never read whole
                    return self._json({"attachments": recs})
            msg = str(body.get("message", "")).strip()[:16000]
            if not msg:
                raise StudioError("Write a message first.")
            purpose = body.get("purpose") or None          # "print" | "model" | "game" (form/start.py), kept on the conversation
            if purpose is not None and purpose not in start_purposes():
                raise StudioError(f"Unknown purpose “{purpose}”.", "Use \"print\", \"model\" or \"game\".")
            attach_ids = list(body.get("attachments") or [])
            from . import start as start_mod              # links pasted in the message: the engine fetches them now
            if start_mod.links_in(msg):
                if cid is None:
                    cid = self._conv(lambda: start_mod.conversation_for(st, body))
                got_ids, link_note = start_mod.fetch_message_links(st, cid, msg)
                attach_ids += [i for i in got_ids if i not in attach_ids]
            else:
                link_note = ""
            job = self._conv(lambda: st.chat.send(msg, cid, body.get("project") or None, body.get("agent") or None,
                                                  body.get("model") or None, body.get("effort"), attach_ids,
                                                  purpose=purpose, note=link_note,
                                                  web=None if body.get("web") is None else bool(body.get("web"))))
            st.activity(job.project, "chat", msg[:200], by="you")
            return self._json({"id": job.id, "conversation": job.conversation, "meta": st.chat.store.meta(job.conversation)})

        def _session_cookie(self, token: str) -> str:
            parts = [f"{_COOKIE}={token}", "Path=/", "HttpOnly", "SameSite=Strict", "Max-Age=31536000"]
            if remote and remote.secure_cookie:
                parts.append("Secure")
            return "; ".join(parts)

        def _pair(self):
            """POST /api/pair with the bearer: the device keeps a session cookie, so a link it taps (a download)
            authenticates itself (docs/plans/ipad/02-engine-remote.md §2.4). The cookie is the token: SameSite=Strict
            and the Origin check are the CSRF story (07-security-privacy.md §2)."""
            if not remote:
                raise StudioError("Pairing is for an engine started with [server] allow_remote.", status=404)
            given = self._bearer(cookie_too=False)
            if not given or not hmac.compare_digest(given.encode(), remote.token.encode()):
                self._note_failure()
                return self._refuse(401, "unauthorized", "This pairing link is not valid for this engine.",
                                    "On the engine: form serve --print-token",
                                    extra={"WWW-Authenticate": 'Bearer realm="form"'})
            from . import shown_version
            self._send(200, json.dumps({"ok": True, "version": shown_version(), "hint": remote.token[:4] + "…",
                                        "public_url": remote.public_url}).encode(),
                       "application/json", {"Set-Cookie": self._session_cookie(remote.token)})

        def _unpair(self):
            self._send(200, b'{"ok": true}', "application/json",
                       {"Set-Cookie": f"{_COOKIE}=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"})

        def _static(self, path):
            rel = {"": "index.html", "/": "index.html", "/pair": "pair.html"}.get(path) or path.lstrip("/")
            f = (WEB / rel).resolve()
            if not f.is_relative_to(WEB.resolve()) or not f.is_file():
                return self._send(404, b"Not found", "text/plain")
            ctype = mimetypes.guess_type(f.name)[0] or "application/octet-stream"
            if f.suffix == ".js":
                ctype = "text/javascript"
            extra = {"Content-Security-Policy": "frame-ancestors 'none'", "X-Frame-Options": "DENY"}
            if f.name == "sw.js" or f.suffix == ".webmanifest":
                extra["Cache-Control"] = "no-cache"       # the service worker is revalidated on every launch (module D)
            elif f.parent.name == "vendor":
                extra["Cache-Control"] = "max-age=3600"   # vendored libraries: an hour, never longer
            self._send(200, f.read_bytes(), ctype + ("; charset=utf-8" if ctype.startswith("text/") else ""), extra)

        # -- POST ----------------------------------------------------------
        def _post(self):
            path = urlparse(self.path).path
            mpr = re.fullmatch(r"/api/probe/([A-Za-z0-9][A-Za-z0-9_-]{0,39})", path)   # a client's probe report (form/probe.py)
            if mpr:
                from . import probe
                raw = self._read_raw_body(probe.MAX_BYTES,
                                          f"A probe report is JSON of at most {probe.MAX_BYTES >> 20} MiB.")
                try:
                    got = probe.save(st.root, mpr.group(1), raw)
                except probe.ProbeError as e:
                    raise StudioError(str(e), status=e.status) from None
                return self._json(got, 201)
            body = self._body()
            if path == "/api/pair":
                return self._pair()
            if path == "/api/unpair":
                return self._unpair()
            if path == "/api/projects":
                p = st.create(body.get("name", ""), body.get("recipe", ""), body.get("brief", ""), body.get("values"),
                              purpose=body.get("purpose"), process=body.get("process"))
                job = st.run(p["id"])
                return self._json({"id": p["id"], "job": job})
            if path == "/api/replace/brief":                # Home › Replace a broken part (form/replace.py): the message only
                from . import replace
                return self._json({"message": replace.brief(str(body.get("name") or ""), str(body.get("what") or ""),
                                                            str(body.get("reference") or "card"), str(body.get("coin") or ""),
                                                            str(body.get("broke") or ""), str(body.get("purpose") or "print")),
                                   "steps": replace.STEPS})
            if path == "/api/cost/rates":                  # Settings › Costs: a shop's rates, currency, exchange rates
                from .costing import rates as cost_rates
                body = body if isinstance(body, dict) else {}
                cost_rates.update_shop(st.cfg, str(body.get("shop") or ""), body.get("label"), body.get("currency"),
                                       body.get("rates"), body.get("fx"), bool(body.get("activate")),
                                       delete=bool(body.get("delete")), part_prices=body.get("part_prices"))
                return self._json(cost_rates.listing(st.cfg, None if body.get("delete") else (body.get("shop") or None)))
            if path == "/api/import":                     # a .formstudio, or an older .formproj (form/bundle.py)
                from . import bundle
                try:
                    got = bundle.import_bytes(st, body if isinstance(body, bytes) else b"")
                except bundle.BundleError as e:
                    raise StudioError(str(e), e.hint, status=e.status) from None
                return self._json({"id": got["id"]})
            if path == "/api/contract/parse":              # what the brief's parser reads in a sentence, as it is typed
                from . import contract
                return self._json(contract.chips(str((body if isinstance(body, dict) else {}).get("text") or "")))
            if path.startswith("/api/conversations") or path == "/api/chat/defaults":   # chat workstream
                return self._conv_post(path, body)
            if path == "/api/chat":
                msg = str(body.get("message", "")).strip()[:8000]
                if not msg:
                    raise StudioError("Write a message first.")
                try:
                    job = st.chat.start(msg, body.get("project") or None, body.get("session") or None)
                except RuntimeError as e:
                    raise StudioError(str(e), status=409)
                st.activity(body.get("project"), "chat", msg[:200], by="you")
                return self._json({"id": job.id})
            mc = re.fullmatch(r"/api/chat/([0-9a-f]{10})/stop", path)
            if mc:
                st.chat.stop(mc.group(1))
                return self._json({"ok": True})
            # -- setup (app setup workstream) --
            if path == "/api/setup/apply":
                job = st.setup_app.apply(body.get("ids"), body.get("shown"))
                return self._json({"job": job.id, **job.public()})
            if path == "/api/setup/seen":
                return self._json(setup_app.mark_seen(st.cfg, str(body.get("how") or "seen")[:20]))
            # -- installer, sign-in, settings, examples (setup workstream; routes live in form/setup_app.py) --
            owned = setup_app.route_post(st, path, body)
            if owned is not None:
                return self._json(owned)
            if path.startswith("/api/backup/"):              # back up now, verify, restore, undelete (form/backup.py)
                from . import backup
                got = backup.route_post(st, path, body)
                if got is not None:
                    return self._json(got)
            # -- Home and new design (home workstream; form/home_api.py) --
            from . import home_api
            got = home_api.route_post(st, path, body, {k: v[0] for k, v in parse_qs(urlparse(self.path).query).items()})
            if got is not None:
                return self._json(got)
            # -- brief templates: save a filled-in brief, get the chat prompt that carries it --
            if path == "/api/metrics/forget":              # Settings: forget the timings learned here (form/metrics.py)
                from . import metrics
                n = len(metrics.rows(st.root))
                metrics.forget(st.root)
                st.activity(None, "settings", f"The local timings were cleared ({n} rows).", by="you")
                return self._json({"rows": n})
            if path == "/api/refine/ledger/reset":         # Settings: forget what refinement learned here
                from .refine import jobs as refine_jobs
                res = refine_jobs.reset_ledger()
                st.activity(None, "refine", f"Refinement's local record was reset ({res['rows']} rows).", by="you")
                return self._json(res)
            if path == "/api/briefs":
                from . import presets
                try:
                    return self._json(presets.start_brief(st.root, str(body.get("preset", "")), body.get("answers") or {},
                                                          bool(body.get("measured"))))
                except ValueError as e:
                    raise StudioError(str(e), "Fill in the required fields; numbers use the unit shown.")
            if path == "/api/studio/refresh":
                st.slicer_info(refresh=True)
                return self._json({"env": st.environment()})
            # -- slicer picker: change only [slicer].kind in studio.toml (backed up first) --
            if path == "/api/studio/slicer":
                from . import slicer as slicer_mod
                try:
                    done = slicer_mod.set_kind(st.cfg, str(body.get("kind", "")))
                except slicer_mod.SlicerBlocked as e:
                    raise StudioError(str(e), "Known kinds: auto, " + ", ".join(slicer_mod.SLICERS) + ".")
                except OSError as e:
                    raise StudioError(f"Could not write studio.toml: {e}", "Check that the file and its folder are writable.")
                st.slicer_info(refresh=True)
                from . import printers as printers_mod
                printers_mod.clear_cache()
                st.activity(None, "slicer", f"Slicer set to {done['kind']} in {Path(done['path']).name}.", by="you")
                return self._json({**done, "env": st.environment()})
            # -- printers: choose the printer of a design, or the default (form/printers.py) --
            if path.startswith("/api/printers"):
                from . import printers as printers_mod
                owned = printers_mod.route_post(st, path, body)
                if owned is not None:
                    return self._json(owned)
            from . import modelling_api                    # sketches drawn by hand, before a project exists
            got = modelling_api.route_global_post(st, path, body)
            if got is not None:
                return self._json(got)
            m = re.fullmatch(r"/api/projects/([a-z0-9-]+)/([a-z_]+)", path)
            if not m:
                raise StudioError("Not found.", status=404)
            pid, action = m.groups()
            # -- project housekeeping: rename, duplicate, delete (app shell). Before the load below, so a project
            #    whose state file is unreadable can still be moved to the trash. --
            if action in ("rename", "duplicate", "delete"):
                body = body if isinstance(body, dict) else {}
                if action == "rename":
                    row = st.rename_project(pid, body.get("name"))
                    st.activity(pid, "project", f"Renamed to “{row['name']}”.", by="you")
                    return self._json(row)
                if action == "duplicate":
                    row = st.duplicate_project(pid, body.get("name"))
                    st.activity(row["id"], "project", f"Copied from {pid} as “{row['name']}”.", by="you")
                    return self._json(row)
                res = st.delete_project(pid)
                st.activity(None, "project", f"Moved {pid} to the trash folder.", by="you")
                return self._json(res)
            p = st.load(pid)
            from . import modelling_api                    # the feature tree and picked features (form/modelling.py)
            got = modelling_api.route_post(st, p, action, body)
            if got is not None:
                return self._json(got)
            recipe = st.recipe(p)
            auto = lambda proj: st.run(pid) if proj.get("auto_run", True) else None
            # -- the game asset (form/game/app.py): build, validate or export; reads the project, never changes it --
            # -- design refinement (form/refine): propose and apply (the Refine button), undo, off, on; start (an MCP
            # server hands an automatic job here, when the person turned automatic refinement on) --
            if action == "refine":
                from .refine import engine as refine_engine, jobs as refine_jobs
                body = body if isinstance(body, dict) else {}
                what = body.get("action") or "status"
                if what in ("propose", "rerun"):          # in the background: the window follows refine.json
                    jid = refine_jobs.propose_start(st, pid, body.get("style") or None)
                    st.activity(pid, "refine", "Proposing refinements", by="you")
                    return self._json({**refine_jobs.status(st, pid), "job": jid})
                if what == "apply":
                    refine_jobs.cancel(pid)
                    names = body.get("names") or []
                    out = refine_engine.apply_proposals(st, pid, names if isinstance(names, list) else [names],
                                                        body.get("expect_head"), "user")
                    st.activity(pid, "commit", f"r{out['head']:02d}: {out['note']}", by="you")
                    return self._json({**refine_jobs.status(st, pid), "head": out["head"], "applied": out["applied"]})
                if what == "start":
                    jid = refine_jobs.start(st, pid, body.get("refine"))
                    return self._json({**refine_jobs.status(st, pid), "job": jid})
                if what == "undo":
                    refine_jobs.cancel(pid)
                    q = refine_engine.undo(st, pid, body.get("feature") or None, body.get("expect_head"))
                    st.activity(pid, "commit", f"r{q['head']:02d}: undid refinement"
                                + (f" ({body['feature']})" if body.get("feature") else ""), by="you")
                    return self._json({**refine_jobs.status(st, pid), "head": q["head"]})
                if what in ("off", "on"):
                    refine_jobs.set_project(st, pid, "off" if what == "off" else "on")
                    return self._json(refine_jobs.status(st, pid))
                return self._json(refine_jobs.status(st, pid))
            if action == "game":
                from .game import app as game_app
                res = game_app.build(st, pid, body if isinstance(body, dict) else {})
                st.activity(pid, "export", f"Game asset ({res['preset']['label']}): "
                            + ("every check passed" if res["validation"]["ok"] else
                               f"{len(res['validation']['failed'])} check(s) failed"), by="you")
                return self._json(res)
            # -- the competing reconstructions of an imported mesh, side by side (form/recon/compare.py) --
            if action == "reconstruct_compare":
                from .recon import compare as recon_compare
                file = str(body.get("file") or "")
                if file not in {r["file"] for r in st.references(p)}:
                    raise StudioError(f"There is no reference part “{file}” in this project.", "Import the mesh first.")
                try:
                    out = recon_compare.compare(st, st.dir(pid) / "references" / file, float(body.get("tolerance") or 0.02),
                                                body.get("routes") or None, float(body.get("budget_s") or 120.0),
                                                force=bool(body.get("force")))
                except recon_compare.CompareError as e:
                    raise StudioError(str(e)) from None
                st.activity(pid, "reconstruct", f"Compared {len(out['candidates'])} reconstructions of {file}"
                            + (f"; best: {out['best']}" if out.get("best") else ""), by="engine")
                return self._json(out)
            # -- "Make editable": an imported mesh reconstructed as a new design (form/recon) --
            if action == "reconstruct":
                kw = {k: body[k] for k in ("name",) if body.get(k)}
                if body.get("tolerance") is not None:
                    kw["tolerance"] = float(body["tolerance"])
                if body.get("layer") is not None:
                    kw["layer"] = int(body["layer"])
                files = [str(f) for f in body.get("files") or [] if f]
                if len(files) >= 2:                     # the parts of one product: one design, one part per mesh
                    from . import multipart
                    known = {r["file"] for r in st.references(p)}
                    bad = [f for f in files if f not in known]
                    if bad:
                        raise StudioError(f"There is no reference part {', '.join(bad)} in this project.",
                                          "Import the meshes first (Brief > Import part).")
                    try:
                        out = multipart.reconstruct_parts(st, [st.dir(pid) / "references" / f for f in files],
                                                          units=str(body.get("units") or "mm"), **kw)
                    finally:
                        with _RECON_LOCK:
                            _RECON_PROGRESS.pop(pid, None)
                    what = f"{len(out['parts'])} meshes"
                else:
                    # in the app the mesh is on screen at the size its numbers give in millimetres: no units question
                    with _RECON_LOCK:
                        _RECON_PROGRESS[pid] = {"stage": "read", "text": "Reading the mesh", "fraction": 0.0, "t": time.time()}
                    try:
                        out = st.reconstruct_reference(p, str(body.get("file") or (files[0] if files else "")),
                                                       units=str(body.get("units") or "mm"), on_progress=_recon_say(pid), **kw)
                    finally:
                        with _RECON_LOCK:
                            _RECON_PROGRESS.pop(pid, None)
                    what = str(body.get("file") or files[0])
                # it comes from this design: same family, and the conversations about this design list it
                st.adopt(out["project"], pid, "reconstruct")
                from .conversations import Conversations
                store = Conversations(st.root)
                last = store.latest(pid)
                if last:
                    store.record(last["id"], out["project"], "made", tool="reconstruct", front=False)
                st.activity(out["project"], "design", f"Made {what} editable as “{out['name']}”.", by="you")
                return self._json(out)
            # -- "Rebuild as editable CAD": the message that starts the agent remodel (form/remodel) --
            if action == "rebuild_brief":
                from .remodel import project as remodel
                return self._json(remodel.rebuild_brief(st, p, body.get("files") or None))
            # -- measuring (form/analysis.py) --
            if action == "probe":
                from . import analysis
                return self._json(analysis.probe(st, p, body.get("at"), body.get("rev")))
            if action == "measure":
                from . import analysis
                return self._json(analysis.measure(st, p, body.get("from"), body.get("to"), body.get("rev"),
                                                   body.get("from_on"), body.get("to_on")))
            # -- colours and materials (form/materials.py): a material changes the checks' notes, so they re-run --
            if action == "appearance":
                from . import materials
                had = materials.fingerprint(p)
                out = materials.set_appearance(st, pid, str(body.get("part") or ""), body.get("color", "keep"),
                                               body.get("material", "keep"), by="you")
                if materials.fingerprint(st.load(pid)) != had:
                    auto(st.load(pid))
                return self._json(out)
            # -- drag a face, change the parameter behind it (form/dragface.py) --
            if action == "drag_face":
                from . import dragface
                return self._json(dragface.find(st, p, body.get("at"), body.get("normal"),
                                                int(body["rev"]) if body.get("rev") is not None else None,
                                                body.get("values") if isinstance(body.get("values"), dict) else None))
            if action == "drag_handles":
                from . import dragface
                return self._json(dragface.handles(st, p, str(body.get("feature") or ""),
                                                   body.get("values") if isinstance(body.get("values"), dict) else None))
            # -- the stage's tools that write the design (form/stagetools.py): the gizmo, a dimension typed on the model --
            if action == "place":
                from . import stagetools
                rot = body.get("rotate") if isinstance(body.get("rotate"), dict) else None
                if body.get("joint") is not None:          # dragged along its joint: the pose becomes its rest
                    out = stagetools.place_joint(st, p, str(body.get("part") or ""), float(body.get("joint")),
                                                 int(body["expect_head"]) if body.get("expect_head") is not None else None,
                                                 str(body.get("label") or ""))
                    out["job"] = auto(out.pop("project"))
                    return self._json(out)
                out = stagetools.place(st, p, str(body.get("part") or ""), body.get("move"), rot,
                                       body.get("scale", 1), body.get("about"),
                                       int(body["expect_head"]) if body.get("expect_head") is not None else None,
                                       body.get("attached") if isinstance(body.get("attached"), list) else None,
                                       str(body.get("label") or ""))
                out["job"] = auto(out.pop("project"))
                return self._json(out)
            if action == "dim_edit":
                from . import stagetools
                return self._json(stagetools.dim_edit(st, p, int(body.get("axis", 0)), body.get("target"),
                                                      float(body["mm"]) if body.get("mm") is not None else None,
                                                      body.get("values") if isinstance(body.get("values"), dict) else None))
            # -- selections and annotations (form/selection.py) --
            if action in ("select", "annotate", "annotation", "annotation_delete", "annotation_analyze"):
                from . import selection
                rv = int(body["rev"]) if body.get("rev") is not None else None
                if action == "select":
                    return self._json(selection.analyze(st, p, body.get("items"), rv))
                if action == "annotate":
                    return self._json(selection.add(st, pid, body.get("items"), body.get("name", ""), body.get("note", ""), rv, by="you"))
                if action == "annotation":
                    return self._json(selection.update(st, pid, str(body.get("id", "")), body.get("name"), body.get("note")))
                if action == "annotation_delete":
                    return self._json(selection.delete(st, pid, str(body.get("id", ""))))
                return self._json(selection.reanalyze(st, pid, str(body.get("id", "")), rv))
            if action in ("text", "text_remove"):
                from . import engrave
                eh = int(body["expect_head"]) if body.get("expect_head") is not None else None
                if action == "text_remove":
                    out = engrave.remove(st, p, str(body.get("id", "")), eh)
                else:
                    out = engrave.add(st, p, body.get("text", ""), body.get("at"), body.get("normal"), float(body.get("height") or 6),
                                      float(body.get("depth") or 0.6), bool(body.get("sunk")), body.get("up"), eh)
                st.activity(pid, "design", f"Text on a face: r{out['head']:02d}.", by="you")
                out["job"] = auto(st.load(pid))
                return self._json(out)
            if action in ("feature", "feature_remove"):
                from . import feature_helpers
                eh = int(body["expect_head"]) if body.get("expect_head") is not None else None
                if action == "feature_remove":
                    out = feature_helpers.remove(st, p, str(body.get("id", "")), eh)
                else:
                    o = {k: v for k, v in (body.get("options") or {}).items()}
                    out = feature_helpers.add(st, p, body.get("kind", ""), body.get("at"), body.get("normal"), eh, "you", **o)
                st.activity(pid, "design", f"Standard feature: r{out['head']:02d}.", by="you")
                out["job"] = auto(st.load(pid))
                return self._json(out)
            if action in ("part_place", "part_remove"):
                from . import placement
                eh = int(body["expect_head"]) if body.get("expect_head") is not None else None
                if action == "part_remove":
                    out = placement.remove(st, p, str(body.get("id", "")), eh)
                else:
                    out = placement.place(st, p, body.get("spec") or {}, body.get("at"), body.get("normal"),
                                          float(body["depth"]) if body.get("depth") else None, int(body.get("qty") or 1),
                                          body.get("cut", True) is not False, body.get("snap", True) is not False, None, eh)
                st.activity(pid, "design", f"Standard part: r{out['head']:02d}.", by="you")
                out["job"] = auto(st.load(pid))
                return self._json(out)
            if action in ("service_specs", "vendor_attach"):            # form/parts_api.py
                from . import parts_api
                return self._json(parts_api.post(st, p, action, body))
            if action in ("supplier_add", "supplier_remove"):
                from . import bom
                if action == "supplier_remove":
                    return self._json(bom.remove_supplier(st, p, str(body.get("designation", "")), str(body.get("supplier", "")),
                                                          str(body.get("part_number", ""))))
                return self._json(bom.add_supplier(st, p, str(body.get("designation", "")), str(body.get("supplier", "")),
                                                   str(body.get("part_number", "")), str(body.get("url", "")),
                                                   str(body.get("note", "")), by="person"))
            if action == "lighten":
                from . import lighten
                return self._json(lighten.search(st, p, builds=int(body.get("builds") or 4)))
            if action == "lighten_apply":
                from . import lighten
                eh = int(body["expect_head"]) if body.get("expect_head") is not None else None
                out = lighten.apply_values(st, p, body.get("changes"), body.get("settings"), eh, "you")
                st.activity(pid, "design", "Lighter: " + (f"r{out['head']:02d}" if body.get("changes") else "print settings") + ".", by="you")
                out["job"] = auto(st.load(pid))
                return self._json(out)
            if action == "slicer_open":                    # Open in <Slicer>: chosen settings, sliced, opened (form/slicer_open.py)
                from . import slicer_open
                out = slicer_open.run(st, p, body.get("printer") or None, open_app=body.get("open", True) is not False)
                st.activity(pid, "look", f"Opened in {out['slicer']} with settings chosen for this part.", by="you")
                return self._json(out)
            if action == "study":                          # run one Bench entry; the app tracks its job (form/studies.py)
                from . import studies
                out = studies.start(st, pid, str(body.get("id") or ""), force=bool(body.get("force")), open=bool(body.get("open")))
                if out.get("job") and isinstance(out["job"], str):
                    st.activity(pid, "study", f"Bench: {studies.get(body['id']).label}.", by="you")
                return self._json(out)
            if action == "job_cancel":                     # stop a running job of this design (a Bench run, a solver)
                jid = str(body.get("job") or "")
                job = st.jobs.get(jid)
                if not job or job.get("project") != pid:
                    raise StudioError("Unknown job.", status=404)
                return self._json({"job": jid, "cancelling": st.cancel_job(jid) if job.get("state") == "running" else False})
            if action in ("strength_define", "strength_remove"):   # the strength setup in the window (StrengthSetup.qml)
                from .fea import study as fea_study
                if action == "strength_remove":
                    out = fea_study.remove(st, p, str(body.get("id") or ""))
                    st.activity(pid, "study", "Strength study removed.", by="you")
                    return self._json(out)
                d = fea_study.define(st, p, body.get("definition") or {}, by="you", sid=body.get("id") or None)
                st.activity(pid, "study", f"Strength study defined: {d['name']}.", by="you")
                return self._json({"study": d})
            if action == "slicecompare":
                from . import slicecompare
                return self._json(slicecompare.compare(st, p, limit=int(body.get("limit") or slicecompare.LIMIT),
                                                       ids=body.get("printers") or None))
            if action == "turntable":
                from . import animate
                return self._json(animate.export(st, p, body.get("fmt") or "webp", int(body.get("frames") or 36),
                                                 float(body.get("elevation") if body.get("elevation") is not None else 24)))
            if action == "instructions":
                from . import instructions
                from . import outputs              # the PDF in the design's outputs folder, as from the chat
                return self._json(outputs.deliver_result(st, p["id"], "assembly_instructions", instructions.build(
                    st, p, int(body["rev"]) if body.get("rev") is not None else None,
                    style="hatched" if body.get("style") == "hatched" else "shaded")))
            if action in ("drawing", "drawing_spec", "drawing_set", "drawing_pmi", "drawing_check"):
                from . import drawing as dr
                rev = int(body["rev"]) if body.get("rev") is not None else None
                try:
                    if action == "drawing_spec":
                        return self._json(dr.set_spec(st, p["id"], body.get("spec") or {}, bool(body.get("replace"))))
                    if action == "drawing_set":            # dragging or typing a dimension edits its parameter
                        out = dr.set_dimension(st, p, str(body["dimension"]), float(body["value"]),
                                               body.get("expect_head"), rev)
                        return self._json({**out, "commit": {"head": out["commit"]["head"]}, "job": auto(out["commit"])})
                    from . import outputs          # the files in the design's outputs folder, as from the chat
                    if action == "drawing_pmi":
                        return self._json(outputs.deliver_result(st, p["id"], "pmi", dr.export_pmi(st, p, rev),
                                                                 rev=st.rev(p, rev)["n"]))
                    if action == "drawing_check":
                        from .drawing import check
                        return self._json(check.run(st, p, str(body["source"]), body.get("rows"), rev))
                    kind = str(body.get("kind") or "part")
                    if kind in ("assembly", "assembly_only"):    # the same call as the drawing tool's
                        return self._json(outputs.deliver_result(st, p["id"], "drawing_assembly", dict(dr.build_assembly(
                            st, p, rev, sheet=body.get("sheet"), projection=body.get("projection"),
                            parts=kind == "assembly"))))
                    if kind != "part":
                        raise dr.DrawingError("kind must be part, assembly or assembly_only")
                    return self._json(outputs.deliver_result(st, p["id"], "drawing", dict(dr.build(
                        st, p, rev, sheet=body.get("sheet"), projection=body.get("projection"),
                        prove=body.get("prove", True) is not False))))
                except dr.DrawingError as e:
                    raise StudioError(str(e), e.hint)
            if action == "fix_preview":                    # a manufacturability fix built and checked, not saved: its ghost
                from . import resultview
                return self._json(resultview.fix_preview(st, p, str(body.get("process") or ""), str(body.get("fix") or ""), body.get("options")))
            if action == "fix_apply":
                from .dfm import fixes
                out = fixes.apply_fix(st, p, str(body.get("process") or ""), str(body.get("fix") or "") or None,
                                      body.get("options") or None, expect_head=body.get("expect_head"))
                out.pop("pictures", None)
                return self._json({**out, "job": auto(st.load(p["id"])) if out.get("applied") else None})
            if action == "preview":
                return self._json(st.preview(p, body.get("values", {})))
            if action == "commit":
                expect_head = body.get("expect_head")
                if expect_head is not None and (isinstance(expect_head, bool) or not isinstance(expect_head, int)):
                    raise StudioError("expect_head must be an integer revision number.",
                                      "Read the project again and pass its head as expect_head.")
                p = st.commit(p, body.get("values", {}), body.get("note", ""), body.get("origin", "user"),
                              body.get("provenance"), expect_head=expect_head)
                return self._json({"head": p["head"], "job": auto(p)})
            if action == "checkout":
                p = st.checkout(p, int(body["rev"]))
                return self._json({"head": p["head"], "job": auto(p)})
            if action == "cost":                           # prices and printer power: kept in <data dir>/cost.json
                from . import cost
                try:
                    cost.save_prefs(st.cfg, body if isinstance(body, dict) else {})
                except ValueError as e:
                    raise StudioError(str(e))
                return self._json(cost.project(st, p, int(body.get("copies") or 1)))
            if action == "settings":
                p = st.settings(p, body)
                return self._json({"job": auto(p)})
            if action == "orient_pick":                    # an orientation of the front, picked in the card: the print setup
                from .printphys import orient
                out = orient.pick(st, p, str(body.get("orientation") or ""))
                return self._json({**out, "job": auto(st.load(p["id"]))})
            if action == "part":                           # per-part orientation, material, colour (form/plates.py, materials.py)
                st.set_part(pid, str(body.get("part") or ""), **{k: body.get(k) for k in ("orientation", "material", "color")})
                return self._json({"job": auto(st.load(pid))})
            if action == "run":
                nodes = [n for n in body.get("nodes", []) if n in NODES] or None
                return self._json({"job": st.run(pid, nodes, bool(body.get("force")))})
            if action == "intent":
                values = st.rev(p)["values"]
                text, feature = str(body.get("text", ""))[:2000], body.get("feature") or None
                tier = body.get("tier", "rule")
                if tier == "rule":
                    prop = advisor.parse_intent(recipe, values, text, feature)
                    if prop is None:
                        return self._json({"proposal": None, "assistant": advisor.cli_status(st.cfg),
                                           "message": "I could not read that as a single parameter change."})
                else:
                    state = st.state(pid)
                    ctx = {"brief": p["brief"]["text"],
                           "derived": recipe.derived(values),
                           "checks": [{k: c[k] for k in ("label", "status", "value", "detail")} for c in (state["checks"] or {}).get("checks", [])],
                           "fit": {k: state["fit"][k] for k in ("yield", "expected_gap", "window", "recommended_clearance")} if state["fit"] else None,
                           "printer": st.profile()}
                    try:
                        prop = advisor.consult(st.cfg, recipe, values, ctx, text, feature, "specialist" if tier == "specialist" else "default")
                    except RuntimeError as e:
                        raise StudioError(str(e), "Nothing was changed. You can still edit parameters directly.", status=502)
                    with st.lock(pid):
                        p = st.load(pid)
                        st.decide(p, "consult", f"Asked {prop['requested_model']}: “{text[:160]}” → {prop['summary'][:200]}",
                                  model=prop["resolved_models"], cost_usd=prop["cost_usd"], tier=prop["tier"])
                        st.save(p)
                if prop["changes"]:
                    try:
                        pv = st.preview(p, {c["key"]: c["to"] for c in prop["changes"]})
                        prop["impact"], prop["buildable"] = pv["impact"], True
                    except StudioError as e:
                        prop["buildable"], prop["build_error"] = False, e.public()
                return self._json({"proposal": prop})
            if action == "alternatives":
                try:
                    return self._json(advisor.alternatives(st, p, body.get("axes", []), body.get("weights", {})))
                except (ValueError, KeyError) as e:
                    raise StudioError(str(e))
            if action == "evidence":
                try:
                    rec = st.add_evidence(p, body)
                except ValueError as e:
                    raise StudioError(str(e))
                return self._json({"evidence": rec, "job": auto(st.load(pid))})
            if action == "calibration_remove":
                st.calibration.remove(str(body.get("id")))
                return self._json({"job": auto(p)})
            if action == "render_photo":                   # Blender render, in the background (form/photo.py)
                from . import photo
                return self._json(photo.start(st, pid, body if isinstance(body, dict) else {}))
            if action == "test_piece":
                return self._json(st.side_slice(p, "test_piece"))
            if action == "approve":
                return self._json(st.approve(p, body.get("acknowledged", []), str(body.get("note", ""))[:500],
                                             override_failures=body.get("override_failures") or None))
            if action == "reference":
                m2 = re.fullmatch(r"data:image/(png|jpeg|webp);base64,(.+)", body.get("data", ""), re.S)
                if not m2:
                    raise StudioError("Only PNG, JPEG or WebP images can be attached.")
                raw = base64.b64decode(m2.group(2))
                if len(raw) > 25_000_000:
                    raise StudioError("Image is larger than 25 MB.")
                d = st.dir(pid) / "references"
                d.mkdir(exist_ok=True)
                name = f"ref_{int(time.time())}.{ 'jpg' if m2.group(1) == 'jpeg' else m2.group(1)}"
                (d / name).write_bytes(raw)
                with st.lock(pid):
                    p = st.load(pid)
                    p["brief"]["references"].append({"file": name, "ts": time.time(), "scale_mm_per_px": None, "measurements": []})
                    st.save(p)
                return self._json({"file": name})
            # -- CAD bridges: import a reference part, open a file in another program ------------------
            if action == "import_part":
                q = {k: v[0] for k, v in parse_qs(urlparse(self.path).query).items()}
                if isinstance(body, bytes):
                    rec = st.import_reference(p, Path(q.get("name", "part.step")), q.get("name"), data=body)
                else:
                    rec = st.import_reference(p, Path(str(body.get("path", ""))).expanduser(), body.get("name"))
                return self._json({"reference": rec})
            if action == "open":
                return self._json(open_output(st, pid, str(body.get("what", "step")), str(body.get("app", ""))))
            # -- design tools: variants and the history animation --
            if action in ("variant_save", "variant_delete", "variant_promote"):
                from . import variants
                if action == "variant_save":
                    rev = body.get("rev")
                    return self._json({"variant": variants.save(st, p, str(body.get("name", "")), body.get("values") or None,
                                                                 int(rev) if rev else None, str(body.get("note", "")),
                                                                 str(body.get("by") or "you")[:40], str(body.get("source") or "")[:20])})
                if action == "variant_delete":
                    return self._json(variants.delete(st, p, str(body.get("id", ""))))
                res = variants.promote(st, p, str(body.get("id", "")))
                return self._json({**res, "job": auto(st.load(pid))})
            if action == "history_export":
                from . import share
                fmt = "webp" if body.get("format") == "webp" else "gif"
                out = st.dir(pid) / "share" / f"{pid}_history.{fmt}"
                info = share.history(st, p, out)
                return self._json({**info, "name": out.name})
            if action == "reference_update":
                with st.lock(pid):
                    p = st.load(pid)
                    for ref in p["brief"]["references"]:
                        if ref["file"] == body.get("file"):
                            ref["scale_mm_per_px"] = body.get("scale_mm_per_px")
                            ref["scale_note"] = str(body.get("scale_note", ""))[:200]
                            ref["measurements"] = body.get("measurements", [])[:40]
                    st.save(p)
                return self._json({"ok": True})
            raise StudioError("Not found.", status=404)

    return Handler


class EngineServer(ThreadingHTTPServer):
    """The engine's HTTP server. socketserver's default listen backlog is 5: the app opens one connection per request,
    and a screen that asks for several things at once (Settings: the config, the software list, the agents, the keys,
    next to the activity and job polls) overflowed it, so macOS reset the extra connections and the app reported
    "The Form Studio engine is not answering." while the engine was fine."""
    request_queue_size = 128
    daemon_threads = True

    def handle_error(self, request, client_address):
        """A page that went away is not an error. Inside a request _guard says nothing for it; before one, while
        socketserver reads the request line, the drop reached here and printed a traceback (on Windows
        ConnectionAbortedError, WinError 10053, whenever the app closed a connection it no longer needed). Dropped
        connections and their timeouts pass quietly; anything else is reported as before."""
        if dropped(sys.exc_info()[1]):
            return
        super().handle_error(request, client_address)


def dropped(e) -> bool:
    """The other end closed or reset the connection, or it timed out: nobody is left to answer."""
    return isinstance(e, (ConnectionError, TimeoutError, socket.timeout))


def _is_form(url: str, data_dir: str) -> bool:
    import urllib.request
    try:
        with urllib.request.urlopen(url + "/api/studio", timeout=2) as r:
            return json.loads(r.read()).get("env", {}).get("data_dir") == data_dir
    except Exception:
        return False


def start_bench(st: Studio, tries: int = 10) -> dict:
    """Serve the bench from a background thread (used by the MCP server).

    If a FORM bench for the same data folder is already listening on the
    configured port, reuse it: both processes share the project files, and
    project locks make concurrent edits safe.
    """
    host, port = st.cfg["server"]["host"], int(st.cfg["server"]["port"])
    if host not in ("127.0.0.1", "localhost", "::1"):
        return {"url": None, "error": "Form Studio binds to loopback only."}
    for p in range(port, port + tries):
        url = f"http://{host}:{p}"
        try:
            httpd = EngineServer((host, p), make_handler(st))      # the MCP server's bench is loopback: never remote
        except OSError:
            if _is_form(url, str(st.root)):
                return {"url": url, "shared": True}
            continue
        httpd.daemon_threads = True
        threading.Thread(target=httpd.serve_forever, daemon=True, name="form-bench").start()
        return {"url": url, "shared": False, "httpd": httpd}
    return {"url": None, "error": f"No free port in {port}-{port + tries - 1}."}


def _quiet(fn):
    try:
        fn()
    except Exception:
        pass   # a failed warm-up is reported on the first real kernel call


def _open(url, cfg):
    import os
    import webbrowser
    if cfg.get("bench", {}).get("auto_open", True) and not os.environ.get("FORM_NO_BROWSER"):
        threading.Timer(0.6, lambda: webbrowser.open(url)).start()


def serve(cfg=None):
    cfg = cfg or config.load()
    from .capabilities import migrate_safely
    migrate_safely(cfg)                                  # once: people who already print keep printing
    st = Studio(cfg)
    remote = remote_from_config(cfg)                      # [server] allow_remote: docs/plans/ipad/02-engine-remote.md
    host, port = cfg["server"]["host"], int(cfg["server"]["port"])
    if host not in ("127.0.0.1", "localhost", "::1") and not remote:
        raise SystemExit("Form Studio binds to loopback only. Set [server].host to 127.0.0.1, or [server] "
                         "allow_remote = true to answer a network.")
    httpd = None
    for p_try in range(port, port + 10):                 # a busy port is not a reason to fail
        try:
            httpd = EngineServer((host, p_try), make_handler(st, remote))
            port = p_try
            break
        except OSError:
            if _is_form(f"http://{host}:{p_try}", str(st.root)):
                print(f"Form Studio is already running for this project folder → http://{host}:{p_try}", flush=True)
                _open(f"http://{host}:{p_try}", cfg)
                return 0
    if httpd is None:
        raise SystemExit(f"No free port between {cfg['server']['port']} and {port + 9}.")
    httpd.daemon_threads = True
    # warm the kernel only once this process owns a port; an early "already running" exit must not leave it mid-call
    def _warm():
        _quiet(st.kernel_id)
        from . import speed
        _quiet(lambda: speed.measure(st))
        line = speed.start_line(st.root)
        if line:
            print(f"Kernel ready: {line}", flush=True)

    threading.Thread(target=_warm, daemon=True).start()
    from . import backup
    backup.start_scheduler(st)                         # [backup] enabled: on its schedule while this runs
    from . import shown_version
    print(f"Form Studio {shown_version()} → http://{host}:{port}   (data: {cfg['data']['dir']})", flush=True)
    if remote:
        from . import http_api
        print(f"Remote mode on: public {remote.public_url or 'any address that reaches this bind'}; "
              f"token file {http_api.token_path(Path(str(cfg['data']['dir'])))}", flush=True)
        if not remote.public_url:
            print("Note: no [server] public_url, so any Host is answered: fine behind a TLS edge on loopback, not on 0.0.0.0.",
                  flush=True)
        if not remote.secure_cookie:
            print("Note: public_url is not https: the session cookie goes without Secure.", flush=True)
        print("Pair a device with: form serve --print-token", flush=True)
    _open(f"http://{host}:{port}", cfg)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        st.stop_jobs()                # running jobs end as cancelled, not as a kernel crash
        st.kernel.shutdown()          # the process ends: no worker is started again (form/worker.py)
