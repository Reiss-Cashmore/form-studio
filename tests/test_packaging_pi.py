"""The Pi packaging's policy switches, edge site and example settings (docs/plans/ipad/07-security-privacy.md §8,
packaging/pi/). Files checked where they are written, not only where they are read."""
import os
import re
import shutil
import stat
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PI = ROOT / "packaging" / "pi"
UNIT = PI / "form-studio.service"
SETUP = PI / "setup.sh"
EXAMPLE = PI / "studio.toml.example"
CADDY = PI / "caddy" / "form-studio.caddy"


def _write_exe(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def _block(text: str, address: str) -> str:
    """The site block for `address`, braces matched so nested handles and log blocks stay inside it."""
    lines = text.splitlines()
    start = next((i for i, line in enumerate(lines)
                  if re.match(rf"^\s*{re.escape(address)}\s*\{{", line)), None)
    if start is None:
        raise AssertionError(f"no site block for {address}")
    depth, out = 0, []
    for line in lines[start:]:
        code = line.split("#", 1)[0]
        depth += code.count("{") - code.count("}")
        out.append(line)
        if depth == 0 and len(out) > 1:
            break
    return "\n".join(out)


class ServiceUnit(unittest.TestCase):
    def setUp(self):
        self.text = UNIT.read_text(encoding="utf-8")
        self.lines = [line.strip() for line in self.text.splitlines()]

    def test_unit_sets_each_privacy_switch(self):
        for name in ("FORM_NO_TELEMETRY", "FORM_NO_TUNING", "FORM_NO_METRICS"):
            with self.subTest(name=name):
                self.assertIn(f"Environment={name}=1", self.lines)

    def test_unit_names_config_working_directory_and_interpreter(self):
        self.assertIn("WorkingDirectory=@SRC@", self.lines)
        self.assertIn("Environment=FORM_CONFIG=@HOME@/.config/form-studio/studio.toml", self.lines)
        self.assertIn("ExecStart=@SRC@/.venv/bin/python -m form serve", self.lines)
        filled = self.text.replace("@HOME@", "/home/pi").replace("@SRC@", "/home/pi/form-studio")
        self.assertNotRegex(filled, r"@[A-Z][A-Z0-9_]*@")


class SetupScript(unittest.TestCase):
    def test_setup_script_passes_sh_syntax(self):
        r = subprocess.run(["sh", "-n", str(SETUP)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


class SetupCaddyfile(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="form-setup-caddy-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

        self.bin_dir = self.tmp / "bin"
        self.caddy_dir = self.tmp / "caddy"
        self.ca_dir = self.tmp / "ca"
        self.log_dir = self.tmp / "log"
        self.ca_root = self.tmp / "root.crt"
        self.bin_dir.mkdir()
        self.caddy_dir.mkdir()
        self.ca_root.write_text("dummy-root-crt\n", encoding="utf-8")

        _write_exe(self.bin_dir / "uname", "#!/bin/sh\necho aarch64\n")
        _write_exe(self.bin_dir / "sudo", '#!/bin/sh\nexec "$@"\n')
        _write_exe(self.bin_dir / "chown", "#!/bin/sh\nexit 0\n")
        _write_exe(self.bin_dir / "caddy", "#!/bin/sh\nexit 0\n")
        _write_exe(
            self.bin_dir / "openssl",
            f'#!/bin/sh\ncp "{self.ca_root}" "{self.ca_dir / "ca.cer"}"\n',
        )
        _write_exe(self.bin_dir / "systemctl", "#!/bin/sh\nexit 0\n")

        self.caddy_main = self.caddy_dir / "Caddyfile"
        self.env = {
            **os.environ,
            "PATH": f"{self.bin_dir}:{os.environ.get('PATH', '')}",
            "FORM_CADDY_DIR": str(self.caddy_dir),
            "FORM_CA_DIR": str(self.ca_dir),
            "FORM_CA_ROOT": str(self.ca_root),
            "FORM_CADDY_LOG_DIR": str(self.log_dir),
        }

    def _run_edge_only(self) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["sh", str(SETUP), "--edge-only", "--yes"],
            env=self.env,
            capture_output=True,
            text=True,
            check=True,
        )

    def test_fresh_caddyfile_writes_global_servers_block_and_import(self):
        self._run_edge_only()
        text = self.caddy_main.read_text(encoding="utf-8")
        self.assertIn("servers {", text)
        self.assertIn("protocols h1 h2", text)
        self.assertIn("import Caddyfile.d/*.caddy", text)
        self.assertLess(text.index("servers {"), text.index("import Caddyfile.d/*.caddy"))

    def test_existing_caddyfile_without_block_prepends_before_import(self):
        self.caddy_main.write_text(
            ":80 {\n\trespond \"ok\"\n}\nimport Caddyfile.d/*.caddy\n",
            encoding="utf-8",
        )
        self._run_edge_only()
        text = self.caddy_main.read_text(encoding="utf-8")
        self.assertEqual(text.count("protocols h1 h2"), 1)
        self.assertEqual(text.count("import Caddyfile.d/*.caddy"), 1)
        self.assertLess(text.index("servers {"), text.index(":80 {"))
        self.assertLess(text.index("servers {"), text.index("import Caddyfile.d/*.caddy"))

    def test_idempotent_when_protocols_h1_h2_already_present(self):
        self._run_edge_only()
        first = self.caddy_main.read_text(encoding="utf-8")
        self._run_edge_only()
        second = self.caddy_main.read_text(encoding="utf-8")
        self.assertEqual(first, second)
        self.assertEqual(second.count("protocols h1 h2"), 1)
        self.assertEqual(second.count("servers {"), 1)
        self.assertEqual(second.count("import Caddyfile.d/*.caddy"), 1)


class StudioExample(unittest.TestCase):
    def setUp(self):
        self.example = tomllib.loads(EXAMPLE.read_text(encoding="utf-8"))

    def test_example_parses_and_is_accepted_by_config(self):
        from form import config
        user, problem = config.read_file(EXAMPLE)
        self.assertIsNone(problem)
        self.assertEqual(set(user), set(self.example))
        for section in self.example:
            self.assertIn(section, config.DEFAULTS)

    def test_example_names_the_three_prusaslicer_presets(self):
        presets = self.example["slicer"]["prusa"]
        self.assertEqual(presets["machine"], "Original Prusa MK4S 0.4 nozzle")
        self.assertEqual(presets["process"], "0.20mm STRUCTURAL @MK4S 0.4")
        self.assertEqual(presets["filament"], "Prusament PLA @MK4S")
        self.assertEqual(self.example["printer"]["name"], presets["machine"])

    @unittest.expectedFailure
    def test_example_carries_remote_mode_and_public_url(self):
        """Known gap: studio.toml.example still has only host and port under [server]; remote mode (allow_remote =
        true, public_url = https://formstudio.local:8443) is set in the live ~/.config config only."""
        server = self.example["server"]
        self.assertIs(server.get("allow_remote"), True)
        self.assertEqual(server.get("public_url"), "https://formstudio.local:8443")


class CaddySite(unittest.TestCase):
    def setUp(self):
        self.text = CADDY.read_text(encoding="utf-8")
        self.port80 = _block(self.text, "http://formstudio.local")
        self.tls = _block(self.text, "formstudio.local:8443")

    def test_the_ca_certificate_handler_is_on_port_80_only(self):
        self.assertRegex(self.port80, r"(?m)^\s*handle /ca\.cer\s*\{")
        self.assertIn("root * /var/lib/form-studio", self.port80)
        self.assertIn("file_server", self.port80)
        self.assertNotIn("/ca.cer", self.tls)
        self.assertEqual(self.text.count("handle /ca.cer"), 1)
        self.assertNotIn(":8443", self.port80)

    def test_the_tls_site_proxies_to_the_loopback_engine(self):
        self.assertEqual(self.text.count("tls internal"), 1)
        self.assertRegex(self.tls, r"(?m)^\s*tls internal\s*$")
        self.assertIn("reverse_proxy 127.0.0.1:4173", self.tls)
        self.assertEqual(self.text.count("reverse_proxy"), 1)
        self.assertIn("roll_size 20MiB", self.tls)
        self.assertIn("roll_keep 3", self.tls)


if __name__ == "__main__":
    unittest.main()
