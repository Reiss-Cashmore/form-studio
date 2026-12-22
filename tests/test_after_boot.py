"""Tests for packaging/pi/after-boot.sh (the after-power-cycle check and bring-up)."""
from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
AFTER_BOOT = ROOT / "packaging" / "pi" / "after-boot.sh"
REAL_PYTHON = shutil.which("python3") or sys.executable


def _write_exe(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def _git(cwd: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    res = subprocess.run(
        ["git", "-C", str(cwd), *args],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


class TestAfterBoot(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="form-after-boot-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

        self.bin_dir = self.tmp / "bin"
        self.state = self.tmp / "state"
        self.data = self.tmp / "FORM"
        self.serving = self.tmp / "serving"
        self.log_file = self.tmp / "calls.log"
        self.token_file = self.tmp / "http_api_token"
        self.ca_file = self.tmp / "ca.cer"
        self.caddyfile = self.tmp / "Caddyfile"
        self.bin_dir.mkdir()
        self.state.mkdir()
        self.data.mkdir()
        self.token = "super-secret-after-boot-token-xyz"

        self.token_file.write_text(self.token + "\n", encoding="utf-8")
        self.token_file.chmod(0o600)
        self.ca_file.write_text("not really a certificate", encoding="utf-8")
        self.caddyfile.write_text(
            "{\n"
            "\tservers {\n"
            "\t\tprotocols h1 h2\n"
            "\t}\n"
            "}\n"
            "import Caddyfile.d/*.caddy\n",
            encoding="utf-8",
        )

        self._set_state("caddy", "active")
        self._set_state("avahi-daemon", "active")
        self._set_state("form-studio-active", "active")
        self._set_state("form-studio-enabled", "enabled")
        self._set_state("gxserver", "running")
        self._set_state("ghostex-app", "running")
        self._set_state("mdns-ok", "yes")

        self.serving.mkdir()
        _git(self.serving, "init", "-b", "pi-shell-spike")
        (self.serving / "README.md").write_text("serving\n", encoding="utf-8")
        _git(self.serving, "add", "README.md")
        _git(self.serving, "commit", "-m", "initial")

        self._install_fakes()

    def _set_state(self, name: str, value: str) -> None:
        (self.state / name).write_text(value + "\n", encoding="utf-8")

    def _state(self, name: str) -> str:
        return (self.state / name).read_text(encoding="utf-8").strip()

    def _install_fakes(self) -> None:
        _write_exe(
            self.bin_dir / "systemctl",
            f"""#!/bin/sh
echo "systemctl $*" >> "{self.log_file}"
case "$*" in
  "is-active caddy") s=$(cat "{self.state}/caddy"); echo "$s"; [ "$s" = active ] && exit 0 || exit 3 ;;
  "is-active avahi-daemon") s=$(cat "{self.state}/avahi-daemon"); echo "$s"; [ "$s" = active ] && exit 0 || exit 3 ;;
  "--user is-active "*) s=$(cat "{self.state}/form-studio-active"); echo "$s"; [ "$s" = active ] && exit 0 || exit 3 ;;
  "--user is-enabled "*) s=$(cat "{self.state}/form-studio-enabled"); echo "$s"; [ "$s" = enabled ] && exit 0 || exit 1 ;;
  "--user enable "*) echo enabled > "{self.state}/form-studio-enabled"; exit 0 ;;
  "--user start "*) echo active > "{self.state}/form-studio-active"; touch "{self.state}/form-started"; exit 0 ;;
  *) echo "fake systemctl: unsupported $*" >&2; exit 1 ;;
esac
""",
        )

        _write_exe(
            self.bin_dir / "curl",
            f"""#!/bin/sh
echo "curl $*" >> "{self.log_file}"
out=""
fmt=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) fmt="$2"; shift 2 ;;
    -H) shift 2 ;;
    -s|-sk|-k) shift ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  https://formstudio.local:8443/*)
    if [ -f "{self.state}/tls-down" ]; then code=000; else code=200; fi ;;
  *)
    if [ -f "{self.state}/healthz-down" ]; then code=503; else code=200; fi ;;
esac
if [ -n "$out" ] && [ "$out" != /dev/null ] && [ "$code" = 200 ]; then
  printf '{{"ok": true, "version": "1.2.1", "remote": true}}' > "$out"
fi
if [ "$fmt" = "%{{http_code}}" ]; then printf '%s' "$code"; fi
exit 0
""",
        )

        _write_exe(
            self.bin_dir / "pgrep",
            f"""#!/bin/sh
echo "pgrep $*" >> "{self.log_file}"
case "$2" in
  gxserver) [ -f "{self.state}/gxserver" ] && {{ echo 101; exit 0; }} ;;
  Ghostex) [ -f "{self.state}/ghostex-app" ] && {{ echo 102; exit 0; }} ;;
esac
exit 1
""",
        )

        _write_exe(
            self.bin_dir / "python3",
            f"""#!/bin/sh
case "$*" in
  *gethostbyname*)
    if [ -f "{self.state}/mdns-ok" ]; then printf '%s\\n' "192.168.105.125"; exit 0; fi
    exit 1 ;;
esac
exec "{REAL_PYTHON}" "$@"
""",
        )

        _write_exe(
            self.bin_dir / "caddy",
            f"""#!/bin/sh
echo "caddy $*" >> "{self.log_file}"
if [ -f "{self.state}/caddy-permission" ]; then
  echo "open {self.caddyfile}: permission denied" >&2
  exit 1
fi
if [ -f "{self.state}/caddy-invalid" ]; then
  echo "Error: adapting config: invalid" >&2
  exit 1
fi
echo "Valid configuration"
exit 0
""",
        )

        _write_exe(
            self.bin_dir / "sudo",
            f"""#!/bin/sh
echo "sudo $*" >> "{self.log_file}"
case "$*" in
  "systemctl start caddy avahi-daemon")
    echo active > "{self.state}/caddy"
    echo active > "{self.state}/avahi-daemon"
    exit 0 ;;
esac
exit 1
""",
        )

    def _env(self, **overrides: str) -> dict[str, str]:
        env = {
            **os.environ,
            "PATH": f"{self.bin_dir}:{os.environ['PATH']}",
            "FORM_SERVING_DIR": str(self.serving),
            "FORM_DATA": str(self.data),
            "FORM_TOKEN_FILE": str(self.token_file),
            "FORM_CA_CER": str(self.ca_file),
            "FORM_CADDYFILE": str(self.caddyfile),
            "FORM_HEALTHZ_URL": "http://127.0.0.1:4173/healthz",
            "FORM_TLS_HEALTHZ_URL": "https://formstudio.local:8443/healthz",
            "FORM_PYTHON": REAL_PYTHON,
            "FORM_HEALTHZ_TIMEOUT": "2",
            "FORM_HEALTHZ_INTERVAL": "1",
            "FAKE_LOG_UNUSED": "",
            "FAKE_STATE": str(self.state),
        }
        env.pop("FAKE_LOG_UNUSED")
        env.update(overrides)
        return env

    def _run(self, args: list[str], **overrides: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["sh", str(AFTER_BOOT), *args],
            env=self._env(**overrides),
            capture_output=True,
            text=True,
        )

    def _calls(self) -> str:
        return self.log_file.read_text(encoding="utf-8") if self.log_file.exists() else ""

    def test_sh_syntax(self) -> None:
        res = subprocess.run(["sh", "-n", str(AFTER_BOOT)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_all_green_text(self) -> None:
        res = self._run(["--check"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        for name in (
            "caddy",
            "avahi-daemon",
            "form-studio",
            "deploy",
            "tls-healthz",
            "ca-root",
            "token-mode",
            "mdns",
            "caddy-config",
            "serving-git",
            "ghostex",
            "disk-space",
        ):
            self.assertRegex(res.stdout, rf"(?m)^{name}: ok \(")
        self.assertNotIn("FAIL", res.stdout)
        self.assertIn("sha ", res.stdout)
        self.assertIn("token-mode: ok (0600)", res.stdout)
        self.assertNotIn(self.token, res.stdout)
        self.assertNotIn(self.token, res.stderr)

    def test_all_green_json(self) -> None:
        res = self._run(["--json"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        self.assertIs(data["overall"], True)
        self.assertIsInstance(data["checks"], dict)
        for key in (
            "caddy",
            "avahi-daemon",
            "form-studio",
            "deploy",
            "tls-healthz",
            "ca-root",
            "token-mode",
            "mdns",
            "caddy-config",
            "serving-git",
            "ghostex",
            "disk-space",
        ):
            self.assertIn(key, data["checks"])
            check = data["checks"][key]
            self.assertIs(check["ok"], True, key)
            self.assertEqual(check["status"], "ok", key)
            self.assertIsInstance(check["detail"], str, key)
        self.assertEqual(data["actions"], [])
        self.assertNotIn(self.token, res.stdout)

    def test_failures_exit_1_and_failing_lines_last(self) -> None:
        self._set_state("caddy", "inactive")
        self.token_file.chmod(0o644)
        self.ca_file.unlink()
        (self.state / "gxserver").unlink()

        res = self._run(["--check"])
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        lines = [line for line in res.stdout.splitlines() if line.strip()]
        first_fail = next(i for i, line in enumerate(lines) if ": FAIL (" in line)
        self.assertTrue(all(": FAIL (" not in line for line in lines[:first_fail]))
        self.assertTrue(all(": FAIL (" in line for line in lines[first_fail:]))
        self.assertIn("caddy: FAIL (inactive)", res.stdout)
        self.assertIn("token-mode: FAIL (mode 644; expected 0600)", res.stdout)
        self.assertIn(f"ca-root: FAIL (missing ({self.ca_file}))", res.stdout)
        self.assertIn("ghostex: FAIL (not running: gxserver (open Ghostex on the desktop))", res.stdout)
        self.assertNotIn(self.token, res.stdout)
        self.assertNotIn(self.token, res.stderr)

    def test_token_mode_failure_never_prints_token(self) -> None:
        self.token_file.chmod(0o644)
        res = self._run(["--check", "--json"])
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        self.assertIs(data["overall"], False)
        self.assertIs(data["checks"]["token-mode"]["ok"], False)
        self.assertIn("0600", data["checks"]["token-mode"]["detail"])
        self.assertNotIn(self.token, res.stdout)
        self.assertNotIn(self.token, res.stderr)

    def test_caddy_protocols_and_mdns_failures(self) -> None:
        self.caddyfile.write_text(
            "{\n\tservers {\n\t\tprotocols h1 h2 h3\n\t}\n}\n",
            encoding="utf-8",
        )
        (self.state / "mdns-ok").unlink()
        (self.state / "tls-down").write_text("1\n", encoding="utf-8")
        res = self._run(["--json"])
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        self.assertIs(data["checks"]["caddy-config"]["ok"], False)
        self.assertIn("h1 h2", data["checks"]["caddy-config"]["detail"])
        self.assertIs(data["checks"]["mdns"]["ok"], False)
        self.assertIs(data["checks"]["tls-healthz"]["ok"], False)
        self.assertEqual(data["checks"]["tls-healthz"]["detail"], "000")

    def test_caddy_validate_permission_refused_is_said(self) -> None:
        (self.state / "caddy-permission").write_text("1\n", encoding="utf-8")
        res = self._run(["--json"])
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        check = data["checks"]["caddy-config"]
        self.assertIs(check["ok"], False)
        self.assertIn("refused", check["detail"])
        self.assertIn("sudo", check["detail"])

    def test_serving_checkout_dirty_or_wrong_branch_fails(self) -> None:
        _git(self.serving, "checkout", "-b", "other-branch")
        res = self._run(["--json"])
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        self.assertIs(data["checks"]["serving-git"]["ok"], False)
        self.assertIn("other-branch", data["checks"]["serving-git"]["detail"])

        _git(self.serving, "checkout", "pi-shell-spike")
        (self.serving / "dirty.txt").write_text("dirty\n", encoding="utf-8")
        res = self._run(["--json"])
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        self.assertIs(data["checks"]["serving-git"]["ok"], False)
        self.assertIn("dirty", data["checks"]["serving-git"]["detail"])

    def test_up_without_sudo_enables_starts_and_prints_sudo_command(self) -> None:
        self._set_state("form-studio-active", "inactive")
        self._set_state("form-studio-enabled", "disabled")
        self._set_state("caddy", "inactive")
        self._set_state("avahi-daemon", "active")

        res = self._run(["--up"])
        # caddy is still down because --sudo was not given, so the final check fails.
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("up: systemctl --user enable form-studio: ok", res.stdout)
        self.assertIn("up: systemctl --user start form-studio: ok", res.stdout)
        self.assertIn("up: healthz: 200 within 2s", res.stdout)
        self.assertIn("up: skipped (needs sudo): sudo systemctl start caddy avahi-daemon", res.stdout)
        self.assertIn("open Ghostex on the desktop", res.stdout)
        self.assertIn("caddy: FAIL (inactive)", res.stdout)

        calls = self._calls()
        self.assertIn("systemctl --user enable form-studio", calls)
        self.assertIn("systemctl --user start form-studio", calls)
        self.assertNotIn("sudo systemctl start", calls)
        self.assertIn(f"Authorization: Bearer {self.token}", calls)
        self.assertEqual(self._state("form-studio-enabled"), "enabled")
        self.assertEqual(self._state("form-studio-active"), "active")
        self.assertNotIn(self.token, res.stdout)
        self.assertNotIn(self.token, res.stderr)

    def test_up_with_sudo_starts_system_services_and_passes(self) -> None:
        self._set_state("caddy", "inactive")
        self._set_state("avahi-daemon", "inactive")
        self._set_state("gxserver", "running")
        self._set_state("ghostex-app", "running")

        res = self._run(["--up", "--sudo"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("up: sudo systemctl start caddy avahi-daemon: ok", res.stdout)
        self.assertIn("caddy: ok (active)", res.stdout)
        self.assertIn("avahi-daemon: ok (active)", res.stdout)
        self.assertIn("open Ghostex on the desktop", res.stdout)
        self.assertIn("sudo systemctl start caddy avahi-daemon", self._calls())
        self.assertNotIn(self.token, res.stdout)
        self.assertNotIn(self.token, res.stderr)

    def test_up_json_has_actions_and_overall(self) -> None:
        res = self._run(["--up", "--json"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        self.assertIs(data["overall"], True)
        self.assertIn("open Ghostex on the desktop", "\n".join(data["actions"]))
        self.assertNotIn(self.token, res.stdout)

    def test_sudo_without_up_refused(self) -> None:
        res = self._run(["--sudo"])
        self.assertEqual(res.returncode, 2)
        self.assertIn("--sudo", res.stderr)


if __name__ == "__main__":
    unittest.main()
