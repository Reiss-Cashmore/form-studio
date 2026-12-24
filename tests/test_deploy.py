"""Tests for packaging/pi/deploy.sh and form/deploy.py."""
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
DEPLOY_SH = ROOT / "packaging" / "pi" / "deploy.sh"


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


def _write_exe(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class TestDeploy(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="form-deploy-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

        self.origin = self.tmp / "origin.git"
        self.serving = self.tmp / "serving"
        self.data = self.tmp / "data"
        self.bin_dir = self.tmp / "bin"
        self.data.mkdir()
        self.bin_dir.mkdir()

        # Bare origin repo with pi-shell-spike
        subprocess.run(["git", "init", "--bare", "-b", "pi-shell-spike", str(self.origin)],
                       check=True, capture_output=True)
        subprocess.run(["git", "clone", str(self.origin), str(self.serving)],
                       check=True, capture_output=True)
        _git(self.serving, "checkout", "-b", "pi-shell-spike") if _git(self.serving, "branch", "--show-current") != "pi-shell-spike" else None

        # Commit 1: pre-capabilities
        (self.serving / "README.md").write_text("v1\n", encoding="utf-8")
        _git(self.serving, "add", "README.md")
        _git(self.serving, "commit", "-m", "initial")
        self.commit1 = _git(self.serving, "rev-parse", "HEAD")

        # Commit 2: with form/capabilities.py and form/__init__.py
        (self.serving / "form").mkdir()
        (self.serving / "form" / "__init__.py").write_text(
            '__version__ = "1.2.1"\ndef shown_version(): return __version__\n',
            encoding="utf-8",
        )
        (self.serving / "form" / "capabilities.py").write_text(
            'MIGRATION_FILE = ".form-migrations.json"\n',
            encoding="utf-8",
        )
        _git(self.serving, "add", "form/__init__.py", "form/capabilities.py")
        _git(self.serving, "commit", "-m", "add capabilities")
        self.commit2 = _git(self.serving, "rev-parse", "HEAD")
        _git(self.serving, "push", "-u", "origin", "pi-shell-spike")

        self.token = "super-secret-test-token-987654"
        (self.data / "http_api_token").write_text(self.token + "\n", encoding="utf-8")

        self.log_file = self.tmp / "calls.log"
        self._install_fakes(healthz_behavior="always_200")

    def _install_fakes(self, *, healthz_behavior: str, journal_lines: list[str] | None = None) -> None:
        _write_exe(
            self.bin_dir / "systemctl",
            f"""#!/bin/sh
echo "systemctl $*" >> "{self.log_file}"
if [ "$1" = "--user" ] && [ "$2" = "is-active" ]; then
  echo "active"
  exit 0
fi
exit 0
""",
        )

        count_file = self.tmp / "curl_count"
        if count_file.exists():
            count_file.unlink()
        _write_exe(
            self.bin_dir / "curl",
            f"""#!/bin/sh
echo "curl $*" >> "{self.log_file}"
out_file="/dev/null"
write_fmt=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out_file="$2"; shift 2 ;;
    -w) write_fmt="$2"; shift 2 ;;
    -H) echo "header $2" >> "{self.log_file}"; shift 2 ;;
    -s) shift ;;
    *) shift ;;
  esac
done
n=0
if [ -f "{count_file}" ]; then n=$(cat "{count_file}"); fi
n=$((n + 1))
echo "$n" > "{count_file}"
behavior="{healthz_behavior}"
code="200"
if [ "$behavior" = "always_503" ]; then
  code="503"
elif [ "$behavior" = "second_200" ] && [ "$n" -lt 2 ]; then
  code="503"
fi
if [ "$code" = "200" ]; then
  printf '{{"ok": true, "version": "1.2.1", "remote": true}}' > "$out_file"
fi
if [ "$write_fmt" = "%{{http_code}}" ]; then
  printf '%s' "$code"
fi
exit 0
""",
        )

        j_text = "\n".join(journal_lines or ["line 1", "line 2"])
        j_file = self.tmp / "journal.txt"
        j_file.write_text(j_text + "\n", encoding="utf-8")
        _write_exe(
            self.bin_dir / "journalctl",
            f"""#!/bin/sh
tail -n 40 "{j_file}"
""",
        )

    def _env(self) -> dict[str, str]:
        return {
            **os.environ,
            "PATH": f"{self.bin_dir}:{os.environ['PATH']}",
            "FORM_SERVING_DIR": str(self.serving),
            "FORM_DATA": str(self.data),
            "FORM_PYTHON": sys.executable,
            "FORM_SMOKE_TIMEOUT": "2",
            "FORM_SMOKE_INTERVAL": "1",
        }

    def _run(self, args: list[str], *, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["sh", str(DEPLOY_SH), *args],
            cwd=str(cwd or self.serving),
            env=self._env(),
            capture_output=True,
            text=True,
        )

    def test_sh_syntax(self) -> None:
        res = subprocess.run(["sh", "-n", str(DEPLOY_SH)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_deploy_imports_without_occt(self) -> None:
        res = subprocess.run(
            [
                sys.executable,
                "-c",
                "import sys, form.deploy; assert 'OCP' not in sys.modules and 'build123d' not in sys.modules",
            ],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_not_from_serving_checkout_refused(self) -> None:
        other = self.tmp / "other-worktree"
        other.mkdir()
        res = self._run(["deploy", "origin/pi-shell-spike"], cwd=other)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("serving checkout", res.stderr)

    def test_dirty_or_wrong_branch_refused(self) -> None:
        (self.serving / "dirty.txt").write_text("x", encoding="utf-8")
        res_dirty = self._run(["deploy", "origin/pi-shell-spike"])
        self.assertNotEqual(res_dirty.returncode, 0)
        self.assertIn("dirty", res_dirty.stderr)
        (self.serving / "dirty.txt").unlink()

        _git(self.serving, "checkout", "-b", "other-branch")
        res_branch = self._run(["deploy", "origin/pi-shell-spike"])
        self.assertNotEqual(res_branch.returncode, 0)
        self.assertIn("pi-shell-spike", res_branch.stderr)

    def _push_remote_commit(self, text: str, message: str) -> str:
        pusher = self.tmp / "pusher"
        if not pusher.exists():
            subprocess.run(["git", "clone", str(self.origin), str(pusher)], check=True, capture_output=True)
        (pusher / "README.md").write_text(text, encoding="utf-8")
        _git(pusher, "add", "README.md")
        _git(pusher, "commit", "-m", message)
        _git(pusher, "push", "origin", "pi-shell-spike")
        return _git(pusher, "rev-parse", "HEAD")

    def test_targeted_fetch_ignores_broken_unrelated_local_ref(self) -> None:
        new_sha = self._push_remote_commit("v3\n", "v3")
        broken = self.serving / ".git" / "refs" / "heads" / "ghostex" / "bc4653b3"
        broken.parent.mkdir(parents=True, exist_ok=True)
        broken.write_text("deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n", encoding="utf-8")

        res = self._run(["deploy", "origin/pi-shell-spike"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), new_sha)
        self.assertIn("deploy.sh: remote ref", res.stdout)
        self.assertIn("deployed origin/pi-shell-spike", res.stdout)

    def test_local_deploy_does_not_fetch_origin(self) -> None:
        (self.serving / "README.md").write_text("local-only\n", encoding="utf-8")
        _git(self.serving, "add", "README.md")
        _git(self.serving, "commit", "-m", "local-only commit")
        local_sha = _git(self.serving, "rev-parse", "HEAD")
        _git(self.serving, "remote", "set-url", "origin", str(self.tmp / "missing.git"))

        res = self._run(["deploy", "--local", "pi-shell-spike"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), local_sha)
        self.assertIn("deploy.sh: deploying local ref pi-shell-spike", res.stdout)
        self.assertIn("origin not contacted", res.stdout)
        self.assertIn("deployed pi-shell-spike", res.stdout)
        calls = self.log_file.read_text(encoding="utf-8")
        self.assertIn("systemctl --user restart form-studio", calls)

    def test_local_commit_ahead_of_origin_falls_back_and_reports(self) -> None:
        remote_sha = _git(self.serving, "rev-parse", "origin/pi-shell-spike")
        (self.serving / "README.md").write_text("ahead-local\n", encoding="utf-8")
        _git(self.serving, "add", "README.md")
        _git(self.serving, "commit", "-m", "ahead local")
        local_sha = _git(self.serving, "rev-parse", "HEAD")

        res = self._run(["deploy", "pi-shell-spike"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), local_sha)
        self.assertIn("local pi-shell-spike is ahead of remote origin/pi-shell-spike", res.stdout)
        self.assertIn("deploying local-only commit(s)", res.stdout)
        self.assertNotEqual(local_sha, remote_sha)
        self.assertEqual(_git(self.serving, "rev-parse", "origin/pi-shell-spike"), remote_sha)
        self.assertIn("deploy.sh: local ref pi-shell-spike", res.stdout)

    def test_explicit_remote_ref_refuses_local_ahead(self) -> None:
        remote_sha = _git(self.serving, "rev-parse", "origin/pi-shell-spike")
        (self.serving / "README.md").write_text("ahead-local\n", encoding="utf-8")
        _git(self.serving, "add", "README.md")
        _git(self.serving, "commit", "-m", "ahead local")
        local_sha = _git(self.serving, "rev-parse", "HEAD")

        res = self._run(["deploy", "origin/pi-shell-spike"])
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("ahead", res.stderr)
        self.assertIn("--rollback", res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), local_sha)
        self.assertEqual(_git(self.serving, "rev-parse", "origin/pi-shell-spike"), remote_sha)

    def test_diverged_local_and_remote_refused(self) -> None:
        remote_sha = self._push_remote_commit("remote diverge\n", "remote diverge")
        (self.serving / "README.md").write_text("local diverge\n", encoding="utf-8")
        _git(self.serving, "add", "README.md")
        _git(self.serving, "commit", "-m", "local diverge")
        local_sha = _git(self.serving, "rev-parse", "HEAD")

        res = self._run(["deploy", "pi-shell-spike"])
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("have diverged", res.stderr)
        self.assertIn("--rollback", res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), local_sha)
        self.assertEqual(_git(self.serving, "rev-parse", "origin/pi-shell-spike"), remote_sha)

    def test_tag_deploy_detaches_at_tag(self) -> None:
        tag_sha = self._push_remote_commit("tagged\n", "tagged")
        pusher = self.tmp / "pusher"
        _git(pusher, "tag", "v-test")
        _git(pusher, "push", "origin", "v-test")

        res = self._run(["deploy", "v-test"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), tag_sha)
        self.assertEqual(_git(self.serving, "rev-parse", "--abbrev-ref", "HEAD"), "HEAD")
        self.assertEqual(_git(self.serving, "rev-parse", "refs/tags/v-test"), tag_sha)

    def test_smoke_success_and_bearer_never_printed(self) -> None:
        # Push a new commit to origin from a separate clone
        pusher = self.tmp / "pusher"
        subprocess.run(["git", "clone", str(self.origin), str(pusher)], check=True, capture_output=True)
        (pusher / "README.md").write_text("v3\n", encoding="utf-8")
        _git(pusher, "add", "README.md")
        _git(pusher, "commit", "-m", "v3")
        new_sha = _git(pusher, "rev-parse", "HEAD")
        _git(pusher, "push", "origin", "pi-shell-spike")

        self._install_fakes(healthz_behavior="second_200")
        res = self._run(["deploy", "origin/pi-shell-spike"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), new_sha)
        self.assertIn("smoke: /healthz returned 200", res.stdout)

        # Token must be sent in Authorization header, never printed in output
        calls = self.log_file.read_text(encoding="utf-8")
        self.assertIn("systemctl --user restart form-studio", calls)
        self.assertIn(f"header Authorization: Bearer {self.token}", calls)
        self.assertNotIn(self.token, res.stdout)
        self.assertNotIn(self.token, res.stderr)

    def test_smoke_timeout_prints_redacted_journal(self) -> None:
        lines = [f"journal line {i}" for i in range(1, 46)]
        lines[40] = f"leaked Authorization: Bearer {self.token} and https://pi/pair#token={self.token}"
        self._install_fakes(healthz_behavior="always_503", journal_lines=lines)

        res = self._run(["deploy", "origin/pi-shell-spike"])
        self.assertNotEqual(res.returncode, 0)
        self.assertNotIn(self.token, res.stdout)
        self.assertNotIn(self.token, res.stderr)
        self.assertIn("[REDACTED]", res.stderr)
        self.assertIn("journal line 45", res.stderr)
        # Only last 40 lines (lines 6..45): line 1 should not be present
        self.assertNotIn("journal line 1\n", res.stderr)

    def test_rollback_refusal_and_force(self) -> None:
        (self.data / ".form-migrations.json").write_text(
            json.dumps({
                "capabilities": {
                    "ts": 1700000000.0,
                    "migrated": True,
                    "why": "the design box is made for printing",
                }
            }),
            encoding="utf-8",
        )
        res = self._run(["--rollback", self.commit1])
        self.assertEqual(res.returncode, 2)
        self.assertIn("capabilities", res.stderr)
        self.assertIn("the design box is made for printing", res.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), self.commit2)

        res_force = self._run(["--rollback", self.commit1, "--force"])
        self.assertEqual(res_force.returncode, 0, res_force.stdout + res_force.stderr)
        self.assertEqual(_git(self.serving, "rev-parse", "HEAD"), self.commit1)
        self.assertNotIn(self.token, res_force.stdout)
        self.assertNotIn(self.token, res_force.stderr)

    def test_status_keys_json_and_text(self) -> None:
        res_json = self._run(["--status", "--json"], cwd=self.tmp)
        self.assertEqual(res_json.returncode, 0, res_json.stderr)
        data = json.loads(res_json.stdout)
        for key in ("checkout", "ref", "sha", "unit", "healthz", "version"):
            self.assertIn(key, data)
        self.assertEqual(data["unit"], "active")
        self.assertTrue(data["healthz"]["ok"])
        self.assertEqual(data["version"], "1.2.1")
        self.assertNotIn(self.token, res_json.stdout)

        res_text = self._run(["--status"], cwd=self.tmp)
        self.assertEqual(res_text.returncode, 0, res_text.stderr)
        for label in ("sha:", "unit:", "healthz:", "version:"):
            self.assertIn(label, res_text.stdout)
        self.assertNotIn(self.token, res_text.stdout)

    def test_check_env_reports_missing_lock_and_ports(self) -> None:
        from form import deploy as deploy_helper

        repo = self.tmp / "env-repo"
        (repo / ".fast" / "ports" / "form.collide.inside").mkdir(parents=True)
        (repo / ".fast" / "ports" / "form.collide.inside" / "Cargo.toml").write_text(
            '[package]\nname = "collide"\n[lib]\nname = "collide_rs"\n',
            encoding="utf-8",
        )
        (repo / "requirements.lock").write_text("nonexistent-pkg-xyz==9.9.9\n", encoding="utf-8")
        out = deploy_helper.check_env(repo)
        self.assertTrue(out["needs_setup"])
        self.assertTrue(any("nonexistent-pkg-xyz" in msg for msg in out["requirements"]))
        self.assertTrue(any("form.collide.inside" in msg for msg in out["ports"]))


if __name__ == "__main__":
    unittest.main()
