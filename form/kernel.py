"""Geometry kernel operations. Runs inside the worker process only.

Everything that touches OCCT lives here so the server stays responsive and a
kernel crash or runaway boolean can be killed without losing project state.
"""
from __future__ import annotations

import base64
import os
import re
import time
from pathlib import Path

import numpy as np

from .recipes import RecipeError, resolve

KERNEL_ID = None
_cache: dict = {}     # geometry key -> built model (kept small)
ORIENTATIONS = {      # name -> (rot_x, rot_y) applied before dropping to the plate
    "as_modelled": (0, 0), "on_back": (90, 0), "on_front": (-90, 0),
    "on_left": (0, 90), "on_right": (0, -90), "inverted": (180, 0),
}
ORIENT_LABEL = {"as_modelled": "Base down", "on_back": "On its back", "on_front": "On its front",
                "on_left": "On left side", "on_right": "On right side", "inverted": "Upside down"}


def kernel_id() -> str:
    global KERNEL_ID
    if KERNEL_ID is None:
        import build123d
        import OCP
        KERNEL_ID = f"build123d {build123d.__version__} / OCP {getattr(OCP, '__version__', '?')}"
    return KERNEL_ID


def _b64(a: np.ndarray) -> str:
    return base64.b64encode(np.ascontiguousarray(a).tobytes()).decode()


class _Skin:
    """The faces of one build stage, for asking "is this point on that stage's surface?" quickly.

    Measuring a point against the whole stage at once costs time in proportion to its faces, for every face of the
    result: a design made of imported meshes (thousands of triangle faces) then took longer than the kernel's time
    limit. A face carried over unchanged is recognised by identity; otherwise only faces whose box holds the point
    are measured, found through a grid of the boxes (a mesh body's stage has tens of thousands of faces, and testing
    every box for every face of the result was quadratic: a lithophane's two stages took minutes)."""

    CELLS_MAX = 64          # a box over more grid cells than this (a long wall) is kept in a short list checked always

    def __init__(self, shape):
        self.faces = list(shape.faces())     # a plain list: indexing a ShapeList copies it (O(n) per face)
        self.ids = {hash(f) for f in self.faces}
        boxes = []
        for f in self.faces:
            bb = f.bounding_box()
            boxes.append((bb.min.X, bb.min.Y, bb.min.Z, bb.max.X, bb.max.Y, bb.max.Z))
        self.lo = np.array([b[:3] for b in boxes], dtype=np.float64).reshape(-1, 3)
        self.hi = np.array([b[3:] for b in boxes], dtype=np.float64).reshape(-1, 3)
        self.grid: dict = {}
        self.big: list = []
        self.cell = 0.0
        if len(self.faces) > 256:
            ext = (self.hi - self.lo).max(axis=1)
            self.cell = max(float(np.median(ext)) * 2.0, 1e-3)
            a = np.floor(self.lo / self.cell).astype(np.int64)
            b = np.floor(self.hi / self.cell).astype(np.int64)
            for i in range(len(self.faces)):
                (x0, y0, z0), (x1, y1, z1) = a[i], b[i]
                if (x1 - x0 + 1) * (y1 - y0 + 1) * (z1 - z0 + 1) > self.CELLS_MAX:
                    self.big.append(i)
                    continue
                for x in range(x0, x1 + 1):
                    for y in range(y0, y1 + 1):
                        for z in range(z0, z1 + 1):
                            self.grid.setdefault((x, y, z), []).append(i)

    def _near(self, probe, d: float):
        """The faces whose box, grown by d, holds the probe."""
        if not self.cell:
            return np.nonzero(np.all((self.lo - d <= probe) & (probe <= self.hi + d), axis=1))[0]
        lo = np.floor((np.asarray(probe) - d) / self.cell).astype(np.int64)
        hi = np.floor((np.asarray(probe) + d) / self.cell).astype(np.int64)
        cand = set(self.big)
        for x in range(lo[0], hi[0] + 1):
            for y in range(lo[1], hi[1] + 1):
                for z in range(lo[2], hi[2] + 1):
                    cand.update(self.grid.get((x, y, z), ()))
        if not cand:
            return []
        idx = np.fromiter(sorted(cand), dtype=np.int64)
        keep = np.all((self.lo[idx] - d <= probe) & (probe <= self.hi[idx] + d), axis=1)
        return idx[keep]

    def holds(self, face, probe, pt, d: float) -> bool:
        if hash(face) in self.ids:
            return True
        return any(pt.distance_to(self.faces[i]) <= d for i in self._near(probe, d))


ON_FACE_UV = ((0.5, 0.5), (0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75), (0.5, 0.25), (0.5, 0.75),
              (0.25, 0.5), (0.75, 0.5), (0.1, 0.1), (0.9, 0.9), (0.1, 0.9), (0.9, 0.1))


def point_on_face(face) -> tuple[float, float, float]:
    """A point that lies on the face itself, for _Skin.holds(): the first of a few (u, v) samples inside the face's
    trimmed region (BRepClass_FaceClassifier); for a face none of them falls on (a thin ring, a sliver), the centre
    of its largest triangle at a fine tessellation, put back on the surface; else its centre. face.center() is the centre of area: on a curved face
    (a lofted or scaled-sphere skin) it lies inside the solid, off every surface, so a skin face an operation only
    trimmed read as made by that operation. Whether it did then depended on whether the two shapes shared the face's
    TShape (built in one run) or not (read from checkpoints), and refine features got frozen boxes over the whole
    body on a design read from its checkpoints and tight ones on the same design built afresh."""
    try:
        from OCP.BRepAdaptor import BRepAdaptor_Surface
        from OCP.BRepClass import BRepClass_FaceClassifier
        from OCP.BRepTools import BRepTools
        from OCP.TopAbs import TopAbs_IN
        from OCP.gp import gp_Pnt2d
        w = face.wrapped
        u0, u1, v0, v1 = BRepTools.UVBounds_s(w)
        srf = BRepAdaptor_Surface(w)
        for a, b in ON_FACE_UV:
            u, v = u0 + a * (u1 - u0), v0 + b * (v1 - v0)
            if BRepClass_FaceClassifier(w, gp_Pnt2d(u, v), 1e-7).State() == TopAbs_IN:
                q = srf.Value(u, v)
                return (q.X(), q.Y(), q.Z())
    except Exception:                                  # noqa: BLE001
        pass
    try:
        from OCP.BRep import BRep_Tool
        from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
        from OCP.gp import gp_Pnt
        bb = face.bounding_box()
        V, T = face.tessellate(max(1e-3, 0.002 * max(bb.size.X, bb.size.Y, bb.size.Z)))
        if T:
            P = np.array([(x.X, x.Y, x.Z) for x in V], dtype=np.float64)
            T = np.asarray(T, dtype=np.int64)
            a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
            k = int(np.argmax(np.linalg.norm(np.cross(b - a, c - a), axis=1)))
            m = (a[k] + b[k] + c[k]) / 3
            pj = GeomAPI_ProjectPointOnSurf(gp_Pnt(*map(float, m)), BRep_Tool.Surface_s(face.wrapped))
            if pj.NbPoints():
                q = pj.NearestPoint()
                return (q.X(), q.Y(), q.Z())
            return tuple(float(x) for x in m)
    except Exception:                                  # noqa: BLE001 - the centre, as before
        pass
    c = face.center()
    return (c.X, c.Y, c.Z)


def _where(e: BaseException, recipe) -> str:
    """The exception and, for a design written as code, the line of that code it came from: an agent fixes the
    source from this, so the type alone ("TypeError") is not enough."""
    import os
    import traceback
    msg = f"{type(e).__name__}: {e}".strip().rstrip(":")
    srcs = {os.path.realpath(f.__code__.co_filename) for c in type(recipe).__mro__ if c.__module__ not in ("builtins",)
            and not c.__module__.startswith("form.") for f in vars(c).values() if hasattr(f, "__code__")}
    if srcs:                                          # a design written as code: point at its line
        frames = [f for f in traceback.extract_tb(e.__traceback__) if os.path.realpath(f.filename) in srcs]
        if frames:
            f = frames[-1]
            msg += f" (line {f.lineno}" + (f": {f.line.strip()[:120]}" if f.line else "") + ")"
    return msg[:600]


def _build(recipe_id: str, values: dict, tol: float):
    """Build, attribute every face to a feature, and tessellate at tol (no store: _get keeps built solids)."""
    return _tessellated(_build_brep(recipe_id, values), tol)


ATTR_TOL = 0.05     # faces are attributed on a mesh at this tolerance, once per build, whatever tolerance is asked


def _build_brep(recipe_id: str, values: dict):
    """Build and attribute every face of the result to a feature: the B-rep model every tessellation, export and
    check is derived from (see _tessellated). This is the expensive step; _brep keeps its result."""
    from build123d import CenterOf
    recipe = resolve(recipe_id)
    v = recipe.validate(values)
    t0 = time.perf_counter()
    craft_notes = _craft_notes()                   # clear what an earlier build left
    from . import build_diag, featureprog
    from .recipes.base import recording
    featureprog.begin()
    _LAST["stages"] = []
    _LAST["features"] = [(getattr(f, "id", ""), getattr(f, "label", "") or "") for f in getattr(recipe, "features", None) or []]
    try:
        with recording(on_stage=_stage_out if PROGRESS is not None else None) as made:
            _LAST["stages"] = made                 # what was built before a failure (op_try_build keeps it)
            stages = recipe.build(v)
    except RecipeError as e:                       # the design's, form.craft's or parts.checked's own words + the line
        try:
            err = build_diag.wrap(e, recipe)
        except Exception:
            raise e
        raise err from e
    except Exception as e:                         # the kernel's text, read into a cause, the feature and fixes
        try:
            err = build_diag.error(e, recipe)
        except Exception:
            err = RecipeError(f"The kernel could not build this shape: {_where(e, recipe)}", "",
                              "Step back toward the last value that built, then change one parameter at a time.")
        raise err from e
    final = stages[-1].shape
    t_build = time.perf_counter() - t0
    craft_notes = _craft_notes()                   # fallbacks form.craft took (a smaller fillet, a ruled loft)
    empty = [s.feature for i, s in enumerate(stages) if i and s.shape is stages[i - 1].shape]
    # a mesh body (every face one planar triangle: a lithophane, a gyroid, a scan) is read as its triangles: OCCT's
    # validity check means nothing for it and took seconds per stage on 60,000 faces (form/recipes/meshsolid.py)
    final_faces = list(final.faces())
    got = _facet_triangles(final_faces, getattr(final, "_form_facets", None))
    facet_body = got is not None and not got[3]
    if not getattr(recipe, "mesh", False) and not facet_body:
        for s in stages[:-1]:                      # a broken boolean early on can hide behind a valid-looking result
            try:
                bad = not s.shape.is_valid
            except Exception:
                bad = False
            if bad:
                craft_notes.append(f"stage {s.feature}: not a valid solid (a boolean failed; often a loft that "
                                   "folds over itself or two faces that just touch); later stages may hide it")
    solids = final.solids()
    want = getattr(recipe, "solids", 1)
    mesh = getattr(recipe, "mesh", False)          # a sewn triangle mesh: OCCT validity is not meaningful for it
    if not mesh and len(solids) != want:
        _stage_report(stages, want)                # name the stage where the solid count first went wrong
    if (not mesh and not facet_body and not final.is_valid and not getattr(recipe, "allow_invalid", False)) or len(solids) != want:  # allow_invalid: a partial build kept as it is (form/featureprog.py)
        raise RecipeError(
            f"The result is {len(solids)} solid(s) (valid={final.is_valid}); this design declares {want}", stages[-1].feature,
            "A cut has split the body, or parts touch and fused. Separate parts by a gap, or reduce the last change.")

    moved: dict = {}
    feats, tess = _attribute(final, stages, ATTR_TOL, moved, faces=final_faces, got=got)
    if facet_body:                                 # exact from its own triangles, no OCCT integration over 60,000 faces
        T3 = got[1]
        vol6 = np.einsum("ij,ij->i", T3[:, 0], np.cross(T3[:, 1], T3[:, 2]))
        volume = float(vol6.sum() / 6.0)
        area = float((np.linalg.norm(np.cross(T3[:, 1] - T3[:, 0], T3[:, 2] - T3[:, 0]), axis=1) / 2).sum())
        c = ((T3.sum(axis=1) / 4.0) * vol6[:, None]).sum(axis=0) / max(vol6.sum(), 1e-300)
        com = (float(c[0]), float(c[1]), float(c[2]))
        lo, hi = T3.reshape(-1, 3).min(axis=0), T3.reshape(-1, 3).max(axis=0)
        bbox = [[float(x) for x in lo], [float(x) for x in hi]]
    else:
        bb = final.bounding_box()
        cm = final.center(CenterOf.MASS)
        com = (cm.X, cm.Y, cm.Z)
        bbox = [[bb.min.X, bb.min.Y, bb.min.Z], [bb.max.X, bb.max.Y, bb.max.Z]]
        volume, area = float(final.volume), float(final.area)
    base = {
        "recipe": recipe, "values": v, "shape": final, "face_features": feats,
        "bbox": bbox, "volume": volume, "area": area, "com": com,
        "t_build": t_build, "t_total": time.perf_counter() - t0, "craft_notes": craft_notes,
        "unchanged_stages": empty, "brep_from": "built", **featureprog.report(), "facet_body": facet_body,
        # faces a feature only carried to another place (form/moves.py): [[face index, [features]], ...]
        "face_moved": sorted([i, f] for i, f in moved.items()),
        # the solid as each feature left it (form/proving.py); not kept on disk: a model read from the store
        # proves its rows on the finished solid only
        "stages": [(s.feature, s.shape) for s in stages],
    }
    _finish_base(base)
    base["_tess"][ATTR_TOL] = tess
    return base


def _face_mesh(face, trsf_loc=None, uv: bool = False):
    """(P, T) of one face's current triangulation (outward winding), or None. uv=True: (P, T, UV), UV the surface
    parameters of every node (None when the triangulation has none): form/surfuv.py evaluates normals and curvature
    there instead of projecting each point back onto the surface."""
    from OCP.BRep import BRep_Tool
    from OCP.TopAbs import TopAbs_REVERSED
    from OCP.TopLoc import TopLoc_Location
    loc = TopLoc_Location()
    tri = BRep_Tool.Triangulation_s(face.wrapped, loc)
    if tri is None or tri.NbTriangles() == 0:
        return None
    trsf = loc.Transformation()
    P = np.empty((tri.NbNodes(), 3), dtype=np.float64)
    for i in range(1, tri.NbNodes() + 1):
        q = tri.Node(i).Transformed(trsf)
        P[i - 1] = (q.X(), q.Y(), q.Z())
    T = np.array([tri.Triangle(i).Get() for i in range(1, tri.NbTriangles() + 1)], dtype=np.uint32) - 1
    if face.wrapped.Orientation() == TopAbs_REVERSED:
        T = T[:, [0, 2, 1]]
    if uv:
        from .surfuv import uv_nodes
        return P, T, uv_nodes(tri, len(P))
    return P, T


REL_DEFLECTION = 2e-5      # a deflection is at least this share of the part's diagonal: 0.02 mm on a metre


