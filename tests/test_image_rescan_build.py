"""Tests for the rebuild step of scripts/image-rescan.sh (python3 -m unittest; needs bash)."""

import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "image-rescan.sh"


# On Windows `bash` is often WSL, which sees neither this PATH nor these paths: run in Git Bash or CI.
@unittest.skipUnless(shutil.which("bash") and sys.platform != "win32", "needs a POSIX bash")
class BuildStep(unittest.TestCase):
    def run_build(self, images, several):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            work = tmp / "work"
            work.mkdir()
            (work / "images.txt").write_text("\n".join(images) + "\n", encoding="utf-8")
            bindir = tmp / "bin"
            bindir.mkdir()
            fake = bindir / "docker"
            fake.write_text(f'#!/bin/sh\necho "$@" > "{(tmp / "docker.args").as_posix()}"\n', encoding="utf-8")
            fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
            env = dict(
                os.environ,
                PATH=f"{bindir.as_posix()}{os.pathsep}{os.environ['PATH']}",
                REPO="o/r",
                WORK=work.as_posix(),
                REBUILD_SEVERAL="true" if several else "false",
            )
            done = subprocess.run(["bash", SCRIPT.as_posix(), "build"], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            args = tmp / "docker.args"
            return args.read_text(encoding="utf-8") if args.exists() else None

    def test_one_image_is_rebuilt(self):
        self.assertIn("build --pull --no-cache", self.run_build(["a:1"], False))

    def test_several_images_are_not_rebuilt_by_default(self):
        self.assertIsNone(self.run_build(["a:1-py3.13", "a:1-py3.14"], False))

    def test_several_images_are_rebuilt_once_when_asked(self):
        self.assertIn("build --pull --no-cache", self.run_build(["a:1-py3.13", "a:1-py3.14"], True))


if __name__ == "__main__":
    unittest.main()
