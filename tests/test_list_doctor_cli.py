#!/usr/bin/env python3
"""eb-local list and eb-local doctor, through the command line of the Zig build.

list reads the trees EESSI-extend makes, one per EESSI version and CPU
target; doctor reports what would stop a build or a module load.
"""
import os
from pathlib import Path
import pwd
import re
import shlex
import subprocess
import unittest

import binary
import hostile_fs
import support
from test_storage import StorageFixture

SITE_DEFAULTS = Path(__file__).resolve().parents[1] / "docs" / "orgmode" / "howto" / "set-site-defaults.org"
DOCTOR_DEFAULT = Path(__file__).resolve().parent / "fixtures" / "doctor-without-workspace.txt"


def guide_block(language):
    """The one source block in LANGUAGE of the site defaults guide, unindented."""
    found = re.search(rf"^( *)#\+begin_src {language}\n(.*?)^\1#\+end_src$", SITE_DEFAULTS.read_text(), re.M | re.S)
    indent = len(found.group(1))
    return "".join(line[indent:] for line in found.group(2).splitlines(keepends=True))

# eessi-arch-guard --strict --shell: a reload, a guard that keeps the
# target, or one that cannot select a target.
GUARD = r'''#!/bin/sh
printf '%s\n' "$*" > "$CONTROL_ROOT/guard-args"
printf '%s\n' "$EESSI_ARCH_GUARD_WORKDIR" > "$CONTROL_ROOT/guard-workdir"
stat -c %a "$EESSI_ARCH_GUARD_WORKDIR" > "$CONTROL_ROOT/guard-workdir-mode"
case "${GUARD_DOUBLE:-reload}" in
    reload) echo "export EESSI_ARCH_GUARD_RELOADED='x86_64/amd/zen4->x86_64/amd/zen2'"
            echo "export EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen2" ;;
    keep) ;;
    fail) echo "eessi-arch-guard: no software directory for x86_64/amd/zen4" >&2; exit 78 ;;
esac
'''


