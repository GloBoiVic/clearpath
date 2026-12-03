"""scripts/build-version.sh, which gives each build of the app its own version, on real
temporary git repositories."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/build-version.sh"


class BuildVersionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        # The user's own git settings, such as commit signing, play no part.
        self.env = {
            "PATH": os.environ["PATH"], "HOME": str(self.root),
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.test",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.test",
        }

    def git(self, folder, *arguments):
        return subprocess.run(["git", *arguments], cwd=folder, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def version(self, folder):
        result = subprocess.run(["sh", str(SCRIPT)], cwd=folder, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def repository(self, commits):
        folder = self.root / "repository"
        (folder / "native").mkdir(parents=True)
        self.git(folder, "init", "-q", "-b", "main")
        for number in range(commits):
            (folder / "native" / "file").write_text(str(number))
            self.git(folder, "add", "native/file")
            self.git(folder, "commit", "-q", "-m", f"Commit {number}")
        return folder

    def test_build_number_counts_commits_and_names_the_commit(self):
        folder = self.repository(3)
        commit = self.git(folder, "rev-parse", "--short=12", "HEAD")
        self.assertEqual(self.version(folder), f"3 {commit}\n")
        (folder / "native" / "file").write_text("next")
        self.git(folder, "commit", "-qam", "Next")
        self.assertEqual(self.version(folder).split()[0], "4")

    def test_changes_to_the_apps_sources_mark_the_commit_modified(self):
        folder = self.repository(2)
        commit = self.git(folder, "rev-parse", "--short=12", "HEAD")
        # A file outside the app's sources isn't built into it.
        (folder / "notes.txt").write_text("x")
        self.assertEqual(self.version(folder), f"2 {commit}\n")
        # An untracked source file is compiled in, so it counts.
        (folder / "native" / "new.swift").write_text("x")
        self.assertEqual(self.version(folder), f"2 {commit}-modified\n")
        (folder / "native" / "new.swift").unlink()
        (folder / "native" / "file").write_text("changed")
        self.assertEqual(self.version(folder), f"2 {commit}-modified\n")

    def test_a_folder_inside_another_checkout_builds_number_zero(self):
        folder = self.repository(3)
        self.assertEqual(self.version(folder / "native"), "0 unknown\n")

    def test_a_shallow_clone_builds_number_zero(self):
        folder = self.repository(3)
        clone = self.root / "clone"
        self.git(self.root, "clone", "-q", "--depth", "1", f"file://{folder}", str(clone))
        self.assertEqual(self.version(clone), "0 unknown\n")

    def test_a_folder_outside_git_builds_number_zero(self):
        folder = self.root / "plain"
        folder.mkdir()
        self.assertEqual(self.version(folder), "0 unknown\n")


if __name__ == "__main__":
    unittest.main()
