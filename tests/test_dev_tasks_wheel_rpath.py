#!/usr/bin/env python3
"""The site wheel tasks reject DT_RUNPATH and keep a real DT_RPATH."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

import binary

REPO = Path(__file__).resolve().parents[1]
DEV_TASKS = REPO / "tests" / "site" / "dev-tasks.sh"


def site_env(probe):
    """The environment that runs a site shim's Zig probe."""
    env = dict(os.environ)
    env["EB_LOCAL_TEST_SITE_PROBE"] = probe
    if binary.ZIG:
        env["EB_LOCAL_SITE_BIN"] = binary.ZIG
    return env


class WheelRpathTests(unittest.TestCase):
    def test_tasks_assert_rpath_on_the_three_builders(self):
        run = subprocess.run([str(DEV_TASKS)], env=site_env("wheel-tasks"), capture_output=True, text=True, check=True)
        lines = run.stdout.splitlines()
        for task in ("setuptools-gsl", "meson-python-gsl", "scikit-build-gsl"):
            self.assertIn(task + " rpath", lines)

    def test_helper_keeps_rpath_and_rejects_runpath(self):
        with tempfile.TemporaryDirectory(prefix="eb-local-wheel-rpath-") as td:
            root = Path(td)
            lib = root / "lib"
            lib.mkdir()
            (root / "answer.c").write_text("int answer(void) { return 42; }\n", encoding="utf-8")
            (root / "main.c").write_text(
                "int answer(void); int main(void) { return answer() == 42 ? 0 : 1; }\n",
                encoding="utf-8",
            )
            subprocess.run(
                ["gcc", "-shared", "-fPIC", "-o", str(lib / "libanswer.so"), str(root / "answer.c")],
                check=True,
            )
            good = root / "good"
            bad = root / "bad"
            link = ["gcc", str(root / "main.c"), "-L" + str(lib), "-lanswer"]
            subprocess.run(
                link + ["-Wl,-rpath," + str(lib), "-Wl,--disable-new-dtags", "-o", str(good)],
                check=True,
            )
            subprocess.run(
                link + ["-Wl,-rpath," + str(lib), "-Wl,--enable-new-dtags", "-o", str(bad)],
                check=True,
            )
            kept = subprocess.run(
                [str(DEV_TASKS), str(good), str(lib)],
                env=site_env("rpath"),
                check=False,
            )
            self.assertEqual(kept.returncode, 0)
            dropped = subprocess.run(
                [str(DEV_TASKS), str(bad), str(lib)],
                env=site_env("rpath"),
                check=False,
            )
            self.assertNotEqual(dropped.returncode, 0)
            loaded = subprocess.run(
                ["env", "-i", "PATH=/usr/bin:/bin", str(good)],
                check=False,
            )
            self.assertEqual(loaded.returncode, 0)
            dump = subprocess.run(["readelf", "-d", str(good)], check=True, capture_output=True, text=True)
            self.assertIn("(RPATH)", dump.stdout)
            self.assertNotIn("(RUNPATH)", dump.stdout)
            self.assertIn(str(lib), dump.stdout)


if __name__ == "__main__":
    unittest.main()
