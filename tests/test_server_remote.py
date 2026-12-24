"""Remote mode of the engine's HTTP server (docs/plans/ipad/02-engine-remote.md).

A Studio in a scratch data folder, two EngineServers on port 0: one made with a Remote, one without (today's behaviour,
which the desktop app always gets). Every request sets its own Host header. Nothing here touches the owner's data.
"""
import json
import sys
import tempfile
import threading
import unittest
from http.client import HTTPConnection
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from form import config, server  # noqa: E402
from test_studio import make_studio  # noqa: E402

TOKEN = "t" * 43                      # what secrets.token_urlsafe(32) is long


class RemoteMode(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import os
        os.environ["FORM_ACCESS_LOG"] = "0"             # the per-request access line stays in the journal, not the test log
        cls.tmp = tempfile.TemporaryDirectory()
        cls.st = make_studio(Path(cls.tmp.name) / "data")
        cls.remote = server.Remote(token=TOKEN, public_url="https://formstudio.local:8443", max_body=4096,
                                   failures_per_minute=3)
        cls.srv = server.EngineServer(("127.0.0.1", 0), server.make_handler(cls.st, cls.remote))
        cls.plain = server.EngineServer(("127.0.0.1", 0), server.make_handler(cls.st))
        for s in (cls.srv, cls.plain):
            threading.Thread(target=s.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        for s in (cls.srv, cls.plain):
            s.shutdown()
            s.server_close()
        try:
            cls.st.kernel.shutdown()
        except Exception:  # noqa: BLE001
            pass
        cls.tmp.cleanup()

    @staticmethod
    def req(srv, method, path, body=None, headers=None, host="127.0.0.1", timeout=60):
        conn = HTTPConnection(*srv.server_address, timeout=timeout)
        h = {"Host": host} | (headers or {})
        data = None
        if body is not None:
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            h["Content-Type"] = "application/octet-stream" if isinstance(body, bytes) else "application/json"
        conn.request(method, path, body=data, headers=h)
        r = conn.getresponse()
        raw = r.read()
        conn.close()
        try:
            parsed = json.loads(raw) if raw else None
        except ValueError:
            parsed = None
        return r.status, {k.lower(): v for k, v in r.getheaders()}, parsed if parsed is not None else raw

    def bearer(self, token=TOKEN):
        return {"Authorization": f"Bearer {token}"}

    # -- today's behaviour, unchanged --------------------------------------------------------------------
    def test_without_remote_loopback_answers_and_other_hosts_do_not(self):
        status, _, body = self.req(self.plain, "GET", "/api/studio")
        self.assertEqual(status, 200, body)
        status, _, body = self.req(self.plain, "GET", "/api/studio", host="192.168.1.10")
        self.assertEqual(status, 403)
        self.assertIn("loopback", body["error"]["message"])

    def test_without_remote_other_websites_are_refused(self):
        status, _, body = self.req(self.plain, "GET", "/api/studio", headers={"Origin": "https://evil.example"})
        self.assertEqual(status, 403)
        self.assertEqual(body["error"]["message"], "Form Studio does not answer other websites.")

    # -- the token -----------------------------------------------------------------------------------------
    def test_api_needs_the_token(self):
        status, headers, body = self.req(self.srv, "GET", "/api/studio")
        self.assertEqual(status, 401)
        self.assertEqual(body["error"]["code"], "unauthorized")
        self.assertIn("Bearer", headers.get("www-authenticate", ""))

    def test_the_bearer_token_and_the_cookie_both_pass(self):
        status, _, body = self.req(self.srv, "GET", "/api/studio", headers=self.bearer())
        self.assertEqual(status, 200, body)
        status, _, body = self.req(self.srv, "GET", "/api/studio", headers={"Cookie": f"form_session={TOKEN}"})
        self.assertEqual(status, 200, body)

    def test_wrong_tokens_are_counted_and_then_throttled(self):
        # the counter is per peer (the TLS edge's X-Forwarded-For names it): this peer's failures are its own
        peer = {"X-Forwarded-For": "10.9.9.9"}
        for _ in range(3):
            status, _, body = self.req(self.srv, "GET", "/api/studio", headers=self.bearer("x" * 43) | peer)
            self.assertEqual(status, 401)
        status, _, body = self.req(self.srv, "GET", "/api/studio", headers=self.bearer() | peer)
        self.assertEqual(status, 429, "the fourth request from a peer with three failures is refused before the token is checked")
        self.assertEqual(body["error"]["code"], "too_many_failures")
        # another address is not affected
        status, _, _ = self.req(self.srv, "GET", "/api/studio", headers=self.bearer() | {"X-Forwarded-For": "10.0.0.9"})
        self.assertEqual(status, 200)

    # -- Host and Origin in remote mode ------------------------------------------------------------------
    def test_the_public_origin_is_answered(self):
        status, _, body = self.req(self.srv, "GET", "/api/studio", headers=self.bearer() | {"Origin": "https://formstudio.local:8443"},
                                   host="formstudio.local:8443")
        self.assertEqual(status, 200, body)

    def test_other_hosts_and_origins_are_refused(self):
        status, _, body = self.req(self.srv, "GET", "/api/studio", headers=self.bearer(), host="pi.hole")
        self.assertEqual(status, 403)
        self.assertEqual(body["error"]["code"], "bad_host")
        status, _, body = self.req(self.srv, "GET", "/api/studio", headers=self.bearer() | {"Origin": "https://evil.example"},
                                   host="formstudio.local:8443")
        self.assertEqual(status, 403)
        self.assertEqual(body["error"]["code"], "bad_origin")

    def test_host_name_reads_ports_and_brackets(self):
        self.assertEqual(server._host_name("[::1]:4173"), "::1")
        self.assertEqual(server._host_name("formstudio.local:8443"), "formstudio.local")
        self.assertEqual(server._host_name("127.0.0.1"), "127.0.0.1")

    # -- what needs no token, and what is never allowed ----------------------------------------------------
    def test_static_files_and_healthz_need_no_token(self):
        status, headers, body = self.req(self.srv, "GET", "/", host="formstudio.local:8443")
        self.assertEqual(status, 200)
        self.assertIn(b"FORM", body)
        self.assertEqual(headers.get("x-frame-options"), "DENY")
        self.assertIn("frame-ancestors 'none'", headers.get("content-security-policy", ""))
        status, _, body = self.req(self.srv, "GET", "/healthz")
        self.assertEqual(status, 200)
        self.assertTrue(body["ok"] and body["remote"])
        self.assertIn("version", body)

    def test_an_authenticated_client_may_approve_and_an_unauthenticated_one_may_not(self):
        """D11: a paired, authenticated client may approve with every gate of Studio.approve holding;
        an unauthenticated asker is 401, never the guard's old 403."""
        status, _, body = self.req(self.srv, "POST", "/api/projects/some-design/approve", body={"acknowledged": []},
                                   headers=self.bearer())
        self.assertNotEqual(status, 403, body)
        self.assertEqual(status, 404, body)
        self.assertIn("some-design", body["error"]["message"])
        status, _, body = self.req(self.srv, "POST", "/api/projects/some-design/approve", body={"acknowledged": []},
                                   headers={"X-Forwarded-For": "10.9.9.2"})
        self.assertEqual(status, 401, body)
        self.assertEqual(body["error"]["code"], "unauthorized")

        p = self.st.create("RemoteApprove", "coupon", purpose="model")
        status, _, body = self.req(self.srv, "POST", f"/api/projects/{p['id']}/approve", body={"acknowledged": []},
                                   headers=self.bearer())
        self.assertEqual(status, 409, body)

        job = self.st.run_sync(p["id"])
        self.assertEqual(job["state"], "done", job)
        g = self.st.state(p["id"])["gate"]
        if g["warnings"]:
            status, _, body = self.req(self.srv, "POST", f"/api/projects/{p['id']}/approve",
                                       body={"acknowledged": []}, headers=self.bearer())
            self.assertEqual(status, 409, body)

        ack = [w["id"] for w in g["warnings"]]
        status, _, body = self.req(self.srv, "POST", f"/api/projects/{p['id']}/approve",
                                   body={"acknowledged": ack},
                                   headers={"Cookie": f"form_session={TOKEN}"})
        self.assertEqual(status, 200, body)
        self.assertIn("release", body)

    def test_commit_expect_head_returns_409_when_stale_and_accepts_match_or_omission(self):
        p = self.st.create("CommitExpectHead", "coupon", purpose="model")
        self.st.settings(p, {"auto_run": False})
        base = self.st.load(p["id"])
        head = base["head"]
        wall = base["revisions"][-1]["values"]["wall"]
        path = f"/api/projects/{p['id']}/commit"

        status, _, body = self.req(self.srv, "POST", path, headers=self.bearer(),
                                   body={"values": {"wall": wall + 0.5}, "expect_head": head})
        self.assertEqual(status, 200, body)
        self.assertEqual(body["head"], head + 1)

        # the matching head advanced: reusing it is stale and changes nothing
        status, _, body = self.req(self.srv, "POST", path, headers=self.bearer(),
                                   body={"values": {"wall": wall + 1.0}, "expect_head": head})
        self.assertEqual(status, 409, body)
        self.assertEqual(body["error"]["head"], head + 1)
        self.assertIn("moved on", body["error"]["message"])
        self.assertEqual(self.st.load(p["id"])["head"], head + 1)

        # omitting expect_head stays backwards compatible (form/web and the app's first edit)
        status, _, body = self.req(self.srv, "POST", path, headers=self.bearer(),
                                   body={"values": {"wall": wall + 1.0}})
        self.assertEqual(status, 200, body)
        self.assertEqual(body["head"], head + 2)

        # a non-integer expect_head is a bad request, not a conflict
        status, _, body = self.req(self.srv, "POST", path, headers=self.bearer(),
                                   body={"values": {"wall": wall + 1.5}, "expect_head": "1"})
        self.assertEqual(status, 400, body)
        self.assertIn("expect_head", body["error"]["message"])

    # -- pairing --------------------------------------------------------------------------------------------
    def test_pairing_sets_the_session_cookie(self):
        status, headers, body = self.req(self.srv, "POST", "/api/pair", body={}, headers=self.bearer())
        self.assertEqual(status, 200, body)
        self.assertTrue(body["ok"])
        cookie = headers.get("set-cookie", "")
        self.assertIn(f"form_session={TOKEN}", cookie)
        for part in ("HttpOnly", "SameSite=Strict", "Secure", "Max-Age=31536000"):
            self.assertIn(part, cookie)
        status, headers, _ = self.req(self.srv, "POST", "/api/unpair", body={})
        self.assertEqual(status, 200)
        self.assertIn("Max-Age=0", headers.get("set-cookie", ""))

    def test_pairing_with_a_wrong_token_sets_no_cookie(self):
        status, headers, body = self.req(self.srv, "POST", "/api/pair", body={}, headers=self.bearer("nope"))
        self.assertEqual(status, 401)
        self.assertNotIn("set-cookie", headers)

    # -- probe reports (form/probe.py) ------------------------------------------------------------------------
    def test_a_probe_report_is_kept_listed_and_readable(self):
        report = {"device": "iPad Pro 13-inch (M4)", "app": "1.2.1 (7472)", "custom_note": "kept",
                  "results": [{"id": "tls", "status": "pass", "ms": 120}, {"id": "pen", "status": "skipped"}]}
        status, _, body = self.req(self.srv, "POST", "/api/probe/build-7472", body=report, headers=self.bearer())
        self.assertEqual(status, 201, body)
        self.assertTrue(body["ok"])
        self.assertTrue(body["file"].startswith("probes/build-7472/"))
        status, _, body = self.req(self.srv, "GET", "/api/probe", headers=self.bearer())
        self.assertEqual(status, 200, body)
        row = next(r for r in body["reports"] if r["name"] == "build-7472")
        self.assertEqual(row["summary"], {"pass": 1, "fail": 0, "skipped": 1, "total": 2})
        self.assertEqual(row["device"], "iPad Pro 13-inch (M4)")
        status, _, doc = self.req(self.srv, "GET", f"/api/probe/{row['name']}/{Path(row['file']).name}",
                                  headers=self.bearer())
        self.assertEqual(status, 200, doc)
        self.assertEqual([r["id"] for r in doc["results"]], ["tls", "pen"])
        self.assertEqual(doc["custom_note"], "kept")
        self.assertIn("received_at", doc)
        self.assertTrue(Path(self.tmp.name, "data", row["file"]).is_file(), "on disk under <data>/probes")

    def test_a_probe_report_needs_credentials_and_a_good_shape(self):
        status, _, _ = self.req(self.srv, "POST", "/api/probe/build-1", body={"results": []},
                                headers={"X-Forwarded-For": "10.9.9.1"})
        self.assertEqual(status, 401, "a probe report is an /api route like any other")
        status, _, body = self.req(self.srv, "POST", "/api/probe/build-1", body={"results": []}, headers=self.bearer())
        self.assertEqual(status, 201, body)
        for bad in ("../elsewhere", "a" * 41, "with%20space", "", "-leading"):
            status, _, body = self.req(self.srv, "POST", f"/api/probe/{bad}", body={"results": []}, headers=self.bearer())
            self.assertIn(status, (400, 404), (bad, body))
        status, _, body = self.req(self.srv, "POST", "/api/probe/build-1", body=b"", headers=self.bearer())
        self.assertEqual(status, 400, body)
        conn = HTTPConnection(*self.srv.server_address, timeout=20)
        conn.putrequest("POST", "/api/probe/build-1")
        for k, v in ({"Host": "127.0.0.1", "Content-Length": str((4 << 20) + 1)} | self.bearer()).items():
            conn.putheader(k, v)
        conn.endheaders()
        r = conn.getresponse()
        body = json.loads(r.read())
        conn.close()
        self.assertEqual(r.status, 413, body)
        status, _, body = self.req(self.srv, "GET", "/api/probe?name=../..", headers=self.bearer())
        self.assertEqual(status, 400, body)
        status, _, body = self.req(self.srv, "GET", "/api/probe/build-1/..%2F..%2Fhttp_api_token.json",
                                   headers=self.bearer())
        self.assertEqual(status, 404, body)
        status, _, body = self.req(self.srv, "GET", "/api/probe/build-1/nothing.json", headers=self.bearer())
        self.assertEqual(status, 404, body)

    # -- the body cap ----------------------------------------------------------------------------------------
    def test_bodies_are_capped_in_remote_mode_only(self):
        big = b"x" * 5000
        status, _, body = self.req(self.srv, "POST", "/api/import", body=big, headers=self.bearer())
        self.assertEqual(status, 413)
        self.assertIn("limit", body["error"]["message"])
        status, _, _ = self.req(self.plain, "POST", "/api/import", body=big)
        self.assertNotEqual(status, 413, "loopback keeps the 300 MB cap")

    # -- config ------------------------------------------------------------------------------------------
    def test_the_config_keys_survive_and_build_a_remote(self):
        toml = Path(self.tmp.name) / "studio.toml"
        toml.write_text('[server]\nhost = "0.0.0.0"\nport = 4173\nallow_remote = true\n'
                        'public_url = "https://formstudio.local:8443/"\nmax_body_mb = 16\n', encoding="utf-8")
        user, problem = config.read_file(toml)
        self.assertIsNone(problem)
        cfg = {k: dict(v) for k, v in config.DEFAULTS.items()}
        for section, values in user.items():
            if section in cfg and isinstance(values, dict):
                cfg[section].update(values)
        self.assertTrue(cfg["server"]["allow_remote"])
        self.assertEqual(cfg["server"]["max_body_mb"], 16)
        cfg["data"]["dir"] = str(Path(self.tmp.name) / "data")
        remote = server.remote_from_config(cfg)
        self.assertIsNotNone(remote)
        self.assertEqual(remote.public_url, "https://formstudio.local:8443")
        self.assertEqual(remote.max_body, 16 << 20)
        self.assertTrue((Path(cfg["data"]["dir"]) / "http_api_token").is_file(), "one token per install, beside the data")
        self.assertIsNone(server.remote_from_config({**cfg, "server": {"allow_remote": False}}))

    def test_a_non_loopback_bind_needs_remote_mode(self):
        cfg = {k: dict(v) for k, v in config.DEFAULTS.items()}
        cfg["data"]["dir"] = str(Path(self.tmp.name) / "data")
        cfg["server"]["host"] = "0.0.0.0"
        with self.assertRaises(SystemExit):
            server.serve(cfg)

    def test_keepalive_post_drains_body_before_next_get(self):
        p = self.st.create("KeepAliveRun", "coupon", purpose="model")
        conn = HTTPConnection(*self.srv.server_address, timeout=20)
        try:
            # 1. Authenticated POST /run with "{}" followed immediately by GET /job/<id> on same connection
            conn.request("POST", f"/api/projects/{p['id']}/run", body=b"{}",
                         headers={"Host": "127.0.0.1", "Content-Type": "application/json",
                                  "Content-Length": "2"} | self.bearer())
            r1 = conn.getresponse()
            b1 = json.loads(r1.read())
            self.assertEqual(r1.status, 200, b1)
            jid = b1["job"]
            conn.request("GET", f"/api/projects/{p['id']}/job/{jid}",
                         headers={"Host": "127.0.0.1"} | self.bearer())
            r2 = conn.getresponse()
            b2 = json.loads(r2.read())
            self.assertNotEqual(r2.status, 501, b2)
            self.assertEqual(r2.status, 200, b2)

            # 2. Unauthenticated POST (401) with "{}" followed immediately by GET /healthz on same connection
            conn.request("POST", f"/api/projects/{p['id']}/run", body=b"{}",
                         headers={"Host": "127.0.0.1", "Content-Type": "application/json",
                                  "Content-Length": "2", "X-Forwarded-For": "10.9.9.3"})
            r3 = conn.getresponse()
            r3.read()
            self.assertEqual(r3.status, 401)
            conn.request("GET", "/healthz", headers={"Host": "127.0.0.1"})
            r4 = conn.getresponse()
            b4 = json.loads(r4.read())
            self.assertNotEqual(r4.status, 501, b4)
            self.assertEqual(r4.status, 200, b4)

            # 3. Bad-host POST (403) with "{}" followed immediately by GET /healthz on same connection
            conn.request("POST", f"/api/projects/{p['id']}/run", body=b"{}",
                         headers={"Host": "pi.hole", "Content-Type": "application/json",
                                  "Content-Length": "2"} | self.bearer())
            r5 = conn.getresponse()
            r5.read()
            self.assertEqual(r5.status, 403)
            conn.request("GET", "/healthz", headers={"Host": "127.0.0.1"})
            r6 = conn.getresponse()
            b6 = json.loads(r6.read())
            self.assertNotEqual(r6.status, 501, b6)
            self.assertEqual(r6.status, 200, b6)
        finally:
            conn.close()


if __name__ == "__main__":
    unittest.main()
