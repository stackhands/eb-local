#!/usr/bin/env python3
"""Verify `tests/site/build-job.sh`'s `setting` parser handles quoted TOML and legacy lines."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

import binary

REPO = Path(__file__).resolve().parents[1]
BUILD_JOB = REPO / "tests" / "site" / "build-job.sh"


def site_env(probe, extra=None):
    """The environment that runs a site shim's Zig probe."""
    env = dict(os.environ)
    env["EB_LOCAL_TEST_SITE_PROBE"] = probe
    if binary.ZIG:
        env["EB_LOCAL_SITE_BIN"] = binary.ZIG
    if extra:
        env.update(extra)
    return env


class BuildJobSettingTests(unittest.TestCase):
    def test_setting_strips_optional_toml_quotes(self):
        with tempfile.TemporaryDirectory(prefix="eb-local-build-job-") as td:
            root = Path(td)
            toml_cfg = root / "config.toml"
            toml_cfg.write_text('[storage]\nnode_local_root = "/local"\nnode_local_mount = "%u.%j"\n', encoding="utf-8")
            legacy_cfg = root / "eb-local.conf"
            legacy_cfg.write_text("node_local_root = /local/scratch\nnode_local_mount = %j\n", encoding="utf-8")

            for cfg, want_root, want_mount in (
                (toml_cfg, "/local", "%u.%j"),
                (legacy_cfg, "/local/scratch", "%j"),
            ):
                env = site_env("setting", {"EB_LOCAL_CONFIG": str(cfg)})
                run = subprocess.run([str(BUILD_JOB)], env=env, capture_output=True, text=True, check=True)
                self.assertEqual(run.stdout.strip(), f"{want_root}|{want_mount}")


if __name__ == "__main__":
    unittest.main()