@unittest.skipUnless(binary.ZIG, "list and doctor are features of the Zig build")
class ListAndDoctor(StorageFixture):
    def setUp(self):
        super().setUp()
        self.env = support.isolated_env(self.env)
        self.env["PATH"] = support.private_tools(self.root)
        # The module double stands in for Lmod's, whose init sets LMOD_CMD,
        # and EESSI's init puts the directory of the EESSI module on MODULEPATH.
        self.env["LMOD_CMD"] = "/usr/share/lmod/lmod/libexec/lmod"
        self.eessi_modules = self.root / "init" / "modules"
        (self.eessi_modules / "EESSI").mkdir(parents=True)
        (self.eessi_modules / "EESSI" / "2026.06.lua").write_text("-- module\n")
        self.env["MODULEPATH"] = str(self.eessi_modules)

    def run_tool(self, args, **extra):
        argv, env = binary.command(self.script, args, dict(self.env, **extra))
        return subprocess.run(argv, env=env, cwd=self.root, capture_output=True, text=True)

    def install(self, target, module):
        tree = self.prefix / "versions" / "2026.06" / "software" / "linux" / target
        name, version = module.split("/")
        (tree / "software" / name / version).mkdir(parents=True, exist_ok=True)
        lua = tree / "modules" / "all" / name / f"{version}.lua"
        lua.parent.mkdir(parents=True, exist_ok=True)
        lua.write_text("-- module\n")

    def two_targets(self):
        self.install("x86_64/amd/zen2", "GSL/2.8-GCC-15.2.0")
        self.install("x86_64/amd/zen2", "pigz/2.8-GCCcore-15.2.0")
        self.install("x86_64/amd/zen4", "GSL/2.8-GCC-15.2.0")

    # -- list ---------------------------------------------------------------

    def test_doctor_workspace_probes_a_private_node_local_path(self):
        workspace = self.job / "candidate"
        cache = workspace / "cache"
        cache.mkdir(parents=True)
        run = self.run_tool(
            ["doctor", "--workspace", str(workspace)],
            XDG_CACHE_HOME=str(cache),
            EB_LOCAL_TEST_WORKSPACE_CAPACITY="987654321:4321",
            EB_LOCAL_TEST_WORKSPACE_EXEC="ok",
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(f"ok   workspace {workspace}: created, wrote, renamed, executed and removed a probe\n", run.stdout)
        self.assertIn(f"info workspace {workspace}: xfs file system, classified node-local\n", run.stdout)
        self.assertIn(f"info workspace {workspace}: 987654321 free bytes, 4321 free inodes\n", run.stdout)
        self.assertIn(f"ok   workspace {workspace}: mount {self.job} does not have noexec\n", run.stdout)
        self.assertIn(f"ok   effective XDG cache {cache} is private to workspace {workspace}\n", run.stdout)
        self.assertEqual(list(workspace.iterdir()), [cache])

    def test_doctor_workspace_reports_shared_noexec_and_failed_execution(self):
        workspace = self.root / "shared" / "candidate"
        workspace.mkdir(parents=True)
        argv, env = binary.command(
            self.script,
            ["doctor", "--workspace", str(workspace)],
            dict(
                self.env,
                EB_LOCAL_TEST_WORKSPACE_CAPACITY="20:3",
                EB_LOCAL_TEST_WORKSPACE_EXEC="fail",
            ),
        )
        mountinfo = Path(env["EB_LOCAL_TEST_MOUNTINFO"])
        with mountinfo.open("a") as table:
            table.write(f"3 1 0:3 / {workspace} rw,noexec - nfs server:/workspace rw\n")
        run = subprocess.run(argv, env=env, cwd=self.root, capture_output=True, text=True)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("execute=failed, remove=ok", run.stdout)
        self.assertIn(f"info workspace {workspace}: nfs file system, classified shared\n", run.stdout)
        self.assertIn(f"FAIL workspace {workspace}: mount {workspace} has noexec\n", run.stdout)
        self.assertEqual(list(workspace.iterdir()), [])

    def test_doctor_workspace_under_a_linked_shared_root_is_shared(self):
        real = self.root / "gpfs" / "scratch"
        workspace = real / "candidate"
        workspace.mkdir(parents=True)
        link = self.root / "scratch-link"
        link.symlink_to(real)
        site = self.root / "shared-link.toml"
        site.write_text(
            f'[storage]\nnode_local_root = "{self.nodes}"\nnode_local_mount = "%u.%j"\n'
            'node_local_fstype = "xfs"\n'
            f'shared_scratch = ["{link}"]\n',
            encoding="utf-8",
        )
        site.chmod(0o644)
        run = self.run_tool(
            ["--config", str(site), "doctor", "--workspace", str(workspace)],
            EB_LOCAL_TEST_WORKSPACE_CAPACITY="100:10",
            EB_LOCAL_TEST_WORKSPACE_EXEC="ok",
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(
            f"info workspace {workspace}: ext4 file system, classified shared\n",
            run.stdout,
        )

    def test_doctor_workspace_fails_when_bytes_or_inodes_are_zero(self):
        workspace = self.job / "full-candidate"
        workspace.mkdir(parents=True)
        for cap in ("0:10", "100:0"):
            with self.subTest(cap=cap):
                run = self.run_tool(
                    ["doctor", "--workspace", str(workspace)],
                    EB_LOCAL_TEST_WORKSPACE_CAPACITY=cap,
                    EB_LOCAL_TEST_WORKSPACE_EXEC="ok",
                )
                self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
                self.assertIn(f"FAIL workspace {workspace} has no space left on device", run.stdout)

    def test_doctor_workspace_accepts_a_file_system_that_does_not_count_inodes(self):
        workspace = self.job / "btrfs-candidate"
        workspace.mkdir(parents=True)
        run = self.run_tool(
            ["doctor", "--workspace", str(workspace)],
            EB_LOCAL_TEST_WORKSPACE_CAPACITY="100:0:uncounted",
            EB_LOCAL_TEST_WORKSPACE_EXEC="ok",
        )
        self.assertNotIn("no space left on device", run.stdout)
        self.assertIn(
            f"info workspace {workspace}: 100 free bytes; this file system does not count inodes\n",
            run.stdout,
        )

    def login(self, home, **extra):
        """What the guide's login script leaves in EESSI_USER_INSTALL."""
        script = guide_block("sh") + 'printf %s "${EESSI_USER_INSTALL-unset}"\n'
        run = subprocess.run(["sh", "-c", script], env={"PATH": support.private_tools(home), "HOME": str(home), **extra},
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        return run.stdout

    def test_the_guide_default_for_a_site_is_one_prefix_for_eb_local_and_eessi_extend(self):
        line = guide_block("toml").strip()
        self.assertRegex(line, r"^prefix = ")
        home = self.root / "home"
        home.mkdir()
        exported = self.login(home)
        self.assertEqual(exported, f"{home}/.local/eessi")
        self.assertEqual(os.stat(exported).st_mode & 0o777, 0o700)
        site = self.root / "site.toml"
        site.write_text(f'{line}\n\n[storage]\nnode_local_root = "{self.nodes}"\nnode_local_fstype = "xfs"\n'
                        'shared_scratch = ["/scratch"]\n')
        site.chmod(0o644)
        del self.env["EB_LOCAL_PREFIX"]
        run = self.run_tool(["doctor"], HOME=str(home), EB_LOCAL_CONFIG=str(site), EESSI_USER_INSTALL=exported)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(f"ok   installs go to {home}/.local/eessi: a user install, prefix from site {site}:1\n", run.stdout)
        self.assertIn("ok   EESSI_USER_INSTALL names your prefix", run.stdout)
        self.assertNotIn("warn EESSI_USER_INSTALL", run.stdout)

    def test_the_guide_login_script_leaves_a_shell_with_an_install_variable_alone(self):
        home = self.root / "home"
        home.mkdir()
        for name in ("EESSI_USER_INSTALL", "EESSI_PROJECT_INSTALL", "EESSI_SITE_INSTALL", "EESSI_CVMFS_INSTALL"):
            with self.subTest(name=name):
                self.assertEqual(self.login(home, **{name: ""}), "" if name == "EESSI_USER_INSTALL" else "unset")
                self.assertFalse((home / ".local").exists())

    def guard_path(self):
        bin = self.root / "guard-bin"
        bin.mkdir()
        (bin / "eessi-arch-guard").write_text(GUARD)
        (bin / "eessi-arch-guard").chmod(0o755)
        return f"{bin}:{support.private_tools(self.root)}"

    def test_doctor_shows_the_target_eessi_arch_guard_selects_in_a_job(self):
        loaded = dict(EESSI_ARCH_GUARD="", PATH=self.guard_path(), EESSI_VERSION="2026.06",
                      EESSI_SOFTWARE_SUBDIR="x86_64/amd/zen4")
        run = self.run_tool(["doctor"], **loaded)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("ok   eessi-arch-guard selects x86_64/amd/zen2 here, not x86_64/amd/zen4, which EESSI is"
                      " loaded for; builds, env and dev use x86_64/amd/zen2\n", run.stdout)
        # Asked as a build asks it, with a private directory of its own.
        self.assertEqual((self.root / "guard-args").read_text(), "--strict --shell\n")
        self.assertEqual((self.root / "guard-workdir-mode").read_text(), "700\n")
        workdir = Path((self.root / "guard-workdir").read_text().strip())
        self.assertEqual(workdir.parent, self.job)
        self.assertFalse(workdir.exists())
        self.assertEqual(list(self.job.iterdir()), [])
        run = self.run_tool(["doctor"], GUARD_DOUBLE="keep", **loaded)
        self.assertIn("ok   eessi-arch-guard selects x86_64/amd/zen4, the target EESSI is loaded for\n", run.stdout)
        run = self.run_tool(["doctor"], GUARD_DOUBLE="fail", **loaded)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("warn eessi-arch-guard cannot select a target here (exit 78: eessi-arch-guard: no software"
                      " directory for x86_64/amd/zen4); builds stop when it cannot, and EESSI_ARCH_GUARD=0 turns it off\n",
                      run.stdout)

    def test_doctor_asks_eessi_arch_guard_only_in_a_job_with_eessi_loaded(self):
        on_path = dict(EESSI_ARCH_GUARD="", PATH=self.guard_path(), EESSI_SOFTWARE_SUBDIR="x86_64/amd/zen4")
        for outside in (dict(SLURM_JOB_ID=""), dict(EESSI_SOFTWARE_SUBDIR="")):
            run = self.run_tool(["doctor"], **dict(on_path, **outside))
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("info eessi-arch-guard is on PATH; builds, env and dev load EESSI for the target it selects,"
                          " which doctor shows inside a job with EESSI loaded\n", run.stdout)
        run = self.run_tool(["doctor"], **dict(on_path, EESSI_ARCH_GUARD="0"))
        self.assertIn("info eessi-arch-guard is on PATH, and EESSI_ARCH_GUARD=0 turns it off\n", run.stdout)
        self.assertFalse((self.root / "guard-args").exists())
        run = self.run_tool(["doctor"], EESSI_ARCH_GUARD="", PATH=support.private_tools(self.root))
        self.assertIn("info eessi-arch-guard is not on PATH; builds, env and dev load EESSI for the target EESSI"
                      " detects\n", run.stdout)

