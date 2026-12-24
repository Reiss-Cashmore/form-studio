"""Face/edge picking metadata for GET /api/projects/<id>/view?pick=1 (Phase 8 P8-BE).

Pure-stdlib tests for form/view_picking.py, plus real-kernel Studio and remote-mode HTTP tests covering cache
gating, single-body, assembly, and mesh-textured designs."""
import base64
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from http.client import HTTPConnection
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from form import config, server, view_picking  # noqa: E402
from form.studio import Studio  # noqa: E402
from test_studio import make_studio  # noqa: E402

TOKEN = "p" * 43

PICK_BLOCK = '''
from build123d import Box, Cylinder
from form.featureprog import FeatureDesign, feature
from form.recipes.base import Param


class Design(FeatureDesign):
    title = "Pick block"
    params = [Param("w", "Width", 40, 10, 80, 1, "mm", "form", "body")]

    @feature("Body")
    def body(self, v, body):
        return Box(v["w"], 30, 10)

    @feature("Hole")
    def hole(self, v, body):
        return body - Cylinder(4, 20)
'''

TWO_PARTS = '''
from build123d import Align, Box, Pos
from form.recipes.base import Assembly, Feature, Param, Part, Recipe, Stage

A = (Align.CENTER, Align.CENTER, Align.MIN)


class Design(Recipe):
    title, summary = "Two blocks", "A block and a cube."
    solids = 2
    params = [Param("size", "Size", 20, 10, 60, 1, "mm", "form", "body")]
    features = [Feature("body", "Body", "structure")]

    def build(self, v):
        return [Stage("body", Box(v["size"], v["size"], v["size"], align=A)
                      + Pos(v["size"] * 2, 0, 0) * Box(10, 10, 10, align=A))]

    def assembly(self, v):
        return Assembly(parts=[Part("block", "Block", 0),
                               Part("cube", "Cube", 1, move=(-40, 0, 20), explode=(0, 0, 15))])
'''

TEXTURED = '''
from build123d import Align, Box
from form.craft import MeshTexture
from form.recipes.base import Feature, Param, Recipe, Stage

A = (Align.CENTER, Align.CENTER, Align.MIN)


class Design(Recipe):
    title, summary = "Textured block", "A block with a mesh texture."
    params = [Param("size", "Size", 20, 10, 60, 1, "mm", "form", "body")]
    features = [Feature("body", "Body", "structure")]

    def build(self, v):
        return [Stage("body", Box(v["size"], 20, 10, align=A))]

    def mesh_texture(self, v):
        return [MeshTexture("cells", amplitude=0.15, scale=8.0, features=["body"])]
'''


def _tri_count(mesh_entry: dict) -> int:
    raw = base64.b64decode(mesh_entry["indices"])
    return len(raw) // 4 // 3


