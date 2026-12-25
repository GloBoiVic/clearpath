""".github/workflows/docs-only.sh, which lets CI skip the tests and build for documentation, on real
temporary git repositories."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / ".github/workflows/docs-only.sh"


class DocsOnlyTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        # The user's own git settings play no part.
        self.env = {
            "PATH": os.environ["PATH"], "HOME": str(self.root),
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.test",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.test",
        }
        self.git("init", "-q", "-b", "main")
        self.base = self.commit("README.md", "docs/BRIEF.md", "native/App.swift")

    def git(self, *arguments):
        return subprocess.run(["git", *arguments], cwd=self.root, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, *paths):
        for path in paths:
            file = self.root / path
            file.parent.mkdir(parents=True, exist_ok=True)
            with file.open("a") as text:
                text.write(f"A line in {path}\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Change")
        return self.git("rev-parse", "HEAD")

    def answer(self, base, head="HEAD"):
        result = subprocess.run(["sh", str(SCRIPT), base, head], cwd=self.root, env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_documentation_is_docs_only(self):
        self.commit("README.md", "AGENTS.md", "docs/BRIEF.md", "docs/mockups/new screen.png")
        self.assertEqual(self.answer(self.base), "true\n")

    def test_any_other_file_is_not(self):
        for path in ("native/App.swift", "clearpath/partner-copy.json", "app/blocked.html", "build.sh",
                     "tests/test_new.py", ".github/workflows/docs-only.sh", ".github/workflows/ci.yml",
                     ".github/notes.md", "native/docs/notes.md", "native/Resources/copy.md"):
            with self.subTest(path=path):
                before = self.git("rev-parse", "HEAD")
                self.commit("README.md", path)
                self.assertEqual(self.answer(before), "false\n")

    def test_code_in_an_earlier_commit_still_counts(self):
        self.commit("native/App.swift")
        self.commit("README.md")
        self.assertEqual(self.answer(self.base), "false\n")

    def test_code_moved_into_docs_or_deleted_counts(self):
        self.git("mv", "native/App.swift", "docs/App.swift")
        self.git("commit", "-q", "-m", "Move")
        self.assertEqual(self.answer(self.base), "false\n")
        before = self.commit("build.sh")
        self.git("rm", "-q", "build.sh")
        self.git("commit", "-q", "-m", "Delete")
        self.assertEqual(self.answer(before), "false\n")

    def test_changes_made_on_main_since_do_not_count(self):
        self.git("switch", "-q", "-c", "branch")
        self.commit("README.md")
        self.git("switch", "-q", "main")
        self.commit("native/App.swift")
        self.assertEqual(self.answer("main", "branch"), "true\n")

    def test_no_changes_or_an_unknown_commit_is_not(self):
        self.assertEqual(self.answer(self.base), "false\n")
        self.assertEqual(self.answer("0" * 40), "false\n")
        self.assertEqual(self.answer(""), "false\n")


if __name__ == "__main__":
    unittest.main()
