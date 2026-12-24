"""The studio: project state, the artifact graph, and the pipeline that fills it.

An artifact is *current* only if it exists under the key computed from the
head revision's inputs. Nothing is ever flagged stale by hand: change an input
and the expected key changes, so the old output simply stops matching.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import threading
import time
import uuid
import zipfile
from pathlib import Path

from . import __version__, checks as checks_mod, config_edit, fit as fit_mod, slicer
from . import cad_bridges
from . import use as use_mod
from .recipes import RecipeBook, RecipeError, SCAD_PREFIX, SOURCE_PREFIX, is_source, source_path, store_source
from . import speed
from .worker import KernelFailure, KernelPool
from . import fsutil
from . import taskstore
from . import printers as printers_mod
from . import filaments as materials_mod, plates as plates_mod
from . import purpose as purpose_mod
from . import wallguard

NODES = ["geometry", "exports", "checks", "slice"]
STATICS_LABELS = {"tip_force_n": ("Tip-over force", "N"), "safety_factor": ("Bending safety factor", "x"),
                  "root_stress_mpa": ("Arm root stress", "MPa"), "upper_screw_pull_n": ("Upper screw load", "N")}
NODE_LABEL = {"geometry": "Solid", "exports": "STEP + STL", "checks": "Checks", "slice": "Slice"}
# what a Design only release does not contain or say, in the gate, the manifest and the report
NOT_COVERED = ["No slice: print time and filament are not estimated.", "No sliced 3MF or G-code in the release.",
               "No print simulation: supports, bridges and the first layer are not previewed."]
MODEL_ENVELOPE = [1e6, 1e6, 1e6]       # a 3D model is checked against no printer: nothing is too big
STL_TOL = 0.01
LIFTED_KEPT = 200    # literals lifted into parameters kept on a revision ("lifted"), the first ones
# Named presets the app's detent sliders offer (docs/plans/2026-11-30-horizonx-ideas.md, idea 3). Each is what the
# engine really does at that stop: the STL export's chord tolerance, and the layer height written into the slicer's
# process preset. "standard" is the default and keeps every existing key.
EXPORT_PRESETS = {"draft": {"stl_tolerance_mm": 0.05, "label": "Draft"},
                  "standard": {"stl_tolerance_mm": STL_TOL, "label": "Standard"},
                  "fine": {"stl_tolerance_mm": 0.003, "label": "Fine"}}
LAYER_PRESETS = {"draft": {"layer_mm": 0.28, "label": "Draft"}, "standard": {"layer_mm": 0.20, "label": "Standard"},
                 "fine": {"layer_mm": 0.12, "label": "Fine"}, "extra_fine": {"layer_mm": 0.08, "label": "Extra fine"}}


def stl_tol(p: dict | None) -> float:
    """The STL chord tolerance this design exports at: its export preset's, or the standard one."""
    q = (p or {}).get("export_quality") or "standard"
    return EXPORT_PRESETS.get(q, EXPORT_PRESETS["standard"])["stl_tolerance_mm"]
SOLID_TOL = 0.05     # the tessellation summaries, checks and impact signatures are read on (the kernel's op_summary
                     # default): a draft's signature compares with its revision's, and the kernel meshes it once
from .formats import PART_KINDS as _PART_KINDS, extensions as _extensions   # noqa: E402 - beside its first use
REF_FORMATS = _extensions(*_PART_KINDS)        # what import_reference keeps (form/formats.py); a .zip is unpacked first
SCHEMA = "form-project/1"


try:
    import fcntl
except ImportError:           # Windows
    fcntl = None
try:
    import msvcrt
except ImportError:           # not Windows
    msvcrt = None


def _flock(fd: int, lock: bool) -> None:
    """Exclusive whole-file lock across processes: flock on POSIX, a one-byte region lock on Windows."""
    if fcntl:
        fcntl.flock(fd, fcntl.LOCK_EX if lock else fcntl.LOCK_UN)
    elif msvcrt:
        os.lseek(fd, 0, os.SEEK_SET)
        if lock:
            while True:
                try:
                    msvcrt.locking(fd, msvcrt.LK_LOCK, 1)      # retries for ~10 s, then raises
                    break
                except OSError:
                    continue
        else:
            msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)


class ProjectLock:
    """Re-entrant within a process, exclusive across processes.

    The bench, the MCP server and the CLI may all run at once against the same
    data folder; a project is only ever mutated by one of them at a time.
    """

    def __init__(self, path: Path):
        self.path, self._r, self._depth, self._fd = path, threading.RLock(), 0, None

    def __enter__(self):
        self._r.acquire()
        if self._depth == 0 and (fcntl or msvcrt):
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self._fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
            _flock(self._fd, True)
        self._depth += 1
        return self

    def __exit__(self, *exc):
        self._depth -= 1
        if self._depth == 0 and self._fd is not None:
            _flock(self._fd, False)
            os.close(self._fd)
            self._fd = None
        self._r.release()



def lineage(src: dict, via: str) -> dict:
    """Where a design came from: {root, parent, parent_rev, via}. root is the first design of the family, so a copy of
    a copy still names the one it all started from. via: duplicate, variant, concept, alternative (create_design
    relation="alternative"), reconstruct (made editable from a mesh imported into src), or request (made by the same
    request as src: form/conversations.py stamp_request)."""
    lin = src.get("lineage") or {}
    return {"root": lin.get("root") or src["id"], "parent": src["id"], "parent_rev": src.get("head"), "via": via}

class _BuildWatch:
    """What a build has made so far, read from the kernel's progress events: what is kept when the kernel times out
    or crashes part-way (form/featureprog.py feature events; stage names for any other design)."""

    def __init__(self, then=None):
        self.features: list = []           # feature_done events, in order
        self.stages: list = []             # (name, solids) of every stage made
        self.running = None                # the feature_start event of the feature being built now
        self.then = then

    def __call__(self, ev):
        if isinstance(ev, dict):
            k = ev.get("kind")
            if k == "feature_start":
                self.running = {**ev, "t": time.monotonic()}
            elif k == "feature_done":
                self.features.append(ev)
                self.running = None
            elif k in ("stage", "stage_made"):
                self.stages.append((ev.get("feature"), ev.get("solids")))
        if self.then is not None:
            self.then(ev)


BUILD_TIMEOUT = float(os.environ.get("FORM_BUILD_TIMEOUT") or 180)   # seconds for a new design's build (quiet machine)
# Kernel call deadlines (Studio.deadline): from the predicted build cost, since a call may have to build the solid.
# The prior is above every build_s in the owner's 97 geometry records (at most 0.8 s per feature, 6.1 s for 8).
DEADLINE_MIN, DEADLINE_MAX = 60.0, 1200.0
EXPORT_MIN_S = 180.0    # an export is not interactive: STEP, then an STL ladder with its own 35 s budget (form/meshclose.py)
CHECKS_MIN_S = 180.0    # nor are the checks: they read the exported mesh (walls, overhangs, the plate), not the build
# ... for a design of one part. The floors grow with the design (floor_for): a 257-solid engine failed its export at the
# fixed 180 s three times while every other limit had grown with it
FLOOR_SOLIDS, FLOOR_FACES = 50.0, 3000.0     # each this many more solids, or faces, adds one more floor
FLOOR_MAX_FACTOR = 6.0
DEADLINE_FACTOR, DEADLINE_PAD = 3.0, 45.0
# the kernel operations whose time follows the size of the solid (meshing, writing, sampling), not its build
SIZED_OPS = ("export", "analyse", "prove", "mass", "dfm", "render", "analysis")
SIZE_FACTOR = 2.5       # a size-based limit is this many times what such work took here (form/metrics.py estimate)
ANALYSE_FACTOR = 3.0
DEADLINE_PRIOR_S, DEADLINE_PER_FEATURE = 2.0, 1.0
# interactive kernel calls refused at once when the design's size predicts they cannot finish (Studio._fits_or_refuse);
# the pipeline's export and checks are background work and are never refused this way
PREDICTED_OPS = ("analysis", "mass", "dfm", "render")
DRAFT_KEEP = 40                     # draft files (the live stages of an attempt) kept; older ones go
DRAFT_AGE_S = 6 * 3600              # and none older than this


def light_rows(r: dict, node: str, err: dict) -> list[dict]:
    """The check rows of a light verdict (Studio._make_lightcheck): what was checked, and that the full checks were
    deferred, as WARN, so a verdict is never UNCHECKED without saying why."""
    rows = []
    bad = r.get("invalid") or []
    rows.append({"id": "light_valid", "label": "Parts valid (light check)",
                 "status": "FAIL" if bad else "PASS",
                 "value": (f"{len(bad)} invalid of {r['solids']}: solids " + ", ".join(str(b["solid"]) for b in bad[:8]))
                 if bad else f"{r.get('parts_checked', r['solids'])} of {r['solids']} parts checked, all valid",
                 "evidence": "computed"})
    it = r.get("interference")
    if it:
        hits = it.get("interfering") or []
        rows.append({"id": "light_interference", "label": "Interference sample (light check)",
                     "status": "FAIL" if hits else ("PASS" if it.get("complete") else "WARN"),
                     "value": (f"{it['count']} overlapping pair(s), e.g. solids {hits[0]['a']} and {hits[0]['b']} "
                               f"({hits[0]['volume_mm3']:g} mm³)") if hits else
                              f"no overlap in {it['pairs_checked']} of {it['pairs_with_overlapping_boxes']} pairs whose "
                              "boxes overlap" + ("" if it.get("complete") else " (a sample)"),
                     "evidence": "computed" if it.get("complete") else "computed, sampled"})
    what = "exports" if node == "exports" else "checks"
    rows.append({"id": "light_deferred", "label": f"Full {what}", "status": "WARN",
                 "value": f"not finished: {str(err.get('message') or 'ran out of time')[:160]} Full walls, mesh and "
                          "print checks are deferred; export_part() exports one part, run_pipeline runs it all again.",
                 "evidence": "not run"})
    return rows


def _obj_text(parts) -> str:
    """An OBJ of named parts (triangles in mm), for a mesh kept in a format other programs and the kernel read."""
    out = ["# converted by Form Studio; units: millimetres"]
    base = 1
    for prt in parts:
        out.append("o " + (re.sub(r"\s+", "_", prt.name) or "part"))
        P = prt.T.reshape(-1, 3)
        out += [f"v {x:.9g} {y:.9g} {z:.9g}" for x, y, z in P]
        out += [f"f {base + 3 * i} {base + 3 * i + 1} {base + 3 * i + 2}" for i in range(len(prt.T))]
        base += len(P)
    return "\n".join(out) + "\n"


class StudioError(Exception):
    def __init__(self, message, hint="", status=400, **extra):
        super().__init__(message)
        self.hint, self.status, self.extra = hint, status, extra

    def public(self):
        return {"message": str(self), "hint": self.hint, **self.extra}


def moved_on(p: dict, expect_head, hint: str = "Read the project again, then re-apply your edit.",
             err=None, building: bool = False) -> Exception:
    """The refusal for a stale expect_head. When every revision after expect_head is automatic refinement's own
    (origin "refine": form/refine), it says so, what refinement changed, and the head to build on, so an agent can
    go on without reading the project again (t11b: "The design moved on: head is r6, not r5", with no word that r6
    was the refinement of its own r5). Refinement stays reversible: refine_design(action="undo")."""
    err = err or StudioError
    head = p["head"]
    after = [r for r in p.get("revisions") or [] if isinstance(expect_head, int) and expect_head < r["n"] <= head]
    what = "while this source was building: " if building else ""
    if after and all(str(r.get("origin") or "").startswith("refine") for r in after):
        notes = "; ".join(f"r{r['n']}: {r.get('note') or 'refined'}" for r in sorted(after, key=lambda r: r["n"]))
        return err(f"The design moved on {what}only by automatic refinement of your r{expect_head}, now r{head} "
                   f"({notes}).",
                   f"Nothing else changed. To build on it, call again with expect_head={head}. To drop it first, "
                   f"refine_design(project, action=\"undo\") (then the head is a new revision of your r{expect_head}'s "
                   "design).", status=409, head=head, moved_by="refine", refined=[r["n"] for r in after])
    return err(f"The design moved on{' ' + what if what else ': '}head is r{head}, not r{expect_head}.", hint,
               status=409, head=head)


def _partial_text(info: dict) -> str:
    """One line for a partial revision: what did not build."""
    pb = info.get("parts") or {}
    parts = f"{pb.get('built')} of {pb.get('declared')} declared parts built so far" if pb else ""
    hang = info.get("hang") or {}
    if hang.get("feature"):
        s = hang.get("s")
        took = f" after {float(s):.1f} s" if isinstance(s, (int, float)) else ""
        what = "crashed the geometry kernel" if hang.get("kind") == "crash" else "did not finish"
        rest = [x for x in info.get("left_out") or [] if x != hang["feature"]]
        return f"feature {hang['feature']} {what}{took} and is left out" + \
            (f" (not tried after it: {', '.join(rest)})" if rest else "") + \
            (f"; kept {', '.join(info.get('built') or [])}" if info.get("built") else "")
    sk = [x["feature"] for x in info.get("skipped") or []]
    if sk:
        return ("feature " if len(sk) == 1 else "features ") + ", ".join(sk) + " did not build and " + \
            ("is" if len(sk) == 1 else "are") + " left out" + (f"; {parts}" if parts else "")
    if parts:
        return parts
    f = info.get("failed")
    return (f"the build stopped at {f}" if f else "the result failed the final check") + \
        (f"; kept {', '.join(info.get('built') or [])}" if info.get("built") else "") + \
        ("; the kept solid fails OCCT's validity check" if info.get("valid") is False else "")


def H(*parts) -> str:
    return hashlib.sha256(json.dumps(parts, sort_keys=True, default=str).encode()).hexdigest()[:16]


def _changed(a, b) -> bool:
    """A derived value changed: numbers by more than 1e-6, anything else (a limits string, a name) when unequal."""
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return abs(a - b) > 1e-6
    return a != b


def _slicer_tag(s: dict) -> list:
    """Artifact keys name the slicer kind, except Bambu Studio's, whose keys predate other slicers."""
    kind = s.get("kind", "bambu")
    return [] if kind == "bambu" else [kind]


