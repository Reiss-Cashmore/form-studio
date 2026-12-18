"""The web client (form/web, docs/plans/ipad/04-web-client.md) as far as a Mac or a Pi can check it without a browser:
every module parses, the manifest is whole, the service worker never caches design data, the engine serves the shell
and the pairing page without a token and with the right headers, and the page's own client carries the token. The touch
pass itself is a person's checklist on the iPad (09-testing.md §3)."""
import json
import re
import shutil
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

from form import server  # noqa: E402
from test_studio import make_studio  # noqa: E402

WEB = ROOT / "form" / "web"


class Shell(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import os
        os.environ["FORM_ACCESS_LOG"] = "0"
        cls.tmp = tempfile.TemporaryDirectory()
        cls.st = make_studio(Path(cls.tmp.name) / "data")
        cls.remote = server.Remote(token="t" * 43, public_url="https://formstudio.local:8443")
        cls.srv = server.EngineServer(("127.0.0.1", 0), server.make_handler(cls.st, cls.remote))
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()
        try:
            cls.st.kernel.shutdown()
        except Exception:  # noqa: BLE001
            pass
        cls.tmp.cleanup()

    @staticmethod
    def get(path, headers=None):
        conn = HTTPConnection(*Shell.srv.server_address, timeout=20)
        conn.request("GET", path, headers={"Host": "formstudio.local:8443"} | (headers or {}))
        r = conn.getresponse()
        body = r.read()
        conn.close()
        return r.status, {k.lower(): v for k, v in r.getheaders()}, body

    def test_every_module_parses_with_node(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("node is not installed here; Xcode Cloud and the Pi have it")
        for f in sorted(WEB.glob("*.js")) + sorted((WEB / "vendor").glob("*.js")):
            with self.subTest(file=f.name):
                r = subprocess.run([node, "--check", str(f)], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_the_manifest_is_whole(self):
        m = json.loads((WEB / "manifest.webmanifest").read_text(encoding="utf-8"))
        self.assertEqual(m["start_url"], "/")
        self.assertEqual(m["display"], "standalone")
        for icon in m["icons"]:
            self.assertTrue((WEB / icon["src"]).is_file(), icon["src"])
        self.assertIn('rel="manifest"', (WEB / "index.html").read_text(encoding="utf-8"))
        self.assertIn("apple-mobile-web-app-capable", (WEB / "index.html").read_text(encoding="utf-8"))

    def test_the_service_worker_never_caches_design_data(self):
        src = (WEB / "sw.js").read_text(encoding="utf-8")
        self.assertRegex(src, r"\(\?:api\|file\|healthz\|pair\)|api\|file\|healthq?z?\|pair|/\\\(api\|file\|healthz\|pair\\\)/",
                         "the worker must send /api, /file, /healthz and /pair to the network")
        self.assertIn("Set-Cookie", src, "a response that sets a cookie is never stored")
        self.assertNotRegex(src, r"cache\.(put|addAll)\([^)]*(api|file)", "nothing under /api or /file is put in a cache")

    def test_the_client_carries_the_token_and_routes_a_401_to_pairing(self):
        core = (WEB / "core.js").read_text(encoding="utf-8")
        self.assertIn("form.token", core)
        self.assertIn("Authorization", core)
        self.assertIn("/pair", core)
        self.assertIn("export function upload", core, "uploads go by XMLHttpRequest for their progress")

    def test_the_shell_is_served_without_a_token_and_with_the_right_headers(self):
        status, headers, body = self.get("/")
        self.assertEqual(status, 200)
        self.assertIn(b"id=\"viewport\"", body)
        self.assertEqual(headers.get("x-frame-options"), "DENY")
        status, headers, body = self.get("/pair")
        self.assertEqual(status, 200)
        self.assertIn(b"pair.js", body)
        status, headers, body = self.get("/manifest.webmanifest")
        self.assertEqual(status, 200)
        self.assertTrue(headers.get("content-type", "").startswith("application/manifest+json"))
        self.assertEqual(headers.get("cache-control"), "no-cache")
        status, headers, body = self.get("/sw.js")
        self.assertEqual(status, 200)
        self.assertTrue(headers.get("content-type", "").startswith("text/javascript"))
        self.assertEqual(headers.get("cache-control"), "no-cache", "the worker is revalidated on every launch")
        status, headers, body = self.get("/icons/icon-192.png")
        self.assertEqual(status, 200)
        self.assertTrue(headers.get("content-type", "").startswith("image/png"))
        status, _, _ = self.get("/core.js")
        self.assertEqual(status, 200)

    def test_the_api_still_needs_the_token(self):
        status, _, body = self.get("/api/studio")
        self.assertEqual(status, 401)
        status, _, _ = self.get("/healthz")
        self.assertEqual(status, 200)


if __name__ == "__main__":
    unittest.main()
