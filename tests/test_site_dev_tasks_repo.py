#!/usr/bin/env python3
"""Verify `tests/site/dev-tasks.sh` honors `EESSI_CVMFS_REPO` in helper checks."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

import binary

REPO = Path(__file__).resolve().parents[1]
DEV_TASKS = REPO / "tests" / "site" / "dev-tasks.sh"


def site_env(probe, extra=None):
    """The environment that runs a site shim's Zig probe."""
    env = dict(os.environ)
    env["EB_LOCAL_TEST_SITE_PROBE"] = probe
    if binary.ZIG:
        env["EB_LOCAL_SITE_BIN"] = binary.ZIG
    if extra:
        env.update(extra)
    return env


class DevTasksRepoTests(unittest.TestCase):
    def test_from_eessi_honors_eessi_cvmfs_repo(self):
        with tempfile.TemporaryDirectory(prefix="eb-local-dev-tasks-") as td:
            repo = Path(td) / "custom-eessi"
            tool_dir = repo / "versions" / "2026.06" / "bin"
            tool_dir.mkdir(parents=True)
            mpicc = tool_dir / "mpicc"
            mpicc.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            mpicc.chmod(0o755)

            env = site_env("from-eessi", {"PATH": f"{tool_dir}:/usr/bin:/bin", "EESSI_CVMFS_REPO": str(repo)})
            run = subprocess.run(
                [str(DEV_TASKS), "mpicc"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertEqual(run.stdout, "")

            outside = site_env("from-eessi", {"PATH": f"{tool_dir}:/usr/bin:/bin", "EESSI_CVMFS_REPO": str(repo) + "-other"})
            run = subprocess.run(
                [str(DEV_TASKS), "mpicc"],
                env=outside,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
            self.assertEqual(run.stdout, f"mpicc is {mpicc}, not EESSI's\n")


if __name__ == "__main__":
    unittest.main()