def size_tol(shape, tol: float) -> float:
    """tol, or a coarser deflection for a large part: a fixed 0.01-0.05 mm on a metre-long profile with small arcs
    makes millions of triangles for a difference no screen or printer shows (parts under 1 m keep tol)."""
    try:
        return max(float(tol), REL_DEFLECTION * float(shape.bounding_box().diagonal))
    except Exception:                                    # noqa: BLE001 - no box: the asked tolerance
        return float(tol)


MESH_BODY_FACES = 200      # from this many faces a solid is looked at as a mesh body (form/meshclose.py, the same)
MESH_BODY_SAMPLE = 64      # faces read first to tell; most of them planar triangles: the rest are read too
MESH_BODY_SHARE = 0.75


def _facet_triangles(faces, cached=None):
    """A mesh body's faces as they are (form/recipes/meshsolid.py: a gyroid, an imported scan, a lithophane is a solid
    whose every face is one planar triangle). Returns (indices, corners (n, 3, 3) wound outward, unit normals (n, 3),
    the other faces' indices), or None when the first faces show it is not one: BRepMesh then meshes it as before.

    BRepMesh on 157,638 triangle faces makes the same triangles again, face by face: 4.9 s on a Mac (with every core)
    and the walk over its result 2.4 s more, for each view, check and study of a gyroid block; a Windows runner took
    minutes, the design's view waiting past its time limit while the checks read the model on the other worker."""
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
    from OCP.BRepTools import BRepTools, BRepTools_WireExplorer
    from OCP.GeomAbs import GeomAbs_Line, GeomAbs_Plane
    from OCP.TopAbs import TopAbs_REVERSED, TopAbs_WIRE
    from OCP.TopExp import TopExp_Explorer
    pnt = BRep_Tool.Pnt_s

    def tri(w):
        s = BRepAdaptor_Surface(w, False)
        if s.GetType() != GeomAbs_Plane:
            return None
        ex, n = TopExp_Explorer(w, TopAbs_WIRE), 0
        while ex.More():
            n += 1
            ex.Next()
        if n != 1:
            return None
        we, pts = BRepTools_WireExplorer(BRepTools.OuterWire_s(w), w), []
        while we.More():
            if len(pts) == 3 or BRepAdaptor_Curve(we.Current()).GetType() != GeomAbs_Line:
                return None
            p = pnt(we.CurrentVertex())
            pts.append((p.X(), p.Y(), p.Z()))
            we.Next()
        if len(pts) != 3:
            return None
        d = s.Plane().Axis().Direction()
        k = -1.0 if w.Orientation() == TopAbs_REVERSED else 1.0
        return pts, (k * d.X(), k * d.Y(), k * d.Z())

    n = len(faces)
    if n < MESH_BODY_FACES:
        return None
    if cached is not None and len(cached) == n:          # the triangles the body was made from, checked on a sample
        C = np.asarray(cached, dtype=np.float64)
        ok = True
        for k in sorted({int(x) for x in np.linspace(0, n - 1, 24)}):
            t = tri(faces[k].wrapped)
            if t is None:
                ok = False
                break
            P = np.asarray(t[0])
            if not np.allclose(np.sort(P, axis=0), np.sort(C[k], axis=0), atol=1e-9, rtol=0) or \
                    np.dot(np.cross(C[k][1] - C[k][0], C[k][2] - C[k][0]), t[1]) <= 0:
                ok = False
                break
        if ok:
            cr = np.cross(C[:, 1] - C[:, 0], C[:, 2] - C[:, 0])
            return list(range(n)), C, cr / np.maximum(np.linalg.norm(cr, axis=1), 1e-300)[:, None], []
    idx, V, N, rest = [], [], [], []
    for i, f in enumerate(faces):
        if i == MESH_BODY_SAMPLE and len(idx) < MESH_BODY_SHARE * MESH_BODY_SAMPLE:
            return None
        try:
            t = tri(f.wrapped)
        except Exception:                                # noqa: BLE001 - a face it cannot read is meshed by BRepMesh
            t = None
        if t is None:
            rest.append(i)
            continue
        idx.append(i)
        V.append(t[0])
        N.append(t[1])
    if not idx:
        return None
    V = np.asarray(V, dtype=np.float64).reshape(-1, 3, 3)
    N = np.asarray(N, dtype=np.float64).reshape(-1, 3)
    cr = np.cross(V[:, 1] - V[:, 0], V[:, 2] - V[:, 0])
    flip = np.einsum("ij,ij->i", cr, N) < 0              # the wire's order is not the face's side: the plane's normal is
    V[flip] = V[flip][:, [0, 2, 1]]
    return idx, V, N, rest


def _mesh_faces(shape, faces, tol, facets: dict | None = None, got=None) -> list:
    """[(face index, P, T, area, UV)] of the solid meshed at tol (size_tol for a large part): shared edge
    discretisation, parallel. The solid's old triangulation goes first, so the result is the one tol gives whatever was
    meshed before. UV: every node's surface parameters (None for a triangulation without them).

    A mesh body's triangle faces are taken as they are (_facet_triangles: exact, no mesher); only its other faces are
    meshed. facets: filled with {face hash: outward normal} when every face is a triangle (the view's _model_facets)."""
    from OCP.BRepMesh import BRepMesh_IncrementalMesh
    from OCP.BRepTools import BRepTools
    if got is None:
        got = _facet_triangles(faces)
    if got is not None:
        idx, V, N, rest = got
        out = []
        if rest:                                         # a mesh body fused with CAD faces: those meshed, sharing edges
            from OCP.BRep import BRep_Builder
            from OCP.TopoDS import TopoDS_Compound
            comp, bld = TopoDS_Compound(), BRep_Builder()
            bld.MakeCompound(comp)
            for i in rest:
                bld.Add(comp, faces[i].wrapped)
            BRepTools.Clean_s(comp)
            BRepMesh_IncrementalMesh(comp, size_tol(shape, tol), False, 0.25, True)
            for i in rest:
                m = _face_mesh(faces[i], uv=True)
                if m is None:
                    continue
                P, T, UV = m
                a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
                out.append((i, P, T, float((np.linalg.norm(np.cross(b - a, c - a), axis=1) / 2).sum()), UV))
        areas = np.linalg.norm(np.cross(V[:, 1] - V[:, 0], V[:, 2] - V[:, 0]), axis=1) / 2
        Ts = np.broadcast_to(np.arange(3, dtype=np.uint32), (len(idx), 1, 3)).copy()
        out.extend((i, V[k], Ts[k], float(areas[k]), None) for k, i in enumerate(idx))
        if rest:
            out.sort(key=lambda x: x[0])
        elif facets is not None:
            facets.update((faces[i].wrapped.__hash__(), N[k]) for k, i in enumerate(idx))
        return out
    BRepTools.Clean_s(shape.wrapped)
    BRepMesh_IncrementalMesh(shape.wrapped, size_tol(shape, tol), False, 0.25, True)
    out = []
    for i, face in enumerate(faces):
        m = _face_mesh(face, uv=True)
        if m is None:
            continue
        P, T, UV = m
        a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
        areas = np.linalg.norm(np.cross(b - a, c - a), axis=1) / 2
        out.append((i, P, T, float(areas.sum()), UV))
    return out


def _tri_keys(V: np.ndarray) -> np.ndarray:
    """One integer per triangle (n, 3, 3): its centroid on a 1e-5 mm grid, hashed. Equal triangles, equal keys."""
    q = np.round(V.mean(axis=1) * 1e5).astype(np.int64)
    return q[:, 0] * np.int64(73856093) ^ q[:, 1] * np.int64(19349663) ^ q[:, 2] * np.int64(83492791)


def _attribute_facets(got, stages):
    """_attribute for a mesh body built from mesh-body stages, by its triangles: a triangle belongs to the last stage
    that did not have it already (the same rule as the surface test, exact on facets). None when a stage is not a
    mesh body or a stage moved a solid (then the surface test decides)."""
    from . import moves as _moves
    idx, V, _N, rest = got
    if rest:
        return None
    keys = _tri_keys(V)
    last_missing = np.full(len(idx), -1, dtype=np.int64)
    stage_keys = []
    for st_ in stages[:-1]:
        g = _facet_triangles(list(st_.shape.faces()), getattr(st_.shape, "_form_facets", None))
        if g is None or g[3]:
            return None
        stage_keys.append(_tri_keys(g[1]))
    stage_keys.append(keys)
    for j in range(len(stages) - 1):
        # a stage that moved a whole solid (a layout) is followed back by the surface test. One that carried most of
        # its triangles over in place, in one solid, moved nothing: the motion test (1.7 s on a lithophane) is skipped
        nxt = stages[j + 1].shape
        carried = float(np.isin(stage_keys[j + 1], stage_keys[j]).mean()) if len(stage_keys[j + 1]) else 0.0
        one = len(nxt.solids()) == 1 if hasattr(nxt, "solids") else False
        if not (one and carried >= 0.5) and _moves.stage_motions(stages[j].shape, nxt):
            return None
        last_missing[~np.isin(keys, stage_keys[j])] = j
    names = [s.feature for s in stages]
    feats: list = [None] * (max(idx) + 1 if idx else 0)
    for i, k in zip(idx, (last_missing + 1).tolist()):
        feats[i] = names[k]
    return feats


def _attribute(final, stages, tol, moved: dict | None = None, faces: list | None = None, got=None):
    """The feature of every face of the result (by face index; None for a face with no triangles), and the mesh at
    tol it was read on. A final face belongs to the last stage that created the surface under it. A stage that only
    moved a solid (form/moves.py: a layout, an arrangement) did not create its surfaces: the face is followed back
    through the motion to the feature that made it. moved: filled with {face index: [features that moved it]}.
    faces, got: the result's faces and their _facet_triangles, when the caller has them. A mesh body whose stages are
    mesh bodies is attributed by its triangles (_attribute_facets): the surface test below took 7 s on a lithophane."""
    from build123d import Vertex
    from . import moves as _moves
    if faces is None:
        faces = list(final.faces())         # a plain list: indexing a ShapeList copies it (O(n) per face)
    tess = _mesh_faces(final, faces, tol, got=got)
    if got is not None and len(stages) > 1:
        fast = _attribute_facets(got, stages)
        if fast is not None and len(fast) == len(faces):
            return fast, tess
    skins = [_Skin(s.shape) for s in stages[:-1]]
    motions = [[]] + [_moves.stage_motions(stages[j - 1].shape, stages[j].shape) for j in range(1, len(stages))]
    feats: list = [None] * len(faces)
    for i, P, T, _area, _uv in tess:
        face = faces[i]
        a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
        areas = np.linalg.norm(np.cross(b - a, c - a), axis=1) / 2
        k = int(np.argmax(areas))
        probe = (a[k] + b[k] + c[k]) / 3
        if face.geom_type.name not in ("PLANE", "CYLINDER", "CONE"):
            # on a large free-form face a coarse triangle's centre can sit tenths of a mm off the surface: use the
            # nearest point on the face's own surface, so the feature test below compares surfaces, not the mesh
            try:
                from OCP.BRep import BRep_Tool
                from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
                from OCP.gp import gp_Pnt
                pj = GeomAPI_ProjectPointOnSurf(gp_Pnt(*map(float, probe)), BRep_Tool.Surface_s(face.wrapped))
                if pj.NbPoints():
                    q = pj.NearestPoint()
                    probe = np.array([q.X(), q.Y(), q.Z()])
            except Exception:
                pass
        feature = stages[0].feature
        pt = Vertex(*probe)
        d = max(1.5 * tol, 0.01)
        f_id = face
        for j in range(len(skins) - 1, -1, -1):
            if skins[j].holds(f_id, probe, pt, d):
                continue
            m = next((x for x in motions[j + 1] if x.holds(probe, d)), None)
            if m is not None:                       # stage j + 1 moved this solid: where was the point before?
                q = m.back(probe)
                if skins[j].holds(None, q, Vertex(*q), d):
                    if moved is not None:
                        moved.setdefault(i, []).append(stages[j + 1].feature)
                    probe, pt, f_id = q, Vertex(*q), None
                    continue
            feature = stages[j + 1].feature
            break
        feats[i] = feature
    return feats, tess


def _finish_base(base, faces=None) -> None:
    """The parts of a B-rep model that follow from its shape and face map: faces in order and faces per feature.
    faces: the shape's faces when the caller has them in order already (the disk store counted them)."""
    if faces is None:
        faces = list(base["shape"].faces())     # a plain list: indexing a ShapeList copies it (O(n) per face)
    base["_faces"] = faces
    by = {}
    for f, feat in zip(faces, base["face_features"]):
        if feat is not None:
            by.setdefault(feat, []).append(f)
    base["by_feature"] = by
    base["_tess"] = {}


def _tessellated(base, tol):
    """The model the operations read: the B-rep model with its faces meshed at tol (each with its feature)."""
    tess = base["_tess"].get(tol)
    t0 = time.perf_counter()
    if tess is None:
        facets: dict = {}
        tess = _mesh_faces(base["shape"], base["_faces"], tol, facets)
        if facets and "_facets" not in base:            # a mesh body: its facets read with its triangles (the view)
            base["_facets"] = facets
    feats, faces = base["face_features"], base["_faces"]
    model = {k: v for k, v in base.items() if k not in ("_tess", "_faces")}
    model["faces"] = [{"feature": feats[i], "P": P, "T": T, "face": faces[i], "area": area, "index": i, "UV": UV}
                      for i, P, T, area, UV in tess if feats[i] is not None]
    model["tol"] = tol
    model["t_mesh"] = time.perf_counter() - t0
    return model


_LAST: dict = {"stages": []}     # the stages the last build made, in order (a failed build's are kept here)


def _stage_mesh(shape):
    """A coarse mesh of one stage, for showing the build as it grows (positions, indices, box)."""
    from OCP.BRepTools import BRepTools
    bb = shape.bounding_box()
    tol = max(0.1, float(bb.diagonal) / 400)
    try:
        P, T = _tessellate(shape, tol)
    finally:
        try:
            BRepTools.Clean_s(shape.wrapped)       # the final build meshes the solid at its own tolerance
        except Exception:
            pass
    return {"positions": _b64(P.astype(np.float32)), "indices": _b64(T.astype(np.uint32)),
            "bbox": [[bb.min.X, bb.min.Y, bb.min.Z], [bb.max.X, bb.max.Y, bb.max.Z]], "triangles": int(len(T))}


def _stage_out(stage) -> None:
    """Send each stage over PROGRESS as it is made, so the last valid solid is on screen while later features build."""
    if PROGRESS is None:
        return
    if not PROGRESS_MESH:                          # by name: what was made before a hang or a crash
        try:
            n = len(stage.shape.solids()) if hasattr(stage.shape, "solids") else 0
            PROGRESS({"kind": "stage_made", "feature": stage.feature, "index": len(_LAST["stages"]), "solids": n})
        except Exception:
            pass
        return
    try:
        if not hasattr(stage.shape, "solids") or not stage.shape.solids():
            return
        m = _stage_mesh(stage.shape)
        if not m["triangles"]:
            return
        feats = _LAST.get("features") or []
        ids = [f for f, _ in feats]
        at = ids.index(stage.feature) + 1 if stage.feature in ids else len(_LAST["stages"])
        PROGRESS({"kind": "stage", "feature": stage.feature, "index": len(_LAST["stages"]), "at": at,
                  "of": max(len(feats), at), "label": dict(feats).get(stage.feature) or "", **m})
    except Exception:
        pass