def sha_file(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _initial_provenance(param) -> dict:
    """A design may declare where a default comes from (Param(..., provenance="specified", doc="Pi 5 drawing"))."""
    src = getattr(param, "provenance", "assumed")
    out = {"source": src if src in ("assumed", "specified", "measured", "calibrated", "photo", "mesh") else "assumed"}
    if out["source"] != "assumed" and param.doc:
        out["note"] = param.doc[:200]
    return out


def unknown_params(unknown, valid) -> StudioError:
    """The refusal for parameter keys a design does not have: it names the keys it does have, and the call that
    lists them (describe_recipe knows only the built-in recipes, not a design written as code)."""
    import difflib
    keys = sorted(valid)
    shown = ", ".join(keys[:40]) + (f" and {len(keys) - 40} more" if len(keys) > 40 else "")
    near = {str(u): difflib.get_close_matches(str(u), keys, n=1, cutoff=0.5) for u in unknown}
    return StudioError("Unknown parameter(s): " + ", ".join(str(u) + (f" (did you mean {near[str(u)][0]!r}?)"
                                                                     if near[str(u)] else "") for u in unknown) + "."
                       + (f" This design's parameters: {shown}." if keys else " This design has no parameters."),
                       "get_project lists every parameter with its range (MCP), or `form state <project>` (CLI).",
                       params=list(map(str, unknown)))


PROVENANCE_KEYS = ("source", "sigma", "instrument", "note", "tolerance")


def check_provenance(provenance: dict | None, values: dict | None = None) -> None:
    """Refuse a provenance entry for a parameter the design does not have (when values are given), an entry key
    Form Studio does not read, a source it does not know, a sigma that is not a positive number, or a tolerance that
    is not ±t or [lower, upper]: each would otherwise vanish while the commit reads as success."""
    from . import fit as _fit
    from .strict import strict_keys, strict_positive
    if provenance is not None and not isinstance(provenance, dict):
        raise StudioError("provenance must be an object {param: {source, sigma, instrument, note, tolerance}}.",
                          "Give one entry per parameter.")
    for k, v in (provenance or {}).items():
        if values is not None and k not in values:
            raise unknown_params([k], values)
        strict_keys(v, PROVENANCE_KEYS, f"provenance[{k!r}]")
        src = v.get("source") if isinstance(v, dict) else None
        if "sigma" in v:
            strict_positive(v["sigma"], f"provenance[{k!r}].sigma")
        if "tolerance" in v:
            t = v["tolerance"]
            ok = (isinstance(t, (int, float)) and not isinstance(t, bool) and t > 0) or (
                isinstance(t, (list, tuple)) and len(t) == 2 and all(isinstance(x, (int, float)) for x in t)
                and float(t[0]) < float(t[1]))
            if not ok:
                raise StudioError(f"provenance[{k!r}].tolerance: {t!r} is not ±t (a number > 0) or [lower, upper].",
                                  "Give the tolerance in the parameter's unit, e.g. 0.05 or [-0.02, 0.05].",
                                  params=[str(k)])
        if src not in _fit.SIGMA_BY_SOURCE:
            raise StudioError(f"Provenance for {k}: “{src}” is not a source Form Studio knows.",
                              "Use one of: measured (the person measured it), specified (a datasheet or standard), "
                              "calibrated, assumed.", params=[str(k)])


def slugify(name: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")[:40]
    return s or "project"


class Studio:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.root = Path(cfg["data"]["dir"])
        self.root.mkdir(parents=True, exist_ok=True)
        self.sources = self.root / ".sources"
        os.environ["FORM_SOURCES"] = str(self.sources)       # the kernel worker inherits this and resolves src: ids
        if (cfg.get("cad") or {}).get("openscad"):
            os.environ["FORM_OPENSCAD"] = str(cfg["cad"]["openscad"])   # OpenSCAD designs build in the worker
        self.kernel = KernelPool(cfg=cfg)                   # parallel kernel workers (form/worker.py)
        self._tl = threading.local()                        # the pipeline step running on this thread (progress)
        self.recipes = RecipeBook(self.sources)
        self.calibration = fit_mod.Calibration(self.root / "calibration.json")
        self.jobs = taskstore.JobBook(self.root)   # pipeline jobs, on disk: get_job finds them after a restart
        self._job_threads: dict = {}                # pipeline job id -> its thread (stop_jobs waits for them)
        self._locks: dict = {}
        self._slicer = None
        self._slicer_at = 0.0
        self._choice_cache: dict = {}                 # printer choice -> (time, resolved), see printer_choice
        self._kernel_id = None
        self._recipe_sha: dict = {}
        self._build_cost: dict = {}                   # recipe id or project id -> seconds its last build took
        self._size_cache: dict = {}                   # geometry summary file -> {"solids", "faces", "triangles"}
        self._layers_cache: dict = {}
        # A new data folder stays empty: nothing is created until the person makes something.

    # ---- environment -----------------------------------------------------
    def slicer_info(self, refresh=False, p: dict | None = None, material: str | None = None) -> dict:
        """What a slice would use. With a project: its own printer choice, else the default printer, else the
        slicer's selection (form/printers.py); and when the design states a material (form/materials.py), that
        printer's filament preset for it. `material` asks for one material explicitly (a plate of one material)."""
        base = self._slicer_info(refresh, p)
        mat = materials_mod.normalise(material) if material else (materials_mod.stated(p) if isinstance(p, dict) else None)
        if not mat:
            return self._with_print_overrides(base, p)
        return self._with_print_overrides(self._slicer_for_material(p, mat, refresh, base), p)

    # a design's own infill and wall count over the process preset ("Make it lighter", form/lighten.py)
    OVERRIDE_KEYS = {"infill": ("sparse_infill_density", "fill_density"), "walls": ("wall_loops", "perimeters"),
                     "layer": ("layer_height",)}

    def _with_print_overrides(self, s: dict, p) -> dict:
        """The slicer info with p["print_overrides"] written into the process preset (a new preset sha, so the slice
        key changes and the slice is redone with them). Overrides the preset does not have are ignored."""
        ov = p.get("print_overrides") if isinstance(p, dict) else None
        proc = (s.get("presets") or {}).get("process") if isinstance(s, dict) else None
        if not ov or not s.get("available") or not proc or "data" not in proc:
            return s
        data, applied = dict(proc["data"]), {}
        for k, v in ov.items():
            key = next((x for x in self.OVERRIDE_KEYS.get(k, ()) if x in data), None)
            if key is None or isinstance(data[key], list):
                continue
            was = data[key]
            if k == "infill":
                data[key] = f"{int(round(float(v)))}%" if isinstance(was, str) else float(v)
            elif k == "layer":
                data[key] = f"{float(v):g}" if isinstance(was, str) else float(v)
            else:
                data[key] = str(int(v)) if isinstance(was, str) else int(v)
            applied[k] = float(v)
        if not applied:
            return s
        sha = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()[:16]
        label = ", ".join(f"infill {v:g}%" if k == "infill" else f"{v:g} mm layers" if k == "layer" else f"{v:g} walls"
                          for k, v in applied.items())
        summ = dict(s.get("summary") or {})
        summ.update({k: data[next(x for x in self.OVERRIDE_KEYS[k] if x in data)] for k in applied})
        return {**s, "presets": {**s["presets"], "process": {**proc, "data": data, "sha": sha, "name": f"{proc['name']} ({label})"}},
                "summary": summ, "print_overrides": applied}

    def _slicer_for_material(self, p, mat: str, refresh: bool, base: dict) -> dict:
        choice, source = self.printer_choice(p)
        b = materials_mod.base_choice(choice, base)
        if b is None:                                   # nothing resolves: keep saying why
            return base
        c, note = materials_mod.choice_for(self.cfg, b, base, mat)
        if not note["changed"]:
            return {**base, "material": note}
        ck = json.dumps(c, sort_keys=True)
        hit = self._choice_cache.get(ck)
        if refresh or hit is None or time.time() - hit[0] > 20:
            hit = (time.time(), printers_mod.resolve(self.cfg, c))
            self._choice_cache[ck] = hit
        r = hit[1]
        if not r.get("available"):                      # that filament does not work with this printer and process
            return {**base, "material": dict(note, matched=False, changed=False, filament=b.get("filament") or "",
                                             text=f"{note['filament']} cannot be used here: {r.get('reason')}")}
        src = dict(base.get("source") or {})
        src["filament"] = f"the {materials_mod.MATERIALS[mat]['label']} set for this design"
        return {**r, "choice_source": base.get("choice_source", source or "slicer"), "source": src, "material": note}

    def _slicer_info(self, refresh=False, p: dict | None = None) -> dict:
        choice, source = self.printer_choice(p)
        if choice is not None:
            ck = json.dumps(choice, sort_keys=True)
            hit = self._choice_cache.get(ck)
            if refresh or hit is None or time.time() - hit[0] > 20:
                r = printers_mod.resolve(self.cfg, choice)
                hit = (time.time(), r)
                self._choice_cache[ck] = hit
            said = "this design's printer in Form Studio" if source == "project" else "the default printer in Form Studio"
            return {**hit[1], "choice_source": source, "source": {k: said for k in ("machine", "process", "filament")}}
        if refresh:
            self._choice_cache.clear()
        if refresh or self._slicer is None or time.time() - self._slicer_at > 20:
            self._slicer = slicer.resolve(self.cfg)
            self._slicer_at = time.time()
        return self._slicer

    # ---- the printer a design uses (form/printers.py) ----------------------
    def printer_choice(self, p: dict | None = None) -> tuple:
        """(choice, "project" | "default") or (None, "") when the slicer's own selection applies."""
        c = printers_mod.normalise(p.get("printer")) if isinstance(p, dict) else None
        if c is not None:
            return c, "project"
        c = printers_mod.default_choice(self.cfg)
        return (c, "default") if c is not None else (None, "")

    def printer_env(self, p: dict | None = None) -> dict:
        """Bed size, margin and printer name the checks use: the chosen printer's when there is a choice and its
        slicer states a bed, else [printer] in studio.toml (as before)."""
        pr = self.cfg["printer"]
        out = {"envelope": list(pr["envelope_mm"]), "margin": pr["plate_margin_mm"], "name": pr["name"], "source": "studio.toml"}
        choice, source = self.printer_choice(p)
        if choice is not None:
            s = self.slicer_info(p=p)
            if s.get("available") and s.get("envelope_mm"):
                out.update(envelope=[round(float(x), 3) for x in s["envelope_mm"]], name=choice["machine"], source=source)
                zones = plates_mod.bed_zones(((s.get("presets") or {}).get("machine") or {}).get("data") or {})
                if zones:                              # excluded corners, or the square inside a round bed (form/plates.py)
                    out["exclude"] = zones
        return out

    def plate_room(self, p: dict | None = None) -> dict:
        """What the plate plan keeps clear besides the gap: {"clearance": mm for a brim, "why", "exclude": zones}."""
        s = self.slicer_info(p=p)
        c, why = plates_mod.clearance(s) if s.get("available") else (0.0, "")
        return {"clearance": c, "why": why, "exclude": self.printer_env(p).get("exclude") or []}

    def plate_plan(self, p: dict, parts: list, bed: list, margin: float, copies: int = 1) -> dict:
        """The plate plan for these parts on this design's printer: the gap, a brim's room and the bed's excluded zones
        (form/plates.py). copies > 1 lays out that many of every part."""
        room = self.plate_room(p)
        pl = plates_mod.plan(plates_mod.copies_of(parts, copies), bed, plates_mod.spacing(self.cfg), margin,
                             room["clearance"], room["exclude"])
        if room["why"]:
            pl["clearance_source"] = room["why"]
        return pl

    def printer_state(self, p: dict) -> dict:
        """The printer this design uses and where that choice comes from (project, default, slicer)."""
        choice, source = self.printer_choice(p)
        s = self.slicer_info(p=p)
        return {"choice": choice, "source": source or "slicer", "slicer": slicer.public(s), "env": self.printer_env(p)}

    # ---- Design only: slicing is optional (per design, for every design, or because no slicer is installed) ----
    def slice_mode(self, p: dict | None = None) -> dict:
        """{"on": bool, "why": "" | "purpose" | "settings" | "project" | "no_slicer", "text", "how"}."""
        if purpose_mod.is_game(p):
            return {"on": False, "why": "purpose", "text": "This design is a game asset, not made for 3D printing, so it is not sliced.",
                    "how": "To print it, set its purpose to “For 3D printing” in the design's settings."}
        if purpose_mod.is_model(p):
            return {"on": False, "why": "purpose", "text": "This design is a 3D model, not made for 3D printing, so it is not sliced.",
                    "how": "To print it, set its purpose to “For 3D printing” in the design's settings."}
        if not self.cfg["slicer"].get("enabled", True):
            return {"on": False, "why": "settings", "text": "Slicing is turned off for every design.",
                    "how": f"Turn on {config_edit.where('slicer.enabled')}, or set [slicer].enabled = true in studio.toml."}
        if isinstance(p, dict) and p.get("design_only"):
            return {"on": False, "why": "project", "text": "This design is set to Design only.",
                    "how": "Turn slicing on for this design in Check, or run `form design-only <project> off`."}
        s = self.slicer_info(p=p)
        app = s.get("app") or ""
        if not s.get("available") and not (app and (Path(app).is_file() or shutil.which(app))):
            return {"on": False, "why": "no_slicer", "text": "No slicer is installed, so designs are not sliced.",
                    "how": "Install Bambu Studio, OrcaSlicer or PrusaSlicer (Settings › Modules); slicing starts on its own."}
        return {"on": True, "why": "", "text": "", "how": ""}

    def set_part(self, pid: str, part: str, by: str = "you", **fields) -> dict:
        """Per-part print settings: orientation (named, "down:x,y,z" or "auto"), material, color, layer (mm). "" (0 for
        layer) clears one."""
        from . import analysis
        part = str(part or "").strip()
        if not re.fullmatch(r"[A-Za-z0-9_.\-]{1,60}", part):
            raise StudioError("Name the part by its id.", "plate_plan(project) lists the part ids (MCP); `form plates <project>` (CLI).")
        known = self.part_ids(self.load(pid))
        clearing = all(v in ("", None, 0) for k, v in fields.items() if k in ("orientation", "material", "color", "layer"))
        if part not in known and not (clearing and part in (self.load(pid).get("parts") or {})):
            # a setting stored for a part the design does not have would be kept and never used
            import difflib
            near = difflib.get_close_matches(part, known, n=1, cutoff=0.5)
            raise StudioError(f"“{part}” is not a part of this design" + (f" (did you mean “{near[0]}”?)" if near else "")
                              + "; nothing was set.",
                              ("Its parts: " + ", ".join(known) + ".") if known else
                              "This design is one part: set its print settings for the whole design (set_print_setup, "
                              "set_appearance).")
        with self.lock(pid):
            p = self.load(pid)
            parts = dict(p.get("parts") or {})
            cur = dict(parts.get(part) or {})
            said = []
            for k, v in fields.items():
                if k not in ("orientation", "material", "color", "layer") or v is None:
                    continue
                if k == "layer":
                    try:
                        lv = float(v) if v not in ("",) else 0.0
                    except (TypeError, ValueError):
                        raise StudioError("A layer height is in mm, 0.04 to 0.4 (0 clears it).") from None
                    if lv and not 0.04 <= lv <= 0.4:
                        raise StudioError(f"Layer height {lv:g} mm is out of range.", "0.04 to 0.4 mm; 0 clears it.")
                    if lv:
                        cur["layer"] = lv
                    else:
                        cur.pop("layer", None)
                    said.append(f"layer height {lv:g} mm" if lv else "layer height cleared")
                    continue
                v = str(v).strip()
                if k == "orientation" and v and v != "auto" and not analysis.valid_orientation(v):
                    raise StudioError("Unknown orientation.", "Use auto, one of: " + ", ".join(analysis.NAMED) + ", or a “down:x,y,z” id.")
                if k == "material" and v and not materials_mod.normalise(v):
                    raise StudioError(f"Unknown material “{v}”.", "Known: " + ", ".join(materials_mod.MATERIALS) + ".")
                if k == "material" and v:
                    v = materials_mod.normalise(v)
                if k == "color" and v and not re.fullmatch(r"#[0-9a-fA-F]{6}", v):
                    raise StudioError("A colour is #rrggbb.")
                if v:
                    cur[k] = v
                else:
                    cur.pop(k, None)
                said.append(f"{k} {v or 'cleared'}")
            if cur:
                parts[part] = cur
            else:
                parts.pop(part, None)
            p["parts"] = parts
            text = f"Part {part}: " + ", ".join(said) + "."
            self.decide(p, "part", text)
            self.save(p)
        self.activity(pid, "part", text, by=by)
        return {"project": pid, "part": part, "settings": parts.get(part, {})}

    def part_ids(self, p: dict) -> list:
        """The ids of the head's parts (its assembly's, or the bodies the view names); [] for a design of one solid."""
        try:
            recipe = self.recipe(p)
            if self._declares_assembly(recipe):
                spec = recipe.assembly(recipe.validate(self.rev(p)["values"]))
                if spec is not None:
                    return [x.id for x in spec.parts]
        except Exception:                                # noqa: BLE001 - the view below says what the kernel built
            pass
        try:
            v = self.view(p)
        except Exception:                                # noqa: BLE001 - nothing built: no part to name
            return []
        return [x["id"] for x in ((v.get("assembly") or {}).get("parts") or []) if x.get("id")]

    def _plate_inputs(self, p: dict, recipe) -> dict:
        """Inputs of the plate plan and the material notes that are not at their defaults (they join the checks and
        slice keys only when set, so designs that use none of this keep their keys)."""
        from . import config as config_mod
        out = {}
        if p.get("material"):
            out["material"] = materials_mod.normalise(p["material"])
        # a colour is only how a part is shown: it changes neither the checks nor the slice
        own = {k: w for k, w in ((k, {kk: vv for kk, vv in v.items() if kk != "color"})
                                 for k, v in sorted((p.get("parts") or {}).items()) if isinstance(v, dict)) if w}
        if own:
            out["parts"] = own
        if getattr(recipe, "solids", 1) > 1:
            if plates_mod.spacing(self.cfg) != plates_mod.DEFAULT_SPACING_MM:
                out["spacing"] = plates_mod.spacing(self.cfg)
            if float(self.cfg["printer"].get("plate_margin_mm", 2.0)) != float(config_mod.DEFAULTS["printer"]["plate_margin_mm"]):
                out["margin"] = float(self.cfg["printer"]["plate_margin_mm"])
            if not purpose_mod.is_model(p):            # the plan's method, a brim's room and the bed's excluded zones
                room = self.plate_room(p)
                out["room"] = {"v": plates_mod.PLATES_VERSION, "clearance": room["clearance"], "exclude": room["exclude"]}
        if out.get("material") or any("material" in v for v in own.values()):
            out["brief"] = H(p["brief"].get("text", ""))           # the material notes read the brief
        return out

    def set_printer(self, pid: str, choice, by: str = "you") -> dict:
        """Use this printer (with its filament and process) for one design; None goes back to the default."""
        with self.lock(pid):
            p = self.load(pid)
            if choice is None:
                p.pop("printer", None)
                text = "Printer: back to the default."
            else:
                try:
                    c = printers_mod.validate(self.cfg, choice)
                except printers_mod.PrinterError as e:
                    raise StudioError(e.message, e.hint)
                p["printer"] = c
                text = "Printer: " + printers_mod.describe(c)
            self.decide(p, "printer", text)
            self.save(p)
        self.activity(pid, "printer", text, by=by)
        s = self.slicer_info(p=p)
        return {"project": pid, "printer": p.get("printer"), "source": self.printer_choice(p)[1] or "slicer",
                "slicer": slicer.public(s), "env": self.printer_env(p)}

    def boot_state(self) -> dict:
        """What is already true while the app starts. Never waits: the kernel is "ready" only once it has answered,
        and the designs are counted by their folders, not loaded."""
        try:
            designs = sum(1 for d in self.root.iterdir() if (d / "project.json").exists())
        except OSError:
            designs = 0
        return {"kernel": self._kernel_id, "designs": designs}

    def kernel_id(self) -> str:
        if self._kernel_id is None:
            self._kernel_id = self.kernel.call("ping", timeout=120)["kernel"]
        return self._kernel_id

    def recipe_sha(self, rid: str) -> str:
        if rid not in self._recipe_sha:
            base = Path(__file__).parent / "recipes"
            h = hashlib.sha256()
            src = source_path(self.sources, rid) if is_source(rid) else base / f"{rid}.py"
            extra = (base / "scad.py", base / "meshsolid.py") if rid.startswith(SCAD_PREFIX) else \
                (base / "style.py",) if not is_source(rid) else ()      # the library's shared design helpers
            for f in (base / "base.py", src, *extra):
                h.update(f.read_bytes())
            self._recipe_sha[rid] = h.hexdigest()[:16]
        return self._recipe_sha[rid]

    def profile(self, p: dict | None = None) -> str:
        s = self.slicer_info(p=p)
        if not s.get("available"):
            return "unknown printer profile"
        p = s["presets"]
        return f"{p['machine']['name']} · {p['filament']['name']}"

    def environment(self) -> dict:
        s = self.slicer_info()
        return {"version": __version__, "kernel": self.kernel_id(), "slicer": slicer.public(s), "slicing": self.slice_mode(),
                "purpose": purpose_mod.catalogue(self.cfg),
                "printer": self.cfg["printer"], "profile": self.profile(),
                "models": {k: v for k, v in self.cfg["models"].items()},
                "config_path": self.cfg["_path"], "config_error": self.cfg.get("_error"), "data_dir": str(self.root),
                "kernel_restarts": self.kernel.restarts, "kernel_last_failure": self.kernel.last_failure,
                "cad": cad_bridges.status(self.cfg)}

    # ---- project store ---------------------------------------------------
    def dir(self, pid: str) -> Path:
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,60}", pid or ""):
            raise self.unknown_project(pid)
        return self.root / pid

    def unknown_project(self, pid) -> StudioError:
        """"Unknown project." that says which id was not found and, when it is a design's name or an id in another
        case, which id to use."""
        want = str(pid or "")
        near = []
        try:
            for d in sorted(self.root.iterdir()):
                f = d / "project.json"
                if not f.is_file():
                    continue
                if d.name.lower() == want.strip().lower():
                    near.append(f"“{d.name}”")
                    continue
                try:
                    name = json.loads(f.read_text(encoding="utf-8")).get("name", "")
                except (OSError, ValueError):
                    continue
                if isinstance(name, str) and name.strip() and name.strip().casefold() == want.strip().casefold():
                    near.append(f"“{d.name}” (named {name.strip()})")
        except OSError:
            pass
        hint = ("Use the project id, not its name: " + ", ".join(near[:5]) + "." if near else
                "search_projects(query=...) or form_overview lists project ids (CLI: `form list`).")
        return StudioError(f"Unknown project “{want[:80]}”.", hint, status=404)

    def lock(self, pid: str) -> ProjectLock:
        self.dir(pid)
        return self._locks.setdefault(pid, ProjectLock(self.root / ".locks" / f"{pid}.lock"))

    def run_lock(self, pid: str) -> ProjectLock:
        """One pipeline at a time per project. Separate from lock(): edits (a colour, a setting, a commit) never wait
        for a running slice; the pipeline takes lock() only to read the project and to record each finished step."""
        self.dir(pid)
        return self._locks.setdefault(pid + "/run", ProjectLock(self.root / ".locks" / f"{pid}.run.lock"))

    def list(self) -> list:
        out = []
        for d in sorted(self.root.iterdir()):
            if (d / "project.json").exists():
                try:
                    p = self.load(d.name)
                    out.append({"id": p["id"], "name": p["name"], "recipe": p["recipe"], "head": p["head"],
                                "revisions": len(p["revisions"]), "updated": p.get("updated", p["created"]),
                                "approved_rev": (p["approvals"][-1]["rev"] if p["approvals"] else None),
                                "purpose": purpose_mod.of(p), "concept": p.get("concept"),   # concepts: form/concepts.py
                                "lineage": p.get("lineage"),                                 # where it came from
                                "alternative": p.get("alternative"),     # set aside behind a chosen design (form/alternatives.py)
                                "origin": p.get("origin"),               # the conversation and request that made it
                                "checks": self.checks_summary(p),        # the head's checks, counted (None: not run)
                                "parts": [q.get("id") for q in (p.get("multipart") or {}).get("parts") or []] or None})
                except StudioError as e:
                    out.append({"id": d.name, "name": d.name, "error": str(e)})
        return out

    def checks_summary(self, p: dict) -> dict | None:
        """The checks of the head revision, counted, for a list of designs: {"pass", "warn", "fail", "rev"}. Only
        what is current counts (the file under the key the head's inputs give); None when the checks have not run
        for the head, or the design cannot be read that far."""
        try:
            ch = self.read(p, "checks", self.keys(p)["checks"])
        except Exception:                             # noqa: BLE001  a design whose recipe no longer loads still lists
            return None
        if not ch:
            return None
        r = ch.get("rollup") or {}
        return {"pass": int(r.get("PASS", 0)), "warn": int(r.get("WARN", 0)), "fail": int(r.get("FAIL", 0)),
                "rev": ch.get("rev")}

    def trash_count(self) -> int:
        """How many deleted designs are in <data dir>/.trash (Recently deleted, form/backup.py)."""
        try:
            return sum(1 for d in (self.root / ".trash").iterdir() if d.is_dir())
        except OSError:
            return 0

    def load(self, pid: str) -> dict:
        path = self.dir(pid) / "project.json"
        if not path.exists() and not path.with_suffix(".json.bak").exists():
            raise self.unknown_project(pid)
        recovered = None
        for cand in (path, path.with_suffix(".json.bak")):
            try:
                p = json.loads(cand.read_text(encoding="utf-8"))
                if p.get("schema") != SCHEMA:
                    raise ValueError("unsupported schema")
                if cand != path:
                    recovered = "project.json was unreadable; restored from the previous save."
                    path.write_text(json.dumps(p, indent=1), encoding="utf-8")
                p["_recovered"] = recovered
                self._complete(p)
                return p
            except (ValueError, OSError):
                continue
        raise StudioError("This project's state file and its backup are both unreadable.",
                          "Restore the project from an exported .formstudio file (Import), or from Recently deleted.", status=500)

    def _complete(self, p: dict) -> None:
        """Built-in recipes gain parameters between versions (marks, vent patterns). A revision saved before
        that gets the new parameter at its default, with provenance "assumed", so it can be edited like any other."""
        for r in p.get("revisions", []):
            rid = r.get("recipe") or p.get("recipe")
            if not isinstance(rid, str) or is_source(rid) or not dict.__contains__(self.recipes, rid):
                continue
            if isinstance(r.get("values"), dict):  # a key the recipe does not have (saved by 1.0.3 and earlier from a
                known = {q.key for q in self.recipes[rid].params}     # mistyped create_project) is dropped, so it opens
                for k in [k for k in r["values"] if k not in known]:
                    r["values"].pop(k, None)
                    (r.get("provenance") or {}).pop(k, None)
            for q in self.recipes[rid].params:
                if q.key not in r["values"]:
                    r["values"][q.key] = float(q.default)
                    r.setdefault("provenance", {}).setdefault(q.key, _initial_provenance(q))

    # ---- marks: label text and revision stamp (form/marks.py) ---------------
    def finish_floor(self, p: dict) -> float:
        """The thinnest wall a decorative feature may leave in this design (form/wallguard.py): the print minimum
        for the project's nozzle, the process minimum for a model."""
        try:
            nz = self.slicer_info(p=p).get("nozzle_mm") if not purpose_mod.is_model(p) else None
        except Exception:
            nz = None
        return wallguard.floor_for(purpose_mod.of(p), nz or 0.4, purpose_mod.process(p))

    def _has_finish(self, rid: str) -> bool:
        """Does the design have a feature the finish guard measures (form/featureprog.py, a decorative role)? Only
        then does the floor shape its solid, and so its keys."""
        try:
            meta = getattr(type(self.recipes[rid]), "_form_meta", None) or {}
        except Exception:
            return False
        return any(wallguard.guarded((m or {}).get("role")) for m in meta.values())

    def mark_context(self, p: dict, rid: str, values: dict, n: int | None = None) -> dict | None:
        """What a design that carries marks needs to know for this build: the revision the geometry is for, the
        project's label text and the stamp hash. None unless one of the recipe's mark_params is switched on,
        so designs without marks keep the keys (and outputs) they always had."""
        try:
            keys = getattr(self.recipes[rid], "mark_params", ())
        except Exception:
            return None
        if not any(values.get(k) for k in keys):
            return None
        from . import marks
        if n is None:                               # the revision these values belong to; a draft is the next one
            same = lambda r: all(abs(float(values.get(k, v)) - v) < 1e-9 for k, v in r["values"].items()) and len(values) <= len(r["values"])
            cands = [self.rev(p)] + sorted(p["revisions"], key=lambda r: -r["n"])
            n = next((r["n"] for r in cands if (r.get("recipe") or p["recipe"]) == rid and same(r)),
                     max(r["n"] for r in p["revisions"]) + 1)
        full = {**self.recipes[rid].defaults(), **{k: float(v) for k, v in values.items()}}
        return {"rev": int(n), "text": marks.clean(p.get("mark_text") or p["name"]), "hash": marks.short_hash(rid, full)}

    def save(self, p: dict) -> None:
        p = {k: v for k, v in p.items() if not k.startswith("_")}
        p["updated"] = time.time()
        path = self.dir(p["id"]) / "project.json"
        tmp = path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(p, indent=1), encoding="utf-8")
        if path.exists():
            try:
                json.loads(path.read_text(encoding="utf-8"))          # never back up a corrupt file over a good backup
                shutil.copyfile(path, path.with_suffix(".json.bak"))
            except ValueError:
                pass
        fsutil.replace(tmp, path)
        taskstore.note_saved(p.get("id"), p.get("head"))
        try:                                          # files of a revision that is no longer the head leave outputs/
            from . import outputs as outputs_mod
            outputs_mod.archive(self, p["id"], int(p["head"]))
        except Exception:                             # noqa: BLE001 - the project is saved; tidying never fails it
            pass      # what a cancelled task kept (form/mcp_tasks.py)

    def rid(self, p: dict, n: int | None = None) -> str:
        """Recipe id a revision was built with (designs written as code change it per revision)."""
        return self.rev(p, n).get("recipe") or p["recipe"]

    def recipe(self, p: dict, n: int | None = None):
        return self.recipes[self.rid(p, n)]

    def _load_design(self, source: str, language: str = "python") -> str:
        if len(source) > 200_000:
            raise StudioError("Design source is larger than 200 kB.")
        if language not in ("python", "openscad"):
            raise StudioError(f"Unknown design language “{language}”.", "Use language=\"python\" (build123d) or \"openscad\".")
        if language == "openscad" and not use_mod.on("openscad", self.cfg):
            raise StudioError(use_mod.off_reason("openscad"),
                              "Turn it on there, or write the design in Python with build123d.", status=409)
        if language == "openscad" and not cad_bridges.find_openscad(self.cfg):
            raise StudioError("OpenSCAD is not installed, so an OpenSCAD design cannot be built.",
                              "Install it from https://openscad.org/downloads.html (or set [cad].openscad in studio.toml), "
                              "or write the design in Python with build123d.", status=409)
        rid = store_source(self.sources, source, language)
        self.recipes.pop(rid, None)
        try:
            self.recipes[rid]
        except RecipeError as e:
            raise StudioError(str(e), e.hint, kind="source")
        return rid

    def _check_assembly(self, rid: str, values: dict) -> None:
        """Refuse a design whose assembly() declaration cannot be used (unknown parts, loops, two parents, ...),
        before it becomes a revision. Plain data: no kernel needed."""
        recipe = self.recipes[rid]
        if not self._declares_assembly(recipe):
            return
        try:
            spec = recipe.assembly(recipe.validate(values))
        except RecipeError:
            return                                     # the build reports parameter problems with their own hints
        except Exception as e:
            raise StudioError(f"assembly() raised {type(e).__name__}: {e}", "Fix assembly() in the design source.", kind="source")
        if spec is None:
            return
        probs = spec.validate(getattr(recipe, "solids", 1)) if hasattr(spec, "validate") else ["assembly() must return an Assembly."]
        if probs:
            raise StudioError("The assembly declaration cannot be used: " + " ".join(probs),
                              "Fix assembly() in the design source; design_guide(topic='assemblies') shows parts, attach, joints with "
                              "parent, and mates.", kind="source", problems=probs)

    def create_design(self, name: str, source: str, brief: str = "", values: dict | None = None,
                      language: str = "python", references: list | None = None, purpose: str | None = None,
                      process: str | None = None, partial: bool = False, draft: str | None = None) -> dict:
        """A new project whose geometry is defined by source: Python (one Recipe subclass) or OpenSCAD.

        references: STEP/STL files to import first, so the design can call self.reference(name) on its first build.
        partial: when a feature fails, save what built before it as a partial revision (flagged, release blocked)
        instead of refusing; the project then exists and its last valid solid is shown (form/featureprog.py).
        draft: an id for this attempt; each stage the build makes is written to .cache/drafts/<draft>.json and
        named in the activity log as it is made.
        The literals lifted into parameters are kept on the revision as "lifted": [{feature, from, to, line}].
        """
        sites: list = []
        if language == "python":
            from . import featureprog
            from . import lift as lift_mod
            source = featureprog.strip_partial(source)
            source, lifted, _keys = lift_mod.auto(source, report=sites)   # every number in the features: a parameter
            if lifted:
                values = {**lifted, **(values or {})}
        rid = self._load_design(source, language)
        declared = [q.key for q in self.recipes[rid].params]
        unknown = [k for k in (values or {}) if k not in declared]
        if unknown:                                   # refused before the build, and before anything is written
            raise unknown_params(unknown, declared)
        refs = {}
        for r in references or []:
            src = Path(str(r).strip().strip('"')).expanduser()
            if not src.exists():
                raise StudioError(f"There is no file at {src}.", "Give the absolute path of the file (for example "
                                  "/Users/me/Downloads/part.step or C:\\Users\\me\\Downloads\\part.step).")
            if not src.is_file() or src.suffix.lower() not in REF_FORMATS:
                from .formats import unsupported
                raise StudioError(f"Not a CAD, mesh or scan file: {src}", unsupported(src))
            key = self._ref_name(src.name)
            stem, ext = os.path.splitext(key)
            i = 2
            while key in refs and refs[key] != str(src.resolve()):   # two files whose names come out the same
                key, i = f"{stem}-{i}{ext}", i + 1
            refs[key] = str(src.resolve())
        vals = {**self.recipes[rid].defaults(), **(values or {})}
        self._check_assembly(rid, vals)
        # the project does not exist yet: its finish floor comes from the purpose it is about to get, so the first
        # build keys its features as every later build of the project does (form/wallguard.py)
        pur = purpose_mod.normalise(purpose) if purpose not in (None, "") else purpose_mod.default(self.cfg)
        stub = {"purpose": pur or "print", "process": purpose_mod.normalise_process(process) if process else ""}
        rid, info = self._try_design(rid, vals, partial=partial and language == "python", refs=refs, draft=draft,
                                     name=name, floor=self.finish_floor(stub))   # must build before it is saved
        self.cancel_point("the design was built but not saved")
        if info:
            values = {k: v for k, v in (values or {}).items() if k in {q.key for q in self.recipes[rid].params}}
        log = self._tl.last_log
        p = self.create(name, rid, brief, values, purpose=purpose, process=process)
        if log or sites:
            with self.lock(p["id"]):
                p = self.load(p["id"])
                if log:
                    p["revisions"][0]["build_log"] = log
                if sites:
                    p["revisions"][0]["lifted"] = sites[:LIFTED_KEPT]
                self.save(p)
        if info:
            with self.lock(p["id"]):
                p = self.load(p["id"])
                p["revisions"][0]["partial"] = info
                p["revisions"][0]["note"] = "First version of the design (partial: " + _partial_text(info) + ")"
                self.decide(p, "partial", f"r1 is a partial build: {_partial_text(info)}.")
                self.save(p)
        for key, path in refs.items():
            self.import_reference(p, Path(path), name=key)
        return self._board_follow(self.load(p["id"]))

    def _try_design(self, rid: str, vals: dict, partial: bool = False, refs: dict | None = None, p: dict | None = None,
                    draft: str | None = None, name: str = "", prev_skipped: set | None = None,
                    floor: float | None = None) -> tuple[str, dict | None]:
        """Build a design source before it becomes a revision: (recipe id to save, partial info or None).

        A FeatureDesign whose later features fail builds with them skipped: refused unless partial (or the same
        features were already skipped in the revision it replaces). Any other design that fails after some stages
        were built: with partial, a partial source keeping those stages (form/featureprog.py); else the error."""
        from . import featureprog
        on = self._draft_sink(draft, name) if draft else None
        watch = _BuildWatch(on)                     # what is kept if the kernel hangs or crashes part-way
        extra = {"refs": refs} if refs else {}
        if p is None and floor is not None:
            extra["_floor"] = floor
        kw = dict(recipe_id=rid, values=vals, tol=SOLID_TOL, p=p, timeout=self.build_timeout(p, rid), on_progress=watch,
                  _progress=True if on else "events", **extra)
        self._tl.last_log = None
        try:
            if not partial:
                s = self._k("summary", key=self.geometry_key(p, rid, vals), **kw)
                self._tl.last_log = s.get("build_log")
                return rid, self._skips(s, False, prev_skipped)
            r = self._k("try_build", key=self.geometry_key(p, rid, vals), **kw)
        except StudioError as e:
            if e.extra.get("kind") not in ("timeout", "crash"):
                raise
            return self._recover(rid, vals, kw, watch, e)
        if r["ok"]:
            self._tl.last_log = r["summary"].get("build_log")
            return rid, self._skips(r["summary"], True, prev_skipped)
        err = r["error"]
        keep = int(r.get("keep") or 0)
        if keep < 1:
            raise self._kernel_error({**err, "kind": "recipe"})
        src = featureprog.partial_source(source_path(self.sources, rid).read_text(encoding="utf-8"), keep,
                                         r.get("solids", 1), rid, r.get("stages", []), err.get("feature") or "",
                                         bool(r.get("valid", True)))
        rid2 = self._load_design(src, "python")
        kw.pop("on_progress", None)                 # its stages were shown as the failed build made them
        kw.pop("_progress", None)
        self._k("summary", key=self.geometry_key(p, rid2, vals), **{**kw, "recipe_id": rid2})
        diag = err.get("diagnosis") or {}
        info = {"failed": err.get("feature") or "", "built": list(r.get("stages", []))[:keep],
                "dropped": list(r.get("stages", []))[keep:],    # made, but not a solid that shows (stage_checks)
                "message": str(err.get("message", ""))[:700], "hint": str(err.get("hint", ""))[:900],
                "source": rid, "evidence": "computed", "valid": bool(r.get("valid", True)),
                "stage_checks": r.get("stage_checks", []),
                "diagnosis": {k: diag[k] for k in ("summary", "operation", "line", "code", "cause", "fixes", "safe")
                              if k in diag}}
        return rid2, info

    def _skips(self, summary: dict, partial: bool, prev: set | None) -> dict | None:
        """Partial info for a FeatureDesign that built with features left out, or with fewer parts than it declares
        (skeleton first: the parts not written yet). A newly skipped feature is refused unless partial; a design
        that has only built some of its parts is saved, flagged, with release blocked until they are all there."""
        sk = summary.get("skipped") or []
        pb = summary.get("parts_built")
        if not sk and not pb:
            return None
        new = [x for x in sk if x["feature"] not in (prev or set())]
        if new and not partial:
            x = new[0]
            raise StudioError(f"Feature {x['feature']} did not build: {x['message']}", x.get("hint", ""), status=422,
                              kind="recipe", feature=x["feature"], skipped=sk,
                              **({"diagnosis": x["diagnosis"]} if x.get("diagnosis") else {}))
        info = {"skipped": sk, "built": [e["feature"] for e in summary.get("build_log", []) if e["status"] != "skipped"],
                "evidence": "computed"}
        if sk:
            info.update(failed=sk[0]["feature"], message=sk[0]["message"], hint=sk[0].get("hint", ""))
            hung = next((x for x in sk if x.get("hung")), None)
            if hung and hung is sk[0]:
                info["hang"] = {"feature": hung["feature"], **hung["hung"]}
        else:
            info.update(failed="", message=f"{pb['built']} of {pb['declared']} declared parts are built so far.",
                        hint="Add the other parts as features (edit_design insert ops); release waits until every "
                             "declared part is there.")
        if pb:
            info["parts"] = pb
        return info

    def _recover(self, rid: str, vals: dict, kw: dict, watch: "_BuildWatch", err: "StudioError") -> tuple[str, dict]:
        """The kernel timed out or crashed while building a design: keep what it had built. A FeatureDesign keeps
        the features finished before the one that hung (they are on disk as checkpoints, so the kept design loads
        them without building anything); any other design keeps the stages it made (built again up to there). The
        result is a partial revision naming the feature that hung and the time it ran. Nothing built: the error."""
        from . import featureprog
        recipe = self.recipes[rid]
        hang = dict(err.extra.get("hang") or {})
        kind = err.extra.get("kind")
        run = watch.running or {}
        fid = hang.get("feature") or run.get("feature") or ""
        secs = hang.get("s")
        if secs is None and run.get("t") is not None:
            secs = round(time.monotonic() - run["t"], 1)
        steps = list(getattr(type(recipe), "_form_steps", None) or [])
        upto = None
        if steps:
            done = [e for e in watch.features if e.get("status") != "skipped"]
            built = [e["feature"] for e in done]
            solids = int(done[-1].get("solids") or 1) if done else 1
            upto = len(watch.features)
            left = steps[upto:]
        else:
            built = [n for n, _k in watch.stages if n]
            solids = int((watch.stages[-1][1] if watch.stages else 1) or 1)
            left = []
        if not built:
            raise err
        d = featureprog._timeout_diag(fid or "next", {"s": secs, "budget": hang.get("budget") or run.get("budget"),
                                                      "kind": "crash" if kind == "crash" else "kill"})
        if not fid:                                 # a design that is not a FeatureDesign: the stage after the last
            ids = [f.id for f in getattr(recipe, "features", None) or []]
            nxt = ids[ids.index(built[-1]) + 1] if built[-1] in ids and ids.index(built[-1]) + 1 < len(ids) else ""
            d["message"] = d["message"].replace("The next feature", f"The stage after {built[-1]}"
                                                + (f" (the next declared feature, {nxt})" if nxt else ""))
        site = err.extra.get("site") or hang.get("site")
        if site:                                    # where in the code it crashed (form/worker.py crash_site)
            from .worker import crash_text
            d["message"] = d["message"].rstrip(".") + "." + crash_text(site)
            d["diagnosis"] = {**d.get("diagnosis", {}), "site": site, "summary": d["message"]}
            if "fillet" in site.get("op", "") or "chamfer" in site.get("op", ""):
                d["hint"] = ("A fillet or chamfer as large as a face it runs along (an arc of that same radius, a rib "
                             "narrower than twice the radius) crashes OCCT: use a smaller size, leave those edges out, or "
                             "use craft.safe_fillet / safe_chamfer, which refuse that size. " + d["hint"])
        src = featureprog.partial_source(source_path(self.sources, rid).read_text(encoding="utf-8"), len(built),
                                         solids, rid, built, fid, True, upto=upto,
                                         why="crashed the kernel" if kind == "crash" else "did not finish")
        rid2 = self._load_design(src, "python")
        kw2 = {k: v for k, v in kw.items() if k not in ("on_progress", "_progress")}
        try:
            s = self._k("summary", key=self.geometry_key(kw.get("p"), rid2, vals), **{**kw2, "recipe_id": rid2})
        except StudioError:
            raise err
        self._tl.last_log = s.get("build_log")
        rows = list(s.get("skipped") or [])
        if fid:
            rows.append({"feature": fid, "message": d["message"], "hint": d["hint"], "hung": d["hung"],
                         "diagnosis": d["diagnosis"]})
        for f in left[1:]:
            rows.append({"feature": f, "message": f"Not built yet: the build stopped at {fid}.", "not_tried": True,
                         "hint": f"Fix {fid} first; {f} builds after it."})
        info = {"failed": fid, "built": built, "dropped": left[1:], "left_out": left, "skipped": rows,
                "message": d["message"], "hint": d["hint"], "source": rid, "evidence": "computed", "valid": True,
                "hang": {"feature": fid, "s": secs, "budget": hang.get("budget") or run.get("budget"),
                         "kind": kind}, "diagnosis": d["diagnosis"]}
        if s.get("parts_built"):
            info["parts"] = s["parts_built"]
        self.activity(None, "engine", f"Kept {', '.join(built)} after {fid or 'the build'} "
                      + ("crashed the kernel" if kind == "crash" else "did not finish")
                      + (f" ({float(secs):.1f} s)" if isinstance(secs, (int, float)) else ""), by="engine")
        return rid2, info

    @staticmethod
    def _kernel_error(i: dict) -> "StudioError":
        return StudioError(i.get("message", "Kernel failure"), i.get("hint", ""), status=422 if i.get("kind") == "recipe" else 500,
                           feature=i.get("feature"), params=i.get("params", []), kind=i.get("kind"),
                           **({"diagnosis": i["diagnosis"]} if i.get("diagnosis") else {}),
                           **({"hang": i["hang"]} if i.get("hang") else {}),
                           **({"site": i["site"]} if i.get("site") else {}),
                           **{k: i[k] for k in ("elapsed_s", "limit_s", "queued_s", "op", "size", "competing",
                                                 "predicted_s") if i.get(k) not in (None, [], {})})

    def _draft_sink(self, draft: str, name: str = ""):
        """on_progress for a build: each stage's mesh goes to .cache/drafts/<draft>.json (the last valid solid of the
        attempt) and is named in the activity log, so the build is visible before it is saved."""
        d = self.root / ".cache" / "drafts"
        f = d / f"{re.sub(r'[^A-Za-z0-9_-]', '', draft)[:64]}.json"
        self._prune_drafts(d)

        def sink(ev):
            if not isinstance(ev, dict) or ev.get("kind") != "stage":
                return
            try:
                d.mkdir(parents=True, exist_ok=True)
                body = {"draft": draft, "name": name, "ts": time.time(), "feature": ev["feature"], "index": ev["index"],
                        "at": ev.get("at", ev["index"]), "of": ev.get("of", 0), "label": ev.get("label", ""),
                        "bbox": ev["bbox"], "mesh": [{"feature": ev["feature"], "positions": ev["positions"],
                                                     "indices": ev["indices"]}]}
                tmp = f.with_suffix(".tmp")
                tmp.write_text(json.dumps(body), encoding="utf-8")
                fsutil.replace(tmp, f)
            except OSError:
                pass
            taskstore.note_draft(draft, ev["feature"], ev["index"], name)
            self.activity(None, "stage", f"Built {ev['feature']} (stage {ev['index']})" + (f" of {name}" if name else ""),
                          by="engine", draft=draft, stage=ev["feature"], index=ev["index"], at=ev.get("at", ev["index"]),
                          of=ev.get("of", 0), label=ev.get("label", ""), triangles=ev.get("triangles"))
        return sink

    @staticmethod
    def _prune_drafts(d: Path) -> None:
        """Drafts are the live stages of one attempt: keep the newest DRAFT_KEEP, none older than DRAFT_AGE_S."""
        try:
            files = sorted(d.glob("*.json"), key=lambda x: x.stat().st_mtime, reverse=True)
        except OSError:
            return
        now = time.time()
        for i, x in enumerate(files):
            try:
                if i >= DRAFT_KEEP or now - x.stat().st_mtime > DRAFT_AGE_S:
                    x.unlink(missing_ok=True)
            except OSError:
                pass

    def draft(self, draft: str) -> dict | None:
        """The last stage built for a draft (see _draft_sink), or None."""
        f = self.root / ".cache" / "drafts" / f"{re.sub(r'[^A-Za-z0-9_-]', '', draft)[:64]}.json"
        try:
            return json.loads(f.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return None

    def update_design(self, p: dict, source: str, note: str = "", values: dict | None = None, origin: str = "agent",
                      expect_head: int | None = None, language: str | None = None, partial: bool = False,
                      draft: str | None = None, lift_only: list | None = None) -> dict:
        """New revision with new source. Values for parameters that still exist carry over.

        partial: when a feature fails, save what built before it as a partial revision (release blocked) instead of
        refusing. Without it a failing feature makes no revision, and the head stays as it was. The literals lifted
        into parameters are kept on the revision as "lifted": [{feature, from, to, line}]."""
        sites: list = []
        if language is None:                       # keep the project's language unless told otherwise
            language = "openscad" if self.rid(p).startswith(SCAD_PREFIX) else "python"
        if language == "python":
            from . import featureprog
            from . import lift as lift_mod
            source = featureprog.strip_partial(source)
            source, lifted, _keys = lift_mod.auto(source, lift_only, report=sites)   # the literal written wins
            if lifted:
                values = {**lifted, **(values or {})}
        rid = self._load_design(source, language)
        new = self.recipes[rid]
        declared = [q.key for q in new.params]
        unknown = [k for k in (values or {}) if k not in declared]
        if unknown:                                   # refused before the build: a value the new source does not read
            raise unknown_params(unknown, declared)
        # The build runs outside the project lock (it can take minutes), so a rename or a note is never held up by
        # it; the lock is taken only to check that the head is still the one this source was built on, and to save.
        p = self.load(p["id"])
        if expect_head is not None and p["head"] != expect_head:
            raise moved_on(p, expect_head)
        built_on = p["head"]
        if True:
            head = self.rev(p)
            keep = {k: v for k, v in head["values"].items() if k in {q.key for q in new.params}}
            vals = {**new.defaults(), **keep, **{k: float(v) for k, v in (values or {}).items()}}
            vals = self._validate(rid, vals)
            self._check_assembly(rid, vals)
            prev = {x["feature"] for x in (head.get("partial") or {}).get("skipped", [])}
            rid, info = self._try_design(rid, vals, partial=partial and language == "python", p=p, draft=draft,
                                         name=p.get("name", ""), prev_skipped=prev)
            self.cancel_point("the new source was built but no revision was saved")
        with self.lock(p["id"]):
            fresh = self.load(p["id"])               # what changed meanwhile (a name, a note, an appearance) is kept
            if fresh["head"] != built_on:
                raise moved_on(fresh, built_on, building=True)
            p = fresh
            head = self.rev(p)
            new = self.recipes[rid]
            prov = {q.key: (head["provenance"][q.key] if q.key in head["provenance"] and q.key in keep
                            and not _changed(vals.get(q.key), keep[q.key])     # a new number drops the old evidence
                            and head["provenance"][q.key].get("source") != "assumed" else _initial_provenance(q)) for q in new.params}
            n = max(r["n"] for r in p["revisions"]) + 1
            old_keys = set(head["values"])
            added = sorted(set(vals) - old_keys)
            removed = sorted(old_keys - set(vals))
            summ = "Design source changed" + (f"; new: {', '.join(added)}" if added else "") + (f"; removed: {', '.join(removed)}" if removed else "")
            rev = {"n": n, "parent": head["n"], "ts": time.time(), "values": vals, "note": note.strip() or summ,
                   "summary": summ, "origin": origin, "provenance": prov, "recipe": rid, "touched": []}
            if info:
                rev["partial"] = info
            if self._tl.last_log:                     # per feature: built, loaded from its checkpoint, or skipped
                rev["build_log"] = self._tl.last_log
            if sites:                                 # what the code now says where a number was written
                rev["lifted"] = sites[:LIFTED_KEPT]
            p["revisions"].append(rev)
            p["head"], p["recipe"] = n, rid
            self.decide(p, "source", f"r{n}: {summ}.")
            if info:
                self.decide(p, "partial", f"r{n} is a partial build: {_partial_text(info)}.")
            self.save(p)
            from . import usage_signal                 # design outcomes for the local log (form/usage_signal.py)
            usage_signal.on_revision(self, p, rev)
        return self._board_follow(p)

    def _board_follow(self, p: dict) -> dict:
        """A design whose code holds a board that board_import read without a project gets that board (its model,
        files and drawing): the agent's own enclosure, written from the skeleton, is checked against it from here."""
        if p.get("board"):
            return p
        try:
            from .board import api as board_api
            if board_api.attach_staged(self, p):
                return self.load(p["id"])
        except Exception:                                # noqa: BLE001 - the design is saved; board_import can attach it
            pass
        return p

    # ---- live activity: what agents are doing, for the bench to follow ------------------------------
    def activity(self, pid: str | None, kind: str, text: str, by: str = "agent", **extra) -> dict:
        ev = {"ts": time.time(), "project": pid, "kind": kind, "text": text[:400], "by": by, **extra}
        # an agent run of a conversation (form/chat.py sets $FORM_CONVERSATION for its MCP server) names it, so the
        # app moves the view only for the conversation that is open and names the others (Store.qml follow)
        if not ev.get("conversation") and os.environ.get("FORM_CONVERSATION"):
            ev["conversation"] = os.environ["FORM_CONVERSATION"]
        f = self.root / ".activity.jsonl"
        try:
            with open(f, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(ev, default=str) + "\n")
            if f.stat().st_size > 2_000_000:                 # keep it small
                lines = f.read_text(encoding="utf-8").splitlines()[-2000:]
                f.write_text("\n".join(lines) + "\n", encoding="utf-8")
        except OSError:
            pass
        return ev

    def activity_since(self, ts: float = 0, limit: int = 60) -> list:
        f = self.root / ".activity.jsonl"
        if not f.exists():
            return []
        out = []
        for line in f.read_text(encoding="utf-8").splitlines()[-400:]:
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            if ev.get("ts", 0) > ts:
                out.append(ev)
        return out[-limit:]

    def source_text(self, p: dict, n: int | None = None) -> str | None:
        rid = self.rid(p, n)
        if not is_source(rid):
            f = Path(__file__).parent / "recipes" / f"{rid}.py"
        else:
            f = source_path(self.sources, rid)
        return f.read_text(encoding="utf-8") if f.exists() else None

    def _purpose_args(self, purpose, process) -> tuple[str, str]:
        pur = purpose_mod.normalise(purpose) if purpose not in (None, "") else purpose_mod.default(self.cfg)
        if pur is None:
            raise StudioError(f"Unknown purpose “{purpose}”.", "Use “print” (for 3D printing), “model” (just a 3D model) or “game” (a game asset).")
        pr = purpose_mod.normalise_process(process) if process not in (None, "") else ""
        if pr is None:
            raise StudioError(f"Unknown process “{process}”.", "Known: " + ", ".join(k for k in purpose_mod.PROCESSES if k) + ".")
        return pur, (pr if pur == "model" else "")

    def create(self, name: str, recipe_id: str, brief: str = "", values: dict | None = None, purpose: str | None = None,
               process: str | None = None) -> dict:
        if recipe_id not in self.recipes:
            raise StudioError("Unknown recipe.")
        pur, proc = self._purpose_args(purpose, process)
        r = self.recipes[recipe_id]
        unknown = [k for k in (values or {}) if k not in {q.key for q in r.params}]
        if unknown:                                 # checked before anything is written: a refusal leaves no folder
            raise unknown_params(unknown, [q.key for q in r.params])
        vals = self._validate(recipe_id, {**r.defaults(), **(values or {})})
        base = slugify(name)
        pid, i = base, 2
        while (self.root / pid).exists():
            pid, i = f"{base}-{i}", i + 1
        (self.root / pid / "artifacts").mkdir(parents=True)
        now = time.time()
        p = {"schema": SCHEMA, "id": pid, "name": (name or "").strip() or r.title or "Untitled design", "recipe": recipe_id, "created": now,
             "brief": {"text": brief, "references": []},
             "fit": dict(zip(("gap_min", "gap_max"), (r.fit or {}).get("window", (0.10, 0.80)))),
             "orientation": "as_modelled", "auto_slice": True, "purpose": pur,
             "revisions": [{"n": 1, "parent": None, "ts": now, "values": vals, "recipe": recipe_id,
                            "note": "First version of the design",
                            "origin": "recipe", "provenance": {pp.key: _initial_provenance(pp) for pp in r.params}}],
             "head": 1, "produced": {n: [] for n in NODES}, "decisions": [], "evidence": [], "approvals": []}
        from . import presets                       # a brief filled in from a template carries its answers
        filled = presets.attach(self.root, brief)
        if filled:
            p["brief"].update(filled)
        if proc:
            p["process"] = proc
        if pur == "model":
            p["decisions"].append({"ts": now, "rev": 1, "kind": "purpose", "text": "Purpose: just a 3D model, not for 3D printing"
                                   + (f" ({purpose_mod.PROCESSES[proc]['label']})." if proc else ".")})
        elif pur == "game":
            p["decisions"].append({"ts": now, "rev": 1, "kind": "purpose", "text": "Purpose: a game asset, not for 3D printing."})
        self.save(p)
        return p

    def rev(self, p: dict, n: int | None = None) -> dict:
        n = p["head"] if n is None else n
        for r in p["revisions"]:
            if r["n"] == n:
                return r
        raise StudioError(f"Revision r{n} does not exist.", status=404)

    def decide(self, p: dict, kind: str, text: str, **extra) -> None:
        p["decisions"].append({"ts": time.time(), "rev": p["head"], "kind": kind, "text": text, **extra})
        p["decisions"] = p["decisions"][-300:]

    # ---- keys and status -------------------------------------------------
    def geometry_key(self, p: dict | None, rid: str, values: dict, n: int | None = None) -> str:
        """The solid's key: the design's code, the kernel and the values (+ imported parts, + marks). The same for a
        draft and the revision it becomes, so the build a commit made is the one the pipeline, the view and every
        check use (the kernel also keys its B-rep store by content: form/brepstore.py)."""
        gk = H("geometry", rid, self.recipe_sha(rid), self.kernel_id(), values)
        if p is not None and self.uses_references(rid):    # the design reads imported parts: their bytes are inputs too
            gk = H(gk, self._refs_fp(p))
        mc = self.mark_context(p, rid, values, n) if p is not None else None
        if mc:                                         # label text and revision stamp are part of the solid
            gk = H(gk, "mark", mc)
        if p is not None:
            floor = self.finish_floor(p)
            if abs(floor - wallguard.DEFAULT_FLOOR) > 1e-9 and self._has_finish(rid):
                gk = H(gk, "floor", floor)           # a finish thinner than this floor is left out of the solid
        return gk

    def keys(self, p: dict, n: int | None = None) -> dict:
        r = self.rev(p, n)
        s = self.slicer_info(p=p)
        rid = self.rid(p, r["n"])
        recipe = self.recipes[rid]
        gk = self.geometry_key(p, rid, r["values"], r["n"])
        ek = H("exports", gk, p["orientation"], stl_tol(p))      # the standard preset keeps the old key
        if p.get("board"):                             # a board's drawing rides in the GLB and the photo: its version too
            from .board import view as board_view
            bfp = board_view.fingerprint(self, p)
            if bfp:
                ek = H(ek, "board", board_view.VERSION, bfp)
        fit_in = None
        if recipe.fit:
            fit_in = [p["fit"], self.calibration.fingerprint(self.profile(p)), r["provenance"].get(recipe.fit["mating"])]
        if purpose_mod.is_model(p):                    # a 3D model: no printer, nozzle or fit model enters its checks
            ck = H("checks", ek, purpose_mod.of(p), purpose_mod.process(p), checks_mod.CHECKS_VERSION)   # model | game
        else:
            pe = self.printer_env(p)
            ck = H("checks", ek, pe["envelope"], pe["margin"],
                   s.get("nozzle_mm", 0.4), checks_mod.CHECKS_VERSION, fit_in)
        if self._declares_assembly(recipe):            # the assembly checks' method and time budget shape their results
            from .assembly import ASSEMBLY_VERSION
            ck = H(ck, "assembly", ASSEMBLY_VERSION, self.assembly_budget())
        fc = self._freecad()
        if fc and not getattr(recipe, "mesh", False):  # an installed FreeCAD adds a re-import check
            ck = H(ck, "freecad", fc)
        extra = self._plate_inputs(p, recipe)          # per-part orientation and material, plate spacing (form/plates.py)
        if extra:
            ck = H(ck, "plates", extra)
        from . import materials as appearance_mod      # a chosen material adds its notes (none chosen: key unchanged)
        mfp = appearance_mod.fingerprint(p) if not purpose_mod.is_model(p) else None
        if mfp:
            ck = H(ck, "material", mfp)
        presets = {k: v["sha"] for k, v in s.get("presets", {}).items()} if s.get("available") else None
        sk = H("slice", ek, presets, slicer.version(s["app"], s.get("kind", "bambu")) if s.get("available") else None,
               *_slicer_tag(s))
        if extra:
            sk = H(sk, "plates", plates_mod.PLATES_VERSION, {k: v for k, v in extra.items() if k != "brief"})
        return {"geometry": gk, "exports": ek, "checks": ck, "slice": sk}

    @staticmethod
    def _declares_assembly(recipe) -> bool:
        from .recipes.base import Recipe
        f = getattr(type(recipe), "assembly", None)
        return f is not None and f is not Recipe.assembly

    def assembly_budget(self) -> float:
        """Seconds the assembly checks may take ([assembly].budget_s; a design's Assembly(budget_s=...) wins)."""
        try:
            return float((self.cfg.get("assembly") or {}).get("budget_s", 45))
        except (TypeError, ValueError):
            return 45.0

    def _assembly_checks(self, p, rev, keys, step=None) -> list:
        """The assembly checks in their own kernel call, with their own budget. Never fails the checks step: a kernel
        timeout or crash becomes a WARN row saying what was not checked."""
        budget = self.assembly_budget()
        try:
            recipe = self.recipe(p)
            spec = recipe.assembly(rev["values"]) if self._declares_assembly(recipe) else None
            if spec is not None and getattr(spec, "budget_s", None):
                budget = float(spec.budget_s)
        except Exception:
            spec = None
        if spec is None:
            return []

        def prog(d):
            if step is not None:
                step["progress"] = {k: d.get(k) for k in ("phase", "label", "done", "total", "value", "joint")}
                step["progress"]["seconds"] = round(time.perf_counter() - t0, 1)
        t0 = time.perf_counter()
        try:
            r = self._k("assembly", key=keys["geometry"], recipe_id=self.rid(p), values=rev["values"], budget_s=budget,
                        p=p, timeout=budget + 180, on_progress=prog)
        except StudioError as e:
            return [{"id": "asm_budget", "label": "Assembly checks finished in their time budget", "status": "WARN",
                     "value": "not finished", "evidence": "computed", "frame": None, "partial": True,
                     "detail": f"The assembly checks did not finish: {e} Nothing about how the parts meet or move "
                               "was verified in this run; the other checks are unaffected."}]
        if step is not None:
            step.pop("progress", None)
        return r.get("checks") or []

    def apath(self, p: dict, node: str, key: str) -> Path:
        base = self.dir(p["id"]) / "artifacts" / node
        return base / key if node in ("exports", "slice") else base / f"{key}.json"

    def _failed(self, p, node, key) -> Path:
        return self.dir(p["id"]) / "artifacts" / node / f"{key}.failed.json"

    def read(self, p: dict, node: str, key: str):
        path = self.apath(p, node, key)
        meta = path / "meta.json" if node in ("exports", "slice") else path
        if meta.exists():
            try:
                return json.loads(meta.read_text(encoding="utf-8"))
            except ValueError:
                return None
        return None

    def status(self, p: dict) -> dict:
        keys = self.keys(p)
        out, upstream_ok = {}, True
        for node in NODES:
            key = keys[node]
            hist = p["produced"].get(node, [])
            data = self.read(p, node, key)
            fail = self._failed(p, node, key)
            if data is not None:
                st = "current"
            elif fail.exists():
                st = "failed"
            elif any(h["ok"] for h in hist):
                st = "stale"
            else:
                st = "missing"
            entry = {"state": st, "key": key, "label": NODE_LABEL[node], "blocked": not upstream_ok and st != "current"}
            if st == "failed":
                entry["error"] = json.loads(fail.read_text(encoding="utf-8"))
            if st == "stale":
                last = next(h for h in reversed(hist) if h["ok"])
                entry["last_rev"], entry["last_key"] = last["rev"], last["key"]
            if st == "current":
                made = next((h for h in reversed(hist) if h["key"] == key), None)
                entry["made"] = made["ts"] if made else None
            out[node] = entry
            upstream_ok = upstream_ok and st == "current"
        mode = self.slice_mode(p)
        if not mode["on"]:                             # Design only: the slice is not part of this design's outputs
            out["slice"] = {"state": "off", "key": keys["slice"], "label": NODE_LABEL["slice"], "blocked": False, "off": mode}
        elif not self.slicer_info(p=p).get("available"):
            out["slice"]["unavailable"] = self.slicer_info(p=p).get("reason")
        return out

    def approval_state(self, p: dict, status: dict | None = None) -> dict:
        status = status or self.status(p)
        keys = {n: status[n]["key"] for n in NODES}
        last = p["approvals"][-1] if p["approvals"] else None
        # an agent asked for this revision to be released (request_release): the work waits on a person's approval
        req = p.get("release_requested")
        req = req if isinstance(req, dict) and req.get("rev") == p["head"] else None
        if last and last["keys"] == keys:
            return {"state": "approved", "rev": last["rev"], "ts": last["ts"], "release": last["release"]}
        extra = {"requested": req} if req else {}
        if last:
            changed = [NODE_LABEL[n] for n in NODES if last["keys"].get(n) != keys[n]]
            return {"state": "superseded", "rev": last["rev"], "ts": last["ts"], "release": last["release"],
                    "changed": changed, **extra}
        return {"state": "none", **extra}

    def request_release(self, p: dict, by: str = "agent") -> dict:
        """Say that the head revision waits for a person's approval (the agent cannot approve). The app shows the
        waiting ring on Approve until it is approved or the head moves on."""
        with self.lock(p["id"]):
            p = self.load(p["id"])
            p["release_requested"] = {"rev": p["head"], "ts": time.time(), "by": by}
            self.save(p)
            return p["release_requested"]

    # ---- kernel wrappers -------------------------------------------------
    def _validate(self, recipe_id, values):
        try:
            return self.recipes[recipe_id].validate(values)
        except Exception as e:
            pub = e.public() if hasattr(e, "public") else {"message": str(e)}
            raise StudioError(pub["message"], pub.get("hint", ""), feature=pub.get("feature"), params=pub.get("params", []), kind="recipe")

    # A design's tessellated view, kept on disk: the CAD kernel takes seconds per design, and Home and the workspace
    # would otherwise rebuild every one at each start. The name holds everything the view depends on.
    VIEW_CACHE_MAX = 400

    def _view_cache_file(self, op, kw):
        if op != "view" or not kw.get("key"):
            return None
        from . import __version__
        from .pkgver import version
        b123 = version("build123d", "?")
        sig = H(kw["key"], kw.get("recipe_id"), kw.get("values"), kw.get("tol"), kw.get("dock_mass_g"), kw.get("_mark"),
                kw.get("_refs"), bool(kw.get("pick")), self.recipe_sha(kw["recipe_id"]) if kw.get("recipe_id") else "",
                __version__, b123)
        return self.root / ".cache" / "views" / f"{sig}.json"

    def _view_cache_put(self, f, out):
        from . import fsutil
        try:
            f.parent.mkdir(parents=True, exist_ok=True)
            tmp = f.with_suffix(".tmp")
            tmp.write_text(json.dumps(out), encoding="utf-8")
            fsutil.replace(tmp, f)
            files = sorted(f.parent.glob("*.json"), key=lambda x: x.stat().st_mtime)
            for old in files[:-self.VIEW_CACHE_MAX]:          # the oldest go first; a miss only costs a rebuild
                old.unlink(missing_ok=True)
        except OSError:
            pass

    def predicted_build_s(self, p: dict | None = None, rid: str | None = None) -> float:
        """Seconds a whole build of this design is expected to take on a quiet machine: the longest of its recent
        builds (this process, else the project's newest solids on disk), else a per-feature prior
        (DEADLINE_PER_FEATURE). The longest, not the last: a build that loaded its features from checkpoints, or
        left one out, took a fraction of what the next one that builds them all again takes (t10: a gearbox built in
        213 s, then an edit that moved a feature rebuilt it all inside a 180 s limit and lost its screws)."""
        for k in (rid, (p or {}).get("id")):
            if k and k in self._build_cost:
                return self._build_cost[k]
        if p is not None:
            try:
                files = sorted((self.dir(p["id"]) / "artifacts" / "geometry").glob("*.json"),
                               key=lambda f: f.stat().st_mtime, reverse=True)
                seen = []
                for f in files[:3]:
                    d = json.loads(f.read_text(encoding="utf-8"))
                    t = (d.get("timing") or {}).get("build_s")
                    if isinstance(t, (int, float)) and not d.get("skipped"):
                        seen.append(float(t))
                if seen:
                    self._build_cost[p["id"]] = max(seen)
                    return max(seen)
            except (OSError, ValueError, StudioError):
                pass
        try:
            n = len(getattr(self.recipes[rid], "features", None) or []) if rid else 0
        except Exception:
            n = 0
        return DEADLINE_PRIOR_S + speed.scale(DEADLINE_PER_FEATURE * n, self.root)

    def size_of(self, p: dict | None) -> dict:
        """The size of a design as the kernel last measured it: {"solids", "faces", "triangles"} from the newest
        geometry summary on disk (the head's when it is built), {} when it was never built. Cached per summary file."""
        if not p:
            return {}
        try:
            d = self.dir(p["id"]) / "artifacts" / "geometry"
            try:
                key = self.keys(p)["geometry"]
                f = d / f"{key}.json"
                files = [f] if f.is_file() else []
            except Exception:                        # noqa: BLE001 - a design that does not build has no keys
                files = []
            if not files:
                files = sorted(d.glob("*.json"), key=lambda x: x.stat().st_mtime, reverse=True)[:1]
            if not files:
                return {}
            f = files[0]
            ck = (str(f), f.stat().st_mtime_ns)
            got = self._size_cache.get(ck)
            if got is not None:
                return got
            g = json.loads(f.read_text(encoding="utf-8"))
        except (OSError, ValueError, StudioError):
            return {}
        log = g.get("build_log") or []
        solids = next((int(e["solids"]) for e in reversed(log) if isinstance(e, dict)
                       and isinstance(e.get("solids"), int) and e.get("status") != "skipped"), None)
        if solids is None:
            try:
                solids = int(getattr(self.recipe(p), "solids", 1) or 1)
            except Exception:                        # noqa: BLE001
                solids = 1
        out = {"solids": solids, "faces": int(g.get("faces") or 0), "triangles": int(g.get("triangles") or 0)}
        self._size_cache[ck] = out
        return out

    def design_kind(self, p: dict | None, size: dict | None = None) -> str:
        """assembly, organic, mesh or prismatic (form/metrics.py), for grouping what was learned."""
        from . import metrics
        try:
            recipe = self.recipe(p) if p else None
        except Exception:                            # noqa: BLE001
            recipe = None
        return metrics.kind_of(p, recipe, size if size is not None else self.size_of(p))

    def deadline(self, op: str, p: dict | None = None, rid: str | None = None) -> float:
        """A kernel call's time limit on a quiet machine: the larger of two predictions, within
        [DEADLINE_MIN, DEADLINE_MAX].
        - From the build (the call may have to build the solid): DEADLINE_FACTOR times the predicted build plus
          DEADLINE_PAD; ANALYSE_FACTOR more for the checks, which mesh, sample and measure the whole solid.
        - From the geometry (solids, faces, triangles of the last build), for an operation whose time follows the
          size (SIZED_OPS): SIZE_FACTOR times what such work took on this computer (form/metrics.py: the 90th
          percentile per face equivalent, nearest size class first; a prior until it has seen two) plus DEADLINE_PAD.
        A call that finds the solid built (the kernel's B-rep store) finishes far inside it."""
        est = self.predicted_build_s(p, rid)
        f = DEADLINE_FACTOR * (ANALYSE_FACTOR if op == "analyse" else 1.0)
        t = f * est + DEADLINE_PAD
        if op in SIZED_OPS and p is not None:
            size = self.size_of(p)
            if size:
                from . import metrics
                e = metrics.estimate(self.root, op, size, self.design_kind(p, size))
                t = max(t, SIZE_FACTOR * e["seconds"] + DEADLINE_PAD)
        return float(min(speed.scale(DEADLINE_MAX, self.root), max(DEADLINE_MIN, t)))

    def floor_for(self, base: float, p: dict | None, rid: str | None = None) -> float:
        """A pipeline step's floor for this design: `base` for one part, one more `base` for each FLOOR_SOLIDS solids
        and each FLOOR_FACES faces of its last build (at most FLOOR_MAX_FACTOR times), and never under what its
        measured build takes (twice the longest build plus DEADLINE_PAD: the step may have to build it again)."""
        size = self.size_of(p) if p is not None else {}
        solids = float(size.get("solids") or 1)
        faces = float(size.get("faces") or 0)
        factor = min(FLOOR_MAX_FACTOR, 1.0 + max(0.0, solids - 1) / FLOOR_SOLIDS + faces / FLOOR_FACES)
        build = 2.0 * self.predicted_build_s(p, rid) + DEADLINE_PAD if p is not None else 0.0
        return float(min(speed.scale(DEADLINE_MAX, self.root), max(base * factor, build)))

    def limit_why(self, op: str, p: dict | None) -> str:
        """In words, what a deadline was sized from (for a timeout message)."""
        size = self.size_of(p) if p is not None and op in SIZED_OPS else {}
        if not size:
            return "sized from the build time"
        from . import metrics
        e = metrics.estimate(self.root, op, size, self.design_kind(p, size))
        return (f"sized for {size.get('solids', 1)} solids and {size.get('faces', 0)} faces"
                + (f" from {e['n']} earlier runs here" if e["source"] == "learned" else ""))

    def build_timeout(self, p: dict | None = None, rid: str | None = None) -> float:
        """The time limit of a build that makes or changes a revision: BUILD_TIMEOUT for a design never built, else
        the deadline its own measured build cost gives (3 x the longest recent build + DEADLINE_PAD), whichever is
        longer. A design that takes 213 s to build is never given 180 s."""
        base = speed.scale(BUILD_TIMEOUT, self.root)
        if p is None:
            return base
        return max(base, self.deadline("summary", p, rid))

    def _note_cost(self, p, rid, out) -> None:
        """Keep what a build cost, for deadline(): the longest seen per source and per design. A build with features
        left out says nothing about the whole build, and a build that loaded checkpoints is not allowed to shrink it."""
        t = (out.get("timing") or {}).get("build_s") if isinstance(out, dict) else None
        if isinstance(t, (int, float)) and not out.get("skipped"):
            for k in (rid, (p or {}).get("id")):
                if k:
                    self._build_cost[k] = max(float(t), self._build_cost.get(k, 0.0))

    def _k(self, op, timeout=None, p=None, refs=None, rev=None, **kw):
        """One kernel call. With p (the project), a design that reads imported parts gets their paths, and a
        design with marks gets the label text and the revision (rev, or the one the values belong to).
        timeout: seconds on a quiet machine; None: deadline() from the design's predicted build cost."""
        self.cancel_point()
        force = bool(kw.pop("_force", False))          # run even when its size says it will not fit (_fits_or_refuse)
        sized = timeout is None
        if sized:
            timeout = self.deadline(op, p, kw.get("recipe_id"))
        floor = kw.pop("_floor", None)              # a design built before its project exists (create_design)
        if p is None and floor is not None:
            kw["_mark"] = {"wall_floor": floor}
        if p is not None and kw.get("recipe_id"):
            vals = kw.get("values") if kw.get("values") is not None else kw.get("base")
            mc = self.mark_context(p, kw["recipe_id"], vals, rev) if isinstance(vals, dict) else None
            if mc and "key" in kw:
                kw["key"] = f"{kw['key']}-{H(mc)}"
            nz = self.slicer_info(p=p).get("nozzle_mm")
            ctx = {**(mc or {}), **({"nozzle": nz} if nz else {}), "wall_floor": self.finish_floor(p)}
            if ctx:
                kw["_mark"] = ctx
        wf = (kw.get("_mark") or {}).get("wall_floor")
        if wf is not None and abs(wf - wallguard.DEFAULT_FLOOR) > 1e-9 and "key" in kw \
                and self._has_finish(kw.get("recipe_id") or ""):
            kw["key"] = f"{kw['key']}-f{wf:g}"        # the worker's model cache: a finish may be left out at this floor
        if refs is None and p is not None and self.uses_references(kw.get("recipe_id", "")):
            refs = self.reference_paths(p)
        if refs:
            kw["_refs"] = refs
            if "key" in kw:
                kw["key"] = f"{kw['key']}-{H(sorted((k, sha_file(Path(v))) for k, v in refs.items()))}"
        cache = self._view_cache_file(op, kw)
        if cache is not None and cache.is_file():
            try:
                return json.loads(cache.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                pass
        if p is not None and "_why" not in kw:
            try:                                     # a limit the caller set is its own, not sized from the build
                kw["_why"] = self.limit_why(op, p) if sized else "the fixed limit of this operation"
            except Exception:                        # noqa: BLE001 - only words for a message
                pass
        if p is not None and op in PREDICTED_OPS and not force:
            self._fits_or_refuse(op, p, timeout)
        from . import progress as progress_mod
        t0 = time.monotonic()
        tok = progress_mod.kernel(op, p.get("id") if p else None, timeout)
        try:
            out = self.kernel.call(op, timeout=timeout, **kw)
            if cache is not None and isinstance(out, dict):
                self._view_cache_put(cache, out)
            self._note_cost(p, kw.get("recipe_id"), out)
            self._learn(op, p, time.monotonic() - t0, True, None, out)
            return out
        except KernelFailure as e:
            if e.info.get("kind") == "timeout":
                self._learn(op, p, float(e.info.get("elapsed_s") or timeout), False,
                            float(e.info.get("limit_s") or timeout))
                try:                                 # what else ran meanwhile, and the design's size (form/recovery.py)
                    e.info["competing"] = progress_mod.others(tok)
                    e.info["op"] = op
                    if p is not None:
                        e.info["size"] = self.size_of(p)
                except Exception:                    # noqa: BLE001 - only words for the message
                    pass
            raise self._kernel_error(e.info)
        finally:
            progress_mod.kernel_done(tok)

    def predicted_s(self, op: str, p: dict | None) -> dict | None:
        """{"seconds", "source": "learned" | "prior", "n"}: what this operation is likely to take for this design here
        (the median of what was measured for its size class, a prior until then: form/metrics.py); None for a design
        never built."""
        size = self.size_of(p) if p is not None else {}
        if not size:
            return None
        from . import metrics
        return metrics.estimate(self.root, op, size, self.design_kind(p, size), q=0.5)

    def _fits_or_refuse(self, op: str, p: dict, limit: float) -> None:
        """Refuse at once, before queueing behind other work, a call this design's size says will not finish within
        its limit: what such calls took here (learned) is past the limit, or even the prior is past DEADLINE_MAX. A
        prior alone never refuses a call inside DEADLINE_MAX (it is not calibrated for every operation). The refusal
        is a timeout with the prediction, so the caller gets the cheaper next calls (form/recovery.py)."""
        e = self.predicted_s(op, p)
        if e is None:
            return
        pred = float(e["seconds"])
        if pred <= limit or (e.get("source") != "learned" and pred <= speed.scale(DEADLINE_MAX, self.root)):
            return
        size = self.size_of(p)
        from .progress import _say
        raise StudioError(
            f"{_say(op)} of this design would take about {pred:.0f} s here ({size.get('solids', 1)} solids, "
            f"{size.get('faces', 0)} faces, from what such work took on this computer), past its {limit:.0f} s limit: "
            "it was not started.",
            "Work on one part, or a cheaper form of the request; pass force=True to start it anyway.",
            status=504, kind="timeout", op=op, predicted_s=round(pred, 1), limit_s=round(limit, 1), size=size,
            not_started=True)

    def _learn(self, op: str, p: dict | None, seconds: float, ok: bool, limit: float | None = None, out=None) -> None:
        """Write the time a kernel call took, with the design's size, to the local metrics (form/metrics.py). A call
        that found its model built (a cache hit, under a second) says nothing about the work and is not kept."""
        if p is None or (ok and seconds < 1.0):
            return
        try:
            from . import metrics
            size = self.size_of(p)
            if not size and isinstance(out, dict) and out.get("faces"):
                size = {"faces": out.get("faces"), "triangles": out.get("triangles"), "solids": 1}
            if not size:
                return
            q = float(getattr(self.kernel, "last_queued", 0.0) or 0.0)
            metrics.record(self.root, "build" if op in ("summary", "view") else op, max(0.0, seconds - q), ok, size,
                           self.design_kind(p, size), timeout=limit, queued=q)
        except Exception:                            # noqa: BLE001 - learning never breaks a call
            pass

    def view(self, p: dict, n: int | None = None, tol=0.03, timeout: float | None = None, pick: bool = False) -> dict:
        r = self.rev(p, n)
        gk = self.keys(p, r["n"])["geometry"]
        v = self._k("view", key=gk, recipe_id=self.rid(p, r["n"]), values=r["values"], tol=tol,
                    dock_mass_g=self._sliced_mass(p, r["n"]), p=p, rev=r["n"], timeout=timeout, pick=bool(pick))
        v["companions"] = (v.get("companions") or []) + self.reference_companions(p)
        from . import sequence                    # a computed assembly sequence: explode along it (nothing computed here)
        return sequence.annotate_view(self, p, v, r["n"])

    def _sliced_mass(self, p, n=None):
        try:
            meta = self.read(p, "slice", self.keys(p, n)["slice"])
            return float(meta["filament_g"]) if meta and meta.get("filament_g") else None
        except StudioError:
            return None

    def fit(self, p: dict, values: dict | None = None, provenance: dict | None = None) -> dict | None:
        r = self.rev(p)
        recipe = self.recipe(p)
        corr = self.calibration.correction(self.profile(p))
        return fit_mod.analyse(recipe, values or r["values"], provenance or r["provenance"], p["fit"], corr)

    def preview(self, p: dict, values: dict) -> dict:
        """Uncommitted candidate: real geometry, plus what committing it would touch."""
        unknown = [k for k in values if k not in self.rev(p)["values"]]
        if unknown:
            raise unknown_params(unknown, self.rev(p)["values"])
        vals = {**self.rev(p)["values"], **{k: float(v) for k, v in values.items()}}
        key = self.geometry_key(p, self.rid(p), vals)
        t0 = time.perf_counter()
        v = self._k("view", key=key, recipe_id=self.rid(p), values=vals, tol=SOLID_TOL, p=p)
        v["companions"] = (v.get("companions") or []) + self.reference_companions(p)
        v["impact"] = self.impact(p, vals, v)
        v["fit"] = self.fit(p, v["values"])
        v["round_trip_s"] = round(time.perf_counter() - t0, 4)
        return v

    def head_summary(self, p: dict, n=None) -> dict:
        r = self.rev(p, n)
        gk = self.keys(p, r["n"])["geometry"]
        cached = self.read(p, "geometry", gk)
        return cached or self._k("summary", key=gk, recipe_id=self.rid(p, r["n"]), values=r["values"], p=p, rev=r["n"])

    def impact(self, p: dict, vals: dict, cand: dict, base_rev: int | None = None) -> dict:
        """What a change touches: parameters, features, interfaces, artifacts."""
        r = self.rev(p, base_rev)
        recipe = self.recipe(p)
        base = self.head_summary(p, r["n"])
        changed = [{"key": k, "label": recipe.spec(k).label, "unit": recipe.spec(k).unit, "from": r["values"][k], "to": vals[k],
                    "group": recipe.spec(k).group}
                   for k in r["values"] if abs(vals.get(k, r["values"][k]) - r["values"][k]) > 1e-9]
        feats = []
        labels = {f.id: f for f in recipe.features}
        for fid in labels:
            a, b = base["signature"].get(fid), cand["signature"].get(fid)
            if a != b:
                if a is None or b is None:
                    kind = "added" if a is None else "removed"
                else:
                    span = lambda s: [h - l for l, h in zip(s["lo"], s["hi"])]
                    same_size = all(abs(x - y) < 1e-3 for x, y in zip(span(a), span(b)))
                    same_place = a["lo"] == b["lo"] and a["hi"] == b["hi"]
                    same_area = abs(a["area"] - b["area"]) < 1e-3
                    kind = "moved" if (same_size and same_area and not same_place) else ("trimmed" if same_size and same_place else "resized")
                feats.append({"id": fid, "label": labels[fid].label, "role": labels[fid].role,
                              "change": kind,
                              "area_delta": (b["area"] if b else 0) - (a["area"] if a else 0)})
        bd = {d["key"]: d for d in base["derived"]}
        derived = [{"key": d["key"], "label": d["label"], "unit": d["unit"], "from": bd[d["key"]]["value"], "to": d["value"],
                    "interface": bool(d.get("interface"))}
                   for d in cand["derived"] if d["key"] in bd and _changed(d["value"], bd[d["key"]]["value"])]
        metrics = [{"key": "volume", "label": "Material volume", "unit": "cm³", "from": base["volume_mm3"] / 1000, "to": cand["volume_mm3"] / 1000}]
        bs, cs = base.get("statics") or {}, cand.get("statics") or {}
        for k, (label, unit) in STATICS_LABELS.items():
            if isinstance(bs.get(k), (int, float)) and isinstance(cs.get(k), (int, float)):
                metrics.append({"key": k, "label": label, "unit": unit, "from": bs[k], "to": cs[k]})
        f0, f1 = self.fit(p, r["values"]), self.fit(p, cand["values"])
        if f0 and f1 and abs(f0["yield"] - f1["yield"]) > 1e-4:
            metrics.append({"key": "fit", "label": "Modelled fit yield", "unit": "%", "from": f0["yield"] * 100, "to": f1["yield"] * 100})
        geometry_changes = bool(feats) or any(c["group"] != "brief" or True for c in changed) and cand["signature"] != base["signature"]
        invalid = []
        if changed:
            invalid = [NODE_LABEL[n] for n in NODES]          # values enter the geometry key
        ap = self.approval_state(p)
        return {"params": changed, "features": feats, "derived": derived, "metrics": metrics,
                "interfaces_touched": [d["label"] for d in derived if d["interface"]],
                "geometry_changes": geometry_changes, "invalidates": invalid,
                "revokes_approval": bool(changed) and ap["state"] == "approved"}

    # ---- mutations -------------------------------------------------------
    def commit(self, p: dict, values: dict, note: str = "", origin: str = "user", provenance: dict | None = None,
               expect_head: int | None = None, partial: bool = False) -> dict:
        """Save new values as a revision once they build. A FeatureDesign feature that no longer builds with them
        (an error, or a postcondition it promised with expects= that the new values miss) is refused with its
        diagnosis, as create_design refuses it; partial=True saves the revision with that feature left out, flagged
        and with release blocked. Features the head already left out stay left out."""
        with self.lock(p["id"]):
            p = self.load(p["id"])                 # another process may have committed since p was read
            if expect_head is not None and p["head"] != expect_head:
                raise moved_on(p, expect_head, "Read the project again, check what changed, then re-apply your edit.")
            head = self.rev(p)
            # checked against the head: update_design may have added Params after the first revision
            unknown = [k for k in values if k not in head["values"]]
            if unknown:
                raise unknown_params(unknown, head["values"])
            check_provenance(provenance, head["values"])
            vals = {**head["values"], **values}
            prov = {k: dict(v) for k, v in head["provenance"].items()}
            for k in vals:                     # a new number is not the one that was measured or specified: assumed,
                if k not in (provenance or {}) and k in head["values"] and _changed(vals[k], head["values"][k]):
                    prov[k] = {"source": "assumed"}                      # unless its provenance comes with it
            for k, v in (provenance or {}).items():
                if k in prov and isinstance(v, dict) and v.get("source") in fit_mod.SIGMA_BY_SOURCE:
                    prov[k] = {kk: v[kk] for kk in PROVENANCE_KEYS if kk in v}
            if vals == head["values"] and prov == head["provenance"]:
                raise StudioError("Nothing changed.", "Edit a parameter or its provenance first.")
            key = self.geometry_key(p, self.rid(p), vals)
            cand = self._k("summary", key=key, recipe_id=self.rid(p), values=vals, tol=SOLID_TOL, p=p)   # must build before it becomes a revision
            prev = {x["feature"] for x in (head.get("partial") or {}).get("skipped", [])}
            part = self._skips(cand, partial, prev)
            imp = self.impact(p, cand["values"], cand)
            n = max(r["n"] for r in p["revisions"]) + 1
            auto = ", ".join(f"{c['label']} {c['from']:g} → {c['to']:g} {c['unit']}" for c in imp["params"]) or "Provenance updated"
            p["revisions"].append({"n": n, "parent": head["n"], "ts": time.time(), "values": cand["values"], "recipe": self.rid(p), "note": note.strip() or auto,
                                   "summary": auto, "origin": origin, "provenance": prov,
                                   "touched": [f["id"] for f in imp["features"]],
                                   # per feature: built, or loaded from its checkpoint (a FeatureDesign)
                                   **({"build_log": cand["build_log"]} if cand.get("build_log") else {}),
                                   **({"partial": part} if part else {})})
            p["head"] = n
            if part and part.get("failed") and part["failed"] not in prev:
                self.decide(p, "partial", f"r{n} is a partial build: {_partial_text(part)}.")
            if imp["revokes_approval"]:
                self.decide(p, "approval", f"r{n} supersedes approved r{head['n']}; the release of r{head['n']} no longer describes the current design.")
            self.save(p)
            from . import usage_signal                 # design outcomes for the local log (form/usage_signal.py)
            usage_signal.on_revision(self, p, p["revisions"][-1])
            return p

    def checkout(self, p: dict, n: int) -> dict:
        with self.lock(p["id"]):
            p = self.load(p["id"])
            self.rev(p, n)
            if n != p["head"]:
                self.decide(p, "checkout", f"Switched head from r{p['head']} to r{n}.")
                from . import usage_signal             # back to an earlier revision: an undo (form/usage_signal.py)
                usage_signal.on_checkout(p, n, p["head"], self)
                p["head"] = n
                p["recipe"] = self.rid(p, n)
                self.save(p)
            return p

    def settings(self, p: dict, body: dict) -> dict:
        with self.lock(p["id"]):
            p = self.load(p["id"])
            if "orientation" in body:
                from . import analysis             # named orientations, or "down:x,y,z" from the orientation finder
                if not analysis.valid_orientation(body["orientation"]):
                    raise StudioError("Unknown orientation.", "Use one of: " + ", ".join(analysis.NAMED) + ", or a "
                                      "“down:x,y,z” id from suggest_orientation / `form orient`.")
                if body["orientation"] != p["orientation"]:
                    self.decide(p, "orientation", f"Print orientation set to “{analysis.orientation_label(body['orientation'])}”.")
                p["orientation"] = body["orientation"]
            if "fit" in body:
                lo, hi = float(body["fit"]["gap_min"]), float(body["fit"]["gap_max"])
                if not (-1 <= lo < hi <= 5):
                    raise StudioError("The acceptance window needs a minimum below its maximum.", "Typical sliding fits: 0.10–0.80 mm total gap.")
                p["fit"] = {"gap_min": lo, "gap_max": hi}
            if "export_quality" in body:              # a named export preset (EXPORT_PRESETS): the STL's chord tolerance
                q = str(body["export_quality"] or "standard")
                if q not in EXPORT_PRESETS:
                    raise StudioError(f"Unknown export quality “{q}”.", "Use one of: " + ", ".join(EXPORT_PRESETS) + ".")
                if q != (p.get("export_quality") or "standard"):
                    self.decide(p, "export_quality", f"STL exported at {EXPORT_PRESETS[q]['label'].lower()} quality "
                                f"({EXPORT_PRESETS[q]['stl_tolerance_mm']:g} mm chord).")
                if q == "standard":
                    p.pop("export_quality", None)
                else:
                    p["export_quality"] = q
            if "auto_slice" in body:
                p["auto_slice"] = bool(body["auto_slice"])
            if "auto_run" in body:
                p["auto_run"] = bool(body["auto_run"])
            if "print_overrides" in body:             # infill / wall count over the process preset; {} clears
                ov = {}
                for k, v in (body["print_overrides"] or {}).items():
                    if k not in self.OVERRIDE_KEYS:
                        raise StudioError(f"Unknown print setting “{k}”.", "Known: infill (percent), walls (count), layer (mm).")
                    v = float(v)
                    if not ((k == "infill" and 0 <= v <= 100) or (k == "walls" and 1 <= v <= 20) or (k == "layer" and 0.04 <= v <= 0.4)):
                        raise StudioError(f"{k} {v:g} is out of range.", "Infill 0–100 %, walls 1–20, layer 0.04–0.4 mm.")
                    ov[k] = v
                if ov != (p.get("print_overrides") or {}):
                    self.decide(p, "print_settings", ("Print settings over the slicer's process: "
                                + ", ".join(f"infill {v:g}%" if k == "infill" else f"{v:g} mm layers" if k == "layer" else f"{v:g} walls"
                                            for k, v in ov.items()) + ".")
                                if ov else "Print settings: the slicer's process as it is.")
                if ov:
                    p["print_overrides"] = ov
                else:
                    p.pop("print_overrides", None)
            if "design_only" in body:
                on = bool(body["design_only"]) if not isinstance(body["design_only"], str) else \
                    body["design_only"].strip().lower() in ("1", "true", "yes", "on")
                if on != bool(p.get("design_only")):
                    self.decide(p, "design_only", "Design only: this design is not sliced." if on else "Slicing turned on for this design.")
                p["design_only"] = on
            if "purpose" in body or "process" in body:  # what the design is for (form/purpose.py)
                pur = purpose_mod.normalise(body["purpose"]) if "purpose" in body else purpose_mod.of(p)
                if pur is None:
                    raise StudioError(f"Unknown purpose “{body['purpose']}”.", "Use “print” (for 3D printing), “model” (just a 3D model) or “game” (a game asset).")
                proc = purpose_mod.normalise_process(body["process"]) if "process" in body else purpose_mod.process(p)
                if proc is None:
                    raise StudioError(f"Unknown process “{body['process']}”.", "Known: " + ", ".join(k for k in purpose_mod.PROCESSES if k) + ".")
                proc = proc if pur == "model" else ""
                if pur != purpose_mod.of(p) or proc != purpose_mod.process(p):
                    self.decide(p, "purpose", "Purpose: for 3D printing." if pur == "print" else
                                "Purpose: a game asset, not for 3D printing." if pur == "game" else
                                "Purpose: just a 3D model, not for 3D printing"
                                + (f" ({purpose_mod.PROCESSES[proc]['label']})." if proc else "."))
                p["purpose"] = pur
                if proc:
                    p["process"] = proc
                else:
                    p.pop("process", None)
            if "material" in body:                     # the whole design's material (form/materials.py); "" clears it
                m = str(body["material"] or "").strip()
                if m and not materials_mod.normalise(m):
                    raise StudioError(f"Unknown material “{m}”.", "Known: " + ", ".join(materials_mod.MATERIALS) + ".")
                m = materials_mod.normalise(m) or ""
                if m != (p.get("material") or ""):
                    self.decide(p, "material", f"Material: {m}." if m else "Material: the selected filament.")
                if m:
                    p["material"] = m
                else:
                    p.pop("material", None)
            if "brief" in body:
                p["brief"]["text"] = str(body["brief"])[:8000]
            if "name" in body and str(body["name"]).strip():
                p["name"] = str(body["name"]).strip()[:80]
            if "mark_text" in body:                    # label text for designs with marks; empty = the project name
                from . import marks
                text = marks.clean(str(body["mark_text"] or ""))
                if text != (p.get("mark_text") or ""):
                    self.decide(p, "mark", f"Label text set to “{text or p['name']}”.")
                p["mark_text"] = text
            self.save(p)
            return p

    # ---- pipeline --------------------------------------------------------
    def _record(self, p, node, key, ok, error=None, rev=None):
        p["produced"].setdefault(node, []).append({"key": key, "rev": p["head"] if rev is None else rev, "ts": time.time(), "ok": ok})
        p["produced"][node] = p["produced"][node][-60:]
        fail = self._failed(p, node, key)
        fail.parent.mkdir(parents=True, exist_ok=True)
        if ok:
            fail.unlink(missing_ok=True)
        else:
            fail.write_text(json.dumps(error, indent=1), encoding="utf-8")

    def run(self, pid: str, nodes: list | None = None, force: bool = False, supersede: bool = False,
            quiet_s: float = 0.0) -> str:
        """Start a pipeline job (exports, checks, slice) for the head; returns its id at once.
        supersede: this run replaces the project's earlier runs in this process: they are cancelled, an export in
        progress is stopped in the kernel (a newer head makes it worthless), and their records say which job
        replaced them. quiet_s: wait this long before starting (an agent that commits again within it supersedes this
        run, so a burst of edits exports only the last head)."""
        job = {"id": uuid.uuid4().hex[:10], "project": pid, "state": "running", "started": time.time(), "steps": []}
        if quiet_s > 0:
            job["quiet_until"] = time.time() + quiet_s
        sig = self._run_sig(pid, nodes, force)
        if sig:
            job["head"], job["sig"] = sig
        if supersede:
            mine = [old for old in list(getattr(self.jobs, "_mem", {}).values())
                    if old.get("project") == pid and old.get("state") == "running" and old.get("id") != job["id"]
                    and old.get("kind", "pipeline") == "pipeline"]     # a photo or a study is not a pipeline run
            # the same work already running (same head, same output keys, same nodes): an agent polling run_pipeline
            # on a design slower than its wait_s must find that run, not restart it on every call
            same = next((old for old in mine if sig and old.get("sig") == sig[1]
                         and not self.jobs.cancel_requested(old["id"])), None)
            if same is not None:
                if same.get("quiet_until"):           # a caller that wants it now starts it now
                    same["quiet_until"] = min(same["quiet_until"], time.time() + max(0.0, quiet_s))
                for old in mine:
                    if old is not same:
                        self._supersede(old, same["id"])
                return same["id"]
            for old in mine:
                self._supersede(old, job["id"])
        self.jobs[job["id"]] = job                           # written to <data>/.tasks/jobs (form/taskstore.py)
        jid = job["id"]
        taskstore.child("pipeline", jid, pid, lambda: self.cancel_job(jid), lambda: job["state"] != "running",
                        lambda: self._job_text(job))
        t = threading.Thread(target=self._run, args=(job, nodes, force), daemon=True)
        for k, old in list(self._job_threads.items()):
            if not old.is_alive():
                self._job_threads.pop(k, None)
        self._job_threads[jid] = t
        t.start()
        return jid

    def stop_jobs(self, wait_s: float = 5.0) -> list[str]:
        """The process is ending (the MCP server's stdin closed): cancel every job still running here, stop the kernel,
        give the jobs wait_s to write their end, and record any still running as cancelled. A job stopped this way
        never records "the geometry kernel stopped unexpectedly" on the head: it was stopped on purpose, and its
        outputs are simply not made (a later run makes them). Returns the ids it cancelled."""
        running = [j for j in list(getattr(self.jobs, "_mem", {}).values()) if j.get("state") == "running"]
        for j in running:
            j["stopped_by"] = "shutdown"
            self.jobs.request_cancel(j["id"])
        try:
            self.kernel.shutdown()
        except Exception:                            # noqa: BLE001 - closing: nothing to report to
            pass
        end = time.time() + max(0.0, wait_s)
        for t in list(self._job_threads.values()):
            t.join(max(0.0, end - time.time()))
        for j in running:
            if j.get("state") == "running":
                for s in j.get("steps") or []:
                    if s.get("state") in ("running", "queued"):
                        s["state"] = "cancelled"
                        s.pop("error", None)
                j["state"], j["cancelled"], j["finished"] = "cancelled", True, time.time()
                self.jobs.save(j)
            self.jobs.clear_cancel(j["id"])
        return [j["id"] for j in running]

    def _supersede(self, old: dict, by: str) -> None:
        old["superseded_by"] = by
        self.jobs.request_cancel(old["id"])
        self.jobs.save(old)

    def _run_sig(self, pid: str, nodes, force: bool) -> tuple[int, str] | None:
        """(head, signature) of the work a pipeline run would do: the head revision, its output keys, the nodes asked
        for and force. Two runs with the same signature make the same files. None when the design cannot be read."""
        try:
            p = self.load(pid)
            return p["head"], H("run", p["head"], self.keys(p), sorted(nodes or []), bool(force))
        except Exception:                            # noqa: BLE001 - no signature: no reuse, as before
            return None

    def pipeline_estimate(self, p: dict) -> float:
        """Seconds the pipeline (export and checks) is likely to take for this design on this computer
        (form/metrics.py, from the size of its last build; a prior for a design never built)."""
        from . import metrics
        size = self.size_of(p)
        kind = self.design_kind(p, size)
        return sum(metrics.estimate(self.root, op, size, kind, q=0.5)["seconds"] for op in ("export", "analyse"))

    def cancel_job(self, jid: str) -> bool:
        """Ask a pipeline job to stop: it finishes the step it is on and marks the rest cancelled (state
        "cancelled"). Outputs already made are kept; they are keyed, so a later run reuses them."""
        return self.jobs.request_cancel(jid)

    def cancel_point(self, what: str = "") -> None:
        """Stop here when the task this work runs for was cancelled (form/taskstore.py). Called between kernel
        calls and before a revision is saved, so a cancelled task never leaves a half-written revision."""
        if taskstore.cancelled():
            raise StudioError("Cancelled." + (f" {what[0].upper()}{what[1:]}." if what else ""),
                              "Nothing more was built or saved; the last saved revision is intact.", status=409,
                              kind="cancelled")

    @staticmethod
    def _job_text(job: dict) -> str:
        run = next((s for s in job.get("steps") or [] if s.get("state") == "running"), None)
        if run:
            return f"Pipeline: {run['label']}"
        done = sum(1 for s in job.get("steps") or [] if s.get("state") in ("done", "cached"))
        return f"Pipeline: {done} of {len(job.get('steps') or [])} steps" if job.get("steps") else "Pipeline queued"

    def run_sync(self, pid: str, nodes: list | None = None, force: bool = False) -> dict:
        job = {"id": "sync", "project": pid, "state": "running", "started": time.time(), "steps": []}
        self._run(job, nodes, force)
        return job

    def _run(self, job, nodes, force):
        pid = job["project"]
        while job.get("quiet_until") and time.time() < job["quiet_until"]:     # waits for the agent to be quiet
            if self._job_cancelled(job):
                break
            time.sleep(0.25)
        if self._job_cancelled(job) and not job["steps"]:
            job["state"], job["cancelled"] = "cancelled", True
            job["finished"] = time.time()
            self.jobs.save(job)
            self.jobs.clear_cancel(job["id"])
            return
        job.pop("quiet_until", None)
        self._tl.job = job
        from . import progress as progress_mod
        try:
            self._run_locked(job, nodes, force)
        finally:
            self._tl.job = None
            progress_mod.step(None)

    def _run_locked(self, job, nodes, force):
        pid = job["project"]
        from . import progress as progress_mod
        with self.run_lock(pid):
            try:
                with self.lock(pid):
                    p = self.load(pid)
                want = [n for n in NODES if not nodes or n in nodes]
                if "slice" in want and not nodes and not p.get("auto_slice", True):
                    want.remove("slice")
                if "slice" in want and not self.slice_mode(p)["on"]:     # Design only: nothing to slice
                    want.remove("slice")
                job["steps"] = [{"node": n, "label": NODE_LABEL[n], "state": "queued"} for n in want]
                keys = self.keys(p)
                rev = self.rev(p)
                name = f"{p['id']}_r{rev['n']:02d}"
                blocked = False
                self.jobs.save(job)
                for step in job["steps"]:
                    if self._job_cancelled(job):                 # cooperative: between steps, never inside one
                        for s in job["steps"]:
                            if s["state"] == "queued":
                                s["state"] = "cancelled"
                        job["cancelled"] = True
                        break
                    node = step["node"]
                    key = keys[node]
                    idx = NODES.index(node)
                    missing_up = [u for u in NODES[:idx] if self.read(p, u, keys[u]) is None]
                    if blocked or missing_up:
                        step["state"] = "blocked"
                        step["error"] = {"message": f"Waiting on {NODE_LABEL[(missing_up or [NODES[idx-1]])[0]]}.",
                                         "hint": "Fix the step above, then run again."}
                        blocked = True
                        continue
                    if not force and self.read(p, node, key) is not None:
                        step["state"] = "cached"
                        continue
                    step["state"] = "running"
                    step["started"] = time.time()
                    self._tl.step = step                         # long steps report progress on it
                    progress_mod.step(step["label"], pid, job["id"])
                    self.jobs.save(job)
                    t0 = time.perf_counter()
                    ok, err = True, None                         # p is the snapshot this run builds from, throughout
                    try:
                        getattr(self, f"_make_{node}")(p, rev, keys, name)   # outputs are keyed: no project lock needed
                        step["state"] = "done"
                    except slicer.SlicerBlocked as e:
                        ok = None
                        step["state"], step["error"] = "blocked", {"message": str(e), "hint": "Geometry and checks are unaffected."}
                        blocked = True
                    except (StudioError, slicer.SlicerFailed) as e:
                        ok, err = False, (e.public() if isinstance(e, StudioError) else {"message": str(e), "hint": e.hint, "log": e.log})
                        step["state"], step["error"] = "failed", err
                        blocked = True
                        if node in ("exports", "checks") and err.get("kind") == "timeout" and not self._job_cancelled(job):
                            # the full step did not fit: a light verdict now, so the design is never left unchecked
                            # without a word (per-part validity, an interference sample: light_verdict)
                            try:
                                lv = self._make_lightcheck(p, rev, keys, node, err)
                                step["light_verdict"] = lv.get("summary")
                            except Exception:            # noqa: BLE001 - the step's own failure is what is reported
                                pass
                        if (isinstance(e, StudioError) and e.extra.get("kind") == "cancelled") or self._job_cancelled(job):
                            ok = None                            # stopped, not failed: nothing to remember
                            step["state"] = "cancelled"
                            step.pop("error", None)
                            job["cancelled"] = True
                    except Exception as e:  # unexpected: record it, never lose the project
                        ok, err = False, {"message": f"Unexpected {type(e).__name__}: {e}", "hint": "The project state is intact. Run again; if it repeats, export the project and report it."}
                        step["state"], step["error"] = "failed", err
                        blocked = True
                        if self._job_cancelled(job):         # stopped on purpose (cancel, shutdown): not a failure
                            ok = None
                            step["state"] = "cancelled"
                            step.pop("error", None)
                            job["cancelled"] = True
                    step["seconds"] = round(time.perf_counter() - t0, 3)
                    if ok is not None:
                        with self.lock(pid):                     # what changed meanwhile (a colour, a note) is kept
                            fresh = self.load(pid)
                            self._record(fresh, node, key, ok, err, rev=rev["n"])
                            self.save(fresh)
                    self.jobs.save(job)
                for s in job["steps"]:
                    if job.get("cancelled") and s["state"] == "queued":
                        s["state"] = "cancelled"
                try:                                     # the head's files where the person finds them (form/outputs.py)
                    from . import outputs as outputs_mod
                    pub = outputs_mod.sync_pipeline(self, pid)
                    if pub:
                        job["outputs"] = {"folder": str(outputs_mod.folder(self, pid)), "files": sorted(pub.values())}
                except Exception as e:                   # noqa: BLE001 - the keyed outputs stand; the reason is kept
                    job["outputs_error"] = f"{type(e).__name__}: {e}"[:300]
                job["state"] = "failed" if any(s["state"] == "failed" for s in job["steps"]) else \
                    ("cancelled" if job.get("cancelled") else
                     "blocked" if any(s["state"] == "blocked" for s in job["steps"]) else "done")
            except StudioError as e:
                job["state"], job["error"] = "failed", e.public()
            except Exception as e:
                job["state"], job["error"] = "failed", {"message": f"{type(e).__name__}: {e}"}
            job["finished"] = time.time()
            self.jobs.save(job)
            self.jobs.clear_cancel(job["id"])

    def _job_cancelled(self, job: dict) -> bool:
        """A pipeline job asked to stop (cancel_job), or a run_sync inside a cancelled task."""
        return self.jobs.cancel_requested(job["id"]) if job["id"] in self.jobs else taskstore.cancelled()

    def _make_geometry(self, p, rev, keys, name):
        s = self._k("summary", key=keys["geometry"], recipe_id=self.rid(p), values=rev["values"], p=p)
        path = self.apath(p, "geometry", keys["geometry"])
        path.parent.mkdir(parents=True, exist_ok=True)
        s.update({"rev": rev["n"], "recipe_sha": self.recipe_sha(self.rid(p))})
        path.write_text(json.dumps(s, indent=1), encoding="utf-8")

    def _cancel_check(self):
        """For a kernel call of a pipeline step: a function that says the job was cancelled or superseded, so the
        kernel stops at once instead of finishing work nobody wants (form/worker.py _cancel)."""
        job = getattr(self._tl, "job", None)
        if not job or job.get("id") == "sync":
            return None
        return lambda: self._job_cancelled(job)

    TMP_AGE_S = 600.0       # a .tmp export folder older than this belongs to no running export
    KEEP_EXPORTS = 2        # exports kept besides the head's and the approved revision's (the newest first)

    def _sweep_exports(self, p, keep_key: str | None = None) -> dict:
        """Tidy a design's exports folder: .tmp folders left by an export that timed out or was stopped, and exports
        of revisions that are neither the head, the approved revision nor among the KEEP_EXPORTS newest (a release
        has its own copy of its files under releases/). Returns {"tmp": n, "pruned": n, "bytes": freed}."""
        d = self.dir(p["id"]) / "artifacts" / "exports"
        out = {"tmp": 0, "pruned": 0, "bytes": 0}
        if not d.is_dir():
            return out
        keep = {keep_key} if keep_key else set()
        try:
            keep.add(self.keys(p)["exports"])
        except Exception:                            # noqa: BLE001 - a head that does not build keeps nothing extra
            pass
        try:
            ap = p["approvals"][-1]["rev"] if p.get("approvals") else None
            if ap:
                keep.add(self.keys(p, ap)["exports"])
        except Exception:                            # noqa: BLE001
            pass
        now = time.time()

        def size(x: Path) -> int:
            try:
                return sum(f.stat().st_size for f in x.rglob("*") if f.is_file())
            except OSError:
                return 0
        built = []
        for x in d.iterdir():
            try:
                if not x.is_dir():
                    continue
                age = now - x.stat().st_mtime
                if x.name.endswith(".tmp"):
                    if age > self.TMP_AGE_S and (not keep_key or x.name != keep_key + ".tmp"):
                        out["bytes"] += size(x)
                        shutil.rmtree(x, ignore_errors=True)
                        out["tmp"] += 1
                    continue
                if (x / "meta.json").is_file():
                    built.append((x.stat().st_mtime, x))
            except OSError:
                continue
        built.sort(reverse=True)
        extra = 0
        for _mt, x in built:
            if x.name in keep:
                continue
            extra += 1
            if extra <= self.KEEP_EXPORTS:
                continue
            out["bytes"] += size(x)
            shutil.rmtree(x, ignore_errors=True)
            out["pruned"] += 1
        return out

    def _make_exports(self, p, rev, keys, name):
        out = self.apath(p, "exports", keys["exports"])
        tmp = out.with_name(out.name + ".tmp")
        shutil.rmtree(tmp, ignore_errors=True)
        try:
            self._sweep_exports(p, keys["exports"])
        except OSError:
            pass
        # STEP, then an STL at STL_TOL (its ladder keeps its own 35 s budget): a large part (a 48-tooth internal gear,
        # 300,000 triangles) takes 25 s on a fast Mac and over a minute on a CI runner; the call is not interactive.
        # A design of many solids and faces gets the time its size needs (deadline: form/metrics.py).
        limit = max(self.floor_for(EXPORT_MIN_S, p, self.rid(p)), self.deadline("export", p, self.rid(p)))
        try:
            r = self._k("export", timeout=limit, key=keys["geometry"], recipe_id=self.rid(p), values=rev["values"],
                        out_dir=str(tmp), name=name, orientation=p["orientation"], tol=stl_tol(p), p=p,
                        _cancel=self._cancel_check())
        except BaseException:
            shutil.rmtree(tmp, ignore_errors=True)       # a timed-out or stopped export leaves nothing behind
            raise
        files = {}
        for kind in ("step", "stl"):
            if not r.get(kind):
                continue                                  # mesh designs have no STEP
            f = Path(r[kind])
            files[kind] = {"name": f.name, "bytes": f.stat().st_size, "sha256": sha_file(f)}
        from .meshio import UNITS_NOTE
        meta = {"rev": rev["n"], "files": files, "orientation": p["orientation"], "stl_tolerance_mm": stl_tol(p),
                "print_bbox": r["print_bbox"], "units": "mm", "units_note": UNITS_NOTE, "source": f"recipe {self.rid(p)}@{self.recipe_sha(self.rid(p))}",
                "kernel": self.kernel_id(), "geometry_key": keys["geometry"]}
        if r.get("frame_note"):                          # a mesh design: the STL's offset from the design (and file)
            meta["frame"], meta["frame_note"] = r.get("frame"), r["frame_note"]
        if "stl" in files:                                # OBJ and GLB for viewers, renderers and other tools (form/meshio.py)
            from . import meshio
            for kind, (_, _, make) in meshio.FORMATS.items():
                f = tmp / f"{name}.{kind}"
                if not (kind == "glb" and r.get("glb") and f.is_file()):   # the kernel wrote it with the design's looks
                    f.write_bytes(make(tmp / files["stl"]["name"], p["name"]))
                files[kind] = {"name": f.name, "bytes": f.stat().st_size, "sha256": sha_file(f)}
        unavailable = dict(r.get("unavailable") or {})
        if p.get("board") and "glb" in files:             # the board it holds rides in the GLB, in its own colours
            try:
                meta["board"] = self._export_board(p, r.get("frame"), tmp, name)
                if meta["board"]:
                    files["glb"] = {**files["glb"], "bytes": (tmp / files["glb"]["name"]).stat().st_size,
                                    "sha256": sha_file(tmp / files["glb"]["name"])}
            except Exception as e:                        # noqa: BLE001 - the part's exports stand; the reason is kept
                unavailable["board"] = f"The board could not be added to the GLB: {e}"
        if "stl" in files:                                # USDZ for AR Quick Look, when usd-core is installed (form/usdz.py)
            from . import usdz
            if usdz.available():
                try:
                    f = tmp / f"{name}.usdz"
                    f.write_bytes(usdz.usdz_bytes(tmp / files["stl"]["name"], p["name"]))
                    files["usdz"] = {"name": f.name, "bytes": f.stat().st_size, "sha256": sha_file(f)}
                except Exception as e:                    # noqa: BLE001 - the other exports stand; the reason is kept
                    unavailable["usdz"] = f"USDZ could not be written: {e}"
            else:
                unavailable["usdz"] = usdz.reason()
        if "stl" in files and purpose_mod.is_model(p) and rev["n"] == p.get("head"):
            # a 3D model has no slice to carry a 3MF: write one with the exports, each body with its colour and
            # material (form/materials.threemf), so "export STEP, STL and 3MF" is one pipeline run (t10)
            try:
                from . import materials as appearance_mod
                f = tmp / f"{name}.3mf"
                f.write_bytes(appearance_mod.threemf(self, p))
                files["3mf"] = {"name": f.name, "bytes": f.stat().st_size, "sha256": sha_file(f)}
            except Exception as e:                        # noqa: BLE001 - the other exports stand; the reason is kept
                unavailable["3mf"] = f"3MF could not be written: {e}"
        if unavailable:
            meta["unavailable"] = unavailable
        if r.get("closure"):                              # the export ladder: closed, its rung and deviation, or why not
            meta["closure"] = r["closure"]
        if r.get("instances"):                            # identical parts written once (form/instances.py)
            meta["instances"] = r["instances"]
        if r.get("mesh_texture"):                         # STL/OBJ/GLB carry the textured mesh; STEP is the smooth solid
            meta["mesh_texture"] = r["mesh_texture"]
        if r.get("parts"):                                # several parts: a STEP and STL per part (parts/), named by part
            meta["parts"] = r["parts"].get("files") or []
            if r["parts"].get("skipped"):
                meta["parts_skipped"] = r["parts"]["skipped"]
        (tmp / "meta.json").write_text(json.dumps(meta, indent=1), encoding="utf-8")
        fsutil.replace_dir(tmp, out)

    def _export_board(self, p, frame, out_dir: Path, name: str) -> dict | None:
        """The circuit board a design holds (form/board/view.py), placed as the exported part is: one STL per material
        beside the exports (for the photo) and one node per material in the GLB. None when it has no drawing."""
        from .adapters.blender import hex_to_linear
        from .board import view as board_view
        from . import meshio
        from .craft import meshtex
        parts = board_view.export_meshes(self, p, frame)
        if not parts:
            return None
        files, nodes, mats = [], [], []
        for i, m in enumerate(parts):
            f = out_dir / f"{name}.board-{m['role']}.stl"
            meshtex.write_stl(f, m["P"], m["T"], name=f"board {m['role']}")
            files.append({"role": m["role"], "label": m["label"], "color": m["color"], "finish": m["finish"],
                          "name": f.name, "triangles": int(len(m["T"]))})
            mats.append({"name": f"Board · {m['label']}", "base_color": [*hex_to_linear(m["color"]), 1.0],
                         "metallic": m["metallic"], "roughness": m["roughness"]})
            nodes.append({"name": f"board_{m['role']}", "P": m["P"], "idx": m["T"], "material": i,
                          "extras": {"board": True, "role": m["role"], "printed": False}})
        g = out_dir / f"{name}.glb"
        g.write_bytes(meshio.glb_append(g.read_bytes(), nodes, mats))
        return {"file": (p.get("board") or {}).get("file", ""), "parts": files,
                "note": "The circuit board the enclosure holds, as drawn in the design (not printed): in the GLB as "
                        "nodes board_*, and beside the exports as one STL per material for the photo."}

    def _make_checks(self, p, rev, keys, name):
        try:                                           # the brief's requirements, measured on this solid (form/contract.py)
            from . import contract
            if rev["n"] == p["head"]:
                contract.prove_soon(self, p, 0.0)          # in the background, one per design (form/contract.py)
        except Exception:                              # noqa: BLE001 - the release gate says when a proof is missing
            pass
        ex = self.read(p, "exports", keys["exports"])
        stl = self.apath(p, "exports", keys["exports"]) / ex["files"]["stl"]["name"]
        model = purpose_mod.is_model(p)
        s = self.slicer_info(p=p) if not model else {}
        pe = self.printer_env(p) if not model else {"envelope": MODEL_ENVELOPE, "margin": 0.0, "name": "no printer"}
        # the assembly checks run beside the part checks, each in its own kernel worker: one after the other, a
        # gearbox's 15 s of walls and mesh waited for its 85 s of joint sweeps
        import contextvars
        from concurrent.futures import ThreadPoolExecutor
        pool = ThreadPoolExecutor(1, thread_name_prefix="form-assembly-checks")
        asm_job = pool.submit(contextvars.copy_context().run, self._assembly_checks, p, rev, keys,
                              getattr(self._tl, "step", None))
        pool.shutdown(wait=False)
        # their time is the mesh's, not the build's: a tablet stand built in 0.4 s took over a minute to check on a
        # busy CI runner and was stopped at the build-based 60 s
        a = self._k("analyse", timeout=max(self.floor_for(CHECKS_MIN_S, p, self.rid(p)), self.deadline("analyse", p, self.rid(p))),
                    _cancel=self._cancel_check(),
                    key=keys["geometry"], recipe_id=self.rid(p), values=rev["values"], stl_path=str(stl),
                    nozzle=s.get("nozzle_mm", 0.4), envelope=pe["envelope"], orientation=p["orientation"], p=p,
                    orient=plates_mod.part_orientations(p), margin=pe["margin"])
        if a.get("mesh", {}).get("sha256") and a["mesh"]["sha256"] != ex["files"]["stl"]["sha256"]:
            raise StudioError("The STL on disk is not the one that was exported.", "Run the pipeline again to regenerate exports.")
        asm_rows = asm_job.result()
        if asm_rows:
            a["assembly"] = asm_rows
        summary = self.read(p, "geometry", keys["geometry"])
        ctx = {"orientation": p["orientation"], "envelope": pe["envelope"],
               "margin": pe["margin"], "printer": pe["name"],
               "nozzle": s.get("nozzle_mm", 0.4), "nozzle_assumed": not s.get("available")}
        if model:                                      # a 3D model: no printer, no plates, no filament (form/purpose.py)
            ctx = {"orientation": p["orientation"], "purpose": "model", "process": purpose_mod.process(p)}
            items = checks_mod.build(self.recipe(p), summary, a, ctx, None)
            fc = self._freecad()
            if fc and "step" in ex["files"]:
                step = self.apath(p, "exports", keys["exports"]) / ex["files"]["step"]["name"]
                res = cad_bridges.freecad_recheck(fc, step, timeout=(self.cfg.get("cad") or {}).get("timeout_s", 120))
                items.append(cad_bridges.recheck_item(res, a["brep"]["volume_mm3"], summary["bbox"]))
            path = self.apath(p, "checks", keys["checks"])
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps({"rev": rev["n"], "checks": items, "rollup": checks_mod.rollup(items),
                                        "orientation_table": a["orientation_table"], "fit": None, "context": ctx, "parts": [],
                                        "not_applicable": [label for _, label in purpose_mod.PRINT_ONLY],
                                        "stl_sha256": ex["files"]["stl"]["sha256"]}, indent=1), encoding="utf-8")
            return
        mats = materials_mod.of_project(p, a.get("parts") or [])
        own = p.get("parts") or {}
        parts = [dict(x, material=mats["parts"].get(x["id"], {}).get("material") or "",
                      color=mats["parts"].get(x["id"], {}).get("color") or "",
                      **({"layer": float(own[x["id"]]["layer"])} if (own.get(x["id"]) or {}).get("layer") else {}))
                 for x in a.get("parts") or []]
        if parts:                                      # several printed parts: how they go onto plates (form/plates.py)
            ctx["parts"] = parts
            ctx["plates"] = self.plate_plan(p, parts, pe["envelope"], pe["margin"])
            ctx["plates"]["needed"] = plates_mod.needed(parts, ex.get("print_bbox") or [0, 0, 0], pe["envelope"], pe["margin"])
        design_mat = materials_mod.stated(p) if not parts else None
        if not design_mat and not parts and materials_mod.normalise(p.get("material")):
            design_mat = materials_mod.normalise(p.get("material"))
        ctx["materials"] = {x["label"]: x["material"] for x in parts if x["material"]} if parts else \
            ({p["name"]: design_mat} if design_mat else {})
        own = bool(self._plate_inputs(p, self.recipe(p)).get("brief"))     # the brief is in the key only then
        ctx["material_brief"] = p["brief"].get("text", "") if own else ""
        if mats["unknown"]:
            ctx["materials_unknown"] = mats["unknown"]
        fit = self.fit(p)
        items = checks_mod.build(self.recipe(p), summary, a, ctx, fit)
        from . import materials as appearance_mod      # material notes: heat, sunlight, warping, flexible, fibre
        items += appearance_mod.check_items(p, a, ctx)
        fc = self._freecad()
        if fc and "step" in ex["files"]:                # optional: re-read the exported STEP in FreeCAD
            step = self.apath(p, "exports", keys["exports"]) / ex["files"]["step"]["name"]
            res = cad_bridges.freecad_recheck(fc, step, timeout=(self.cfg.get("cad") or {}).get("timeout_s", 120))
            items.append(cad_bridges.recheck_item(res, a["brep"]["volume_mm3"], summary["bbox"]))
        path = self.apath(p, "checks", keys["checks"])
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"rev": rev["n"], "checks": items, "rollup": checks_mod.rollup(items),
                                    "orientation_table": a["orientation_table"], "fit": fit, "context": ctx,
                                    "parts": ctx.get("parts") or [],
                                    "stl_sha256": ex["files"]["stl"]["sha256"]}, indent=1), encoding="utf-8")

    def export_part(self, p: dict, part: str = "", rev: int | None = None) -> dict:
        """One part's STEP and STL (kernel op export_part), kept under artifacts/parts/<geometry key>/; part="": the
        parts to choose from. For a design too large to export whole at once, or to look at one part's files."""
        r = self.rev(p, rev)
        gk = self.keys(p, r["n"])["geometry"]
        out = self.dir(p["id"]) / "artifacts" / "parts" / gk
        limit = max(120.0, 2.0 * self.predicted_build_s(p, self.rid(p, r["n"])) + DEADLINE_PAD)
        res = self._k("export_part", timeout=limit, key=gk, recipe_id=self.rid(p, r["n"]), values=r["values"],
                      out_dir=str(out), name=f"{p['id']}_r{r['n']:02d}", part=part, tol=stl_tol(p), p=p, rev=r["n"])
        res["rev"] = r["n"]
        return res

    LIGHT_TIMEOUT_S = 150.0

    def _lightcheck_path(self, p, key: str) -> Path:
        return self.dir(p["id"]) / "artifacts" / "lightcheck" / f"{key}.json"

    def _make_lightcheck(self, p, rev, keys, node: str, err: dict) -> dict:
        """The light verdict of a design whose exports or checks ran out of time (kernel op lightcheck): each part's
        validity and an interference sample, kept beside the geometry until the full checks exist."""
        r = self._k("lightcheck", timeout=self.LIGHT_TIMEOUT_S, key=keys["geometry"], recipe_id=self.rid(p),
                    values=rev["values"], p=p)
        rows = light_rows(r, node, err)
        out = {"rev": rev["n"], "geometry_key": keys["geometry"], "deferred": node, "result": r, "checks": rows,
               "summary": "; ".join(f"{c['status']} {c['label']}: {c['value']}" for c in rows)}
        path = self._lightcheck_path(p, keys["geometry"])
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(out, indent=1), encoding="utf-8")
        return out

    def light_verdict(self, p: dict) -> dict | None:
        """The head's light verdict (_make_lightcheck), when its full checks are not current; else None."""
        try:
            return json.loads(self._lightcheck_path(p, self.keys(p)["geometry"]).read_text(encoding="utf-8"))
        except (OSError, ValueError, StudioError, KeyError):
            return None

    def _make_slice(self, p, rev, keys, name):
        ex = self.read(p, "exports", keys["exports"])
        stl = self.apath(p, "exports", keys["exports"]) / ex["files"]["stl"]["name"]
        out = self.apath(p, "slice", keys["slice"])
        s = self.slicer_info(refresh=True, p=p)
        if self.keys(p)["slice"] != keys["slice"]:
            raise StudioError("Slicer presets changed while the pipeline was running.", "Run again to slice with the presets now selected.")
        if getattr(self.recipe(p), "solids", 1) > 1:
            parts = self._plate_parts(p, rev, keys, name, s)
            if parts:
                pe = self.printer_env(p)
                bed = list(pe["envelope"])               # the bed the checks planned with, so "N plates" is what is sliced
                if plates_mod.needed(parts, ex.get("print_bbox") or [0, 0, 0], bed, pe["margin"]):
                    return self._slice_plates(p, rev, keys, out, parts, bed, pe["margin"], s, ex)
        info = slicer.slice_stl(s, stl, out, timeout=self.cfg["slicer"]["timeout_s"])
        info.update({"rev": rev["n"], "stl_sha256": ex["files"]["stl"]["sha256"], "orientation": p["orientation"],
                     "evidence": "simulated"})
        if s.get("material"):
            info["material"] = s["material"]
        if s.get("plate_note"):
            info["plate_note"] = s["plate_note"]
        (out / "meta.json").write_text(json.dumps(info, indent=1), encoding="utf-8")

    # ---- several plates (form/plates.py) ---------------------------------
    def _plate_parts(self, p, rev, keys, name, s, out_dir: Path | None = None) -> list:
        """Each printed part as its own STL in its print orientation, with its material. [] for one solid."""
        pe = self.printer_env(p)
        tmp = Path(out_dir) if out_dir else self.dir(p["id"]) / "artifacts" / "slice" / f"{keys['slice']}.parts"
        shutil.rmtree(tmp, ignore_errors=True)
        r = self._k("plate_parts", key=keys["geometry"], recipe_id=self.rid(p), values=rev["values"], out_dir=str(tmp), name=name,
                    orientation=p["orientation"], orient=plates_mod.part_orientations(p),
                    envelope=list(pe["envelope"]), margin=pe["margin"], p=p, timeout=300)
        mats = materials_mod.of_project(p, r["parts"])
        own = p.get("parts") or {}
        return [dict(x, material=mats["parts"].get(x["id"], {}).get("material") or "",
                     color=mats["parts"].get(x["id"], {}).get("color") or "",
                     **({"layer": float(own[x["id"]]["layer"])} if (own.get(x["id"]) or {}).get("layer") else {}))
                for x in r["parts"]]

    def _slice_plates(self, p, rev, keys, out, parts, bed, margin, s, ex):
        """Pack the parts onto plates, slice each plate on its own, and add up the slicer's estimates."""
        pl = self.plate_plan(p, parts, bed, margin)
        if pl["too_big"]:
            b = pl["too_big"][0]
            raise StudioError(f"{b['label']} is {' × '.join(f'{v:g}' for v in b['size'])} mm: larger than the plate "
                              f"({bed[0]:g} × {bed[1]:g} mm, {margin:g} mm margin) as it lies.",
                              " ".join(b.get("suggestions") or ["Split or scale the part, or choose a printer with a larger bed."]))
        stl_of = {x["id"]: x["stl"] for x in parts}
        shutil.rmtree(out, ignore_errors=True)
        out.mkdir(parents=True)
        rows, t0 = [], time.time()
        for plate in pl["plates"]:
            n = plate["n"]
            work = out / f".plate_{n}"
            work.mkdir()
            model = work / f"{p['id']}_r{rev['n']:02d}_plate{n}.stl"
            geo = plates_mod.write_plate_stl(model, plate["parts"], stl_of)
            res = s
            if plate["material"] and plate["material"] != (s.get("material") or {}).get("material"):
                res = self.slicer_info(p=p, material=plate["material"])       # this plate's filament
            if plate.get("layer"):                                              # this plate's own layer height
                res = self._with_print_overrides(res, {"print_overrides": {"layer": plate["layer"]}})
            try:
                info = slicer.slice_stl(res, model, work / "sliced", timeout=self.cfg["slicer"]["timeout_s"])
            except (slicer.SlicerFailed, slicer.SlicerBlocked) as e:
                why = f"Plate {n} of {pl['count']} ({', '.join(q['label'] for q in plate['parts'])}): {e}"
                if isinstance(e, slicer.SlicerBlocked):
                    raise slicer.SlicerBlocked(why)
                raise slicer.SlicerFailed(why, e.hint, e.log)
            sliced = work / "sliced"
            files = {}
            for src, dst in ((info.get("gcode"), f"plate_{n}.gcode"), (info.get("threemf"), f"plate_{n}.3mf")):
                if src and (sliced / src).exists():
                    shutil.move(str(sliced / src), out / dst)
                    files[src] = dst
            imgs = []
            for img in info.get("images") or []:
                if (sliced / img).exists():
                    dst = f"plate_{n}.png" if img.startswith("plate") else f"plate_{n}_{img}"
                    shutil.move(str(sliced / img), out / dst)
                    imgs.append(dst)
            if (sliced / "slicer.log").exists():
                shutil.move(str(sliced / "slicer.log"), out / f"plate_{n}.slicer.log")
            shutil.move(str(model), out / f"plate_{n}.stl")
            shutil.rmtree(work, ignore_errors=True)
            mat = res.get("material") or {}
            rows.append({k: info.get(k) for k in ("time_s", "filament_g", "filament_mm", "layers", "max_z_mm", "support_used",
                                                  "slicer_version", "presets", "warnings", "plate_warnings", "seconds")}
                        | {"n": n, "gcode": files.get(info.get("gcode")), "threemf": files.get(info.get("threemf")),
                           "images": imgs, "thumbnail": imgs[0] if imgs else None, "stl": f"plate_{n}.stl",
                           "material": plate["material"], "layer": plate.get("layer"),
                           "filament": (info.get("presets") or {}).get("filament", {}).get("name"),
                           "filament_note": mat.get("text") if mat.get("changed") or not mat.get("matched", True) else "",
                           "plate_note": res.get("plate_note") or "",
                           "parts": plate["parts"], "used_mm": plate["used_mm"], "triangles": geo["triangles"]})
        def total(k):
            vals = [r.get(k) for r in rows]
            return None if any(v is None for v in vals) else round(sum(vals), 3)
        first = rows[0]
        meta = {"rev": rev["n"], "stl_sha256": ex["files"]["stl"]["sha256"], "orientation": p["orientation"], "evidence": "simulated",
                "plates": rows, "plate_count": len(rows), "time_s": total("time_s"), "filament_g": total("filament_g"),
                "filament_mm": total("filament_mm"), "layers": max((r.get("layers") or 0) for r in rows),
                "max_z_mm": max((r.get("max_z_mm") or 0) for r in rows), "support_used": any(r.get("support_used") for r in rows),
                "gcode": first["gcode"], "threemf": first["threemf"], "images": ["plate_1.png"] if "plate_1.png" in first["images"] else [],
                "slicer_version": first.get("slicer_version"), "presets": first.get("presets"),
                "slicer_kind": s.get("kind", "bambu"), "slicer_name": slicer.label(s.get("kind", "bambu")),
                "seconds": round(time.time() - t0, 2), "warnings": sorted({w for r in rows for w in (r.get("warnings") or [])})[:12],
                "plan": {k: pl[k] for k in ("count", "bed_mm", "spacing_mm", "margin_mm", "evidence", "note")},
                "how": "one slice per plate"}
        if s.get("material"):
            meta["material"] = s["material"]
        (out / "meta.json").write_text(json.dumps(meta, indent=1), encoding="utf-8")
        shutil.rmtree(self.dir(p["id"]) / "artifacts" / "slice" / f"{keys['slice']}.parts", ignore_errors=True)

    def plate_meta(self, p: dict, plate: int | None = None) -> tuple[dict, Path, str]:
        """(meta of one plate, the slice folder, its G-code name) of the current slice; plate None or 1 for a single slice."""
        key = self.keys(p)["slice"]
        meta = self.read(p, "slice", key)
        if not meta:
            raise StudioError("There is no current slice to inspect.", "Run the pipeline first.", status=409)
        plates = meta.get("plates") or []
        if plates and plate:
            if not 1 <= int(plate) <= len(plates):
                raise StudioError(f"There is no plate {plate}.", f"This slice has {len(plates)} plates.", status=404)
            m = dict(meta, **{k: v for k, v in plates[int(plate) - 1].items() if v is not None})
            return m, self.apath(p, "slice", key), m["gcode"]
        return meta, self.apath(p, "slice", key), meta["gcode"]

    # ---- side prints: coupon / test piece --------------------------------
    def side_slice(self, p: dict, kind: str) -> dict:
        """Slice the pocket ring (cut from this revision) so its real cost is known."""
        rev, keys = self.rev(p), self.keys(p)
        s = self.slicer_info(p=p)
        presets = {k: v["sha"] for k, v in s.get("presets", {}).items()}
        key = H(kind, keys["geometry"], presets, *_slicer_tag(s))
        out = self.dir(p["id"]) / "artifacts" / "side" / key
        meta = out / "meta.json"
        if meta.exists():
            return json.loads(meta.read_text(encoding="utf-8"))
        name = f"{p['id']}_r{rev['n']:02d}_{kind}"
        tmp = out.with_name(out.name + ".src")
        r = self._k("test_piece", key=keys["geometry"], recipe_id=self.rid(p), values=rev["values"], out_dir=str(tmp), name=name, p=p)
        try:
            info = slicer.slice_stl(s, Path(r["stl"]), out, timeout=self.cfg["slicer"]["timeout_s"])
        except slicer.SlicerBlocked as e:
            raise StudioError(str(e), "The test piece STL was still written.", status=409)
        except slicer.SlicerFailed as e:
            raise StudioError(str(e), e.hint, status=422)
        shutil.copyfile(r["stl"], out / Path(r["stl"]).name)
        shutil.rmtree(tmp, ignore_errors=True)
        info.update({"kind": kind, "rev": rev["n"], "piece": {k: r[k] for k in ("bbox", "volume_mm3", "label", "doc")},
                     "stl": Path(r["stl"]).name, "key": key, "evidence": "simulated"})
        meta.write_text(json.dumps(info, indent=1), encoding="utf-8")
        return info

    def costs(self, p: dict) -> dict:
        out = {}
        try:
            keys = self.keys(p)
            m = self.read(p, "slice", keys["slice"])
            if m:
                out["part"] = {"time_s": m.get("time_s"), "filament_g": m.get("filament_g")}
            s = self.slicer_info(p=p)
            presets = {k: v["sha"] for k, v in s.get("presets", {}).items()}
            side = self.dir(p["id"]) / "artifacts" / "side" / H("test_piece", keys["geometry"], presets, *_slicer_tag(s)) / "meta.json"
            if side.exists():
                m = json.loads(side.read_text(encoding="utf-8"))
                out["test_piece"] = {"time_s": m.get("time_s"), "filament_g": m.get("filament_g")}
        except (StudioError, ValueError):
            pass
        for q in self.list():
            if q.get("recipe") == "coupon":
                try:
                    qp = self.load(q["id"])
                    m = self.read(qp, "slice", self.keys(qp)["slice"])
                    if m:
                        out["coupon"] = {"time_s": m.get("time_s"), "filament_g": m.get("filament_g"), "project": q["id"]}
                        break
                except StudioError:
                    pass
        return out

    # ---- evidence, approval, release ------------------------------------
    def add_evidence(self, p: dict, body: dict) -> dict:
        with self.lock(p["id"]):
            p = self.load(p["id"])
            kind = body.get("kind")
            rec = {"id": uuid.uuid4().hex[:8], "ts": time.time(), "rev": p["head"], "kind": kind, "class": "physical",
                   "profile": self.profile(p), "note": str(body.get("note", ""))[:1000]}
            if kind == "widths":
                cal = self.calibration.add(self.profile(p), body.get("pairs", []), body.get("source", "part"), rec["note"],
                                           {"project": p["id"], "rev": p["head"]})
                rec.update({"pairs": cal["pairs"], "calibration_id": cal["id"], "source": cal["source"]})
            elif kind == "fit":
                if body.get("result") not in ("too_tight", "good", "too_loose"):
                    raise StudioError("Choose how the printed part fitted.")
                rec["result"] = body["result"]
            elif kind == "machined":                   # what the person saw when the posted CNC program ran
                from . import cam
                rec.update(cam.record(self, p, body.get("result"), rec["note"]))
            elif kind == "test":                      # a reading against the test plan, checked by form/reports.py
                tr = body.get("test_record")
                if not isinstance(tr, dict) or not tr.get("test") or tr.get("source") != "measured":
                    raise StudioError("A test result is recorded through the test plan.",
                                      "record_physical_result(kind=\"test\", test=<id>, values=[...]) or `form testplan record`.")
                rec.update({"test_record": tr, "source": "measured"})
            else:
                raise StudioError("Unknown evidence type.")
            p["evidence"].append(rec)
            self.decide(p, "evidence", f"Physical result recorded for r{p['head']}: " +
                        (f"{len(rec['pairs'])} measured width(s)" if kind == "widths" else
                         ("machined, " if kind == "machined" else "")
                         + (f"{rec['test_record']['title']}: {rec['test_record']['verdict']} (measured)" if kind == "test"
                            else rec["result"].replace("_", " "))))
            self.save(p)
            return rec

    def gate(self, p: dict, status: dict | None = None) -> dict:
        status = status or self.status(p)
        keys = self.keys(p)
        reasons, warns, failures = [], [], []
        off = status["slice"].get("off") if status["slice"]["state"] == "off" else None
        for n in NODES:
            st = status[n]
            if n == "slice" and off:                  # Design only: said below, never a reason to block
                continue
            if st["state"] != "current":
                why = {"stale": f"is stale (last made for r{st.get('last_rev')})", "failed": "failed",
                       "missing": "has not been produced"}[st["state"]]
                if n == "slice" and st.get("unavailable"):
                    why = "is blocked: " + st["unavailable"]
                reasons.append(f"{NODE_LABEL[n]} {why}.")
        blocking = list(reasons)                  # outputs that are missing, stale or failed: there is nothing to release
        ch = self.read(p, "checks", keys["checks"]) if status["checks"]["state"] == "current" else None
        if ch:
            for c in ch["checks"]:
                if c["status"] == "FAIL":
                    reasons.append(f"Check failed: {c['label']} ({c['value']}).")
                    failures.append({"id": c["id"], "label": c["label"], "value": c["value"]})
                elif c["status"] == "WARN":
                    warns.append({"id": c["id"], "label": c["label"], "value": c["value"]})
        # a coupon calibrates the printer; only a result from this part speaks for this revision
        part = self.rev(p).get("partial")            # a partial build: features are missing, nothing to release
        if part:
            why = f"r{p['head']} is a partial build: {_partial_text(part)}. Fix the feature and build again."
            reasons.append(why)
            blocking.append(why)
        from . import staged                          # a briefed or planned design needs a critique pass of this revision
        crit = staged.needs_critique(p)
        if crit:
            reasons.append(crit)
            blocking.append(crit)
        from . import contract                        # a requirement of the brief that the solid does not meet
        unmet = contract.gate_reason(self, p)
        if unmet:
            reasons.append(unmet)
            blocking.append(unmet)
        from . import cam                             # a CNC program asked into the release: simulated, current, confirmed
        cg = cam.gate(self, p)
        for why in cg["reasons"]:
            reasons.append(why)
            blocking.append(why)
        warns += cg["warnings"]
        physical = [e for e in p["evidence"] if e["rev"] == p["head"] and (e["kind"] in ("fit", "test") or e.get("source") == "part")]
        model = bool(off) and off.get("why") == "purpose"
        level = ("Geometry computed · game asset, not for 3D printing" if purpose_mod.is_game(p) else
                 "Geometry computed · 3D model, not for 3D printing") if model else \
            ("Geometry computed · not sliced (Design only) · " if off else "Geometry computed · slice simulated · ") \
            + ("physical result recorded for this revision" if physical else "not physically validated")
        # a person may still release over failed checks: each one acknowledged and a reason written, and the release
        # says so in its manifest and report. Missing or stale outputs always block: there would be no files to freeze.
        if cg.get("include") and not cg["reasons"]:
            level += " · CNC program " + cg["label"]
        out = {"ready": not reasons, "reasons": reasons, "warnings": warns, "failures": failures, "blocking": blocking,
               "can_override": not blocking and bool(failures), "evidence_level": level, "physical": len(physical)}
        if cg.get("include"):
            out["cam"] = {k: cg.get(k) for k in ("state", "label", "simulation", "programs")}
        if model:                                      # nothing about slicing is missing from a model: it is not a print
            out["purpose"] = "model"
        elif off:
            out["design_only"] = off
            out["not_covered"] = NOT_COVERED
        return out

    def approve(self, p: dict, acknowledged: list, note: str = "", override_failures: list | None = None) -> dict:
        """Release the head revision. Warnings must each be acknowledged. Failed checks block, unless the person
        acknowledges every one of them in `override_failures` and writes the reason in `note`."""
        with self.lock(p["id"]):
            p = self.load(p["id"])
            status = self.status(p)
            g = self.gate(p, status)
            overridden = []
            if not g["ready"]:
                if not g["can_override"] or not override_failures:
                    raise StudioError("This revision cannot be released yet.", " ".join(g["reasons"]), status=409)
                left = [f["label"] for f in g["failures"] if f["id"] not in override_failures]
                if left:
                    raise StudioError("Every failed check must be acknowledged to release with it.",
                                      "Not acknowledged: " + ", ".join(left) + ".", status=409)
                if len(note.strip()) < 3:
                    raise StudioError("Say why this revision is released with failed checks.",
                                      "The reason goes into the release note, the report and the manifest.", status=409)
                overridden = g["failures"]
            missing = [w["label"] for w in g["warnings"] if w["id"] not in (acknowledged or [])]
            if missing:
                raise StudioError("Every warning must be acknowledged before release.", "Unacknowledged: " + ", ".join(missing) + ".", status=409)
            keys, rev = self.keys(p), self.rev(p)
            rel = self.dir(p["id"]) / "releases" / f"r{rev['n']:02d}-{keys['exports'][:6]}"
            shutil.rmtree(rel, ignore_errors=True)
            rel.mkdir(parents=True)
            ex = self.read(p, "exports", keys["exports"])
            model = g.get("purpose") == "model"
            sl = None if (g.get("design_only") or model) else self.read(p, "slice", keys["slice"])
            ch = self.read(p, "checks", keys["checks"])
            files = {}
            for kind in ("step", "stl", "obj", "glb", "usdz"):
                if kind not in ex["files"]:
                    continue
                src = self.apath(p, "exports", keys["exports"]) / ex["files"][kind]["name"]
                shutil.copyfile(src, rel / src.name)
                files[src.name] = ex["files"][kind]["sha256"]
            for row in ex.get("parts") or []:             # a design of several parts: each part's STEP and STL too
                for kind in ("step", "stl"):
                    src = self.apath(p, "exports", keys["exports"]) / row[kind] if row.get(kind) else None
                    if src is not None and src.is_file():
                        (rel / "parts").mkdir(exist_ok=True)
                        shutil.copyfile(src, rel / "parts" / src.name)
                        files[f"parts/{src.name}"] = sha_file(rel / "parts" / src.name)
            files.update(self._release_extras(p, rel, ex, keys, model))
            sdir = self.apath(p, "slice", keys["slice"])
            stem = f"{p['id']}_r{rev['n']:02d}"
            outs = []
            if sl and sl.get("plates"):                   # several plates: every plate's sliced 3MF and G-code
                for pl in sl["plates"]:
                    outs += [(pl.get("threemf"), f"{stem}_plate{pl['n']}_sliced.3mf"), (pl.get("gcode"), f"{stem}_plate{pl['n']}.gcode")]
            elif sl:
                outs = [(sl.get("threemf"), f"{stem}_sliced.3mf"), (sl.get("gcode"), f"{stem}.gcode")]
            for fname, target in outs:
                if fname and (sdir / fname).exists():
                    shutil.copyfile(sdir / fname, rel / target)
                    files[target] = sha_file(rel / target)
            from . import maker_docs                      # BOM, ASSEMBLY, PRINT_REPORT, MEASUREMENT_PLAN (+ images), hashed like the rest
            documents = maker_docs.write(self, p, rel, release=rel.name)
            files.update(documents)
            from .cam import project as cam_project       # the CNC program, only with its current simulation
            cam_files, cam_entry = cam_project.release_files(self, p, rel)
            files.update(cam_files)
            manifest = {
                "schema": "form-release/1", "project": p["id"], "name": p["name"], "revision": rev["n"], "approved": time.time(),
                "units": "mm", "recipe": self.rid(p), "recipe_sha": self.recipe_sha(self.rid(p)), "kernel": self.kernel_id(),
                "values": rev["values"], "provenance": rev["provenance"], "keys": keys, "files": files,
                "orientation": p["orientation"],
                "slicer": ({k: sl.get(k) for k in ("slicer_version", "presets", "time_s", "filament_g", "layers", "support_used")}
                           | {k: sl[k] for k in ("slicer_kind", "slicer_name") if k in sl}
                           | ({"plates": [{k: x.get(k) for k in ("n", "time_s", "filament_g", "layers", "material", "filament", "layer")}
                                          | {"parts": [q["label"] for q in x.get("parts", [])]} for x in sl["plates"]]}
                              if sl.get("plates") else {})
                           | ({"material": sl["material"]} if sl.get("material") else {}))
                          if sl else {"not_for_printing": True, "text": "A 3D model, not made for 3D printing."} if model else
                          {"design_only": True, "why": g["design_only"]["why"], "text": g["design_only"]["text"]},
                "purpose": purpose_mod.describe(p),
                "not_covered": g.get("not_covered", []),
                "checks": [{k: c[k] for k in ("id", "label", "status", "value", "evidence")} for c in ch["checks"]],
                "acknowledged_warnings": [w for w in g["warnings"]], "released_with_failed_checks": overridden,
                "note": note, "evidence_level": g["evidence_level"] + (" · released with failed checks" if overridden else ""),
                "documents": sorted(documents),
                **({"cam": cam_entry} if cam_entry else {}),
                "physical_evidence": [e for e in p["evidence"] if e["rev"] == rev["n"] and (e["kind"] in ("fit", "test") or e.get("source") == "part")],
                "limits": (["A 3D model: print checks and slicing do not apply."] if model else
                           ["Not sliced (Design only): print time, filament and toolpaths were not estimated."] if not sl else
                           ["Slicer output is a simulation, not a print."]) + ["No structural analysis was performed."]
                          + ([] if model else ["Fit yield is a statistical model; see checks for the source of each input."])
                          + (["Mesh design (OpenSCAD): no STEP file and no B-rep checks."] if getattr(self.recipe(p), "mesh", False) else [])
                          + (["CNC program: " + cam_entry["label"] + ". Prove it on the machine."] if cam_entry else []),
            }
            (rel / "MANIFEST.json").write_text(json.dumps(manifest, indent=1), encoding="utf-8")
            (rel / "REPORT.md").write_text(self._report(p, manifest), encoding="utf-8")
            p["approvals"].append({"rev": rev["n"], "ts": manifest["approved"], "keys": keys, "release": rel.name, "note": note,
                                   "acknowledged": [w["id"] for w in g["warnings"]], "overridden": [f["id"] for f in overridden]})
            self.decide(p, "approval", f"r{rev['n']} approved and released as {rel.name}. {manifest['evidence_level']}."
                        + (" Released with failed checks: " + ", ".join(f"{f['label']} ({f['value']})" for f in overridden)
                           + f". Reason: {note.strip()}" if overridden else ""))
            self.save(p)
            from . import usage_signal                 # a release: the design is accepted (form/usage_signal.py)
            usage_signal.on_approve(p, self)
            return {"release": rel.name, "manifest": manifest}

    def _release_extras(self, p, rel: Path, ex: dict, keys: dict, model: bool) -> dict:
        """What a release carries besides the exports: for a 3D model, a 3MF and rendered views (a four-view sheet and
        an iso view), so it can go to a renderer, a machine shop or a client without Form Studio. {file: sha256}."""
        out = {}
        stem = f"{p['id']}_r{p['head']:02d}"
        if model:
            try:
                from . import materials as appearance_mod
                (rel / f"{stem}.3mf").write_bytes(appearance_mod.threemf(self, p))
                out[f"{stem}.3mf"] = sha_file(rel / f"{stem}.3mf")
            except Exception:                         # a 3MF is a convenience; the STEP and STL are the record
                pass
            try:
                from . import render as rendering
                v = rendering.with_looks(self.view(p), p)       # in the design's looks, as the app shows it
                feats = [{"id": f.id, "label": f.label} for f in self.recipe(p).features]
                title = f"{p['name']} - r{p['head']:02d}"
                (rel / f"{stem}_views.png").write_bytes(rendering.contact_sheet(
                    [rendering.render_png(v, feats, vw, None, size=(640, 460), title=title) for vw in ("iso", "front", "top", "right")]))
                (rel / f"{stem}_iso.png").write_bytes(rendering.render_png(v, feats, "iso", None, size=(1280, 900), title=title))
                for f in (f"{stem}_views.png", f"{stem}_iso.png"):
                    out[f] = sha_file(rel / f)
            except Exception:
                pass
        else:                                          # several plates: every plate in one 3MF the slicer reads as plates
            ch = self.read(p, "checks", keys["checks"]) or {}
            pl = (ch.get("context") or {}).get("plates") or {}
            if pl.get("needed") and pl.get("count", 0) > 1:
                try:
                    w = plates_mod.write_3mf(self, p, rel)
                    for f in w["files"]:
                        out[Path(f).name] = sha_file(Path(f))
                except Exception:                     # the per-plate G-code and the STL are the record
                    pass
        return out

    def _report(self, p, m) -> str:
        t = time.strftime("%Y-%m-%d %H:%M", time.localtime(m["approved"]))
        s = m["slicer"]
        lines = [f"# {m['name']} — release r{m['revision']:02d}", "", f"Approved {t}. Units: mm. **{m['evidence_level']}.**", "",
                 "## Files", ""] + [f"- `{k}` — sha256 `{v[:16]}…`" for k, v in m["files"].items()] + ["",
                 "## Source", "", f"- Recipe `{m['recipe']}` @ `{m['recipe_sha']}`, {m['kernel']}"]
        if not s.get("not_for_printing"):
            lines.append(f"- Print orientation: {m['orientation']}")
        lines += ["",
                 "## Parameters", "", "| Parameter | Value | Source |", "|---|---|---|"]
        r = self.recipes[m["recipe"]]
        for k, v in m["values"].items():
            sp = r.spec(k)
            lines.append(f"| {sp.label} | {v:g} {sp.unit} | {m['provenance'].get(k, {}).get('source', 'assumed')} |")
        lines += ["", "## Checks", "", "| Check | Result | Value | Evidence |", "|---|---|---|---|"]
        lines += [f"| {c['label']} | {c['status']} | {c['value']} | {c['evidence']} |" for c in m["checks"]]
        if m["acknowledged_warnings"]:
            lines += ["", "Warnings acknowledged at approval: " + ", ".join(w["label"] for w in m["acknowledged_warnings"]) + "."]
        if m.get("released_with_failed_checks"):
            lines += ["", "**Released with failed checks:** " + ", ".join(f"{f['label']} ({f['value']})" for f in m["released_with_failed_checks"])
                      + f". Reason given at approval: {m.get('note') or '—'}"]
        if s.get("not_for_printing"):
            pu = m.get("purpose") or {}
            lines += ["", "## Purpose", "", "A 3D model, not made for 3D printing"
                      + (f": {pu['process_label']}" if pu.get("process") else "") + ". Print checks and slicing do not apply."]
        elif s.get("design_only"):
            lines += ["", "## Slice", "", f"Not part of this release: Design only. {s.get('text', '')}"] + [f"- {x}" for x in m.get("not_covered", [])]
        elif s.get("time_s"):
            lines += ["", "## Slice (simulated)", "", f"- {s.get('slicer_name') or 'The slicer'} {s['slicer_version']}: {(f"{s['time_s']/60:.0f} min" if s.get('time_s') is not None else 'no time estimate')}, {(f"{s['filament_g']:.1f} g" if s.get('filament_g') is not None else 'no filament estimate')}, {s['layers']} layers, supports: {'yes' if s.get('support_used') else 'no'}",
                      "- Presets: " + " · ".join(v["name"] for v in s["presets"].values())]
            for pl in s.get("plates") or []:
                lines.append(f"- Plate {pl['n']}: " + ", ".join(pl["parts"]) + " · "
                             + (f"{pl['time_s']/60:.0f} min" if pl.get("time_s") is not None else "no time estimate") + ", "
                             + (f"{pl['filament_g']:.1f} g" if pl.get("filament_g") is not None else "no filament estimate")
                             + (f" · {pl['filament']}" if pl.get("filament") else ""))
        lines += ["", "## Limits", ""] + [f"- {x}" for x in m["limits"]] + [""]
        return "\n".join(lines)

    def verify_release(self, p: dict, name: str) -> dict:
        rel = self.dir(p["id"]) / "releases" / name
        if not re.fullmatch(r"r\d+-[0-9a-f]+", name) or not (rel / "MANIFEST.json").exists():
            raise StudioError("Unknown release.", status=404)
        m = json.loads((rel / "MANIFEST.json").read_text(encoding="utf-8"))
        rows = []
        for fname, sha in m["files"].items():
            f = rel / fname
            rows.append({"file": fname, "ok": f.exists() and sha_file(f) == sha})
        return {"release": name, "revision": m["revision"], "intact": all(r["ok"] for r in rows), "files": rows,
                "matches_head": m["keys"] == self.keys(p)}

    # ---- save / restore --------------------------------------------------
    def import_archive(self, data: bytes) -> dict:
        """An older .formproj (the project folder alone). Export writes .formstudio (form/bundle.py), which also
        carries the code a design written as code was built from."""
        import io
        try:
            z = zipfile.ZipFile(io.BytesIO(data))
            p = json.loads(z.read("project.json"))
        except (zipfile.BadZipFile, KeyError, ValueError):
            raise StudioError("That file is not a Form Studio project archive.", "Choose a .formproj file exported from Form Studio.")
        if p.get("schema") != SCHEMA:
            raise StudioError("This archive was made by an incompatible version of Form Studio.")
        if p.get("recipe") not in self.recipes:
            if is_source(str(p.get("recipe"))):
                raise StudioError("This .formproj holds a design written as code, but not its code.",
                                  "Export the design again as .formstudio on the computer that made it (Release › "
                                  "Project file, or Home › Export); that file carries the code.")
            raise StudioError(f"The design uses a recipe this Form Studio does not have: {p.get('recipe')}.",
                              "Update Form Studio and try again.")
        base = slugify(p.get("id", "project"))
        pid, i = base, 2
        while (self.root / pid).exists():
            pid, i = f"{base}-{i}", i + 1
        dest = self.root / pid
        for info in z.infolist():
            target = (dest / info.filename).resolve()
            if not target.is_relative_to(dest.resolve()) or info.file_size > 200_000_000:
                shutil.rmtree(dest, ignore_errors=True)
                raise StudioError("The archive contains an unsafe path and was not restored.")
            if info.is_dir():
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(z.read(info))
        p["id"] = pid
        self.save(p)
        return self.load(pid)

    # ---- other CAD tools: imported reference parts, FreeCAD -------------
    def _freecad(self) -> str | None:
        """FreeCADCmd for the optional re-import check; cached briefly like the slicer."""
        now = time.time()
        if getattr(self, "_fc_at", 0) < now - 30:
            self._fc, self._fc_at = cad_bridges.freecad(self.cfg), now      # None too when it is switched off
        return self._fc

    @staticmethod
    def _ref_name(name: str) -> str:
        """A file name safe on every system that keeps the person's letters: accents, Cyrillic and CJK stay (in NFC,
        as macOS gives NFD); path separators, control and Windows-reserved characters become "_"."""
        import unicodedata
        base, ext = os.path.splitext(Path(unicodedata.normalize("NFC", str(name)).replace("\\", "/")).name)
        base = re.sub(r"[^\w.\-]+", "_", base).strip("._-")[:60] or "part"
        if base.split(".")[0].upper() in {"CON", "PRN", "AUX", "NUL", *(f"COM{i}" for i in range(1, 10)),
                                          *(f"LPT{i}" for i in range(1, 10))}:
            base = "_" + base
        return base + ext.lower()

    def _free_ref_name(self, p: dict, name: str, origin: str) -> str:
        """The name a newly imported part is kept under. Re-importing the file it came from replaces it; another file
        whose name comes out the same gets -2, -3, … so neither is lost."""
        taken = {r["file"]: r.get("imported_from") for r in self.references(p)}
        if name not in taken or taken[name] in (None, origin):
            return name
        stem, ext = os.path.splitext(name)
        i = 2
        while f"{stem}-{i}{ext}" in taken and taken[f"{stem}-{i}{ext}"] not in (None, origin):
            i += 1
        return f"{stem}-{i}{ext}"

    def references(self, p: dict) -> list:
        return [r for r in p["brief"].get("references", []) if r.get("kind") == "part"]

    def reference_paths(self, p: dict) -> dict:
        d = self.dir(p["id"]) / "references"
        return {r["file"]: str(d / r["file"]) for r in self.references(p) if (d / r["file"]).exists()}

    def _refs_fp(self, p: dict) -> str:
        return H(sorted((r["file"], r.get("sha256")) for r in self.references(p)))

    def _import_zip(self, p: dict, src: Path | None, name: str | None, data: bytes | None, units: str = "auto",
                    scale: float = 1.0) -> dict:
        """Every 3D part in a zip as a reference of its own (form/formats.py unpacks it safely). Returns the first
        part's record with {"archive": {"imported", "skipped"}}."""
        import tempfile
        from . import formats
        with tempfile.TemporaryDirectory(prefix="zip-", dir=self.root) as tmp:
            z = Path(tmp) / "in.zip"
            if data is not None:
                if len(data) > 200_000_000:
                    raise StudioError("The file is larger than 200 MB.")
                z.write_bytes(data)
            elif src and src.is_file():
                z = src
            else:
                raise StudioError(f"File not found: {src}", "Give the absolute path of the zip.")
            try:
                got = formats.unpack(z, Path(tmp) / "files")
            except formats.ArchiveError as e:
                raise StudioError(str(e), "Unpack it and import the files one by one.")
            recs, skipped = [], list(got["skipped"])
            for f in got["files"]:
                if f["kind"] not in formats.PART_KINDS:
                    skipped.append({"name": f["name"], "why": f"a {f['kind']}, not a 3D part"})
                    continue
                try:
                    recs.append(self.import_reference(p, Path(f["path"]), Path(f["name"]).name, units=units, scale=scale))
                except StudioError as e:
                    skipped.append({"name": f["name"], "why": str(e)[:200]})
        if not recs:
            raise StudioError(f"{(name or (src.name if src else 'The zip'))} holds no 3D part Form Studio reads.",
                              formats.unsupported("x.zip").split(". ", 1)[-1])
        return {**recs[0], "archive": {"imported": [r["file"] for r in recs], "skipped": skipped[:20]}}

    def uses_references(self, rid: str) -> bool:
        """Only designs that call self.reference(...) or MeshBody.load(...) depend on imported parts (cheap text test, cached per source)."""
        if not rid.startswith(SOURCE_PREFIX):
            return False
        cache = self.__dict__.setdefault("_uses_refs", {})
        if rid not in cache:
            f = source_path(self.sources, rid)
            if f.exists():
                text = f.read_text(encoding="utf-8")
                cache[rid] = "reference(" in text or "MeshBody.load(" in text   # a mesh body reads a reference too
            else:
                cache[rid] = False
        return cache[rid]

    def import_reference(self, p: dict, src: Path, name: str | None = None, data: bytes | None = None,
                         units: str = "auto", scale: float = 1.0) -> dict:
        """Copy a STEP or STL into the project's references, measure it in the kernel, keep a display mesh.

        The part is drawn as a blueprint companion in its own coordinates (the design's frame), and a design can
        read it with self.reference(name). Re-importing the same name replaces the file.

        units ("auto", "mm", "cm", "m", "in") and scale say what a mesh's numbers are: a mesh given in other units is
        kept as an STL in millimetres (STEP, IGES and BREP state their own units: refused there). With "auto", a
        mesh whose size makes no sense in millimetres (0.08 across) is imported as it is, with units_check carrying
        the warning and the one question to ask before designing around it.
        """
        from . import formats
        from .recon import project as recon_project
        factor = recon_project.units_factor(units, scale)
        if (Path(name or "").suffix.lower() == ".zip" or (src and src.suffix.lower() == ".zip")):
            return self._import_zip(p, src, name, data, units=units, scale=scale)
        if abs(factor - 1.0) > 1e-12:
            from .recon.mesh import FORMATS as MESH_FORMATS
            suffix = Path(name or "").suffix.lower() or (src.suffix.lower() if src else "")
            if suffix not in MESH_FORMATS:
                raise StudioError(f"units/scale apply to meshes; {suffix or 'this file'} states its own units.",
                                  "Import STEP, IGES or BREP without units or scale.")
            import tempfile
            with tempfile.TemporaryDirectory(prefix="ref-units-", dir=self.root) as tmp:
                srcf = src
                if data is not None:
                    srcf = Path(tmp) / ("in" + suffix)
                    srcf.write_bytes(data)
                try:
                    out = recon_project.scaled_copy(srcf, factor, Path(tmp) / "scaled")
                except (ValueError, OSError) as e:
                    raise StudioError(f"Could not read {Path(name or srcf).name} as a mesh to scale: {e}",
                                      "Export it as STL, OBJ or 3MF, or import it without units.") from None
                data = out.read_bytes()
            stem = Path(name).stem if name else (src.stem if src else "part")
            name, src = stem + ".stl", None
            rec = self.import_reference(p, Path(name), name, data=data)
            rec["units_check"] = {"units": units, "factor": factor, "source": "the call",
                                  "note": f"the mesh's numbers × {factor:g} = millimetres; kept as an STL in mm"}
            return rec
        if name and src and Path(name).suffix.lower() not in REF_FORMATS and src.suffix.lower() in REF_FORMATS:
            name += src.suffix.lower()          # a label ("Original base") for a .stl: keep the file's format
        asked = name or src.name
        name = self._ref_name(asked)
        if Path(name).suffix not in REF_FORMATS:
            raise StudioError(formats.unsupported(name), "Export the part from its program as STEP, or as STL, OBJ or "
                              "3MF for a mesh.")
        d = self.dir(p["id"]) / "references"
        d.mkdir(parents=True, exist_ok=True)
        converted = None
        if Path(name).suffix == ".gltf" and data is None and src and src.is_file():
            # a .gltf keeps its data in files beside it: read it where it is, keep the triangles as an OBJ
            from .recon import mesh as meshmod
            try:
                parts, _info = meshmod.read_parts(src)
            except (OSError, ValueError) as e:
                raise StudioError(f"Could not read {src.name}: {e}", "Send the .glb, or a zip of the .gltf with its .bin.")
            src, data, converted = None, _obj_text(parts).encode("utf-8"), "gltf"
            name = name[:-5] + ".obj"
        origin = src.name if src else asked
        kept = self._free_ref_name(self.load(p["id"]), name, origin)
        renamed = kept != name and name
        name = kept
        target = d / name
        tmp = d / (name + ".tmp")
        if data is not None:
            if len(data) > 200_000_000:
                raise StudioError("The file is larger than 200 MB.")
            tmp.write_bytes(data)
        else:
            if not src.is_file():
                raise StudioError(f"File not found: {src}", "Give the absolute path of a STEP or STL file.")
            shutil.copyfile(src, tmp)
        try:
            info = self._k("reference", timeout=180, path=str(tmp), fmt=Path(name).suffix,
                           out=str(d / (name + ".view.json")))
        except StudioError as e:
            tmp.unlink(missing_ok=True)
            raise StudioError(f"Could not read {name}: {e}", e.hint or "Check that the file is a valid STEP or a closed STL.")
        fsutil.replace(tmp, target)
        rec = {"file": name, "kind": "part", "format": "step" if name.endswith((".step", ".stp")) else Path(name).suffix[1:],
               **({"converted_from": converted} if converted else {}),
               "ts": time.time(), "sha256": sha_file(target), "bytes": target.stat().st_size,
               "bbox": info["bbox"], "volume_mm3": info["volume_mm3"], "solids": info.get("solids"),
               "triangles": info.get("triangles_in_file", info.get("triangles")), "evidence": "computed",
               "imported_from": origin, **({"renamed_from": renamed} if renamed else {}),
               **({"surface_from_points": info["pointcloud"]} if info.get("pointcloud") else {}), **({"drawn": info["drawn"]} if info.get("drawn") else {})}
        if rec["format"] not in ("step", "stp", "iges", "igs", "brep") and info.get("bbox"):
            uc = recon_project.units_check(target, "auto", 1.0, size=[b - a for a, b in zip(*info["bbox"])])
            if not uc.get("plausible", True):
                rec["units_check"] = {k: uc[k] for k in ("units", "source", "plausible", "likely", "why", "ask", "size_mm")
                                      if k in uc}
        with self.lock(p["id"]):
            p = self.load(p["id"])
            refs = [r for r in p["brief"]["references"] if not (r.get("kind") == "part" and r["file"] == name)]
            p["brief"]["references"] = refs + [rec]
            self.decide(p, "reference", f"Imported reference part {name}: "
                        + " × ".join(f"{b - a:.1f}" for a, b in zip(*info["bbox"])) + " mm"
                        + (f", {info['volume_mm3'] / 1000:.2f} cm³" if info.get("volume_mm3") else "") + " (computed).")
            self.save(p)
        self.__dict__.get("_uses_refs", {}).clear()
        return rec

    # ---- mesh to editable CAD (form/recon) ----------------------------
    def reconstruct(self, src, **kw) -> dict:
        """A new design reconstructed from an STL, OBJ or 3MF file (form/recon/project.py)."""
        from .recon import project
        return project.reconstruct(self, src, **kw)

    def reconstruct_reference(self, p: dict, file: str, **kw) -> dict:
        """"Make editable": a new design reconstructed from a mesh imported into project p."""
        from .recon import project
        return project.reconstruct_reference(self, p, file, **kw)

    def reference_companions(self, p: dict) -> list:
        """Imported parts as viewport companions. `size`/`origin` give older viewers a bounding box to draw."""
        out, d, drawn = [], self.dir(p["id"]) / "references", False
        if p.get("board"):                           # a design made around a circuit board: the board itself, in colour
            from .board import view as board_view
            b = board_view.companion(self, p)
            if b:
                out.append(b)
                drawn = True
        for r in self.references(p):
            if r.get("role") == "board" and drawn:     # drawn above as the board, not as a blueprint outline
                continue
            f = d / (r["file"] + ".view.json")
            try:
                v = json.loads(f.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            (x0, y0, z0), (x1, y1, z1) = r["bbox"]
            out.append({"kind": "part", "label": r["file"], "size": [x1 - x0, y1 - y0, z1 - z0],
                        "origin": [(x0 + x1) / 2, (y0 + y1) / 2, z0], "rot_x_deg": 0,
                        "mesh": {"positions": v["positions"], "indices": v["indices"]}, "edges": v.get("edges", "")})
        return out

    def freecad_macro(self, p: dict) -> tuple[str, str]:
        """(file name, text) of a FreeCAD macro that rebuilds the current export from its STEP."""
        keys = self.keys(p)
        ex = self.read(p, "exports", keys["exports"])
        if not ex:
            raise StudioError("There is no current export.", "Run the pipeline first.", status=409)
        if "step" not in ex["files"]:
            raise StudioError("This is a mesh design (OpenSCAD); there is no STEP file for FreeCAD to rebuild from.",
                              "Open the STL in FreeCAD instead (Mesh workbench).", status=409)
        rev, recipe = self.rev(p), self.recipe(p)
        params = [{"key": k, "label": recipe.spec(k).label, "value": v, "unit": recipe.spec(k).unit,
                   "source": rev["provenance"].get(k, {}).get("source", "assumed")} for k, v in rev["values"].items()]
        st = ex["files"]["step"]
        name = f"{p['id']}_r{rev['n']:02d}.FCMacro"
        return name, cad_bridges.freecad_macro(p["name"], rev["n"], st["name"], st["sha256"], params)

    # ---- composed state for the UI --------------------------------------
    def state(self, pid: str) -> dict:
        p = self.load(pid)
        recipe = self.recipe(p)
        status = self.status(p)
        keys = {n: status[n]["key"] for n in NODES}
        model = purpose_mod.is_model(p)
        fit = None if model else self.fit(p)          # the fit model is about a printer's accuracy
        costs = {} if model else self.costs(p)
        out = {
            "purpose": purpose_mod.describe(p),
            "project": {k: v for k, v in p.items() if k != "produced"},
            "recipe": recipe.public(), "status": status, "approval": self.approval_state(p, status),
            "gate": self.gate(p, status), "fit": fit, "actions": fit_mod.next_actions(fit, costs), "costs": costs,
            "calibration": {"profile": self.profile(p), "correction": self.calibration.correction(self.profile(p)),
                            "records": [r for r in self.calibration.records() if r["profile"] == self.profile(p)][-20:]},
            "printer": self.printer_state(p),
            "checks": self.read(p, "checks", keys["checks"]) if status["checks"]["state"] == "current" else None,
            "slice": self.read(p, "slice", keys["slice"]) if status["slice"]["state"] == "current" else None,
            "exports": self.read(p, "exports", keys["exports"]) if status["exports"]["state"] == "current" else None,
            "releases": sorted(d.name for d in (self.dir(pid) / "releases").glob("r*")) if (self.dir(pid) / "releases").exists() else [],
            "recovered": p.get("_recovered"),
        }
        from . import contract, maker_docs
        out["documents"] = maker_docs.available(self, p)          # maker documents the working files can produce
        # the named presets the app's detents offer, and which one this design uses
        out["presets"] = {"export": [{"id": k, **v} for k, v in EXPORT_PRESETS.items()], "export_now": p.get("export_quality") or "standard",
                          "layer": [{"id": k, **v} for k, v in LAYER_PRESETS.items()],
                          "layer_now": (p.get("print_overrides") or {}).get("layer")}
        sheet = contract.prove(self, p, compute=False)            # the brief's requirements as measured, when they were
        if sheet:
            out["proof"] = {"summary": contract.summary(sheet), "green": sheet["green"], "rows": contract.table(sheet)}
        return out

    def layers(self, p: dict, plate: int | None = None) -> list:
        key = self.keys(p)["slice"]
        ck = f"{key}:{plate or 1}"
        if ck not in self._layers_cache:
            meta, folder, gcode = self.plate_meta(p, plate)
            self._layers_cache.clear()
            self._layers_cache[ck] = slicer.parse_layers(folder / gcode, meta.get("slicer_kind"))
        return self._layers_cache[ck]

    # ── project housekeeping: rename, duplicate, delete (app shell) ──────────────────────────────────────────
    def _summary(self, pid: str) -> dict:
        """One project as Studio.list() reports it."""
        for row in self.list():
            if row["id"] == pid:
                return row
        raise StudioError("Unknown project.", status=404)

    @staticmethod
    def _pid(p_or_id) -> str:
        return p_or_id["id"] if isinstance(p_or_id, dict) else str(p_or_id or "")

    @staticmethod
    def _clean_name(name) -> str:
        name = " ".join(str(name or "").split())
        if not name:
            raise StudioError("A project needs a name.", "Type a name of up to 80 characters.")
        if len(name) > 80:
            raise StudioError("That name is too long.", "Use 80 characters or fewer.")
        return name

    def rename_project(self, p_or_id, name) -> dict:
        """Change the display name only. The id (and so the folder, links and releases) stays what it was."""
        pid, name = self._pid(p_or_id), self._clean_name(name)
        with self.lock(pid):
            p = self.load(pid)
            p["name"] = name
            self.save(p)
        return self._summary(pid)

    def adopt(self, pid: str, src_pid: str, via: str) -> dict:
        """Put design pid into src_pid's family (lineage via `via`): an alternative to it, or a design made editable
        from a mesh imported into it. Returns the design's summary."""
        src = self.load(src_pid)
        with self.lock(pid):
            p = self.load(pid)
            p["lineage"] = lineage(src, via)
            self.save(p)
        return self._summary(pid)

    def duplicate_project(self, p_or_id, name=None) -> dict:
        """Copy a project (revisions, variants, built artifacts) under a new id derived from the new name.
        The copy is not approved: approvals and release folders describe the original and are left out."""
        src_id = self._pid(p_or_id)
        with self.lock(src_id):
            src = self.load(src_id)
            if name is None or not str(name).strip():
                name = str(src["name"])[:75] + " copy"
            name = self._clean_name(name)
            base = slugify(name)
            pid, i = base, 2
            while (self.root / pid).exists():
                pid, i = f"{base}-{i}", i + 1
            dest = self.root / pid
            try:
                shutil.copytree(self.dir(src_id), dest, ignore=shutil.ignore_patterns("*.tmp", "*.bak", "releases"))
                p = json.loads((dest / "project.json").read_text(encoding="utf-8"))
                had = len(p.get("approvals") or [])
                p.update({"id": pid, "name": name, "created": time.time(), "approvals": [],
                          "lineage": lineage(src, "duplicate")})
                p.setdefault("decisions", []).append({
                    "ts": time.time(), "rev": p["head"], "kind": "note",
                    "text": f"Copied from “{src['name']}” ({src_id})."
                            + (" Its approval and releases stay with the original; this copy is not approved." if had else "")})
                self.save(p)
            except (OSError, ValueError) as e:
                shutil.rmtree(dest, ignore_errors=True)
                raise StudioError(f"Could not copy the project: {e}",
                                  "Check that the projects folder is writable and has free space.", status=500)
        # the copy carries on the original's latest conversation as a branch of the same thread, not a blank one
        from .conversations import Conversations
        try:
            store = Conversations(self.root)
            last = store.latest(src_id)
            if last:
                store.fork(last["id"], project=pid, reason="duplicate")
        except Exception as e:                        # the copy exists either way; say what was not linked
            self.activity(pid, "warning", f"The conversation of {src['name']} was not carried over: {e}", by="Form Studio")
        return self._summary(pid)

    def delete_project(self, p_or_id) -> dict:
        """Move the project folder to <data dir>/.trash/<id>-<UTC timestamp>. Nothing is erased: moving the folder
        back restores the project."""
        pid = self._pid(p_or_id)
        d = self.dir(pid)
        if not (d / "project.json").exists() and not (d / "project.json.bak").exists():
            raise StudioError("Unknown project.", status=404)
        if any(j.get("project") == pid and j.get("state") == "running" for j in list(self.jobs.values())):
            raise StudioError("This project is still building.", "Wait for the pipeline to finish, then delete it.", status=409)
        try:
            name = self.load(pid).get("name") or pid
        except Exception:
            name = pid
        trash = self.root / ".trash"
        stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
        dest, i = trash / f"{pid}-{stamp}", 2
        with self.run_lock(pid), self.lock(pid):         # another process's pipeline finishes first
            try:
                trash.mkdir(parents=True, exist_ok=True)
                while dest.exists():
                    dest, i = trash / f"{pid}-{stamp}-{i}", i + 1
                shutil.move(str(d), str(dest))
            except OSError as e:
                raise StudioError(f"Could not move the project to the trash: {e}",
                                  "Close any program that has the project's files open and try again.", status=500)
        self._locks.pop(pid, None)
        self._layers_cache.clear()
        # conversations about this design stay, but no longer point at a project that is gone
        detached, missed = 0, []
        from .conversations import Conversations
        store = Conversations(self.root)              # shares the chat service's lock on the same folder
        try:
            metas = store.list(project=pid, limit=100000)
        except Exception as e:                        # the project is in the trash either way; say what was not done
            metas, missed = [], [f"list: {type(e).__name__}: {e}"]
        for m in metas:
            try:
                store.update(m["id"], project=None, project_was={"id": pid, "name": name})
                detached += 1
            except Exception as e:
                missed.append(f"{m['id']}: {type(e).__name__}: {e}")
        try:                                          # the conversations that made or touched it list it as trashed
            store.mark_trashed(pid)
        except Exception as e:
            missed.append(f"designs: {type(e).__name__}: {e}")
        if missed:
            self.activity(None, "warning", f"{len(missed)} conversation(s) still name the deleted design {name}.", by="Form Studio")
        return {"ok": True, "id": pid, "trash": str(dest), "conversations_detached": detached, "conversations_missed": missed}
