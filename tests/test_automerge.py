"""Tests for actions/dependabot-automerge/automerge.sh (python3 -m unittest; needs bash)."""

import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "actions" / "dependabot-automerge" / "automerge.sh"
PR = "https://github.com/o/r/pull/1"


# On Windows `bash` is often WSL, which sees neither this PATH nor these paths: run in Git Bash or CI.
@unittest.skipUnless(shutil.which("bash") and sys.platform != "win32", "needs a POSIX bash")
class Automerge(unittest.TestCase):
    def run_script(self, update_type, method="squash", gh_exit=0):
        """Run the script with a fake gh. Returns the process and the gh calls, one per line."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            calls = tmp / "gh.calls"
            fake = tmp / "gh"
            fake.write_text(f'#!/bin/sh\necho "$@" >> "{calls}"\nexit {gh_exit}\n', encoding="utf-8")
            fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
            env = dict(
                os.environ,
                PATH=f"{tmp}{os.pathsep}{os.environ['PATH']}",
                GH_TOKEN="test",
                PR_URL=PR,
                UPDATE_TYPE=update_type,
                DEPENDENCIES="some-package",
                MERGE_METHOD=method,
            )
            done = subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True)
            return done, calls.read_text(encoding="utf-8").splitlines() if calls.exists() else []

    def test_minor_and_patch_are_approved_then_merged(self):
        for level in ("minor", "patch"):
            with self.subTest(level):
                done, calls = self.run_script(f"version-update:semver-{level}")
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(len(calls), 2)
                self.assertTrue(calls[0].startswith(f"pr review --approve {PR}"), calls[0])
                self.assertIn(f"the highest update is {level}", calls[0])
                self.assertEqual(calls[1], f"pr merge --auto --squash {PR}")

    def test_major_and_unknown_are_left_for_a_person(self):
        for update_type in ("version-update:semver-major", "", "something-new"):
            with self.subTest(update_type):
                done, calls = self.run_script(update_type)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(calls, [])
                self.assertIn("left for a human review", done.stdout)

    def test_other_merge_methods(self):
        _, calls = self.run_script("version-update:semver-patch", method="rebase")
        self.assertEqual(calls[1], f"pr merge --auto --rebase {PR}")
        done, calls = self.run_script("version-update:semver-patch", method="admin")
        self.assertEqual(done.returncode, 1)
        self.assertEqual(calls, [])

    def test_no_merge_without_the_approval(self):
        done, calls = self.run_script("version-update:semver-patch", gh_exit=1)
        self.assertNotEqual(done.returncode, 0)
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