def _stage_quality(s, mesh: bool) -> tuple[bool, bool]:
    """(shows, valid) for one stage. shows: a non-empty solid whose triangle mesh encloses the volume the B-rep states
    (within 10 %): a boolean that half-failed can leave a "valid" solid that meshes to nothing or to a sliver.
    valid: OCCT's own check (always True for a mesh design)."""
    from OCP.BRepTools import BRepTools
    sh = s.shape
    try:
        if not hasattr(sh, "solids") or not sh.solids():
            return False, False
        vol = float(sh.volume)
        if vol <= 1e-9:
            return False, False
        if mesh:
            return True, True
        bb = sh.bounding_box()
        try:
            P, T = _tessellate(sh, max(0.05, float(bb.diagonal) / 1000))
        finally:
            BRepTools.Clean_s(sh.wrapped)
        if not len(T):
            return False, False
        a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
        mv = abs(float(np.einsum("ij,ij->i", a, np.cross(b, c)).sum()) / 6.0)
        shows = abs(mv - vol) <= 0.10 * vol
        return shows, bool(sh.is_valid)
    except Exception:
        return False, False


def op_try_build(key, recipe_id, values, tol=0.1, dock_mass_g=None):
    """Build like op_summary. When it fails: the error, and how many of the stages made before the failure can be
    kept (they are saved as checkpoints for the partial design, form/featureprog.py): the longest run of valid
    stages that show, else (when the first stage is already not valid by OCCT's check) the longest run that shows,
    with valid=False."""
    try:
        return {"ok": True, "summary": _summary(_get(key, recipe_id, values, tol), dock_mass_g)}
    except RecipeError as e:
        made = list(_LAST["stages"])
        recipe = resolve(recipe_id)
        mesh = bool(getattr(recipe, "mesh", False))
        q = []
        for st in made:
            q.append(_stage_quality(st, mesh))
            if not q[-1][0]:
                break
        keep = next((i for i, (shows, ok) in enumerate(q) if not (shows and ok)), len(q))
        valid = True
        if keep == 0:
            keep = next((i for i, (shows, _ok) in enumerate(q) if not shows), len(q))
            valid = False
        out = {"ok": False, "error": e.public(), "keep": keep, "valid": valid, "stages": [st.feature for st in made],
               "stage_checks": [{"feature": st.feature, "shows": a, "valid": b} for st, (a, b) in zip(made, q)]}
        if keep:
            from . import featureprog
            kept = made[:keep]
            featureprog.save_prefix(recipe_id, recipe.validate(values), kept)
            out["solids"] = len(kept[-1].shape.solids())
        return out


def _stage_report(stages, want: int) -> None:
    """A design whose result has the wrong number of solids: raise a RecipeError naming the first stage that left the
    solid empty (a failed boolean returns nothing) or that changed the count to something the next stages never
    repair, with each stage's count, so the agent fixes that feature instead of guessing."""
    counts = []
    for s in stages:
        try:
            n, vol = len(s.shape.solids()), float(s.shape.volume)
        except Exception:
            n, vol = 0, 0.0
        counts.append((s.feature, n, vol))
    trail = ", ".join(f"{f} {n}" for f, n, _ in counts)
    for i, (f, n, vol) in enumerate(counts):
        if n == 0 or vol <= 1e-9:
            raise _CountError(stages, want, f"The {f} step left no solid (a boolean failed and returned nothing). Solids per stage: "
                              f"{trail}", f, "Overlap the shapes by 0.2 mm instead of touching, move the cut off a loft "
                              "seam or a tangent face, or simplify the shape added in this step.")
    changed = [counts[i][0] for i in range(1, len(counts)) if counts[i][1] != counts[i - 1][1]]
    f = changed[-1] if changed else counts[0][0]
    raise _CountError(stages, want, f"The result is {counts[-1][1]} solid(s); this design declares {want}. Solids per stage: {trail} "
                      f"(read it to find the step that split or fused a part; the count last changed at {f}).", f,
                      "Parts that should stay separate touch or overlap (leave a gap), a cut split a body in two, or a "
                      "piece added does not reach the body it should join.")


def _CountError(stages, want, message, feature, hint):
    """A solid-count failure as a BuildError whose diagnosis lists each stage's solids, volume and validity."""
    from . import build_diag
    try:
        d = build_diag.stage_counts(stages, want)
        d["summary"] = message
    except Exception:
        d = {}
    return build_diag.BuildError(message, feature, hint, [], d)


def _craft_notes() -> list:
    try:
        from .craft import notes
        return notes()
    except Exception:                              # craft is optional for a design; never fail a build over its notes
        return []


CACHE_MAX = 12          # tessellated models kept in a worker, by (caller key, tolerance)
BREPS_MAX = 8           # B-rep models kept in a worker, by content key (form/brepstore.py)
EPHEMERAL = ("var-", "opt-", "mv-", "upto-")   # sweeps, optimiser candidates, morph frames, rollback views: in memory only
_breps: dict = {}       # content key -> B-rep model (no tessellation)
STATS = {"built": 0, "disk": 0, "memory": 0, "waited": 0, "build_s": 0.0}


# A worker's caches are kept by count, and one model can be gigabytes (an octet lattice of 2,000 struts: 3.7 GB): a
# worker over this many MB after a call drops its caches and hands the memory back, so four workers that each built
# something large do not hold it all at once (a 16 GB CI runner ran out of memory and shut down). The B-rep store on
# disk (form/brepstore.py) brings a model back quickly. FORM_KERNEL_WORKER_MB sets it; 0 turns it off.
WORKER_MB = 3072


def _rss_mb() -> float | None:
    """This process's resident memory now, in MB (None where it cannot be read)."""
    try:
        import psutil
        return psutil.Process().memory_info().rss / 2 ** 20
    except Exception:                                    # noqa: BLE001 - psutil is optional
        pass
    try:
        import os
        with open("/proc/self/statm", encoding="ascii") as fh:
            return int(fh.read().split()[1]) * os.sysconf("SC_PAGE_SIZE") / 2 ** 20
    except (OSError, ValueError, IndexError):
        return None


def trim_if_large() -> dict | None:
    """After a call: over the budget, drop the caches and return the memory to the system (see WORKER_MB)."""
    import os
    try:
        budget = float(os.environ.get("FORM_KERNEL_WORKER_MB") or WORKER_MB)
    except ValueError:
        budget = float(WORKER_MB)
    if budget <= 0:
        return None
    before = _rss_mb()
    if before is None or before <= budget:
        return None
    _cache.clear()
    _breps.clear()
    import gc
    gc.collect()
    try:                                                 # glibc keeps freed pages until asked
        import ctypes
        ctypes.CDLL("libc.so.6").malloc_trim(0)
    except (OSError, AttributeError):
        pass
    return {"rss_before_mb": round(before), "rss_after_mb": round(_rss_mb() or 0), "budget_mb": budget}


def _cache_put(k, m) -> None:
    _cache.pop(k, None)
    _cache[k] = m
    while len(_cache) > CACHE_MAX:
        _cache.pop(next(iter(_cache)))


def _brep_put(ck, base) -> None:
    _breps.pop(ck, None)
    _breps[ck] = base
    while len(_breps) > BREPS_MAX:
        _breps.pop(next(iter(_breps)))


def _meta(base) -> dict:
    """What form/brepstore.py keeps next to the B-rep: everything _tessellated needs besides the shape."""
    return {k: base.get(k) for k in ("face_features", "bbox", "volume", "area", "com", "t_build", "t_total",
                                       "craft_notes", "unchanged_stages", "log", "skipped", "parts", "face_moved",
                                       "facet_body")} | \
        {"n_faces": len(base["_faces"]), "kernel": kernel_id()}


def _from_store(ck, recipe, v):
    from . import brepstore
    hit = brepstore.load(ck)
    if hit is None:
        return None
    shape, meta = hit
    base = {"recipe": recipe, "values": v, "shape": shape, "brep_from": "disk",
            **{k: meta.get(k) for k in ("face_features", "bbox", "volume", "area", "t_build", "t_total",
                                        "unchanged_stages")},
            "com": tuple(meta.get("com") or (0.0, 0.0, 0.0)), "craft_notes": list(meta.get("craft_notes") or []),
            "log": list(meta.get("log") or []), "skipped": list(meta.get("skipped") or []),
            "face_moved": list(meta.get("face_moved") or [])}
    if meta.get("parts"):
        base["parts"] = meta["parts"]
    if meta.get("facet_body"):
        base["facet_body"] = True
    _finish_base(base, meta.get("_faces"))
    if len(base["_faces"]) != len(base["face_features"] or []):
        return None
    STATS["disk"] += 1
    return base


def _brep(key: str, recipe_id: str, values: dict):
    """The B-rep model of (recipe, values): this worker's memory, else the disk store any process may have filled,
    else built once (a process already building it is waited for, not raced)."""
    from . import brepstore
    recipe = resolve(recipe_id)
    v = recipe.validate(values)
    ck = brepstore.key(recipe, recipe_id, v)
    base = _breps.get(ck)
    if base is not None:
        STATS["memory"] += 1
        _brep_put(ck, base)
        return base
    persist = not str(key).startswith(EPHEMERAL)
    base = _from_store(ck, recipe, v) if persist else None
    mine = False
    if base is None and persist:
        mine = brepstore.claim(ck)
        if not mine:                                   # another process builds it: wait, then read what it stored
            STATS["waited"] += 1
            from . import featureprog
            left = featureprog.time_left()
            brepstore.wait(ck, None if left is None else max(1.0, left))
            base = _from_store(ck, recipe, v)
            if base is None:
                mine = brepstore.claim(ck)
    try:
        if base is None:
            t = time.perf_counter()
            base = _build_brep(recipe_id, values)
            STATS["built"] += 1
            STATS["build_s"] += time.perf_counter() - t
            if persist and not base.get("skipped"):    # a skip can depend on a hang mark that expires: rebuild then
                brepstore.save(ck, base["shape"], _meta(base))
    finally:
        if mine:
            brepstore.release(ck)
    base["content_key"] = ck
    if not base.get("skipped"):                        # a build that left features out asks again next time: its
        _brep_put(ck, base)                            # skip records (and hang marks) decide, and they change
    return base


def _get(key: str, recipe_id: str, values: dict, tol: float):
    """The model of (recipe, values) tessellated at tol. One build serves every tolerance and every caller key."""
    m = _cache.get((key, tol))
    if m is None:
        m = _tessellated(_brep(key, recipe_id, values), tol)
        _cache_put((key, tol), m)
    return m


def _get_near(key: str, recipe_id: str, values: dict, tol: float):
    """The built model for `key` at any tessellation already in the cache, else tessellated at `tol`.

    For questions answered on the B-rep (what face is here, how thick is the wall): the viewer's model is
    tessellated at 0.03 mm and is good enough, so a click does not wait for another tessellation."""
    for (k, t), m in _cache.items():
        if k == key:
            return m
    return _get(key, recipe_id, values, tol)


def op_stats():
    """How this worker got its B-rep models: built, read from the disk store, from memory, or waited for."""
    return dict(STATS, breps=len(_breps), models=len(_cache))


FEATURE_EDGE_DEG = 25.0     # between two facets, an edge is drawn only where the surface turns more than this


def _facet_normals(shape) -> dict:
    """Faces of a solid that are mesh facets (a planar triangle: three straight edges): {face hash: outward normal}.
    A mesh brought in as a solid (Layer 0, frozen facets of Layer 1, a design that reads an STL) is made of them."""
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.GeomAbs import GeomAbs_Plane
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_REVERSED
    from OCP.TopExp import TopExp_Explorer
    out = {}
    for f in shape.faces():
        w = f.wrapped
        s = BRepAdaptor_Surface(w)
        if s.GetType() != GeomAbs_Plane:
            continue
        ex, k = TopExp_Explorer(w, TopAbs_EDGE), 0
        while ex.More() and k < 4:
            k += 1
            ex.Next()
        if k != 3:
            continue
        d = s.Plane().Axis().Direction()
        n = np.array([d.X(), d.Y(), d.Z()])
        if w.Orientation() == TopAbs_REVERSED:
            n = -n
        out[w.__hash__()] = n
    return out


def _edges(shape, facets: dict | None = None) -> np.ndarray:
    """The solid's edges as line segments, for drawing. Between two mesh facets an edge is drawn only where the
    surface turns by more than FEATURE_EDGE_DEG (a crease or a boundary), so a faceted solid reads like a part,
    not like a wireframe of triangles; every edge of a real CAD face is drawn."""
    if facets is None:
        facets = _facet_normals(shape)
    if len(facets) <= 3:
        segs = []
        for e in shape.edges():
            n = 2 if e.geom_type.name == "LINE" else max(8, min(48, int(e.length / 1.2)))
            pts = [e.position_at(i / (n - 1)) for i in range(n)]
            for p, q in zip(pts, pts[1:]):
                segs.append((p.X, p.Y, p.Z, q.X, q.Y, q.Z))
        return np.array(segs, dtype=np.float32).reshape(-1, 6)
    # a faceted solid: walk each edge once with its faces, straight edges by their two ends (fast on 10,000s of edges)
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.GCPnts import GCPnts_AbscissaPoint
    from OCP.GeomAbs import GeomAbs_Line
    from OCP.TopAbs import TopAbs_EDGE
    from OCP.TopExp import TopExp_Explorer
    from OCP.TopoDS import TopoDS
    cos = np.cos(np.radians(FEATURE_EDGE_DEG))
    seen = {}                                             # edge (orientation ignored) -> [edge, normals of its facets]
    for f in shape.faces():
        n = facets.get(f.wrapped.__hash__())
        ex = TopExp_Explorer(f.wrapped, TopAbs_EDGE)
        while ex.More():
            e = ex.Current()
            seen.setdefault(e.__hash__(), [e]).append(n)
            ex.Next()
    segs = []
    for row in seen.values():
        ns = row[1:]
        if len(ns) == 2 and ns[0] is not None and ns[1] is not None and float(ns[0] @ ns[1]) > cos:
            continue                                      # two facets meeting at a gentle angle: no line
        e = TopoDS.Edge(row[0])
        if BRep_Tool.Degenerated_s(e):
            continue
        c = BRepAdaptor_Curve(e)
        a, b = c.FirstParameter(), c.LastParameter()
        if c.GetType() == GeomAbs_Line:
            n = 2
        else:
            n = max(8, min(48, int(GCPnts_AbscissaPoint.Length_s(c) / 1.2)))
        pts = [c.Value(a + (b - a) * k / (n - 1)) for k in range(n)]
        for p, q in zip(pts, pts[1:]):
            segs.append((p.X(), p.Y(), p.Z(), q.X(), q.Y(), q.Z()))
    return np.array(segs, dtype=np.float32).reshape(-1, 6)


