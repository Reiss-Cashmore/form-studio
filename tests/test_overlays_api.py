"""Read-only result overlays API (form/overlays_api.py and the /overlays routes in form/server.py).

A fresh project lists nothing; every listed overlay serialises a stored result back without changing its numbers;
an unknown id is 404; in remote mode the routes need the bearer token; the module imports without OCCT.
"""
import base64
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from http.client import HTTPConnection
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from form import analysis, dfm, overlays_api, server  # noqa: E402
from test_studio import make_studio  # noqa: E402

TOKEN = "o" * 43


def b64(a, dtype):
    return base64.b64encode(np.ascontiguousarray(a, dtype=dtype).tobytes()).decode()


class OverlaysApi(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.environ["FORM_ACCESS_LOG"] = "0"
        cls.tmp = tempfile.TemporaryDirectory()
        cls.st = make_studio(Path(cls.tmp.name) / "data")
        cls.remote = server.Remote(token=TOKEN, public_url="https://formstudio.local:8443", max_body=1 << 20,
                                   failures_per_minute=3)
        cls.srv = server.EngineServer(("127.0.0.1", 0), server.make_handler(cls.st, cls.remote))
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.empty = cls.st.create("Fresh overlay project", "coupon", purpose="model")

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()
        try:
            cls.st.kernel.shutdown()
        except Exception:                                   # noqa: BLE001
            pass
        cls.tmp.cleanup()

    def req(self, method, path, headers=None, host="127.0.0.1"):
        conn = HTTPConnection(*self.srv.server_address, timeout=60)
        h = {"Host": host} | (headers or {})
        conn.request(method, path, headers=h)
        r = conn.getresponse()
        raw = r.read()
        conn.close()
        try:
            body = json.loads(raw) if raw else None
        except ValueError:
            body = raw
        return r.status, {k.lower(): v for k, v in r.getheaders()}, body

    def auth(self):
        return {"Authorization": f"Bearer {TOKEN}"}

    def project(self, name):
        return self.st.create(name, "coupon", purpose="model")

    def test_importable_without_occt(self):
        code = (
            "import importlib.abc, sys\n"
            "class Block(importlib.abc.MetaPathFinder):\n"
            "    def find_spec(self, fullname, path=None, target=None):\n"
            "        if fullname.split('.')[0] in ('OCP', 'build123d'):\n"
            "            raise ImportError('OCCT blocked: ' + fullname)\n"
            "        return None\n"
            "sys.meta_path.insert(0, Block())\n"
            f"sys.path.insert(0, {str(ROOT)!r})\n"
            "import form.overlays_api as o\n"
            "assert callable(o.listing) and callable(o.get)\n"
            "print('IMPORT_OK')\n"
        )
        got = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=60)
        self.assertEqual(got.returncode, 0, got.stderr + got.stdout)
        self.assertIn("IMPORT_OK", got.stdout)

    def test_fresh_project_lists_no_overlays(self):
        status, _, body = self.req("GET", f"/api/projects/{self.empty['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        self.assertEqual(body, {"project": self.empty["id"], "revision": 1, "overlays": []})

    def test_invalid_overlay_id_is_404(self):
        p = self.project("Unknown overlay")
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays/no-such-overlay", headers=self.auth())
        self.assertEqual(status, 404, body)
        self.assertIn("overlay", json.dumps(body).lower())
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays/dfm%3Ainjection", headers=self.auth())
        self.assertEqual(status, 404, body)

    def test_synthetic_analysis_thickness_overlay_round_trip(self):
        p = self.project("Thickness overlay")
        P = np.array([[0, 0, 0], [4, 0, 0], [4, 1, 0], [0, 1, 0]], "<f4")
        T = np.array([[0, 1, 2], [0, 2, 3]], "<u4")
        vals = np.array([1.0, 2.5, 7.25, 4.0], "<f4")
        colors = np.array([[255, 111, 81, 255], [233, 184, 96, 255], [216, 211, 200, 255], [62, 230, 255, 255]], "u1")
        normals = np.tile([0, 0, 1], (4, 1)).astype("<f4")
        key = analysis.map_key(self.st, p, "thickness")
        d = self.st.dir(p["id"]) / "artifacts" / "analysis"
        d.mkdir(parents=True, exist_ok=True)
        stops = [{"color": "#ff6f51", "label": "under 0.8 mm"}, {"color": "#d8d3c8", "label": "2.0 mm and over"}]
        doc = {"map": "thickness", "label": "Wall thickness", "evidence": "computed", "rev": 1,
               "positions": b64(P, "<f4"), "indices": b64(T, "<u4"), "values": b64(vals, "<f4"),
               "colors": b64(colors, "u1"), "normals": b64(normals, "<f4"),
               "legend": {"title": "Wall thickness", "unit": "mm", "evidence": "computed", "stops": stops,
                          "what": "Distance through the material to the opposing face.",
                          "not": "Not a strength analysis."},
               "stats": {"min_mm": 1.0, "median_mm": 3.25}, "markers": [], "tessellation_mm": 0.05}
        (d / f"thickness-{key}.json").write_text(json.dumps(doc), encoding="utf-8")

        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        self.assertEqual(body["revision"], 1)
        self.assertEqual([o["id"] for o in body["overlays"]], ["thickness"])
        row = body["overlays"][0]
        self.assertEqual((row["kind"], row["title"], row["unit"]), ("thickness", "Wall thickness", "mm"))
        self.assertEqual((row["min"], row["max"], row["evidence_class"]), (1.0, 7.25, "computed"))
        self.assertEqual(row["legend"]["stops"], stops)

        status, _, got = self.req("GET", f"/api/projects/{p['id']}/overlays/thickness", headers=self.auth())
        self.assertEqual(status, 200, got)
        self.assertEqual(got["id"], "thickness")
        self.assertEqual((got["min"], got["max"], got["range"]), (1.0, 7.25, [1.0, 7.25]))
        self.assertEqual(got["unit"], "mm")
        self.assertEqual(got["evidence_class"], "computed")
        self.assertEqual(got["stops"], stops)
        self.assertEqual(got["legend"]["title"], "Wall thickness")
        self.assertEqual(got["order"], "positions")
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["values"]), "<f4"), vals)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["positions"]), "<f4").reshape(-1, 3), P)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["indices"]), "<u4").reshape(-1, 3), T)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["colors"]), "u1").reshape(-1, 4), colors)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["normals"]), "<f4").reshape(-1, 3), normals)
        self.assertEqual((got["vertex_count"], got["triangle_count"]), (4, 2))
        # the wall_thickness alias resolves to the same single overlay
        status, _, alias = self.req("GET", f"/api/projects/{p['id']}/overlays/wall_thickness", headers=self.auth())
        self.assertEqual(status, 200, alias)
        self.assertEqual(alias["id"], "thickness")
        self.assertEqual(alias.get("requested_id"), "wall_thickness")

    def test_synthetic_scan_overlay_round_trip(self):
        p = self.project("Scan overlay")
        P = np.array([[0, 0, 0], [1, 0, 0], [1, 1, 0]], "<f4")
        T = np.array([[0, 1, 2]], "<u4")
        dev = np.array([-0.25, 0.0, 0.5], "<f4")
        thick = np.array([2.0, -1.0, 3.5], "<f4")
        base = self.st.dir(p["id"]) / "artifacts" / "scans"
        base.mkdir(parents=True, exist_ok=True)
        view = {"format": "form-scan-view/1", "positions": b64(P, "<f4"), "indices": b64(T, "<u4"),
                "deviation": b64(dev, "<f4"), "thickness": b64(thick, "<f4"), "range": [-0.5, 0.5]}
        (base / "view-abc.json").write_text(json.dumps(view), encoding="utf-8")
        evidence = "MEASURED from the scan against the design; scan accuracy ASSUMED"
        last = {"rev": 1, "geometry": self.st.keys(p)["geometry"], "view": "view-abc.json", "range": [-0.5, 0.5],
                "evidence": evidence, "tolerance_mm": 0.1, "scan": {"name": "part.stl"},
                "deviation": {"min_mm": -0.25, "max_mm": 0.5}, "thickness": {"min_mm": 2.0, "max_mm": 3.5}}
        (base / "last.json").write_text(json.dumps(last), encoding="utf-8")

        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        ids = [o["id"] for o in body["overlays"]]
        self.assertEqual(ids, ["scan:deviation", "scan:thickness"])
        dev_row = next(o for o in body["overlays"] if o["id"] == "scan:deviation")
        self.assertEqual((dev_row["kind"], dev_row["unit"], dev_row["min"], dev_row["max"]), ("scan", "mm", -0.5, 0.5))
        self.assertEqual(dev_row["evidence_class"], "measured")
        status, _, got = self.req("GET", f"/api/projects/{p['id']}/overlays/scan", headers=self.auth())
        self.assertEqual(status, 200, got)
        self.assertEqual(got["id"], "scan:deviation")
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["values"]), "<f4"), dev)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["positions"]), "<f4").reshape(-1, 3), P)
        self.assertEqual(got["legend"]["stops"][1]["value"], 0.0)
        status, _, th = self.req("GET", f"/api/projects/{p['id']}/overlays/scan%3Athickness", headers=self.auth())
        self.assertEqual(status, 200, th)
        self.assertEqual((th["kind"], th["min"], th["max"], th["evidence_class"]), ("thickness", 2.0, 3.5, "measured"))
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(th["values"]), "<f4"), thick)

    def test_synthetic_dfm_overlay_round_trip(self):
        p = self.project("DFM overlay")
        P = np.array([[0, 0, 0], [0, 0, 0], [0, 0, 0], [1, 0, 0], [1, 0, 0], [1, 0, 0]], "<f4")
        T = np.arange(6, dtype="<u4")
        vals = np.array([2.0, 2.0, 2.0, 5.0, 5.0, 5.0], "<f4")
        colors = np.tile(np.array([[255, 111, 81, 255]], "u1"), (6, 1))
        status_codes = np.array([2, 2, 2, 0, 0, 0], "u1")
        faces = np.array([7, 7], "<u4")
        gk = self.st.keys(p)["geometry"]
        base = self.st.dir(p["id"]) / "artifacts" / "dfm"
        base.mkdir(parents=True, exist_ok=True)
        opts = dfm.options_for(self.st, p, "injection", {})
        key = dfm.result_key(gk, "injection", opts)
        stops = [{"color": "#ff6f51", "label": "fail"}, {"color": "#d8d3c8", "label": "pass"}]
        ov = {"format": "form-dfm-overlay/1", "process": "injection", "rev": 1, "geometry_key": gk,
              "map": "draft", "positions": b64(P, "<f4"), "indices": b64(T, "<u4"),
              "values": b64(vals, "<f4"), "colors": b64(colors, "u1"), "status": b64(status_codes, "u1"),
              "face": b64(faces, "<u4"), "faces": [{"face": 7, "status": "fail", "rules": ["injection.draft"]}],
              "legend": {"title": "Manufacturability · Injection moulding", "evidence": "computed (B-rep)", "stops": stops,
                         "what": "Each face takes the worst status.", "not": "Not checked here: tooling cost."}}
        (base / f"overlay-{key}.json").write_text(json.dumps(ov), encoding="utf-8")
        result = {"process": "injection", "rev": 1, "geometry_key": gk, "key": key, "verdict": "fail",
                  "options": {k: v for k, v in opts.items() if k != "overrides"},
                  "headline": "Injection moulding: fail", "evidence": "computed (B-rep)"}
        (base / f"injection-{key}.json").write_text(json.dumps(result), encoding="utf-8")

        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        row = body["overlays"][0]
        self.assertEqual((row["id"], row["kind"], row["unit"], row["min"], row["max"]),
                         ("dfm:injection", "dfm", "°", 2.0, 5.0))
        self.assertEqual(row["evidence_class"], "computed")
        self.assertEqual(row["verdict"], "fail")
        status, _, got = self.req("GET", f"/api/projects/{p['id']}/overlays/dfm%3Ainjection", headers=self.auth())
        self.assertEqual(status, 200, got)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["values"]), "<f4"), vals)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["colors"]), "u1").reshape(-1, 4), colors)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["status"]), "u1"), status_codes)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["face"]), "<u4"), faces)
        self.assertEqual(got["faces"], ov["faces"])
        self.assertEqual(got["stops"], stops)
        self.assertEqual(got["map"], "draft")

    def test_stale_key_revision_and_geometry_are_excluded(self):
        p = self.project("Stale overlays")
        P = np.array([[0, 0, 0], [0, 0, 0], [0, 0, 0]], "<f4")
        T = np.array([0, 1, 2], "<u4")
        vals = np.array([1.0, 1.0, 1.0], "<f4")
        gk = self.st.keys(p)["geometry"]
        base = self.st.dir(p["id"]) / "artifacts" / "dfm"
        base.mkdir(parents=True, exist_ok=True)

        def dfm_doc(process, geometry_key, rev):
            return {"format": "form-dfm-overlay/1", "process": process, "rev": rev, "geometry_key": geometry_key,
                    "map": None, "positions": b64(P, "<f4"), "indices": b64(T, "<u4"),
                    "values": b64(vals, "<f4"), "colors": b64(np.tile([[255, 111, 81, 255]], (3, 1)), "u1"),
                    "status": b64([0, 0, 0], "u1"),
                    "legend": {"title": f"Manufacturability · {process}", "evidence": "computed (B-rep)", "stops": []}}

        # a mismatched geometry key at the current options key
        opts = dfm.options_for(self.st, p, "injection", {})
        key = dfm.result_key(gk, "injection", opts)
        (base / f"overlay-{key}.json").write_text(json.dumps(dfm_doc("injection", "not-the-head-geometry", 1)),
                                                  encoding="utf-8")
        # a current geometry key with a stale revision
        opts = dfm.options_for(self.st, p, "cnc", {})
        key = dfm.result_key(gk, "cnc", opts)
        (base / f"overlay-{key}.json").write_text(json.dumps(dfm_doc("cnc", gk, 0)), encoding="utf-8")
        # current geometry and revision, but not the key dfm.result_key computes (and no result to justify it)
        opts = dfm.options_for(self.st, p, "fdm", {})
        key = dfm.result_key(gk, "fdm", opts)
        (base / "overlay-not-the-current-key.json").write_text(json.dumps(dfm_doc("fdm", gk, 1)), encoding="utf-8")
        # fields omitted altogether must not be treated as current
        (base / f"overlay-{key}-missing.json").write_text(
            json.dumps({**dfm_doc("fdm", gk, 1), "geometry_key": None, "rev": None}), encoding="utf-8")

        base = self.st.dir(p["id"]) / "artifacts" / "scans"
        base.mkdir(parents=True, exist_ok=True)
        view = {"format": "form-scan-view/1", "positions": b64(P, "<f4"), "indices": b64(T, "<u4"),
                "deviation": b64([0.0, 0.0, 0.0], "<f4"), "range": [-0.5, 0.5]}
        (base / "view.json").write_text(json.dumps(view), encoding="utf-8")
        last = {"rev": 0, "geometry": gk, "view": "view.json", "range": [-0.5, 0.5], "evidence": "measured"}
        (base / "last.json").write_text(json.dumps(last), encoding="utf-8")

        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        self.assertEqual(body["overlays"], [])
        for oid in ("dfm%3Ainjection", "dfm%3Acnc", "dfm%3Afdm", "scan", "scan%3Athickness"):
            status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays/{oid}", headers=self.auth())
            self.assertEqual(status, 404, (oid, body))

        last = {**last, "rev": 1, "geometry": "not-the-head-geometry"}
        (base / "last.json").write_text(json.dumps(last), encoding="utf-8")
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual((status, body["overlays"]), (200, []))
        last = {"rev": 1, "geometry": gk, "view": "view.json", "range": [-0.5, 0.5], "evidence": "measured"}
        (base / "last.json").write_text(json.dumps(last), encoding="utf-8")
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual([o["id"] for o in body["overlays"]], ["scan:deviation"])

    def test_traversal_and_symlink_scan_refused(self):
        p = self.project("Traversal refusal")
        for bad in ("%2e%2e%2fsecret", "..%2f..%2fetc%2fpasswd", "%2e%2e%2f%2e%2e%2fsecret"):
            status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays/{bad}", headers=self.auth())
            self.assertEqual(status, 404, (bad, body))
        P = np.array([[0, 0, 0], [1, 0, 0], [1, 1, 0]], "<f4")
        T = np.array([0, 1, 2], "<u4")
        gk = self.st.keys(p)["geometry"]
        base = self.st.dir(p["id"]) / "artifacts" / "scans"
        base.mkdir(parents=True, exist_ok=True)
        outside = self.st.dir(p["id"]) / "outside.json"
        outside.write_text(json.dumps({"format": "form-scan-view/1", "positions": b64(P, "<f4"), "indices": b64(T, "<u4"),
                                       "deviation": b64([0.1, 0.1, 0.1], "<f4"), "range": [-0.5, 0.5]}), encoding="utf-8")
        link = base / "view-link.json"
        os.symlink(outside, link)
        last = {"rev": 1, "geometry": gk, "view": "view-link.json", "range": [-0.5, 0.5], "evidence": "measured"}
        (base / "last.json").write_text(json.dumps(last), encoding="utf-8")
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        self.assertEqual(body["overlays"], [])
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays/scan", headers=self.auth())
        self.assertEqual(status, 404, body)

    def test_synthetic_strength_field_overlay_round_trip(self):
        from form.fea import study as fea_study
        p = self.project("Strength overlay")
        body = {"kind": "static", "name": "Shelf load", "material": "AL-6061",
                "fixtures": [{"type": "fixed", "faces": [[0, 0, 0]]}],
                "loads": [{"type": "force", "faces": [[1, 1, 1]], "vector": [0, 0, -10]}]}
        d = fea_study.define(self.st, p, body, by="agent")
        p = self.st.load(p["id"])
        key = fea_study.key(self.st, p, d)
        P = np.array([[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0]], "<f4")
        T = np.array([[0, 1, 2], [0, 2, 3]], "<u4")
        vals = np.array([0.0, 10.0, 20.0, 30.0], "<f4")
        base = self.st.dir(p["id"]) / "artifacts" / "studies" / f"strength.{d['id']}"
        base.mkdir(parents=True, exist_ok=True)
        field = {"format": "form.fea.field/1", "version": 1, "kind": "static",
                 "positions": b64(P, "<f4"), "indices": b64(T, "<u4"), "face": b64([0, 0], "<u4"),
                 "fields": {"von_mises": {"type": "f4", "components": 1, "data": b64(vals, "<f4")}},
                 "ranges": {"von_mises": [0.0, 30.0]}}
        (base / f"{key}.field.json").write_text(json.dumps(field), encoding="utf-8")
        result = {"kind": "static", "rev": 1, "headline": "safety factor 2.50; peak von Mises 30 MPa",
                  "evidence": "simulated (FEA, linear static, converged to 1.2 %)", "converged": True}
        (base / f"{key}.json").write_text(json.dumps(result), encoding="utf-8")

        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        oid = f"stress:{d['id']}"
        self.assertEqual([o["id"] for o in body["overlays"]], [oid])
        row = body["overlays"][0]
        self.assertEqual((row["kind"], row["unit"], row["min"], row["max"], row["evidence_class"]),
                         ("stress", "MPa", 0.0, 30.0, "simulated"))
        self.assertEqual(row["field"], "von_mises")
        status, _, got = self.req("GET", f"/api/projects/{p['id']}/overlays/{oid}", headers=self.auth())
        self.assertEqual(status, 200, got)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["values"]), "<f4"), vals)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["positions"]), "<f4").reshape(-1, 3), P)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["indices"]), "<u4").reshape(-1, 3), T)
        np.testing.assert_array_equal(np.frombuffer(base64.b64decode(got["face"]), "<u4"), np.array([0, 0], "<u4"))
        self.assertEqual(got["stops"][0]["value"], 0.0)
        self.assertEqual(got["stops"][-1]["value"], 30.0)
        status, _, alias = self.req("GET", f"/api/projects/{p['id']}/overlays/stress", headers=self.auth())
        self.assertEqual(status, 200, alias)
        self.assertEqual(alias["id"], oid)

    def test_remote_mode_requires_bearer_token(self):
        p = self.project("Remote overlay auth")
        headers = {"X-Forwarded-For": "10.250.1.1"}
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=headers)
        self.assertEqual(status, 401, body)
        self.assertEqual(body["error"]["code"], "unauthorized")
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays/thickness", headers=headers)
        self.assertEqual(status, 401, body)
        status, _, body = self.req("GET", f"/api/projects/{p['id']}/overlays", headers=self.auth())
        self.assertEqual(status, 200, body)
        self.assertEqual(body["overlays"], [])
        status, _, _ = self.req("GET", f"/api/projects/{p['id']}/overlays/thickness",
                                headers={"Cookie": f"form_session={TOKEN}"})
        self.assertEqual(status, 404, "authenticated cookie reaches the route, which says the overlay is absent")

    def test_module_listing_matches_route(self):
        p = self.project("Module listing")
        self.assertEqual(overlays_api.listing(self.st, self.st.load(p["id"])),
                         {"project": p["id"], "revision": 1, "overlays": []})
        self.assertIsNone(overlays_api.get(self.st, self.st.load(p["id"]), "missing"))


if __name__ == "__main__":
    unittest.main()
