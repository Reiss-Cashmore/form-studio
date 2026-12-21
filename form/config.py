"""Studio configuration.

Where the config file is looked for, first match wins:
  1. $FORM_CONFIG (a studio.toml; a folder means the studio.toml in it)
  2. studio.toml in a source checkout (next to the `form` package)
  3. ~/.config/form-studio/studio.toml

Relative paths in the file resolve against the file's own folder. Without any
file, projects live in $FORM_DATA or ~/FORM.
"""
from __future__ import annotations

import os
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
USER_CONFIG = Path("~/.config/form-studio/studio.toml").expanduser()


def user_config() -> Path:
    """The person's own studio.toml (~/.config/form-studio/studio.toml); inside the stand-in home when the run is
    isolated (form/isolation.py), so a test or harness never picks up the settings of the computer it runs on."""
    from .isolation import host_home
    return host_home() / ".config" / "form-studio" / "studio.toml"

if sys.platform == "darwin":
    _BAMBU_APP = "/Applications/BambuStudio.app/Contents/MacOS/BambuStudio"
    _BAMBU_CONF = "~/Library/Application Support/BambuStudio"
elif sys.platform.startswith("linux"):
    _BAMBU_APP = "bambu-studio"
    _BAMBU_CONF = "~/.config/BambuStudio"
else:
    _BAMBU_APP = r"C:\Program Files\Bambu Studio\bambu-studio.exe"
    _BAMBU_CONF = "~/AppData/Roaming/BambuStudio"