def smooth_facets(P: np.ndarray, T: np.ndarray, crease_deg: float = FEATURE_EDGE_DEG) -> tuple[np.ndarray, np.ndarray]:
    """Share vertices between triangles that meet at the same point across an edge bending less than crease_deg, so
    a viewer's vertex normals shade a faceted surface smooth and keep creases sharp. Positions are not moved; only
    the indexing changes (vertices already shared stay shared)."""
    from scipy.sparse import coo_matrix
    from scipy.sparse.csgraph import connected_components
    if len(T) < 2:
        return P, T
    T = np.asarray(T, dtype=np.int64)
    q = np.round(np.asarray(P, dtype=np.float64) / 1e-5).astype(np.int64)
    _, wid = np.unique(q, axis=0, return_inverse=True)
    wid = wid.reshape(-1)
    W = wid[T]
    a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
    n = np.cross(b - a, c - a).astype(np.float64)
    n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-300)
    # every triangle edge as (welded a, welded b) -> (triangle, corner of a, corner of b)
    ka = np.concatenate([W[:, 0], W[:, 1], W[:, 2]])
    kb = np.concatenate([W[:, 1], W[:, 2], W[:, 0]])
    va = np.concatenate([T[:, 0], T[:, 1], T[:, 2]])
    vb = np.concatenate([T[:, 1], T[:, 2], T[:, 0]])
    tri = np.tile(np.arange(len(T)), 3)
    lo, hi = np.minimum(ka, kb), np.maximum(ka, kb)
    swap = ka > kb
    va2, vb2 = np.where(swap, vb, va), np.where(swap, va, vb)     # va2 at the lower welded id
    o = np.lexsort((hi, lo))
    lo, hi, va2, vb2, tri = lo[o], hi[o], va2[o], vb2[o], tri[o]
    pair = np.flatnonzero((lo[1:] == lo[:-1]) & (hi[1:] == hi[:-1]))
    t1, t2 = tri[pair], tri[pair + 1]
    smooth = np.einsum("ij,ij->i", n[t1], n[t2]) > np.cos(np.radians(crease_deg))
    i0 = np.r_[va2[pair][smooth], vb2[pair][smooth]]
    i1 = np.r_[va2[pair + 1][smooth], vb2[pair + 1][smooth]]
    g = coo_matrix((np.ones(len(i0)), (i0, i1)), shape=(len(P), len(P)))
    k, lab = connected_components(g, directed=False)
    rep = np.zeros(k, dtype=np.int64)
    rep[lab] = np.arange(len(P))
    return np.asarray(P)[rep], lab[T]


def _mesh_edges(P, T, angle_deg=30.0) -> np.ndarray:
    """Crease and boundary edges of a triangle mesh (drawing every triangle edge of a mesh design is noise)."""
    if not len(T):
        return np.zeros((0, 6), dtype=np.float32)
    q = np.round(P / 1e-4).astype(np.int64)                    # weld coincident vertices
    _, inv = np.unique(q, axis=0, return_inverse=True)
    inv = inv.reshape(-1)
    V = inv[T]
    a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
    n = np.cross(b - a, c - a)
    n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-12)
    e = np.concatenate([V[:, [0, 1]], V[:, [1, 2]], V[:, [2, 0]]])
    src = np.concatenate([T[:, [0, 1]], T[:, [1, 2]], T[:, [2, 0]]])
    tri = np.tile(np.arange(len(T)), 3)
    key = np.sort(e, axis=1)
    order = np.lexsort((key[:, 1], key[:, 0]))
    key, src, tri = key[order], src[order], tri[order]
    start = np.ones(len(key), dtype=bool)
    start[1:] = np.any(key[1:] != key[:-1], axis=1)
    first = np.flatnonzero(start)                           # one entry per distinct edge, in sorted order
    count = np.diff(np.append(first, len(key)))
    shared = count >= 2
    nxt = np.minimum(first + 1, len(key) - 1)
    crease = np.einsum("ij,ij->i", n[tri[first]], n[tri[nxt]]) < np.cos(np.radians(angle_deg))
    keep = first[~shared | crease]                          # boundary edges, and creases between two triangles
    if not len(keep):
        return np.zeros((0, 6), dtype=np.float32)
    s0 = src[keep]
    return np.hstack([P[s0[:, 0]], P[s0[:, 1]]]).astype(np.float32)


def _mesh_arrays(model):
    P = np.concatenate([f["P"] for f in model["faces"]])
    off, T = 0, []
    for f in model["faces"]:
        T.append(f["T"] + off)
        off += len(f["P"])
    return P, np.concatenate(T)


def _signature(model) -> dict:
    """Per-feature fingerprint used to tell which features a change touched."""
    out = {}
    for f in model["faces"]:
        s = out.setdefault(f["feature"], {"area": 0.0, "faces": 0, "lo": [1e9] * 3, "hi": [-1e9] * 3})
        s["area"] += f["area"]
        s["faces"] += 1
        lo, hi = f["P"].min(axis=0), f["P"].max(axis=0)
        s["lo"] = [min(a, float(b)) for a, b in zip(s["lo"], lo)]
        s["hi"] = [max(a, float(b)) for a, b in zip(s["hi"], hi)]
    for s in out.values():
        s["area"] = round(s["area"], 3)
        s["lo"] = [round(x, 3) for x in s["lo"]]
        s["hi"] = [round(x, 3) for x in s["hi"]]
    # features whose faces must not move (fit, access, mechanism, interface): their B-rep faces too, so a comparison
    # does not depend on how the tessellation of a neighbouring face changed (form/refine/engine.gate)
    roles = {f.id: getattr(f, "role", "") for f in getattr(model["recipe"], "features", None) or []}
    for fid, s in out.items():
        if roles.get(fid) in FROZEN_ROLES:
            s["brep"] = _brep_faces([f["face"] for f in model["faces"] if f["feature"] == fid and f.get("face") is not None])
    return out


FROZEN_ROLES = ("fit", "access", "mechanism", "interface")    # form.refine.FROZEN_ROLES (no import: kernel side)
BREP_FACES_MAX = 400


def _brep_faces(faces) -> list | None:
    """[[surface type, area mm2, centre x, y, z], ...] of B-rep faces, sorted; exact (GProp), not tessellated. None
    for more than BREP_FACES_MAX faces (a texture: the tessellation signature is used)."""
    if len(faces) > BREP_FACES_MAX:
        return None
    rows = []
    try:
        for f in faces:
            c = f.center()
            rows.append([f.geom_type.name, round(float(f.area), 4), round(float(c.X), 4), round(float(c.Y), 4),
                         round(float(c.Z), 4)])
    except Exception:                                  # a face OCCT cannot measure: no exact signature
        return None
    return sorted(rows)


def _summary(model, extra_mass=None) -> dict:
    r, v = model["recipe"], model["values"]
    statics = None
    try:
        statics = r.statics(v, model["volume"], model["com"], extra_mass) if extra_mass is not None \
            else r.statics(v, model["volume"], model["com"])
    except TypeError:
        statics = r.statics(v, model["volume"], model["com"])
    return {
        "values": v, "bbox": model["bbox"], "volume_mm3": model["volume"], "area_mm2": model["area"],
        "com": model["com"], "derived": r.derived(v), "interface_audit": r.measure(v, model["by_feature"]),
        "statics": statics, "signature": _signature(model), "companions": r.companions(v),
        "faces": len(model["faces"]), "triangles": int(sum(len(f["T"]) for f in model["faces"])),
        "timing": {"build_s": round(model["t_build"], 4), "total_s": round(model["t_total"], 4),
                   "brep": model.get("brep_from", "built")},
        "kernel": kernel_id(),
        "craft_notes": model.get("craft_notes", []),
        **({"build_log": model["log"]} if model.get("log") else {}),
        **({"skipped": model["skipped"]} if model.get("skipped") else {}),
        **({"parts_built": model["parts"]} if model.get("parts") else {}),
    }


# --- operations -----------------------------------------------------------

def op_view(key, recipe_id, values, tol=0.05, edges=True, dock_mass_g=None, pick=False):
    """Tessellated, feature-attributed view for the browser."""
    model = _get(key, recipe_id, values, tol)
    groups = {}
    for f in model["faces"]:
        g = groups.setdefault(f["feature"], {"P": [], "T": [], "n": 0, **({"ids": []} if pick else {})})
        g["T"].append(f["T"] + g["n"])
        if pick:
            g["ids"].append(np.full(len(f["T"]), int(f["index"]), dtype=np.uint32))
        g["P"].append(f["P"])
        g["n"] += len(f["P"])
    facets = _model_facets(model)
    mesh = []
    for k, g in groups.items():
        P, T = np.concatenate(g["P"]), np.concatenate(g["T"])
        if facets:                                   # a faceted solid shades smooth, creases stay sharp
            P, T = smooth_facets(P, T, float(getattr(model["recipe"], "crease_deg", FEATURE_EDGE_DEG)))
        entry = {"feature": k, "positions": _b64(P.astype(np.float32)), "indices": _b64(T.astype(np.uint32))}
        if pick:
            entry["face_ids"] = _b64(np.concatenate(g["ids"]).astype("<u4"))
        mesh.append(entry)
    out = _summary(model, dock_mass_g)
    out["mesh"] = mesh
    tex = None
    if not getattr(model["recipe"], "mesh", False):                  # mesh textures show in the viewer and renders
        from .craft import meshtex
        tex = _textured(model, meshtex.VIEW_BUDGET)
        if tex is not None:
            V, F, tags, info = tex
            V32 = V.astype(np.float32)
            out["mesh"] = []
            for feat in dict.fromkeys(tags.tolist()):
                sel = F[tags == feat]
                used, inv = np.unique(sel, return_inverse=True)
                out["mesh"].append({"feature": feat, "positions": _b64(V32[used]),
                                    "indices": _b64(inv.reshape(-1, 3).astype(np.uint32))})
            out["mesh_texture"] = {"label": meshtex.LABEL, "triangles": info["triangles_out"]}
            out["triangles"] = info["triangles_out"]
    from . import assembly as asm                      # parts, placements and per-part meshes when the design declares an assembly
    if asm.get(model) is not None:
        out["assembly"] = asm.view(model, _b64, _edges)
        if not out["assembly"]["error"]:
            a = asm.get(model)
            tm = _textured_parts(model, a["face_part"], [p.id for p in a["spec"].parts]) if tex is not None else None
            # per-part meshes; the parts that carry a mesh texture keep it (the viewer and the render sheets)
            out["mesh"] = tm or asm.mesh(model, _b64, smooth_facets if facets else None)
            if pick and tm is None:
                _add_assembly_face_ids(out["mesh"], model, a)
    out.update(bodies_of(model, out.get("assembly")))
    if pick:
        out["picking"] = _picking(model)
    lk = _looks(model)
    if lk:                                             # per-feature looks (appearance zones and the ones a texture implies)
        out["looks"] = lk
    if edges:
        out["edges"] = _b64(_mesh_edges(*_mesh_arrays(model), float(getattr(model["recipe"], "crease_deg", 30.0)))
                            if getattr(model["recipe"], "mesh", False)
                            else _edges(model["shape"], facets))
    return out


def _add_assembly_face_ids(mesh, model, a) -> None:
    """Attach face_ids to assembly meshes (asm.mesh grouping order) where triangles map 1:1 to OCCT faces."""
    ids = [p.id for p in a["spec"].parts]
    groups: dict = {}
    for f, k in zip(model["faces"], a["face_part"]):
        key = (f["feature"], ids[k] if 0 <= k < len(ids) else "")
        groups.setdefault(key, []).append(np.full(len(f["T"]), int(f["index"]), dtype=np.uint32))
    by = {key: _b64(np.concatenate(v).astype("<u4")) for key, v in groups.items()}
    for m in mesh:
        key = (m.get("feature"), m.get("part", ""))
        if key in by:
            m["face_ids"] = by[key]


def _picking(model) -> dict:
    """Face and edge picking metadata from the B-rep model (form/view_picking.py contract)."""
    from . import view_picking
    parts = face_part = None
    try:
        from . import assembly as asm
        a = asm.get(model)
        if a is not None and not a.get("error"):
            parts = [p.id for p in a["spec"].parts]
            face_part = a["face_part"]
    except Exception:                                  # noqa: BLE001 - metadata never breaks a view
        parts = face_part = None
    edge_feats: dict = {}
    edge_parts: dict = {}
    faces: dict = {}
    for pos, f in enumerate(model["faces"]):
        face = f["face"]
        fid = int(f["index"])
        feat = str(f["feature"])
        part = parts[face_part[pos]] if (parts is not None and face_part is not None and pos < len(face_part)
                                         and 0 <= face_part[pos] < len(parts)) else None
        center = normal = None
        try:
            c = face.center()
            center = [round(float(c.X), 6), round(float(c.Y), 6), round(float(c.Z), 6)]
            nv = face.normal_at(c)
            n = np.array([float(nv.X), float(nv.Y), float(nv.Z)], dtype=np.float64)
            ln = float(np.linalg.norm(n))
            if ln > 1e-12:
                n = n / ln
            normal = [round(float(x), 6) for x in n]
        except Exception:                              # noqa: BLE001 - fall back to the triangulation
            pass
        if center is None or normal is None:
            P, T = f["P"], f["T"]
            if len(T):
                tri = P[T[0]]
                if center is None:
                    center = [round(float(x), 6) for x in tri.mean(axis=0)]
                if normal is None:
                    cr = np.cross(tri[1] - tri[0], tri[2] - tri[0])
                    ln = float(np.linalg.norm(cr))
                    n = cr / ln if ln > 1e-12 else np.array([0.0, 0.0, 1.0])
                    normal = [round(float(x), 6) for x in n]
        if center is None:
            center = [0.0, 0.0, 0.0]
        if normal is None:
            normal = [0.0, 0.0, 1.0]
        kind = str(getattr(face.geom_type, "name", face.geom_type)).lower()
        faces[str(fid)] = {"id": fid, "feature": feat, "part": part, "kind": kind,
                           "center": center, "normal": normal, "area": round(float(f.get("area") or 0.0), 6)}
        try:
            for e in face.edges():
                h = hash(e)
                edge_feats.setdefault(h, []).append(feat)
                if part is not None:
                    edge_parts.setdefault(h, []).append(part)
        except Exception:                              # noqa: BLE001
            pass
    default_feat = str(model["faces"][0]["feature"]) if model["faces"] else ""

    def pick_feature(feats: list) -> str:
        if not feats:
            return default_feat
        counts, last = {}, {}
        for i, x in enumerate(feats):
            counts[x] = counts.get(x, 0) + 1
            last[x] = i
        return max(counts, key=lambda x: (counts[x], last[x]))

    edge_rows = []
    try:
        shape_edges = list(model["shape"].edges())
    except Exception:                                  # noqa: BLE001
        shape_edges = []
    for i, e in enumerate(shape_edges):
        try:
            p0, p1, mid = e.position_at(0.0), e.position_at(1.0), e.position_at(0.5)
        except Exception:                              # noqa: BLE001 - an edge OCCT cannot measure is left out
            continue
        h = hash(e)
        ps = edge_parts.get(h) or []
        edge_rows.append({
            "id": i, "feature": pick_feature(edge_feats.get(h) or []), "part": ps[0] if ps else None,
            "p0": [round(float(p0.X), 6), round(float(p0.Y), 6), round(float(p0.Z), 6)],
            "p1": [round(float(p1.X), 6), round(float(p1.Y), 6), round(float(p1.Z), 6)],
            "mid": [round(float(mid.X), 6), round(float(mid.Y), 6), round(float(mid.Z), 6)],
            "kind": str(getattr(e.geom_type, "name", e.geom_type)).lower(),
        })
    return view_picking.validate_picking({"faces": faces, "edges": edge_rows})


