from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from clearpath.partners import Pairing


class PairingCodeTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name) / "state"
        Pairing(self.state)
        self.key = (self.state / "owner-key").read_text()

    def run_command(self, origin):
        return subprocess.run(
            [sys.executable, "-m", "clearpath.pairing_code", "--state-dir", str(self.state), "--public-origin", origin],
            capture_output=True, text=True, timeout=10,
        )

    def test_prints_the_origin_and_owner_key(self):
        result = self.run_command("https://partners.example.test")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, f"https://partners.example.test#{self.key}\n")
        self.assertEqual(result.stderr, "")
        self.assertEqual(self.run_command("https://partners.example.test:8443").stdout,
                         f"https://partners.example.test:8443#{self.key}\n")

    def test_refuses_origins_the_app_would_refuse_without_printing_the_key(self):
        for origin in ("http://partners.example.test", "https://partners.example.test/",
                       "https://user@partners.example.test", "https://partners.example.test/path",
                       "https://partners.example.test:0", "https://", "partners.example.test",
                       "https://[::1]", "https://partners_1.example.test", "https://pärtners.example.test",
                       "https://partners.example.test:", "https://partners.example.test:08443",
                       "https://partners.example.test:65536", "https://partners..example.test",
                       "https://-partners.example.test", "HTTPS://partners.example.test"):
            with self.subTest(origin=origin):
                result = self.run_command(origin)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertNotIn(self.key, result.stderr)

    def test_refuses_a_missing_or_invalid_owner_key(self):
        (self.state / "owner-key").write_bytes(b"\xff" * 43)
        result = self.run_command("https://partners.example.test")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (1, "", "Invalid owner key.\n"))
        (self.state / "owner-key").write_text("short")
        result = self.run_command("https://partners.example.test")
        self.assertEqual((result.returncode, result.stdout), (1, ""))
        (self.state / "owner-key").unlink()
        result = self.run_command("https://partners.example.test")
        self.assertEqual((result.returncode, result.stdout), (1, ""))
        self.assertEqual(result.stderr, "Could not read the owner key.\n")


if __name__ == "__main__":
    unittest.main()