class PureHelpers(unittest.TestCase):
    def test_imports_without_occt_or_build123d(self):
        code = ("import sys; sys.path.insert(0, r%r); import form.view_picking; "
                "assert 'OCP' not in sys.modules, 'OCP imported'; "
                "assert 'build123d' not in sys.modules, 'build123d imported'; "
                "assert 'numpy' not in sys.modules, 'numpy imported'" % str(ROOT))
        r = subprocess.run([sys.executable, "-c", code], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_parse_pick_is_strict(self):
        for value in ("1", "true", "TRUE", "True", "tRuE"):
            self.assertIs(view_picking.parse_pick(value), True, value)
        for value in (None, "", "0", "false", "FALSE", "False", "fAlSe"):
            self.assertIs(view_picking.parse_pick(value), False, value)
        for value in ("2", "yes", "no", "on", " true", "true ", "1.0", "-1"):
            with self.assertRaises(ValueError, msg=value):
                view_picking.parse_pick(value)

    def test_face_ids_round_trip_little_endian_uint32(self):
        ids = [0, 1, 12, 65535, 0xFFFFFFFF]
        encoded = view_picking.encode_face_ids(ids)
        self.assertEqual(encoded, base64.b64encode(struct.pack("<5I", *ids)).decode("ascii"))
        self.assertEqual(view_picking.decode_face_ids(encoded), ids)
        self.assertEqual(view_picking.validate_face_ids(encoded, 5), ids)
        with self.assertRaises(ValueError):
            view_picking.validate_face_ids(encoded, 4)
        self.assertEqual(view_picking.decode_face_ids(view_picking.encode_face_ids([])), [])
        with self.assertRaises(ValueError):
            view_picking.encode_face_ids([-1])
        with self.assertRaises(ValueError):
            view_picking.encode_face_ids([1.5])
        with self.assertRaises(ValueError):
            view_picking.decode_face_ids("not base64!")
        with self.assertRaises(ValueError):
            view_picking.decode_face_ids(base64.b64encode(b"12345").decode())

    def test_validate_picking_accepts_sparse_string_keys(self):
        payload = {
            "faces": {
                "3": {"id": 3, "feature": "body", "part": None, "kind": "plane",
                      "center": [0.0, 0.0, 10.0], "normal": [0.0, 0.0, 1.0], "area": 120.5},
                "12": {"id": 12, "feature": "hole", "part": "block", "kind": "cylinder",
                       "center": [1.0, 2.0, 3.0], "normal": [1.0, 0.0, 0.0], "area": 50.25},
            },
            "edges": [
                {"id": 0, "feature": "body", "part": None, "p0": [0, 0, 0], "p1": [10, 0, 0],
                 "mid": [5, 0, 0], "kind": "line"},
                {"id": 4, "feature": "hole", "part": "block", "p0": [1, 2, 3], "p1": [1, 2, 3],
                 "mid": [2, 2, 3], "kind": "circle"},
            ],
        }
        self.assertIs(view_picking.validate_picking(payload), payload)
        bad_cases = [
            {"faces": [], "edges": []},
            {"faces": {}, "edges": {}},
            {"faces": {"12": {"id": 3, "feature": "b", "part": None, "kind": "plane",
                              "center": [0, 0, 0], "normal": [0, 0, 1], "area": 1}}, "edges": []},
            {"faces": {"x": {}}, "edges": []},
            {"faces": {}, "edges": [{"id": 0, "feature": "b"}]},
            {"faces": {"1": {"id": 1, "feature": "b", "part": None, "kind": "plane",
                             "center": [0, 0, "x"], "normal": [0, 0, 1], "area": 1}}, "edges": []},
            {"faces": {"1": {"id": 1, "feature": "b", "part": None, "kind": "plane",
                             "center": [0, 0, 0], "normal": [0, 0, 1], "area": -1}}, "edges": []},
            {"faces": {}, "edges": [{"id": -1, "feature": "b", "part": None, "p0": [0, 0, 0],
                                     "p1": [1, 0, 0], "mid": [0.5, 0, 0], "kind": "line"}]},
        ]
        for bad in bad_cases:
            with self.assertRaises(ValueError, msg=bad):
                view_picking.validate_picking(bad)


class KernelAndHttp(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.environ["FORM_ACCESS_LOG"] = "0"
        cls.tmp = tempfile.TemporaryDirectory()
        cls.st = make_studio(Path(cls.tmp.name) / "data")
        cls.block = cls.st.create_design("Pick block", PICK_BLOCK, purpose="model")
        cls.two = cls.st.create_design("Two blocks", TWO_PARTS, purpose="model")
        cls.tex = cls.st.create_design("Textured block", TEXTURED, purpose="model")
        cls.remote = server.Remote(token=TOKEN, public_url="https://formstudio.local:8443", max_body=1024 * 1024,
                                   failures_per_minute=50)
        cls.srv = server.EngineServer(("127.0.0.1", 0), server.make_handler(cls.st, cls.remote))
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()
        try:
            cls.st.kernel.stop()
        except Exception:  # noqa: BLE001
            pass
        cls.tmp.cleanup()

    @staticmethod
    def req(path, headers=None, host="127.0.0.1", timeout=90):
        conn = HTTPConnection(*KernelAndHttp.srv.server_address, timeout=timeout)
        conn.request("GET", path, headers={"Host": host} | (headers or {}))
        r = conn.getresponse()
        raw = r.read()
        conn.close()
        try:
            body = json.loads(raw) if raw else None
        except ValueError:
            body = raw
        return r.status, body

    def bearer(self):
        return {"Authorization": f"Bearer {TOKEN}"}

    def test_view_cache_file_differs_for_pick(self):
        st = self.st
        kw = {"key": "k", "recipe_id": None, "values": {}, "tol": 0.03, "dock_mass_g": None}
        plain = st._view_cache_file("view", {**kw, "pick": False})
        pick = st._view_cache_file("view", {**kw, "pick": True})
        absent = st._view_cache_file("view", kw)
        self.assertNotEqual(plain, pick)
        self.assertEqual(absent, plain)
        self.assertIsNone(st._view_cache_file("summary", {**kw, "pick": True}))

    def test_single_body_picking_and_cache_gating(self):
        p = self.st.load(self.block["id"])
        vp = self.st.view(p, pick=True)
        # default view after pick=True must not inherit picking from the disk cache
        v0 = self.st.view(p)
        self.assertNotIn("picking", v0)
        self.assertTrue(v0["mesh"])
        self.assertTrue(all("face_ids" not in m for m in v0["mesh"]))
        self.assertIn("picking", vp)
        view_picking.validate_picking(vp["picking"])
        faces = vp["picking"]["faces"]
        self.assertTrue(faces)
        self.assertTrue(all(isinstance(k, str) and str(rec["id"]) == k for k, rec in faces.items()))
        self.assertTrue(all(rec["part"] is None for rec in faces.values()))
        self.assertIn("plane", {rec["kind"] for rec in faces.values()})
        self.assertTrue(all(rec["feature"] in ("body", "hole") for rec in faces.values()))
        self.assertTrue(any(rec["feature"] == "hole" and rec["kind"] == "cylinder" for rec in faces.values()))
        any_ids = set()
        for m in vp["mesh"]:
            ids = view_picking.validate_face_ids(m["face_ids"], _tri_count(m))
            self.assertTrue(ids)
            for fid in ids:
                self.assertIn(str(fid), faces)
                self.assertEqual(faces[str(fid)]["feature"], m["feature"])
            any_ids.update(ids)
        self.assertTrue(any_ids)
        edges = vp["picking"]["edges"]
        self.assertTrue(edges)
        self.assertEqual([e["id"] for e in edges], list(range(len(edges))))
        self.assertTrue({"line", "circle"} <= {e["kind"] for e in edges})
        self.assertTrue(all(e["part"] is None for e in edges))

    def test_assembly_picking_has_part_ids_and_face_ids(self):
        p = self.st.load(self.two["id"])
        v = self.st.view(p, pick=True)
        self.assertIn("assembly", v)
        self.assertFalse(v["assembly"]["error"])
        view_picking.validate_picking(v["picking"])
        parts = {x["id"] for x in v["assembly"]["parts"]}
        self.assertEqual(parts, {"block", "cube"})
        seen_parts = set()
        for m in v["mesh"]:
            self.assertIn("part", m)
            self.assertIn(m["part"], parts)
            ids = view_picking.validate_face_ids(m["face_ids"], _tri_count(m))
            self.assertTrue(ids)
            for fid in ids:
                rec = v["picking"]["faces"][str(fid)]
                self.assertEqual(rec["part"], m["part"])
                self.assertEqual(rec["feature"], m["feature"])
            seen_parts.add(m["part"])
        self.assertEqual(seen_parts, parts)
        self.assertEqual({r["part"] for r in v["picking"]["faces"].values()}, parts)
        self.assertTrue(v["picking"]["edges"])
        self.assertEqual({e["part"] for e in v["picking"]["edges"]}, parts)
        plain = self.st.view(p)
        self.assertNotIn("picking", plain)
        self.assertTrue(all("face_ids" not in m for m in plain["mesh"]))

    def test_mesh_textured_omits_face_ids_but_keeps_picking(self):
        p = self.st.load(self.tex["id"])
        v = self.st.view(p, pick=True)
        self.assertIn("mesh_texture", v)
        self.assertTrue(v["mesh"])
        self.assertTrue(all("face_ids" not in m for m in v["mesh"]))
        view_picking.validate_picking(v["picking"])
        self.assertTrue(v["picking"]["faces"])
        self.assertTrue(v["picking"]["edges"])
        plain = self.st.view(p)
        self.assertNotIn("picking", plain)
        self.assertTrue(all("face_ids" not in m for m in plain["mesh"]))

    def test_remote_http_view_and_pick_gating_and_strict_query(self):
        base = f"/api/projects/{self.block['id']}"
        status, body = self.req(base + "/view?pick=1")
        self.assertEqual(status, 401, body)
        status, body = self.req(base + "/view", headers=self.bearer())
        self.assertEqual(status, 200)
        self.assertNotIn("picking", body)
        self.assertTrue(all("face_ids" not in m for m in body["mesh"]))
        status, body = self.req(base + "/view?pick=1", headers=self.bearer())
        self.assertEqual(status, 200)
        self.assertIn("picking", body)
        self.assertTrue(all("face_ids" in m for m in body["mesh"]))
        status, body = self.req(base + "/view?pick=true", headers=self.bearer())
        self.assertEqual(status, 200)
        self.assertIn("picking", body)
        status, body = self.req(base + "/view?pick=TRUE", headers=self.bearer())
        self.assertEqual(status, 200)
        self.assertIn("picking", body)
        for value in ("0", "false", ""):
            status, body = self.req(base + f"/view?pick={value}", headers=self.bearer())
            self.assertEqual(status, 200, value)
            self.assertNotIn("picking", body, value)
            self.assertTrue(all("face_ids" not in m for m in body["mesh"]), value)
        for value in ("yes", "2", "on"):
            status, body = self.req(base + f"/view?pick={value}", headers=self.bearer())
            self.assertEqual(status, 400, value)
            self.assertIn("pick", body["error"]["message"].lower())


if __name__ == "__main__":
    unittest.main()