def _zones(model) -> list:
    """The design's appearance zones with the ones its mesh textures imply (form/appearance.py); [] when it has none or
    they cannot be read (the view and the exports then use one neutral look)."""
    from . import appearance
    try:
        return appearance.declared(model["recipe"], model["values"])
    except Exception:                                  # noqa: BLE001 - a broken appearance() never hides the part
        return []


def _looks(model) -> dict:
    from . import appearance
    return appearance.looks(_zones(model))


def bodies_of(model, asm_view: dict | None = None) -> dict:
    """{"bodies": [...], "moved": {feature: [body ids]}}: every separate solid of the design as one body, and the
    bodies a feature only moved (form/moves.py), for the tree's Bodies rows, the stage's one-solid picking and a
    layout feature's outlines. A design in several solids uses its assembly's part ids (part1, part2...); a single
    solid is the body "body". Each body lists the features that made faces on it."""
    from . import assembly as asm
    a = asm.get(model)
    moved_faces = {int(i): list(f) for i, f in (model.get("face_moved") or [])}
    if a is not None and not a.get("error"):
        ids = [p.id for p in a["spec"].parts]
        labels = {p.id: p.label for p in a["spec"].parts}
        face_part = a["face_part"]
        solids = a["printed"]
    else:
        ids, labels, face_part, solids = ["body"], {"body": getattr(model["recipe"], "title", "") or "Body"}, \
            [0] * len(model["faces"]), [model["shape"]]
    feats: dict = {i: [] for i in ids}
    moved: dict = {}
    for f, k in zip(model["faces"], face_part):
        if not 0 <= k < len(ids):
            continue
        bid = ids[k]
        if f["feature"] not in feats[bid]:
            feats[bid].append(f["feature"])
        for m in moved_faces.get(f.get("index", -1), []):
            lst = moved.setdefault(m, [])
            if bid not in lst:
                lst.append(bid)
    order = [x.id for x in getattr(model["recipe"], "features", None) or []]
    rank = {fid: n for n, fid in enumerate(order)}
    out = []
    for k, bid in enumerate(ids):
        s = solids[k] if k < len(solids) else None
        if s is model["shape"] and model.get("bbox") and model.get("volume") is not None:
            # one body, the model itself: its box and volume as the build measured them (a second VolumeProperties of a
            # 157,638-face mesh body was a second of every view)
            box, vol = [list(model["bbox"][0]), list(model["bbox"][1])], float(model["volume"])
        else:
            try:
                bb = s.bounding_box()
                box = [[bb.min.X, bb.min.Y, bb.min.Z], [bb.max.X, bb.max.Y, bb.max.Z]]
                vol = float(s.volume)
            except Exception:
                box, vol = None, None
        out.append({"id": bid, "label": labels.get(bid) or bid, "index": k, "volume_mm3": vol, "bbox": box,
                    "features": sorted(feats[bid], key=lambda x: rank.get(x, 1 << 20)),
                    "moved_by": sorted((m for m, b in moved.items() if bid in b), key=lambda x: rank.get(x, 1 << 20))})
    return {"bodies": out, "moved": moved}


def _model_facets(model) -> dict:
    """The model's mesh facets (see _facet_normals), found once per built model."""
    if "_facets" not in model:
        model["_facets"] = _facet_normals(model["shape"])
    return model["_facets"]


def op_summary(key, recipe_id, values, tol=0.05, dock_mass_g=None):
    return _summary(_get(key, recipe_id, values, tol), dock_mass_g)


def _rotated(shape, orientation):
    """The shape turned as the print orientation says (before it is dropped onto the plate)."""
    from build123d import Axis, Rot
    from . import analysis
    if orientation in ORIENTATIONS:
        rx, ry = ORIENTATIONS[orientation]
        return Rot(rx, ry, 0) * shape if (rx or ry) else shape
    aa = analysis.axis_angle(orientation)              # "down:x,y,z": the design direction that faces the plate (form/analysis.py)
    if aa is None:
        raise RecipeError(f"Unknown print orientation “{orientation}”.", "", "Pick one from the orientation table.")
    return shape.rotate(Axis((0, 0, 0), aa[0]), aa[1]) if abs(aa[1]) > 1e-9 else shape


def _rotation_matrix(orientation) -> np.ndarray:
    """3x3 matrix of _rotated(), read off by turning the unit points (for meshes made outside the B-rep)."""
    from build123d import Vertex
    o = _rotated(Vertex(0, 0, 0), orientation)
    o = np.array([o.X, o.Y, o.Z])
    cols = []
    for e in ((1, 0, 0), (0, 1, 0), (0, 0, 1)):
        v = _rotated(Vertex(*e), orientation)
        cols.append(np.array([v.X, v.Y, v.Z]) - o)
    return np.stack(cols, axis=1)


def _oriented(shape, orientation):
    from build123d import Pos
    s = _rotated(shape, orientation)
    bb = s.bounding_box()
    return Pos(-(bb.min.X + bb.max.X) / 2, -(bb.min.Y + bb.max.Y) / 2, -bb.min.Z) * s


def _stl_ids(path):
    """(records (n, 50) uint8, welded vertex ids (n, 3)) of a binary STL; vertices welded at 1e-6 mm."""
    raw = np.fromfile(str(path), dtype=np.uint8)
    n = int(raw[80:84].view(np.uint32)[0]) if raw.size >= 84 else 0
    if n == 0:
        return raw[:0].reshape(0, 50), np.zeros((0, 3), np.int64)
    rec = raw[84:84 + 50 * n].reshape(n, 50)
    V = np.ascontiguousarray(rec[:, 12:48]).view(np.float32).reshape(n, 3, 3).astype(np.float64)
    _, ids = np.unique(np.round(V.reshape(-1, 3) / 1e-6).astype(np.int64), axis=0, return_inverse=True)
    return rec, ids.reshape(n, 3)


def drop_degenerate(path) -> int:
    """Remove the triangles of a binary STL whose corners weld to fewer than three points (zero-area slivers) and
    return how many went. OCCT's mesher leaves them where a fillet's vertex blend has a collapsed edge (three or more
    fillets meeting at a corner): the triangle (a, a, b) has no area, but its edge (a, a) is used once and a-b three
    times, so the mesh audit reads a closed solid as open and non-manifold. Dropping them changes no surface."""
    rec, ids = _stl_ids(path)
    if not len(ids):
        return 0
    bad = (ids[:, 0] == ids[:, 1]) | (ids[:, 1] == ids[:, 2]) | (ids[:, 2] == ids[:, 0])
    k = int(bad.sum())
    if k:
        raw = np.fromfile(str(path), dtype=np.uint8)
        keep = rec[~bad]
        head = raw[:80].copy()
        with open(path, "wb") as fh:
            fh.write(head.tobytes())
            fh.write(np.uint32(len(keep)).tobytes())
            fh.write(np.ascontiguousarray(keep).tobytes())
    return k


def _open_edges(path) -> int:
    """Edges of a binary STL used by one triangle only (vertices welded at 1e-6 mm, zero-area triangles left out):
    0 for a closed mesh."""
    _rec, ids = _stl_ids(path)
    if not len(ids):
        return 0
    ok = (ids[:, 0] != ids[:, 1]) & (ids[:, 1] != ids[:, 2]) & (ids[:, 2] != ids[:, 0])
    ids = ids[ok]
    E = np.sort(np.concatenate([ids[:, [0, 1]], ids[:, [1, 2]], ids[:, [2, 0]]]), axis=1)
    _, counts = np.unique(E, axis=0, return_counts=True)
    return int((counts == 1).sum())


def write_stl(shape, path, tol: float = 0.01, ang: float = 0.1, budget_s: float = 35.0) -> dict:
    """An STL of a valid solid with no holes, or one that says exactly why it has them. OCCT's mesher can fail on a
    face at one setting (a small or sliver face between tangent surfaces) and still return: that face gets no
    triangles, or its edges get a different polygon from its neighbour's, and the STL has an open boundary although
    the CAD solid is fine. Each solid climbs the export ladder (form/meshclose.py: finer mesh, sewing, welding, a
    last-resort repair) until its mesh is closed; `closure` reports the rung, the most the mesh can be from the CAD
    surface, and, for a solid still open, the cause. The climb stops after budget_s (the kernel call must answer)."""
    from . import meshclose
    tol = size_tol(shape, tol)
    pieces, closure = meshclose.close(shape, tol, ang, budget_s)
    meshclose.write(path, pieces)
    first = next((r["tries"][0]["open_edges"] for r in closure["per_solid"] if r["tries"]), 0)
    open_ = sum(sum((r.get("open") or {}).values()) for r in closure["per_solid"])
    used = [r.get("tolerance") or tol for r in closure["per_solid"]]
    return {"tolerance": min(used) if used else tol, "angular_tolerance": ang, "remeshed": closure["rung"] != "mesh",
            "open_edges": open_, "open_edges_first": first, "closure": closure}


def _textured_parts(model, face_part: list, ids: list, budget: int | None = None) -> list | None:
    """The view mesh split by part, with the design's mesh textures applied part by part (each part gets a share of
    the triangle budget by its area), so a design with an assembly keeps its texture in the view. None when the
    design declares no texture."""
    from .craft import meshtex
    budget = budget or meshtex.VIEW_BUDGET
    specs = meshtex.declared(model["recipe"], model["values"])
    if not specs:
        return None
    by: dict = {}
    for f, k in zip(model["faces"], face_part):
        by.setdefault(k, []).append(f)
    total = sum(f["area"] for f in model["faces"]) or 1.0
    out = []
    for k, fs in by.items():
        share = sum(f["area"] for f in fs) / total
        V, F, tags, _info = meshtex.apply_to_faces(fs, specs, max(4000, int(budget * share)))
        V32 = V.astype(np.float32)
        for feat in dict.fromkeys(tags.tolist()):
            sel = F[tags == feat]
            used, inv = np.unique(sel, return_inverse=True)
            out.append({"feature": feat, "part": ids[k] if 0 <= k < len(ids) else "", "positions": _b64(V32[used]),
                        "indices": _b64(inv.reshape(-1, 3).astype(np.uint32))})
    return out


UNFOLD_S = 120.0          # seconds an export's texture may spend checking that it does not cross itself


def _textured(model, budget):
    """The design's mesh textures applied to its tessellation (form/craft/meshtex.py), or None when it declares none.
    Cached on the model per triangle budget: (V, F, feature per triangle, info)."""
    from .craft import meshtex
    cache = model.setdefault("_textured", {})
    if budget in cache:
        return cache[budget]
    try:
        specs = meshtex.declared(model["recipe"], model["values"])
    except RecipeError:
        raise
    except Exception as e:
        raise RecipeError(f"mesh_texture() raised {type(e).__name__}: {e}", "", "Fix mesh_texture() in the design source.")
    # an export carries the texture on a finer tessellation than the view: smooth surfaces between the texture's
    # features must not show the view mesh's facets in a photo or a print
    export = bool(specs) and budget >= meshtex.EXPORT_BUDGET
    faces = _fine_faces(model) if export else model["faces"]
    # an export's texture is checked for places where it would cross itself, and damped there (meshtex._unfold),
    # within UNFOLD_S; the view's is not (it is drawn, not printed, and must come quickly)
    cache[budget] = meshtex.apply_to_faces(faces, specs, budget, unfold=export,
                                           deadline=time.monotonic() + UNFOLD_S if export else None) if specs else None
    return cache[budget]


def _fine_faces(model, tol: float = 0.02, ang: float = 0.12):
    """The model's faces re-tessellated at an export tolerance, each keeping its feature (cached on the model)."""
    if "_fine_faces" in model:
        return model["_fine_faces"]
    from OCP.BRep import BRep_Tool
    from OCP.BRepMesh import BRepMesh_IncrementalMesh
    from OCP.TopAbs import TopAbs_REVERSED
    from OCP.TopLoc import TopLoc_Location
    BRepMesh_IncrementalMesh(model["shape"].wrapped, tol, False, ang, True)
    out = []
    for f in model["faces"]:
        loc = TopLoc_Location()
        tri = BRep_Tool.Triangulation_s(f["face"].wrapped, loc)
        if tri is None or tri.NbTriangles() == 0:
            out.append(f)
            continue
        trsf = loc.Transformation()
        P = np.empty((tri.NbNodes(), 3), dtype=np.float64)
        for i in range(1, tri.NbNodes() + 1):
            q = tri.Node(i).Transformed(trsf)
            P[i - 1] = (q.X(), q.Y(), q.Z())
        T = np.array([tri.Triangle(i).Get() for i in range(1, tri.NbTriangles() + 1)], dtype=np.uint32) - 1
        if f["face"].wrapped.Orientation() == TopAbs_REVERSED:
            T = T[:, [0, 2, 1]]
        from .surfuv import uv_nodes
        out.append({**f, "P": P, "T": T, "UV": uv_nodes(tri, len(P))})
    model["_fine_faces"] = out
    return out


def step_parts(model, name: str) -> list:
    """[(label, solid, colour hex or None, why no colour)] for the STEP file: each part of an assembly under its
    assembly() label (a single solid under the design's name), coloured when every coloured face of it shares one
    look of the design's appearance(). STEP keeps a colour per part here, so a part with several looks gets none
    and says so."""
    from . import assembly as asm
    looks = _looks(model)
    a = asm.get(model)
    if a is None or a.get("error"):
        cols = {looks[f["feature"]]["color"] for f in model["faces"]
                if f.get("feature") in looks and looks[f["feature"]].get("color")}
        one = next(iter(cols)) if len(cols) == 1 else None
        return [(name, model["shape"], one, "several looks" if len(cols) > 1 else "")]
    out = []
    for i, part in enumerate(a["spec"].parts):
        cols = {looks[f["feature"]]["color"] for f, owner in zip(model["faces"], a["face_part"])
                if owner == i and f.get("feature") in looks and looks[f["feature"]].get("color")}
        one = next(iter(cols)) if len(cols) == 1 else None
        out.append((part.label or part.id, a["printed"][i], one, "several looks" if len(cols) > 1 else ""))
    return out


def write_named_step(parts: list, path, name: str) -> dict:
    """Write parts [(label, shape, colour hex | None, why)] as one STEP file: each a named product with its colour,
    under one assembly named `name` (a single part is written as itself, named). Returns what it carries."""
    import copy
    from build123d import Color, Compound, export_step
    kids = []
    for label, shp, col, _why in parts:
        c = copy.copy(shp)
        c.label = str(label)
        if col:
            c.color = Color(col)
        kids.append(c)
    root = kids[0] if len(kids) == 1 else Compound(children=kids, label=str(name))
    export_step(root, str(path))
    return {"parts": [str(x[0]) for x in parts], "colours": {str(x[0]): x[2] for x in parts if x[2]},
            **({"no_colour": {str(x[0]): x[3] for x in parts if x[3]}} if any(x[3] for x in parts) else {})}


