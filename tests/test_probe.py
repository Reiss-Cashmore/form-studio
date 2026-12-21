"""Probe reports on disk (form/probe.py): one document per report under <data>/probes/<name>/, listed newest first,
pruned, confined to their folder. A scratch folder; no server, no Studio."""
import json
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from form import probe  # noqa: E402


class ProbeReports(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.addCleanup(self.tmp.cleanup)

    def save(self, name="build-1", results=None, device="iPad Pro 13-inch (M4)"):
        doc = {"device": device, "app": "1.2.1 (10)", "results": results or [{"id": "tls", "status": "pass"}]}
        return probe.save(self.root, name, json.dumps(doc).encode(), device=device)

    def test_a_report_is_one_json_file_with_its_time_and_device(self):
        got = self.save()
        f = self.root / got["file"]
        self.assertTrue(f.is_file() and got["file"].startswith("probes/build-1/"))
        self.assertTrue(f.name.endswith("-iPad-Pro-13-inch-M4.json"), f.name)
        doc = json.loads(f.read_text(encoding="utf-8"))
        self.assertEqual(doc["name"], "build-1")
        self.assertEqual(doc["from"], "iPad-Pro-13-inch-M4")
        self.assertEqual(doc["results"][0]["id"], "tls")
        self.assertLessEqual(abs(doc["received_at"] - got["received_at"]), 1)
        self.assertEqual(sorted(p.name for p in f.parent.iterdir()), [f.name], "the .tmp is renamed away")

    def test_two_posts_within_the_same_second_both_survive(self):
        a = self.save(device="iPad")
        b = self.save(device="iPad")
        self.assertNotEqual(a["file"], b["file"])
        self.assertEqual(len(probe.list_reports(self.root, "build-1")), 2)

    def test_bad_names_bodies_and_documents_are_refused(self):
        for name in ("", "with space", "a" * 41, "../x", "slash/name", ".hidden", "-leading"):
            with self.assertRaises(probe.ProbeError):
                probe.save(self.root, name, b"{}")
            with self.assertRaises(probe.ProbeError):
                probe.list_reports(self.root, name)
        with self.assertRaises(probe.ProbeError) as e:
            probe.save(self.root, "build-1", b"")
        self.assertEqual(e.exception.status, 400)
        with self.assertRaises(probe.ProbeError) as e:
            probe.save(self.root, "build-1", b"x" * (probe.MAX_BYTES + 1))
        self.assertEqual(e.exception.status, 413)
        for body in (b"not json", b"[1, 2]", b"\xff\xfe", b'"text"'):
            with self.assertRaises(probe.ProbeError):
                probe.save(self.root, "build-1", body)
        self.assertFalse((self.root / "probes").exists(), "nothing is written for a refused report")

    def test_listing_is_newest_first_with_a_summary_and_reading_is_confined(self):
        self.save("build-1", [{"id": "a", "status": "pass"}, {"id": "b", "status": "fail"}, {"id": "c"}])
        time.sleep(0.002)
        self.save("build-1", [{"id": "a", "status": "skipped"}], device="iPad")
        time.sleep(0.002)
        self.save("build-2", [{"id": "a", "status": "pass"}])
        rows = probe.list_reports(self.root)
        self.assertEqual([r["name"] for r in rows][:1], ["build-2"], "written last, listed first")
        self.assertEqual(sorted(r["name"] for r in rows), ["build-1", "build-1", "build-2"])
        b1 = next(r for r in rows if r["name"] == "build-1" and r["device"] == "iPad")
        self.assertEqual(b1["summary"], {"pass": 0, "fail": 0, "skipped": 1, "total": 1})
        other = next(r for r in rows if r["name"] == "build-1" and r["device"] != "iPad")
        self.assertEqual(other["summary"], {"pass": 1, "fail": 1, "skipped": 0, "total": 3})
        self.assertEqual([r["name"] for r in probe.list_reports(self.root, "build-2")], ["build-2"])
        f = probe.read(self.root, "build-1", Path(b1["file"]).name)
        self.assertEqual(f, self.root / b1["file"])
        for name, file in (("build-1", "../build-2/x.json"), ("build-1", "nope.json"), ("../x", "a.json"),
                           ("build-1", "a.txt")):
            with self.assertRaises(probe.ProbeError) as e:
                probe.read(self.root, name, file)
            self.assertEqual(e.exception.status, 404)
        self.assertEqual(probe.list_reports(self.root / "nowhere"), [])

    def test_only_the_newest_keep_reports_stay_per_name(self):
        keep = probe.KEEP
        probe.KEEP = 3
        try:
            for i in range(6):
                self.save("build-1", [{"id": str(i), "status": "pass"}], device=f"d{i}")
                time.sleep(0.002)
        finally:
            probe.KEEP = keep
        rows = probe.list_reports(self.root, "build-1")
        self.assertEqual(len(rows), 3)
        self.assertEqual([r["from"] for r in rows], ["d5", "d4", "d3"], "newest kept, oldest pruned")
        self.assertEqual(probe.prune(self.root, "build-1"), 0)


if __name__ == "__main__":
    unittest.main()
