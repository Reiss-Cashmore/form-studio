"""The Pi packaging's policy switches, edge site and example settings (docs/plans/ipad/07-security-privacy.md §8,
packaging/pi/). Files checked where they are written, not only where they are read."""
import re
import subprocess
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PI = ROOT / "packaging" / "pi"
UNIT = PI / "form-studio.service"
SETUP = PI / "setup.sh"
EXAMPLE = PI / "studio.toml.example"
CADDY = PI / "caddy" / "form-studio.caddy"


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