def op_export(key, recipe_id, values, out_dir, name, orientation="as_modelled", tol=0.01, ang=0.1):
    """Write STEP (design frame) and STL (print frame). Returns paths and sizes.
    A design with mesh textures gets the textured mesh in its STL (and so its OBJ and GLB); the STEP stays smooth."""
    from build123d import export_step
    from .craft import meshtex
    model = _get(key, recipe_id, values, 0.05)
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    step, stl = out / f"{name}.step", out / f"{name}.stl"
    t = time.perf_counter()
    mesh = getattr(model["recipe"], "mesh", False)
    step_info = None
    tex = None if mesh else _textured(model, meshtex.EXPORT_BUDGET)
    groups = None if (mesh or tex is not None) else _instance_groups(model)
    if not mesh:
        if groups:                                     # each shape once, every copy a placed instance (form/instances.py)
            from . import instances
            instances.write_step(step, groups, name)
            step_info = {"parts": [], "note": "identical parts written once each and placed as instances "
                                              "(form/instances.py)"}
        else:
            try:                                       # each part named, coloured by the design's looks
                step_info = write_named_step(step_parts(model, name), step, name)
            except Exception:                          # noqa: BLE001 - names never cost the file: the plain solid
                export_step(model["shape"], str(step))
                step_info = {"parts": [], "note": "written as one unnamed solid: the parts could not be named"}
    zones = [] if mesh else _zones(model)
    glb = out / f"{name}.glb"
    if tex is not None:
        V, F, _tags, info = tex
        R = _rotation_matrix(orientation)
        V = V @ R.T
        lo, hi = V.min(axis=0), V.max(axis=0)
        shift = np.array([(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, lo[2]])
        V = V - shift
        frame = [[round(float(v), 6) for v in row] for row in np.hstack([R, -shift[:, None]])]
        meshtex.write_stl(stl, V, F)
        if zones:                                      # the GLB carries the design's looks, zone by zone
            from . import appearance
            glb.write_bytes(appearance.glb_zones(V, F, _tags, zones, name))
        from . import meshclose
        topo = meshclose.topology(*meshclose.weld(V[F].astype(np.float32).astype(np.float64)))
        closure = {"closed": meshclose.closed(topo), "rung": "texture", "solids": 1,
                   "deviation_mm": 0.02,                  # _fine_faces: the tessellation the texture displaces
                   "note": "A mesh texture displaces the surface by design: the STL is the CAD surface meshed within "
                           "0.02 mm and then displaced by the texture, so it differs from the smooth STEP by the "
                           "texture's amplitude and its volume differs from the CAD volume."}
        if not closure["closed"]:
            closure["why"] = f"the textured mesh has {meshclose.open_edges(topo)} open or non-manifold edges"
        size = hi - lo
        out = {"step": str(step), "stl": str(stl), "orientation": orientation, "stl_tolerance_mm": tol,
               "print_bbox": [float(size[0]), float(size[1]), float(size[2])], "brep_volume_mm3": model["volume"],
               "seconds": round(time.perf_counter() - t, 3), "closure": closure, "frame": frame,
               "mesh_texture": {"label": meshtex.LABEL, "triangles": info["triangles_out"],
                                "textures": [{k: x[k] for k in ("kind", "amplitude", "scale", "features")} for x in info["textures"]],
                                **({"coarser": info["coarser"]} if info.get("coarser") else {})}}
        if zones:
            out["glb"] = str(glb)
        if step_info:
            out["step_content"] = step_info
        return out
    oriented = _oriented(model["shape"], orientation)
    used = _write_stl_instanced(model, oriented, groups, orientation, stl, tol, ang) if groups else \
        write_stl(oriented, stl, tol, ang)
    bb = oriented.bounding_box()
    out = {"step": None if mesh else str(step), "stl": str(stl), "orientation": orientation,
           "stl_tolerance_mm": used["tolerance"], "print_bbox": [bb.size.X, bb.size.Y, bb.size.Z],
           "brep_volume_mm3": model["volume"], "seconds": round(time.perf_counter() - t, 3),
           "closure": used["closure"]}                     # closed or why not, the rung and the stated deviation
    if step_info:
        out["step_content"] = step_info
    # 3x4: the design frame -> the STL's (what sits with the part, a board in its box, is placed by it). A mesh
    # design (a scan) has no STEP to keep its own frame, so the STL's offset from it is stated as well: to put the
    # export back over the file it was made from, apply the inverse
    out["frame"] = _flat_matrix(model["shape"], orientation)
    if mesh:
        t = [row[3] for row in out["frame"]]
        out["frame_note"] = ("The STL is placed for printing (centred, standing on z = 0): it is the design moved by "
                             f"({t[0]:+.4g}, {t[1]:+.4g}, {t[2]:+.4g}) mm. The design (and compare_to_reference) "
                             "keeps the frame of the file it was made from.")
    if groups:
        from . import instances
        out["instances"] = instances.summary(groups, sum(g.count for g in groups))
    if zones:                                          # the GLB carries the design's looks: the view tessellation, laid
        from . import appearance                       # as the STL is (rotated, centred, standing on z = 0)
        P, T = _mesh_arrays(model)
        tags = np.concatenate([np.full(len(f["T"]), f["feature"], dtype=object) for f in model["faces"]])
        M = np.asarray(_flat_matrix(model["shape"], orientation))
        glb.write_bytes(appearance.glb_zones(P @ M[:, :3].T + M[:, 3], T, tags, zones, name))
        out["glb"] = str(glb)
    if not mesh:                                       # a design of several parts: a STEP and STL per part as well
        # within the time the combined export took (at least 8 s): the export's deadline is never put at risk
        parts = _export_parts(model, Path(out_dir), name, orientation, tol, ang,
                              budget_s=min(PART_FILES_S, max(8.0, time.perf_counter() - t)))
        if parts:
            out["parts"] = parts
    if mesh:
        out["unavailable"] = {"step": "Not available for a mesh design (OpenSCAD, a mesh lattice, an imported mesh): it is triangles, not a CAD solid."}
    return out


PART_FILES_MAX = 40        # a design with more parts than this gets its combined files only (export_part for one)
PART_FILES_S = 90.0        # seconds the per-part files may take in all; the parts not reached say so


def _export_parts(model, out: Path, name: str, orientation="as_modelled", tol=0.01, ang=0.1,
                  budget_s: float = PART_FILES_S) -> dict | None:
    """One STEP (design frame) and one STL (laid as the design's print orientation lays it, centred, on z = 0) per
    part of a design with several parts, in out/parts/, named by part: <name>_<part id>.step|stl. None for a design
    of one part. {"files": [{id, label, step, stl, copies?}], "skipped": why}; paths are relative to out."""
    import copy
    from build123d import export_step
    rows = _part_rows(model)
    if len(rows) < 2:
        return None
    if len(rows) > PART_FILES_MAX:
        return {"files": [], "skipped": f"{len(rows)} parts (more than {PART_FILES_MAX}): the combined files hold them; "
                                        "export_part(project, part) writes one part's files"}
    d = out / "parts"
    d.mkdir(parents=True, exist_ok=True)
    files, seen, left = [], {}, None
    t0 = time.perf_counter()
    for i, (pid, label, sol) in enumerate(rows):
        if time.perf_counter() - t0 > budget_s:
            left = [r[0] for r in rows[i:]]
            break
        safe = re.sub(r"[^A-Za-z0-9_-]+", "_", str(pid))[:60] or f"part{i + 1}"
        while safe in seen:
            safe += "_"
        seen[safe] = 1
        step, stl = d / f"{name}_{safe}.step", d / f"{name}_{safe}.stl"
        row = {"id": str(pid), "label": str(label), "step": f"parts/{step.name}", "stl": f"parts/{stl.name}"}
        try:
            c = copy.copy(sol)
            c.label = str(label)
            export_step(c, str(step))
        except Exception as e:                         # noqa: BLE001 - the other parts and the combined file stand
            row["step"] = None
            row["step_error"] = f"{type(e).__name__}: {e}"[:200]
        try:
            used = write_stl(_oriented(sol, orientation), stl, tol, ang,
                             budget_s=max(3.0, min(35.0, budget_s - (time.perf_counter() - t0))))
            row["closed"] = bool((used.get("closure") or {}).get("closed", True))
        except Exception as e:                         # noqa: BLE001
            row["stl"] = None
            row["stl_error"] = f"{type(e).__name__}: {e}"[:200]
        files.append(row)
    res = {"files": files}
    if left:
        res["skipped"] = f"out of time after {len(files)} of {len(rows)} parts; not written: " + ", ".join(left[:20])
    return res


INSTANCE_MIN_SOLIDS = 16   # fewer solids: the exports and walls take each one as it is (finding copies costs more)


def _instance_groups(model):
    """The design's solids as groups of identical parts (form/instances.py), cached on the model; None when there are
    no copies to share (one solid, or every solid different), or fewer than INSTANCE_MIN_SOLIDS solids: the export
    then writes the shape as it is. On a 9-solid vise the search added 0.3 s to a 2.1 s export and found one copy; on a
    25-solid gearbox the exports took 23 s instead of 26 and the walls 8.5 s instead of 17."""
    if "_instances" not in model:
        from . import instances
        groups = None
        try:
            solids = list(model["shape"].solids())
            if len(solids) >= max(instances.MIN_SOLIDS, INSTANCE_MIN_SOLIDS) and instances.enabled():
                g = instances.find(solids)
                groups = g if instances.saves(g) else None
        except Exception:                              # noqa: BLE001 - not found: the export writes every solid
            groups = None
        model["_instances"] = groups
    return model["_instances"]


def _write_stl_instanced(model, oriented, groups, orientation, path, tol=0.01, ang=0.1, budget_s=35.0) -> dict:
    """write_stl for a design with identical parts: each group's shape meshed once (the same export ladder) and its
    triangles moved to every copy, laid as the print orientation lays the whole design."""
    from . import instances, meshclose
    tol = size_tol(oriented, tol)
    M = np.vstack([np.asarray(_flat_matrix(model["shape"], orientation), dtype=np.float64), [0.0, 0.0, 0.0, 1.0]])
    pieces, closure = instances.mesh(groups, sum(g.count for g in groups), tol, ang, budget_s, M)
    meshclose.write(path, pieces)
    rows = closure.get("per_solid") or []
    first = next((r["tries"][0]["open_edges"] for r in rows if r and r.get("tries")), 0)
    open_ = sum(sum((r.get("open") or {}).values()) for r in rows if r)
    used = [r.get("tolerance") or tol for r in rows if r]
    return {"tolerance": min(used) if used else tol, "angular_tolerance": ang, "remeshed": closure["rung"] != "mesh",
            "open_edges": open_, "open_edges_first": first, "closure": closure}


def _part_rows(model) -> list:
    """[(id, label, solid)] of the design's parts: its assembly's parts (declared, or one per solid), or the one body."""
    from . import assembly as asm
    a = asm.get(model)
    if a is not None and not a.get("error"):
        return [(p.id, p.label, s) for p, s in zip(a["spec"].parts, a["printed"])]
    solids = list(model["shape"].solids())
    if len(solids) <= 1:
        return [("body", "Design", model["shape"])]
    return [(f"solid{i + 1}", str(getattr(s, "label", "") or f"Solid {i + 1}"), s) for i, s in enumerate(solids)]


def op_export_part(key, recipe_id, values, out_dir, name, part="", tol=0.01, ang=0.1):
    """One part's STEP and STL (as built, design frame), for a design too large to export whole in one go; part="":
    the parts to choose from, nothing written. A part is named by its id, its label, or its number (1 = first)."""
    from build123d import export_step
    model = _get_near(key, recipe_id, values, 0.05)
    rows = _part_rows(model)
    groups = _instance_groups(model) or []
    copies = {}
    solids = list(model["shape"].solids())
    for g in groups:
        for i, _M in g.members:
            copies[i] = g.count

    def n_copies(sol):
        for i, s in enumerate(solids):
            if s.wrapped.IsSame(sol.wrapped):
                return copies.get(i, 1)
        return 1
    listing = [{"id": pid, "label": label, **({"copies": n_copies(s)} if n_copies(s) > 1 else {})}
               for pid, label, s in rows[:400]]
    if not part:
        return {"parts": listing, "count": len(rows)}
    want = str(part).strip().lower()
    hit = next((r for r in rows if r[0].lower() == want or r[1].lower() == want), None)
    if hit is None and want.isdigit() and 1 <= int(want) <= len(rows):
        hit = rows[int(want) - 1]
    if hit is None:
        raise RecipeError(f"Unknown part “{part}”.", "", "Parts: " + ", ".join(r[0] for r in rows[:40]) +
                          (f" and {len(rows) - 40} more" if len(rows) > 40 else "") +
                          ". Call export_part(project) for the list.")
    pid, label, sol = hit
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    safe = re.sub(r"[^A-Za-z0-9_-]+", "_", pid)[:60] or "part"
    step, stl = out / f"{name}_{safe}.step", out / f"{name}_{safe}.stl"
    t = time.perf_counter()
    export_step(sol, str(step))
    used = write_stl(sol, stl, tol, ang)
    bb = sol.bounding_box()
    return {"part": pid, "label": label, "step": str(step), "stl": str(stl), "copies": n_copies(sol),
            "volume_mm3": float(sol.volume), "valid": bool(sol.is_valid),
            "bbox": [[bb.min.X, bb.min.Y, bb.min.Z], [bb.max.X, bb.max.Y, bb.max.Z]],
            "closure": {k: used["closure"].get(k) for k in ("closed", "rung", "deviation_mm")},
            "seconds": round(time.perf_counter() - t, 3), "count": len(rows)}


def _printed_parts(model, orientation="as_modelled", orient=None, envelope=(180, 180, 180), margin=2.0):
    """The design's printed parts, each laid on the plate by itself: [(id, label, material, oriented solid, orientation)].
    orient: {part id: orientation | "auto"}; a part without one lies as the design's `orientation` says.
    [] for a design of one solid."""
    from . import assembly as asm
    a = asm.get(model)
    if a is None or a.get("error") or len(a["printed"]) < 2:
        return []
    out = []
    for p, solid in zip(a["spec"].parts, a["printed"]):
        o = (orient or {}).get(p.id) or orientation
        if o == "auto":                                # the best-ranked way for this part alone (form/analysis.py)
            from . import analysis
            P, T = _tessellate(solid, 0.1)
            ranked = analysis.rank_orientations(P, T, [None] * len(T), set(), list(envelope), margin)
            o = ranked["candidates"][0]["id"] if ranked["candidates"] else orientation
        out.append((p.id, p.label, p.material, _oriented(solid, o), o))
    return out


def _flat_matrix(solid, orientation) -> list:
    """3×4: the part as modelled -> laid flat as `orientation` says, centred on the origin, standing on z = 0 (what
    _oriented does), so a view can draw the part where a plate plan puts it (form/plates.py on_plate)."""
    R = _rotation_matrix(orientation)
    bb = _rotated(solid, orientation).bounding_box()
    t = np.array([-(bb.min.X + bb.max.X) / 2, -(bb.min.Y + bb.max.Y) / 2, -bb.min.Z])
    return [[round(float(v), 6) for v in row] for row in np.hstack([R, t[:, None]])]


def _printed_parts_with_matrix(model, orientation="as_modelled", orient=None, envelope=(180, 180, 180), margin=2.0):
    """_printed_parts with each part's _flat_matrix: [(id, label, material, oriented solid, orientation, matrix)]."""
    from . import assembly as asm
    rows = _printed_parts(model, orientation, orient, envelope, margin)
    if not rows:
        return []
    a = asm.get(model)
    return [r + (_flat_matrix(solid, r[4]),) for r, solid in zip(rows, a["printed"])]


def op_plate_parts(key, recipe_id, values, out_dir, name, orientation="as_modelled", orient=None, envelope=(180, 180, 180),
                   margin=2.0, tol=0.01, ang=0.1):
    """Each printed part as its own STL, centred and standing on z = 0, for the plate plan (form/plates.py)."""
    model = _get(key, recipe_id, values, 0.05)
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    parts = []
    for pid, label, material, solid, o, m in _printed_parts_with_matrix(model, orientation, orient, envelope, margin):
        stl = out / f"{name}_{pid}.stl"
        write_stl(solid, stl, tol, ang)
        bb = solid.bounding_box()
        parts.append({"id": pid, "label": label, "material": material, "orientation": o, "stl": str(stl),
                      "size": [bb.size.X, bb.size.Y, bb.size.Z], "volume_mm3": float(solid.volume), "matrix": m})
    return {"parts": parts}


def band_test_piece(shape):
    """A test piece for a design that does not define one: a thin horizontal band of the part, at the height where
    its cross-section has the most outline for its area (thin walls, slots, clips and holes: where a fit is), lowered
    to z = 0. (solid, info) or None when no band is one solid smaller than the part."""
    from build123d import Align, Box, Pos
    bb = shape.bounding_box()
    H = bb.size.Z
    if H < 3.0:
        return None
    h = min(5.0, max(2.0, 0.25 * H))
    best = None
    for k in range(1, 12):
        z = bb.min.Z + H * k / 12
        try:
            sec = shape & (Pos(bb.center().X, bb.center().Y, z) * Box(bb.size.X + 2, bb.size.Y + 2, 0.02))
            area = sum(f.area for f in sec.faces() if abs(f.normal_at().Z) > 0.99) / 2
            length = sum(e.length for e in sec.edges()) / 2
        except Exception:                                          # noqa: BLE001 - a level that does not section
            continue
        if area > 1e-6:
            score = length / area ** 0.5
            if best is None or score > best[0] + 1e-9:
                best = (score, z)
    if best is None:
        return None
    z0 = min(max(best[1] - h / 2, bb.min.Z), bb.max.Z - h)
    piece = shape & (Pos(bb.center().X, bb.center().Y, z0) * Box(bb.size.X + 2, bb.size.Y + 2, h,
                                                                   align=(Align.CENTER, Align.CENTER, Align.MIN)))
    if not piece.is_valid or len(piece.solids()) != 1 or piece.volume >= 0.9 * shape.volume:
        return None
    return Pos(0, 0, -z0) * piece, {
        "label": "Band", "height": h, "z_mm": round(z0, 3), "generic": True,
        "doc": f"A {h:g} mm band of the part from z = {z0:.2f} mm, where its section has the most outline for its area "
               "(the design defines no test piece of its own): it prints the slots, clips and holes there as the part "
               "has them, so their fit can be checked first."}


def op_test_piece(key, recipe_id, values, out_dir, name, tol=0.01):
    model = _get(key, recipe_id, values, 0.05)
    res = model["recipe"].test_piece(model["values"], model["shape"])
    if res is None:
        res = band_test_piece(model["shape"])
    if res is None:
        raise RecipeError("This design defines no test piece, and no thin band of it is one solid smaller than the "
                          "part", "", "Print the fit coupon instead, or define test_piece(v, shape) in the design.")
    piece, info = res
    if not piece.is_valid or len(piece.solids()) != 1:
        raise RecipeError("The test piece did not come out as one solid", "", "Adjust the pocket so its walls are continuous.")
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    path = out / f"{name}.stl"
    bb = piece.bounding_box()
    write_stl(Pos0(piece, bb), path, tol, 0.1)
    return {"stl": str(path), "bbox": [bb.size.X, bb.size.Y, bb.size.Z], "volume_mm3": float(piece.volume), **info}


def Pos0(shape, bb):
    from build123d import Pos
    return Pos(-(bb.min.X + bb.max.X) / 2, -(bb.min.Y + bb.max.Y) / 2, -bb.min.Z) * shape


def _orientation_table(P, T, extra=()):
    """One row per named orientation, plus any "down:x,y,z" orientation in `extra` (the project's, when it is not a named one)."""
    from . import analysis
    names = list(ORIENTATIONS) + [o for o in extra if o not in ORIENTATIONS and analysis.valid_orientation(o)]
    return [analysis.orientation_row(P, T, name) for name in names]


def _thickness(model, max_rays=1500, floor=0.8, key=None):
    """Opposing-wall thickness over the whole surface (form/thickness.py): (the thinnest wall, every thin region).

    The thinnest is {"t": inf} when no opposing wall is found. `max_rays` is kept for callers of the sampled
    measurement this replaced; the field measures every vertex."""
    from . import thickness
    one = _one_of_each(model)
    if one is not None:                                 # identical parts measured once (form/instances.py)
        sub, copies, boxes, summ = one
        res = thickness.regions(f"{key}-one-of-each" if key is not None else sub, floor, model=sub)
        res = {**res, "instanced": summ}
        for r in res.get("regions") or []:
            n = next((c for c, (lo, hi) in zip(copies, boxes)
                      if all(lo[k] - 1e-3 <= r["at"][k] <= hi[k] + 1e-3 for k in range(3))), 1)
            if n > 1:
                r["copies"] = n
    else:
        res = thickness.regions(key if key is not None else model, floor, model=model)
    best = dict(res["thinnest"]) if res["thinnest"] else {"t": float("inf")}
    # a wall of a structural feature (role "structure", the load path) is held to a stricter minimum by the
    # Thinnest-wall check than a decorative ridge: the thinnest region a structural feature carries
    feats = getattr(model["recipe"], "features", None) or []
    roles, labels = {f.id: f.role for f in feats}, {f.id: f.label for f in feats}
    for r in res.get("regions") or []:                      # sorted thinnest first
        sides = [x for x in dict.fromkeys([r.get("feature")] + list(r.get("features") or [])) if x]
        carry = [x for x in sides if roles.get(x) == "structure"]
        if carry:
            best["structural"] = {"t": r["min_mm"], "at": r["at"], "to": r["to"], "feature": carry[0],
                                  "features": sides, "label": labels.get(carry[0], carry[0]),
                                  "cut_by": [labels.get(x, x) for x in sides if roles.get(x) != "structure"]}
            break
    return best, res


def _one_of_each(model):
    """The model with one solid of each group of identical parts (form/instances.py), for measurements that stay
    inside a part (wall thickness: a ray never crosses into another part). None when there are no copies.
    (sub-model, copies per kept solid, each kept solid's box, summary). A copy's walls are its base's walls."""
    groups = _instance_groups(model)
    if not groups:
        return None
    from build123d import Compound
    from . import instances
    from .thickness import _solid_of_face
    solids = list(model["shape"].solids())
    keep = [g.members[0][0] for g in groups]
    owner = _solid_of_face(model)
    want = set(keep)
    faces = [f for i, f in enumerate(model["faces"]) if int(owner[i]) in want]
    kept = [solids[i] for i in keep]
    boxes = []
    for sol in kept:
        bb = sol.bounding_box()
        boxes.append(([bb.min.X, bb.min.Y, bb.min.Z], [bb.max.X, bb.max.Y, bb.max.Z]))
    sub = {**model, "faces": faces, "shape": Compound(kept)}
    return sub, [g.count for g in groups], boxes, instances.summary(groups, len(solids))


LIGHT_PAIRS = 400          # part pairs whose boxes overlap that the light check intersects at most
LIGHT_BUDGET_S = 60.0


def op_lightcheck(key, recipe_id, values, budget_s=LIGHT_BUDGET_S, max_pairs=LIGHT_PAIRS):
    """A light verdict for a design whose full export or checks did not finish (form/studio.py light_verdict): each
    part's B-rep validity (one of each group of identical parts: form/instances.py) and an interference sample, the
    part pairs whose boxes overlap most first, each intersected on the B-rep, within budget_s. Computed, and says
    how much of it was checked."""
    t0 = time.perf_counter()
    model = _get_near(key, recipe_id, values, 0.05)
    solids = list(model["shape"].solids())
    n = len(solids)
    groups = _instance_groups(model) or None
    reps = [(g.members[0][0], g.count) for g in groups] if groups else [(i, 1) for i in range(n)]
    invalid, checked = [], 0
    for i, count in reps:
        if time.perf_counter() - t0 > budget_s / 2:
            break
        s = solids[i]
        checked += count
        try:
            ok = bool(s.is_valid) and float(s.volume) > 0
        except Exception:                              # noqa: BLE001 - a solid that cannot be measured is not valid
            ok = False
        if not ok:
            invalid.append({"solid": i, "copies": count})
    out = {"solids": n, "parts_checked": checked, "invalid": invalid, "evidence": "computed"}
    if n > 1:
        lo = np.array([[b.min.X, b.min.Y, b.min.Z] for b in (s.bounding_box() for s in solids)])
        hi = np.array([[b.max.X, b.max.Y, b.max.Z] for b in (s.bounding_box() for s in solids)])
        ov = np.clip(np.minimum(hi[:, None, :], hi[None, :, :]) - np.maximum(lo[:, None, :], lo[None, :, :]), 0, None)
        vol = ov.prod(axis=2)
        iu = np.triu_indices(n, 1)
        cand = [(float(vol[a, b]), int(a), int(b)) for a, b in zip(*iu) if vol[a, b] > 1e-6]
        cand.sort(reverse=True)
        hits, tried = [], 0
        for v, a, b in cand[:max_pairs]:
            if time.perf_counter() - t0 > budget_s:
                break
            tried += 1
            try:
                from OCP.BRepAlgoAPI import BRepAlgoAPI_Common
                from OCP.BRepGProp import BRepGProp
                from OCP.GProp import GProp_GProps
                op = BRepAlgoAPI_Common(solids[a].wrapped, solids[b].wrapped)
                if not op.IsDone():
                    continue
                g = GProp_GProps()
                BRepGProp.VolumeProperties_s(op.Shape(), g)
                cv = abs(float(g.Mass()))
            except Exception:                          # noqa: BLE001 - a boolean that fails is not an overlap found
                continue
            if cv > 1e-3:
                hits.append({"a": a, "b": b, "volume_mm3": round(cv, 3)})
        out["interference"] = {"pairs_with_overlapping_boxes": len(cand), "pairs_checked": tried,
                               "interfering": hits[:20], "count": len(hits),
                               "complete": tried >= len(cand)}
    out["seconds"] = round(time.perf_counter() - t0, 2)
    return out


def op_analyse(key, recipe_id, values, stl_path=None, nozzle=0.4, envelope=(180, 180, 180), orientation="as_modelled",
               orient=None, margin=2.0, assembly=False):
    """Computed checks on the solid and on the exported mesh. No heuristics dressed as facts."""
    from . import mesh_audit
    model = _get(key, recipe_id, values, 0.05)
    mesh_like = bool(getattr(model["recipe"], "mesh", False) or model.get("facet_body"))
    P, T = _mesh_arrays(model)
    table = _orientation_table(P, T, extra=(orientation,))
    thin, field = _thickness(model, floor=2 * nozzle, key=key)
    struct = thin.pop("structural", None)
    out = {"orientation_table": table, "thin": thin if thin["t"] < float("inf") else None, "thin_structural": struct,
           "thickness_samples": field["samples"], "thin_regions": field,
           # a mesh body (a lithophane, a scan): no B-rep validity to check (seconds on 60,000 faces, and meaningless)
           "brep": {"valid": True if mesh_like else bool(model["shape"].is_valid), "solids": len(model["shape"].solids()),
                    "expected_solids": getattr(model["recipe"], "solids", 1),
                    "volume_mm3": model["volume"], "mesh_design": mesh_like},
           "interface_audit": model["recipe"].measure(model["values"], model["by_feature"])}
    parts = _printed_parts_with_matrix(model, orientation, orient, envelope, margin)   # each part as it lies by itself
    if parts:
        out["parts"] = [{"id": pid, "label": label, "material": material, "orientation": o,
                         "size": [round(b.size.X, 3), round(b.size.Y, 3), round(b.size.Z, 3)], "matrix": m}
                        for pid, label, material, solid, o, m in parts for b in [solid.bounding_box()]]
    if assembly:                                       # normally its own op (op_assembly), with its own time budget
        from . import assembly as asm
        assembly_checks = asm.analyse(model)           # [] for a single part
        if assembly_checks:
            out["assembly"] = assembly_checks
    if stl_path:
        tris, stl_format, stl_sha = mesh_audit.read_stl(Path(stl_path))
        row = next(r for r in table if r["id"] == orientation)
        size = [row["footprint_mm"][0], row["footprint_mm"][1], row["height_mm"]]
        try:                                            # a declared mesh texture displaces the STL on purpose
            from .craft import meshtex
            specs = meshtex.declared(model["recipe"], model["values"])
        except Exception:                               # noqa: BLE001 - only the size and volume comparisons read this
            specs = []
        # the STL's size may differ from the solid's by the texture's depth on each side
        dtol = 0.05 + 2 * max((abs(float(s.amplitude)) for s in specs), default=0.0)
        try:
            a = mesh_audit.audit(tris, bed=tuple(envelope), margin=2.0, expected_size=size, dimension_tolerance=dtol,
                                 expected_components=getattr(model["recipe"], "solids", 1), parts=tris.parts)
        except ValueError as e:
            a = {"status": "ERROR", "failures": [str(e)]}
        a.pop("limitations", None)
        vols = a.get("signed_component_volumes_mm3") or [0]
        a["volume_mm3"] = float(sum(vols))
        a["format"], a["sha256"] = stl_format, stl_sha
        a["textured"] = bool(specs)
        a["dimension_tolerance_mm"] = dtol
        out["mesh"] = a
    return out


def op_variants(recipe_id, base, grid, tol=0.15):
    """Build every candidate for real. Infeasible ones report why."""
    import hashlib
    import json
    rows = []
    for changes in grid:
        vals = {**base, **changes}
        key = hashlib.sha1(json.dumps(vals, sort_keys=True).encode()).hexdigest()
        try:
            m = _get("var-" + key, recipe_id, vals, tol)
            s = _summary(m)
            P, T = _mesh_arrays(m)
            row0 = _orientation_table(P, T)[0]
            rows.append({"changes": changes, "ok": True, "volume_mm3": s["volume_mm3"], "bbox": s["bbox"],
                         "statics": s["statics"], "overhang_mm2": row0["steep_mm2"], "contact_mm2": row0["contact_mm2"],
                         "derived": s["derived"],
                         "mesh": {"positions": _b64(P.astype(np.float32)), "indices": _b64(T.astype(np.uint32))}})
        except RecipeError as e:
            rows.append({"changes": changes, "ok": False, "error": e.public()})
    return rows


def op_evaluate(recipe_id, base, candidates, need_wall=False, tol=0.2):
    """Metrics for a batch of candidates, built for real. Used by the optimizer; no meshes returned."""
    import hashlib
    import json
    rows = []
    for changes in candidates:
        vals = {**base, **changes}
        key = hashlib.sha1(json.dumps(vals, sort_keys=True).encode()).hexdigest()
        t0 = time.perf_counter()
        try:
            m = _get("opt-" + key, recipe_id, vals, tol)
            s = _summary(m)
            P, T = _mesh_arrays(m)
            row0 = _orientation_table(P, T)[0]
            size = [b - a for a, b in zip(*s["bbox"])]
            met = {"volume_cm3": s["volume_mm3"] / 1000,           # mass: volume x the material the caller reads
                   "width": size[0], "depth": size[1], "height": size[2],
                   "overhang_mm2": row0["steep_mm2"], "contact_mm2": row0["contact_mm2"]}
            for d in s["derived"]:
                met["derived." + d["key"]] = d["value"]
            for k, v in (s["statics"] or {}).items():
                if isinstance(v, (int, float)) and not isinstance(v, bool):
                    met["statics." + k] = v
            if need_wall:
                thin, _ = _thickness(m, max_rays=600)
                met["min_wall_mm"] = thin["t"] if thin["t"] < float("inf") else None
            rows.append({"changes": changes, "ok": True, "metrics": met, "s": round(time.perf_counter() - t0, 3)})
        except RecipeError as e:
            rows.append({"changes": changes, "ok": False, "error": e.public()})
    return rows


def _tessellate(shape, tol, uv: bool = False):
    """All faces of a shape as one triangle mesh (for drawing a reference part). uv=True: (P, T, UV), every node's
    surface parameters on its face (NaN where the triangulation has none; form/surfuv.py)."""
    from OCP.BRep import BRep_Tool
    from OCP.BRepMesh import BRepMesh_IncrementalMesh
    from OCP.TopAbs import TopAbs_REVERSED
    from OCP.TopLoc import TopLoc_Location
    BRepMesh_IncrementalMesh(shape.wrapped, size_tol(shape, tol), False, 0.35, True)
    Ps, Ts, UVs, off = [], [], [], 0
    for face in shape.faces():
        loc = TopLoc_Location()
        tri = BRep_Tool.Triangulation_s(face.wrapped, loc)
        if tri is None or tri.NbTriangles() == 0:
            continue
        if uv:
            from .surfuv import uv_nodes
            got = uv_nodes(tri, tri.NbNodes())
            UVs.append(got if got is not None else np.full((tri.NbNodes(), 2), np.nan))
        trsf = loc.Transformation()
        P = np.empty((tri.NbNodes(), 3), dtype=np.float64)
        for i in range(1, tri.NbNodes() + 1):
            q = tri.Node(i).Transformed(trsf)
            P[i - 1] = (q.X(), q.Y(), q.Z())
        T = np.array([tri.Triangle(i).Get() for i in range(1, tri.NbTriangles() + 1)], dtype=np.int64) - 1
        if face.wrapped.Orientation() == TopAbs_REVERSED:
            T = T[:, [0, 2, 1]]
        Ps.append(P)
        Ts.append(T + off)
        off += len(P)
    if not Ps:
        return (np.zeros((0, 3)), np.zeros((0, 3), dtype=np.int64)) + ((np.zeros((0, 2)),) if uv else ())
    if uv:
        return np.concatenate(Ps), np.concatenate(Ts), np.concatenate(UVs)
    return np.concatenate(Ps), np.concatenate(Ts)


DRAW_TRIANGLES = 400_000   # a reference mesh above this is drawn from a lighter copy (never refused)


def op_reference(path, fmt, out):
    """Read an imported STEP or STL: measure it and write a display mesh (positions, indices, edges) to `out`.

    STEP: volume and box from the B-rep. STL: signed mesh volume and box from the triangles (not sewn: drawing only).
    """
    import json
    from . import mesh_audit
    p = Path(path)
    fmt = fmt.lower()
    from .formats import extensions, unsupported
    if fmt in extensions("brep"):
        from .recipes.meshsolid import import_cad
        if fmt in (".step", ".stp"):
            from .triage import step_complete
            if not step_complete(p):
                raise ValueError("the STEP file is cut short (it does not end with END-ISO-10303-21;): download or "
                                 "export it again")
        try:
            shape = import_cad(p, fmt)
        except AssertionError as e:              # the reader's own check, with no message of its own
            raise ValueError(f"the {fmt[1:].upper()} file has no readable solid" + (f" ({e})" if str(e) else "")
                             + "; is the file complete?") from None
        bb = shape.bounding_box()
        diag = max(bb.diagonal, 1.0)
        P, T = _tessellate(shape, min(0.5, max(0.02, diag / 600)))
        edges = shape.edges()
        segs = []
        if len(edges) <= 20000:
            for e in edges:                          # draw curves coarsely: a reference is context, not the design
                n = 2 if e.geom_type.name == "LINE" else max(4, min(24, int(e.length / 2.5)))
                pts = [e.position_at(i / (n - 1)) for i in range(n)]
                segs += [(a.X, a.Y, a.Z, b.X, b.Y, b.Z) for a, b in zip(pts, pts[1:])]
        E = np.array(segs, dtype=np.float32) if segs else _mesh_edges(P, T)
        info = {"format": fmt[1:].replace("stp", "step").replace("igs", "iges").replace("brp", "brep"),
                "bbox": [[bb.min.X, bb.min.Y, bb.min.Z], [bb.max.X, bb.max.Y, bb.max.Z]],
                "volume_mm3": float(shape.volume), "solids": len(shape.solids()), "faces": len(shape.faces())}
    elif fmt in extensions("mesh", "pointcloud"):
        if fmt == ".stl":
            tris, _f, _sha = mesh_audit.read_stl(p)
        else:
            from .recon.mesh import read_triangles
            tris = read_triangles(p, fmt)[0].tolist()
        if not tris:
            raise RecipeError("The mesh has no triangles.", "", "Export the part again.")
        P = np.array(tris, dtype=np.float64).reshape(-1, 3)
        T = np.arange(len(P), dtype=np.int64).reshape(-1, 3)
        a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
        vol = float(np.einsum("ij,ij->i", a, np.cross(b, c)).sum() / 6.0)
        lo, hi = P.min(axis=0), P.max(axis=0)
        n_file = int(len(T))
        drawn = None
        if n_file > DRAW_TRIANGLES:                  # a heavy mesh is drawn from a lighter copy; the file is unchanged
            from . import meshprep
            from .recon.mesh import weld
            Vw, Fw, _w = weld(P.reshape(-1, 3, 3), 0.0)
            Vd, Fd, cell = meshprep.decimate(Vw, Fw, DRAW_TRIANGLES // 2)
            P, T = Vd[Fd].reshape(-1, 3), np.arange(3 * len(Fd), dtype=np.int64).reshape(-1, 3)
            drawn = {"triangles": int(len(Fd)), "cell_mm": round(float(cell), 4),
                     "note": f"Drawn from a lighter copy ({len(Fd):,} of {n_file:,} triangles, vertex clustering at "
                             f"{cell:.3g} mm). The file itself is unchanged and is what every measurement uses."}
        E = _mesh_edges(P, T, FEATURE_EDGE_DEG)
        P, T = smooth_facets(P, T)                   # drawn smooth: no triangle edges, creases stay sharp
        info = {"format": fmt[1:], "bbox": [lo.tolist(), hi.tolist()], "volume_mm3": abs(vol), "solids": None,
                "triangles_in_file": n_file}
        if drawn:
            info["drawn"] = drawn
    else:
        raise RecipeError(unsupported(p.with_suffix(fmt)), "", "Import a STEP or a mesh file.")
    if len(T) > 2 * DRAW_TRIANGLES:                  # a STEP whose tessellation is this heavy: say what to do next
        raise RecipeError(f"The part has {len(T):,} triangles to draw; Form Studio draws up to {2 * DRAW_TRIANGLES:,}.", "",
                          "Import the part's main bodies as separate STEP files, or leave out fasteners and threads.")
    info["triangles"] = int(len(T))
    view = {"positions": _b64(P.astype(np.float32)), "indices": _b64(T.astype(np.uint32)), "edges": _b64(E)}
    Path(out).write_text(json.dumps(view), encoding="utf-8")
    return info


PROGRESS = None        # set by the worker: sends ("progress", {...}) to the caller while an op runs
PROGRESS_MESH = True   # False: report stages by name only (the caller watches the build, it does not draw it)
REPORT_EVERY_S = 1.0   # a long op says where it is at most this often (report)
_reported = [0.0]


def report(text: str, fraction: float | None = None, force: bool = False) -> None:
    """Where a long op is, for the person waiting: {"kind": "op_progress", "text", "fraction"} to the caller
    (form/worker.py hands it to form/progress.py and the call's on_progress), at most every REPORT_EVERY_S unless
    force. Nothing when the caller did not ask for progress."""
    if PROGRESS is None:
        return
    t = time.monotonic()
    if not force and t - _reported[0] < REPORT_EVERY_S:
        return
    _reported[0] = t
    try:
        PROGRESS({"kind": "op_progress", "text": str(text),
                  **({"fraction": round(min(1.0, max(0.0, float(fraction))), 4)} if fraction is not None else {})})
    except Exception:                                    # noqa: BLE001 - a report never breaks the work
        pass


def op_assembly(key, recipe_id, values, budget_s=45.0):
    """Assembly checks (interference, fits, joint sweeps, tool access) within budget_s seconds of work.

    Separate from op_analyse so a long sweep has its own time limit and never holds up the other checks.
    Reports progress through PROGRESS while it runs."""
    from . import assembly as asm
    model = _get(key, recipe_id, values, 0.05)
    t0 = time.perf_counter()
    rows = asm.analyse(model, budget_s=budget_s, progress=PROGRESS)
    return {"checks": rows, "seconds": round(time.perf_counter() - t0, 2)}


def op_prove(key, recipe_id, values, assertions=None, tol=0.1):
    """The proof sheet's rows for a design: every contract assertion and every feature's expects=, measured on the
    built solid (form/proving.py). The model is the cached one when the design was just built."""
    from . import proving
    model = _get_near(key, recipe_id, values, tol)
    return {"rows": proving.rows(model, list(assertions or [])), "kernel": kernel_id(),
            "volume_mm3": model["volume"], "faces": len(model["faces"])}


def op_ping():
    return {"kernel": kernel_id()}


OPS = {k[3:]: v for k, v in list(globals().items()) if k.startswith("op_")}

# analysis maps, measuring and print orientations (form/analysis.py)
from .analysis import KERNEL_OPS as _ANALYSIS_OPS  # noqa: E402
OPS.update(_ANALYSIS_OPS)

# selections and annotations (form/selection.py)
from .selection import KERNEL_OPS as _SELECTION_OPS  # noqa: E402
OPS.update(_SELECTION_OPS)
from .stagetools import KERNEL_OPS as _STAGE_OPS  # noqa: E402  (a dimension typed on the model)
OPS.update(_STAGE_OPS)
from .materials import KERNEL_OPS as _MATERIAL_OPS  # noqa: E402  (3MF with colours)
OPS.update(_MATERIAL_OPS)
from .geomdiff import KERNEL_OPS as _DIFF_OPS  # noqa: E402  (what changed between revisions)
OPS.update(_DIFF_OPS)
from .instructions import KERNEL_OPS as _INSTR_OPS  # noqa: E402  (assembly instructions)
OPS.update(_INSTR_OPS)
from .recon import KERNEL_OPS as _RECON_OPS  # noqa: E402  (mesh to editable CAD)
OPS.update(_RECON_OPS)
from .sculpt import KERNEL_OPS as _SCULPT_OPS  # noqa: E402  (a sculpted mesh as a surface body or a mesh body)
OPS.update(_SCULPT_OPS)
from .critique import KERNEL_OPS as _CRITIQUE_OPS  # noqa: E402  (design critique metrics and section views)
OPS.update(_CRITIQUE_OPS)
from .intent.score import KERNEL_OPS as _INTENT_OPS  # noqa: E402  (design rules: the mid-height section's modulus)
OPS.update(_INTENT_OPS)
from .appearance import KERNEL_OPS as _APPEARANCE_OPS  # noqa: E402  (material zones for photos)
OPS.update(_APPEARANCE_OPS)
from .candidates import KERNEL_OPS as _CANDIDATE_OPS  # noqa: E402  (several candidates built and scored)
OPS.update(_CANDIDATE_OPS)
from .fea.prep import KERNEL_OPS as _FEA_OPS  # noqa: E402  (strength studies: the solid as STEP, the picked faces)
OPS.update(_FEA_OPS)
from .dfm.measure import KERNEL_OPS as _DFM_OPS  # noqa: E402  (manufacturability, measured on the B-rep)
OPS.update(_DFM_OPS)
from .sheet.ops import KERNEL_OPS as _SHEET_OPS  # noqa: E402  (sheet metal: unfold, flat profiles)
OPS.update(_SHEET_OPS)
from .cam.target import KERNEL_OPS as _CAM_OPS  # noqa: E402  (the solid's triangles and bores for CAM)
OPS.update(_CAM_OPS)
from .handfeat import KERNEL_OPS as _HAND_OPS  # noqa: E402  (picked edges and faces as stable queries)
OPS.update(_HAND_OPS)
from .printphys.orient import KERNEL_OPS as _PRINT_OPS  # noqa: E402  (print orientation search, oriented STL)
OPS.update(_PRINT_OPS)
from .printphys.warp import KERNEL_OPS as _WARP_OPS  # noqa: E402  (the first layer's outline for the warp indicator)
OPS.update(_WARP_OPS)
from .massprops import KERNEL_OPS as _MASS_OPS  # noqa: E402  (mass, centre of mass and inertia from the B-rep)
OPS.update(_MASS_OPS)
from .partdesign import KERNEL_OPS as _PD_OPS  # noqa: E402  (a FreeCAD PartDesign feature tree)
OPS.update(_PD_OPS)
from .fusion import KERNEL_OPS as _FUSION_OPS  # noqa: E402  (an Autodesk Fusion script: the plan and its STEP files)
OPS.update(_FUSION_OPS)
from .drawing.kernel_ops import KERNEL_OPS as _DRAWING_OPS  # noqa: E402  (drawing views, sections, PMI)
OPS.update(_DRAWING_OPS)
from .catalog import KERNEL_OPS as _CATALOG_OPS  # noqa: E402  (standard parts: build and measure one part)
OPS.update(_CATALOG_OPS)
from .catalogue import KERNEL_OPS as _CATALOGUE_OPS  # noqa: E402  (the catalogue sheet's part pictures)
OPS.update(_CATALOGUE_OPS)
from .placement import KERNEL_OPS as _PLACEMENT_OPS  # noqa: E402  (standard parts placed: snap and fit)
OPS.update(_PLACEMENT_OPS)
from .board.fit import KERNEL_OPS as _BOARD_OPS  # noqa: E402  (a circuit board against its enclosure)
OPS.update(_BOARD_OPS)
from .stack.kernel import KERNEL_OPS as _STACK_OPS  # noqa: E402  (tolerance stack-up: the loop and its sensitivities)
OPS.update(_STACK_OPS)
from .lattice.geom import KERNEL_OPS as _LATTICE_OPS  # noqa: E402  (lattice infill: the output decided, the build's report)
OPS.update(_LATTICE_OPS)
from .texturing import KERNEL_OPS as _TEXTURE_OPS  # noqa: E402  (a design's textured export mesh, audited)
OPS.update(_TEXTURE_OPS)
from .procmesh import KERNEL_OPS as _PROCMESH_OPS  # noqa: E402  (process-grade meshing of the B-rep or a STEP file)
OPS.update(_PROCMESH_OPS)
from .scan import KERNEL_OPS as _SCAN_OPS  # noqa: E402  (the design's surface for a scan check)
OPS.update(_SCAN_OPS)