DEFAULTS = {
    # capabilities: what Form Studio is set up for (form/capabilities.py), chosen in the launcher and in Settings ›
    # Set up for. Unset: parametric CAD, mechanical parts and mesh to CAD. 3D printing ("print") is opt-in.
    "general": {"new_designs": "model"},  # a new design is a 3D model unless said (form/purpose.py default)
    # allow_remote (docs/plans/ipad/02-engine-remote.md): true, and the engine answers a network: every /api request
    # carries the bearer token (form/http_api.py's, <data>/http_api_token) or the session cookie, Host and Origin may
    # name public_url ("" = any, bring-up only), bodies are capped at max_body_mb, and no route approves a release.
    "server": {"host": "127.0.0.1", "port": 4173, "allow_remote": False, "public_url": "", "max_body_mb": 64},
    "data": {"dir": "~/FORM"},
    # slicer/machine/process/filament: the default printer (form/printers.py); empty = the slicer's own selection.
    "printer": {"name": "Bambu Lab A1 mini", "envelope_mm": [180, 180, 180], "plate_margin_mm": 2.0,
                "slicer": "", "machine": "", "process": "", "filament": "",
                "plate_spacing_mm": 6.0},             # gap between parts when a design is laid out on plates (form/plates.py)
    "slicer": {
        # "auto" uses the first installed of Bambu Studio, OrcaSlicer, PrusaSlicer (form/adapters AUTO_ORDER).
        # app/config_dir/machine/process/filament here are Bambu Studio's; other slicers read [slicer.orca],
        # [slicer.prusa], … (see form/adapters/orca.py and prusa.py).
        "kind": "auto",
        "enabled": True,                    # false: Design only for every design (no slicing; form/studio.py slice_mode)
        "app": _BAMBU_APP,
        "config_dir": _BAMBU_CONF,
        "machine": "auto", "process": "auto", "filament": "auto",
        "timeout_s": 600,
    },
    # Apps that `open_in` may hand files to. Values are application names (macOS)
    # or commands (Linux/Windows). Empty means the system default for the file type.
    "apps": {"slicer": "BambuStudio", "cad": "", "viewer": ""},
    # Other CAD tools (optional). Empty = look in the usual places. OpenSCAD builds `language="openscad"` designs;
    # FreeCADCmd, when found, re-imports each exported STEP as an extra check. KiCad's kicad-cli runs board checks
    # and makes board fab files for a design made around a circuit board (form/board). kicad_symbols and
    # kicad_footprints: KiCad's library folders, when they are not where its installer puts them. freerouting: the
    # path of your own Freerouting (.jar or launcher), a separate GPL program used only when [use] freerouting is on.
    "cad": {"openscad": "", "freecad": "", "kicad_cli": "", "kicad_symbols": "", "kicad_footprints": "",
            "freerouting": "", "timeout_s": 120},
    # Chat runs the agent you choose with Form Studio's tools: an agent CLI headless on your account, or a model
    # provider's API (key in Settings › Agents), or a local model server. agent / model / effort are what a new
    # conversation starts with (the app's model picker writes them here); agent "" = the first one available.
    # model: an alias or id that agent accepts, or "default" (the agent chooses for your account). Unset (""): the
    # agent's best (Claude Code: "opus", the newest Opus your account offers; Claude Code's own default is Sonnet on
    # some plans), else "default". effort: "" = the agent's own. cli: Claude Code's command.
    "chat": {"enabled": True, "cli": "claude", "model": "", "web": True, "budget_usd_per_message": 3.0, "ask_timeout_s": 900,
             # how long an agent may stay silent (no text, no tool call, no output at all) before chat stops it as
             # stuck; activity resets it and long thinking earns more (form/chat.py quiet_allowance); 0 = never
             "quiet_limit_s": 1200,
             "agent": "", "effort": "", "auto_effort": True,
             # Claude Code: "auto" lets it defer Form Studio's tools behind its ToolSearch tool; "false" loads every
             # tool up front
             "tool_search": "auto",
             # which tools an agent is offered up front (form/mcp_toolsets.py): "" = the agent's own ("all" for
             # Claude Code, "core" for the others, which load packs with load_tools); "all", "core" or
             # "core,strength,...". <agent>_toolset (codex_toolset, ...) sets it for one agent.
             "toolset": ""},
    # Optional: Blender, run headless for illustrative renders (render_photo). Empty app = look in the usual places.
    "blender": {"app": "", "timeout_s": 180, "samples": 128},
    # Assembly checks (interference, fits, joint sweeps): seconds of work before they stop and report what they reached.
    "assembly": {"budget_s": 45},
    # Mesh to CAD. cadfit: also try CADFit's IoU search as a candidate (form/recon/cadfit; CC BY-NC 4.0 code included
    # with its author's permission, needs `pip install form-studio[cadfit]`). Off by default.
    # learned: also ask CAD-Recode (form/recon/learned, CC BY-NC 4.0 weights) when it is installed. On by default.
    # Both are the "Use in Form Studio" switches of Settings › Modules (form/use.py).
    "recon": {"cadfit": False, "learned": True},
    # "Use in Form Studio" for the other optional engines and apps (form/use.py): false = installed but never called.
    "use": {"coacd": True, "mujoco": True, "corpus": True, "library": False, "blender": True, "freecad": True, "openscad": True, "kicad": True,
            "freerouting": False, "bambu": True, "orca": True, "prusa": True, "superslicer": True, "qidi": True, "elegoo": True,
            "snapmaker": True},
    # "Use my own copy" (form/modules/apps.py, Settings › Modules): true runs the person's own installation of that
    # program instead of the tested copy Form Studio installed in its folder. Off: the tested copy, when installed.
    "own": {"blender": False, "freecad": False, "openscad": False, "kicad": False, "freerouting": False, "bambu": False,
            "orca": False, "prusa": False, "superslicer": False, "qidi": False, "elegoo": False, "snapmaker": False},
    # Design refinement (form/refine): named, reversible refine features (fillet tiers, an edge break, a knurl, ribs;
    # cage ops for game assets) are proposals an agent or the person picks (refine_design action="propose", then
    # "apply"; the Refine button in the workspace). enabled: automatic refinement, a background revision after every
    # build that nobody picked. Off by default (since 1.1.0; a file that never set it reads as off, a file that set
    # it keeps its value). On, it runs under strict rules: features without a role stay frozen, no parts or paint
    # are added, and the brief's requirements must still pass. game: the same for game assets (Beta).
    "refine": {"enabled": False, "game": False},
    # Standard parts (form/catalog.py, form/bom.py). catalogue: an optional supplier catalogue service, off by
    # default; before each search it says what is sent and to whom. catalogue_provider: its id (none ships yet).
    "parts": {"catalogue": False, "catalogue_provider": ""},
    # Backups of every design and conversation (form/backup.py): to a folder you choose (outside the project folder),
    # and optionally pushed to a Git repository you created, with your own Git credentials. every: hourly | daily |
    # weekly; keep: how many backup files stay in the folder; built: include STEP, STL, renders and slices (they are
    # made again from the revisions; the Git copy never has them). Off until a destination is chosen and enabled.
    "backup": {"enabled": False, "every": "daily", "folder": "", "keep": 10, "conversations": True, "built": True,
               "git_remote": "", "git_branch": "main"},
    # Open the bench in your browser when an agent starts working (MCP server).
    "bench": {"auto_open": True},
    # Look for a newer FORM release on GitHub at most once a day (public release metadata only; nothing is
    # downloaded or installed). Off: check = false, or set FORM_NO_UPDATE_CHECK=1. live: Form Studio Live, the daily
    # signed guidance and known-error fixes (form/live; off with live = false, FORM_NO_LIVE=1, or with check = false). There is one release line, the
    # releases on main; channel stays "stable" for older files and readers (an old "preview" or "dev" reads as stable).
    "updates": {"check": True, "channel": "stable", "live": True},
    "network": {"proxy": "", "no_proxy": "", "ca_file": ""},
    "kernel": {"workers": "auto"},
    # Usage statistics (form/telemetry.py, docs/PRIVACY.md): off until you say yes. share: send a daily summary of the
    # local timings and failures (never geometry, text, paths or names). asked: the version that asked, so the card shows
    # once. endpoint: the statistics service; the placeholder means nothing is sent. tuning: use the signed community
    # tuning pack beside what this computer learned (form/tuning.py). FORM_NO_TELEMETRY=1 / FORM_NO_TUNING=1 turn them off.
    # count: the anonymous daily count (form/ping.py: version, OS, processor family, started cleanly; no id), on by default.
    "stats": {"share": False, "asked": "", "endpoint": "https://form-telemetry.form-studio-bot.workers.dev", "tuning": True,
              "count": True, "kinds": ""},
    "setup": {"printer_brand": ""},
    # Optional in-app model consultation through a local `claude` CLI. Off by
    # default: when FORM is used over MCP, the calling agent is the intelligence.
    "models": {
        "cli": "",
        "default": "opus",
        "specialist": "",
        "specialist_budget_usd": 0.5,
        "timeout_s": 120,
    },
}


