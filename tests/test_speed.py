"""Tests for the machine factor (form/speed.py), its budget scaling, and [kernel] in config.DEFAULTS."""
import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock


class SpeedFactorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_env_overrides_machine_json_and_start_line(self):
        from form import speed
        (self.root / speed.FILE).write_text(json.dumps({
            "version": "1.2.1", "date": "2026-12-14", "timestamp": time.time(),
            "recipe": "coupon", "seconds": 7.1, "reference_s": 1.5, "factor": 4.6,
        }), encoding="utf-8")
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop(speed.FACTOR_ENV, None)
            self.assertAlmostEqual(speed.factor(self.root), 4.6)
            line = speed.start_line(self.root)
            self.assertEqual(line, "machine factor 4.6 (measured 2026-12-14, coupon 7.1 s here, 1.5 s reference)")
        with mock.patch.dict(os.environ, {speed.FACTOR_ENV: "5"}):
            self.assertAlmostEqual(speed.factor(self.root), 5.0)
            self.assertAlmostEqual(speed.scale(180.0, self.root), 900.0)
            self.assertEqual(speed.start_line(self.root), "machine factor 5 (from FORM_MACHINE_FACTOR)")

    def test_measure_skipped_under_test_run_and_writes_with_force(self):
        from form import __version__, speed
        fake_st = mock.MagicMock()
        fake_st.root = self.root
        fake_st.recipes = {"coupon": mock.MagicMock(defaults=mock.MagicMock(return_value={"a": 1}))}
        fake_st.recipe_sha.return_value = "deadbeef"
        fake_st.kernel.call.return_value = {"summary": {}}

        self.assertIsNone(speed.measure(fake_st))
        fake_st.kernel.call.assert_not_called()

        rec = speed.measure(fake_st, force=True)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["version"], __version__)
        self.assertEqual(rec["recipe"], "coupon")
        self.assertGreaterEqual(rec["factor"], 1.0)
        fake_st.kernel.call.assert_called_once()
        self.assertTrue((self.root / speed.FILE).is_file())
        self.assertAlmostEqual(speed.factor(self.root), rec["factor"])
        self.assertFalse(speed.is_stale(rec, __version__))
        self.assertTrue(speed.is_stale(rec, "other-version"))
        self.assertTrue(speed.is_stale({**rec, "timestamp": time.time() - 31 * 86400}, __version__))

    def test_budget_sites_scale_with_factor(self):
        from form import config, speed, studio, worker
        cfg = {k: dict(v) for k, v in config.DEFAULTS.items()}
        cfg["data"]["dir"] = str(self.root)
        st = studio.Studio(cfg)
        try:
            with mock.patch.dict(os.environ, {speed.FACTOR_ENV: "5"}):
                self.assertAlmostEqual(st.build_timeout(), 5.0 * studio.BUILD_TIMEOUT)
                st.recipes["fake_r"] = mock.MagicMock(features=["a", "b", "c"])
                self.assertAlmostEqual(
                    st.predicted_build_s(rid="fake_r"),
                    studio.DEADLINE_PRIOR_S + 5.0 * studio.DEADLINE_PER_FEATURE * 3,
                )
                with mock.patch.object(st, "predicted_build_s", return_value=10000.0):
                    self.assertAlmostEqual(st.deadline("summary", rid="fake_r"), 5.0 * studio.DEADLINE_MAX)
                    self.assertAlmostEqual(st.floor_for(180.0, {"id": "p1"}), 5.0 * studio.DEADLINE_MAX)
                self.assertAlmostEqual(worker.scaled_timeout(180.0, 1, 4, load=0.0, root=self.root), 900.0)
                self.assertAlmostEqual(worker.scaled_timeout(100.0, 1, 4, load=0.0), 500.0)

                seen_kw = []

                class FakeWorker:
                    restarts, last_failure = 0, None

                    def alive(self):
                        return True

                    def call(self, op, timeout=60, on_progress=None, **kw):
                        seen_kw.append((timeout, kw))
                        return {}

                st.kernel._workers = [FakeWorker()]
                st.kernel._keys = [[]]
                with mock.patch("os.getloadavg", return_value=(0.0, 0.0, 0.0), create=True):
                    st.kernel.call("summary", timeout=900.0)
                self.assertEqual(len(seen_kw), 1)
                self.assertAlmostEqual(seen_kw[0][0], 900.0)
                self.assertAlmostEqual(seen_kw[0][1]["_stretch"], 5.0)
                self.assertIn("×5.0 for this machine", worker.limit_text(900.0, seen_kw[0][1]["_limit"]))
        finally:
            st.kernel.shutdown()

    def test_kernel_section_in_config_defaults_and_read_file(self):
        from form import config, worker
        self.assertIn("kernel", config.DEFAULTS)
        toml = self.root / "studio.toml"
        toml.write_text("[kernel]\nworkers = 1\n", encoding="utf-8")
        user, problem = config.read_file(toml)
        self.assertIsNone(problem)
        self.assertEqual(user["kernel"]["workers"], 1)
        with mock.patch.dict(os.environ, {"FORM_CONFIG": str(toml), "FORM_DATA": str(self.root)}):
            os.environ.pop("FORM_KERNEL_WORKERS", None)
            cfg = config.load()
        self.assertEqual(cfg["kernel"]["workers"], 1)
        self.assertEqual(worker.default_workers(cfg), 1)