def env_config() -> Path | None:
    """The studio.toml $FORM_CONFIG names, or None when it is not set. A folder names the studio.toml inside it, so
    FORM_CONFIG=<folder> works the same as FORM_CONFIG=<folder>/studio.toml instead of failing on open()."""
    raw = os.environ.get("FORM_CONFIG")
    if not raw:
        return None
    p = Path(raw).expanduser()
    # a folder named studio.toml is a config path that is a folder by mistake: kept, so load() reports it
    return p / "studio.toml" if p.is_dir() and p.name.lower() != "studio.toml" else p


def _find_config() -> Path | None:
    env = env_config()
    if env is not None:
        return env
    for cand in (ROOT / "studio.toml", user_config()):
        if cand.exists():
            return cand
    return None


def read_file(path: Path) -> tuple[dict, str | None]:
    """(the settings in studio.toml, None) or ({}, what is wrong). A file Form Studio cannot read never stops it: it
    starts on the defaults, leaves the file as it is, and says which line (setup_status, form_overview, Settings).
    A byte order mark (Notepad's "UTF-8 with BOM", PowerShell 5's Set-Content -Encoding UTF8) is read past."""
    try:
        raw = Path(path).read_bytes()
    except OSError as e:
        if isinstance(e, IsADirectoryError) or Path(path).is_dir():     # Windows says "Permission denied" for a folder
            return {}, f"{path} is a folder, not a settings file; Form Studio started on its defaults."
        return {}, f"{path} could not be read ({e.strerror or e}); Form Studio started on its defaults."
    try:
        text = raw.decode("utf-8-sig")
        data = tomllib.loads(text)
    except UnicodeDecodeError:
        return {}, (f"{path} is not UTF-8 text; Form Studio started on its defaults. Save it as UTF-8, or remove it "
                    "to start again.")
    except tomllib.TOMLDecodeError as e:
        import re as _re
        m = _re.search(r"line (\d+)", str(e))
        where = f"line {m.group(1)}" if m else "a line"
        return {}, (f"studio.toml {where} could not be read ({e}); Form Studio started on its defaults and left the "
                    f"file as it is. Fix that line (text values go in quotes: kind = \"auto\"), or remove {path}.")
    return data, None


def load() -> dict:
    cfg = {k: dict(v) for k, v in DEFAULTS.items()}
    path = _find_config()
    base = Path.home()
    problem = None
    if path and path.exists():
        user, problem = read_file(path)
        for section, values in user.items():
            if section in cfg and isinstance(values, dict):
                cfg[section].update(values)
        base = path.parent
    cfg["updates"]["channel"] = "stable"          # one release line: an old "preview" or "dev" reads as stable
    cfg["_path"] = str(path) if path else "(defaults; no studio.toml found)"
    if problem:
        cfg["_error"] = problem
    raw = os.environ.get("FORM_DATA", cfg["data"]["dir"])
    if raw == DEFAULTS["data"]["dir"]:                  # ~/FORM: inside the stand-in home when isolated (form/isolation.py)
        from .isolation import expand
        d = Path(expand(raw))
    else:
        d = Path(raw).expanduser()
    cfg["data"]["dir"] = str(d if d.is_absolute() else (base / d).resolve())
    return cfg
