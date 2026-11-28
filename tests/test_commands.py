#!/usr/bin/env python3
"""The env, dev and clean commands, and the build workspace's lifetime.

The fixture and the module, eb and findmnt doubles are those of
test_storage; rtrash is a double that records what it was given.
"""
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import time
import unittest

import binary
from test_storage import StorageFixture

RTRASH = r'''#!/bin/sh
[ "$1" = put ] || exit 64
shift
recursive=
[ "$1" = -r ] && { recursive=1; shift; }
[ "$1" = -- ] && shift
for f in "$@"; do
    if [ -d "$f" ] && [ ! -L "$f" ] && [ -z "$recursive" ]; then
        echo "rtrash: cannot remove '$f': Is a directory" >&2
        exit 1
    fi
done
for f in "$@"; do printf '%s\n' "$f" >> "$CONTROL_ROOT/trashed"; rm -rf -- "$f"; done
'''


def last_load(printed):
    """The last module load line of what env or dev printed."""
    return [l for l in printed.splitlines() if l.startswith("module load ")][-1]


class Commands(StorageFixture):
    def setUp(self):
        super().setUp()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env["PATH"] = os.environ["PATH"]

    def with_rtrash(self):
        rtrash = self.bin / "rtrash"
        rtrash.write_text(RTRASH)
        rtrash.chmod(0o755)
        self.env["PATH"] = f"{self.bin}:{os.environ['PATH']}"

    def workspaces(self):
        return sorted(p.name for p in self.job.iterdir() if p.name.startswith("eb-local."))

    def replay(self, text):
        """Run printed lines in bash with a module double that records each call."""
        script = self.root / "replay.sh"
        script.write_text('module() { printf "%s\\n" "$*" >> "$CONTROL_ROOT/module-calls"; }\n' + text)
        return subprocess.run(["bash", str(script)], env=self.env, cwd=self.root, text=True, capture_output=True)

    # -- the build workspace -------------------------------------------------

    def test_successful_build_removes_its_workspace(self):
        run = self.run_wrapper()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.workspaces(), [])
        self.assertIn('eval "$(eb-local env)"', run.stdout)

    def test_failed_build_keeps_its_workspace_and_says_where(self):
        run = self.run_wrapper(CONTROL_EB_STATUS="5")
        self.assertEqual(run.returncode, 5, run.stdout + run.stderr)
        kept = self.workspaces()
        self.assertEqual(len(kept), 1)
        self.assertIn(str(self.job / kept[0]), run.stderr)
        self.assertEqual(run.stderr.count("build workspace kept"), 1)

    def test_keep_work_keeps_a_successful_workspace(self):
        run = self.run_wrapper(EB_LOCAL_KEEP_WORK="1")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(len(self.workspaces()), 1)

    @unittest.skipUnless(binary.ZIG, "re-raising the child's signal is a feature of the Zig build")
    def test_a_killed_build_is_that_signal_after_the_workspace_is_reported(self):
        killer = self.root / "doubles-kill.sh"
        killer.write_text((self.root / "doubles.sh").read_text() + "\neb() { kill -TERM $$; }\n")
        argv, env = binary.command(self.script, ["recipe.eb"], dict(self.env, BASH_ENV=str(killer)))
        run = subprocess.run(argv, env=env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(run.returncode, -signal.SIGTERM, run.stdout + run.stderr)
        self.assertIn("build workspace kept", run.stderr)
        self.assertEqual(run.stderr.count("build workspace kept"), 1)
        self.assertEqual(len(self.workspaces()), 1)

    # -- env and dev ---------------------------------------------------------

    def dev_calls(self):
        run = self.run_wrapper(["dev", "GSL/2.8-GCC-15.2.0", "FFTW/3.3.10-GCC-15.2.0"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        replay = self.replay(run.stdout)
        self.assertEqual(replay.returncode, 0, replay.stderr)
        calls = (self.root / "module-calls").read_text().splitlines()
        return [call for call in calls if call.startswith("load ")]

    def test_dev_loads_the_named_modules_then_the_build_environment_last(self):
        self.prefix.mkdir(parents=True)
        # EESSI-extend is found only once EESSI is loaded, so it is a load of its own.
        self.assertEqual(self.dev_calls(), ["load EESSI/2026.06",
                                            "load EESSI-extend/2026.06-easybuild",
                                            "load GSL/2.8-GCC-15.2.0 FFTW/3.3.10-GCC-15.2.0",
                                            "load buildenv/default-foss-2026.1"])

    @unittest.skipUnless(binary.ZIG, "the install prefix is a feature of the Zig build")
    def test_dev_names_an_install_prefix_for_the_target(self):
        self.prefix.mkdir(parents=True)
        run = self.run_wrapper(["dev"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.env.update(EESSI_VERSION="2026.06", EESSI_SOFTWARE_SUBDIR="x86_64/amd/zen4", EESSI_ACCELERATOR_TARGET="accel/nvidia/cc90")
        replay = self.replay(run.stdout + 'printf %s "$EB_LOCAL_DEV_PREFIX" > "$CONTROL_ROOT/dev-prefix"\n')
        self.assertEqual(replay.returncode, 0, replay.stderr)
        self.assertEqual((self.root / "dev-prefix").read_text(),
                         f"{self.prefix}/dev/2026.06/x86_64/amd/zen4/accel/nvidia/cc90")

    def test_dev_before_the_first_install_loads_the_stack_without_the_extension(self):
        # EESSI-extend refuses a missing install directory, so with no prefix
        # yet only the stack is loaded.
        self.assertEqual(self.dev_calls(), ["load EESSI/2026.06",
                                            "load GSL/2.8-GCC-15.2.0 FFTW/3.3.10-GCC-15.2.0",
                                            "load buildenv/default-foss-2026.1"])
        self.assertFalse(self.prefix.exists())

    @unittest.skipUnless(binary.ZIG, "requires the Zig front end")
    def test_dev_and_env_leave_the_shell_unchanged_without_a_module_command(self):
        # Every initializer is unusable. The evaluating shell has no module
        # function of its own, so the lines have nothing to load with.
        if Path("/etc/profile.d/lmod.sh").exists():
            self.skipTest("/etc/profile.d/lmod.sh is this host's Lmod init")
        host = self.root / "lmod" / "init" / "bash"
        host.mkdir(parents=True)
        eessi = self.root / "repo" / "versions" / "2026.06" / "init" / "lmod" / "bash"
        eessi.mkdir(parents=True)
        shells = ["bash"]
        if shutil.which("zsh"):
            shells.append("zsh")
        saved = (
            "eb-local-dev-v1\n"
            "prior:Base/1\n"
            "PATH:u\n"
            "EB_LOCAL_DEV_PREFIX:u\n"
            "EB_LOCAL_RPATH_WRAPPERS:u\n"
            "LD_LIBRARY_PATH:u\n"
            "LD_PRELOAD:u\n"
            "LD_AUDIT:u\n"
            "active:Old/1"
        )
        clean = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(self.root),
            "LMOD_PKG": str(self.root / "lmod"),
            "EESSI_CVMFS_REPO": str(self.root / "repo"),
            "EESSI_VERSION": "2026.06",
            "LOADEDMODULES": "Base/1:Old/1",
            "EB_LOCAL_DEV_SAVED": saved,
            "EXPECTED_DEV_SAVED": saved,
        }
        for command, argv in (("dev", ["dev"]), ("dev --replace", ["dev", "--replace"]), ("env", ["env"])):
            run = self.run_wrapper(argv, SLURM_JOB_ID="", **{
                name: clean[name] for name in (
                    "LMOD_PKG", "EESSI_CVMFS_REPO", "EESSI_VERSION",
                    "LOADEDMODULES", "EB_LOCAL_DEV_SAVED",
                )
            })
            self.assertEqual(run.returncode, 0, run.stderr)
            for shell in shells:
                with self.subTest(command=command, shell=shell):
                    flags = ["-f"] if shell == "zsh" else ["--noprofile", "--norc"]
                    script = (run.stdout
                              + 'eb_local_eval_status=$?\n'
                              + '[ "${EB_LOCAL_DEV_SAVED-unset}" = "$EXPECTED_DEV_SAVED" ] && saved=unchanged || saved=changed\n'
                              + 'printf "%s|%s|%s" "${EESSI_USER_INSTALL-unset}" "${EB_LOCAL_DEV_PREFIX-unset}" "$saved"\n'
                              + 'exit "$eb_local_eval_status"\n')
                    replay = subprocess.run([shell, *flags, "-c", script], env=clean,
                                            capture_output=True, text=True)
                    self.assertEqual((replay.returncode, replay.stdout),
                                     (1, "unset|unset|unchanged"), replay.stderr)
                    self.assertIn("no module command found", replay.stderr)
                    stopped = subprocess.run(
                        [shell, *flags, "-c", "set -e\n" + run.stdout + "echo survived\n"],
                        env=clean, capture_output=True, text=True,
                    )
                    self.assertEqual(stopped.returncode, 1, stopped.stderr)
                    self.assertNotIn("survived", stopped.stdout)
            # A shell that already has a module command still receives the install variable.
            ready = subprocess.run(
                ["bash", "--noprofile", "--norc", "-c",
                 'module() { return 0; }\n' + run.stdout
                 + 'eb_local_eval_status=$?\nprintf "%s" "${EESSI_USER_INSTALL-unset}"\nexit "$eb_local_eval_status"\n'],
                env=clean, capture_output=True, text=True,
            )
            self.assertEqual(ready.returncode, 0, ready.stderr)
            self.assertEqual(ready.stdout, str(self.prefix))

        for init_kind in ("lmod", "eessi"):
            with self.subTest(init=init_kind):
                init_root = self.root / init_kind
                lmod = init_root / "lmod"
                repo = init_root / "repo"
                if init_kind == "lmod":
                    init = lmod / "init" / "bash"
                else:
                    init = repo / "versions" / "2026.06" / "init" / "lmod" / "bash"
                init.parent.mkdir(parents=True)
                init.write_text("module() { return 0; }\n")
                init_env = {
                    "PATH": "/usr/bin:/bin",
                    "HOME": str(self.root),
                    "LMOD_PKG": str(lmod),
                    "EESSI_CVMFS_REPO": str(repo),
                    "EESSI_VERSION": "2026.06",
                }
                run = self.run_wrapper(["env"], SLURM_JOB_ID="", **init_env)
                self.assertEqual(run.returncode, 0, run.stderr)
                replay = subprocess.run(
                    ["bash", "--noprofile", "--norc", "-c",
                     run.stdout + "type module >/dev/null 2>&1 && printf module-visible\n"],
                    env=init_env, capture_output=True, text=True,
                )
                self.assertEqual((replay.returncode, replay.stdout),
                                 (0, "module-visible"), replay.stderr)

    @unittest.skipUnless(binary.ZIG, "requires the Zig front end")
    def test_replace_failure_keeps_saved_state_complete(self):
        self.prefix.mkdir(parents=True)
        script = self.root / "replace-failure.sh"
        script.write_text(
            "set -eu\n"
            "module() { [ \"${1-}\" = is-avail ] && return 1; return 0; }\n"
            f"eb_local={shlex.quote(binary.ZIG)}\n"
            'eval "$($eb_local dev --replace)"\n'
            'saved=$EB_LOCAL_DEV_SAVED\n'
            "export EBROOTNVHPC=1 XDG_CACHE_HOME=/dev/null\n"
            'if eval "$($eb_local dev --replace)"; then exit 1; fi\n'
            'test "$EB_LOCAL_DEV_SAVED" = "$saved"\n'
            "unset EBROOTNVHPC XDG_CACHE_HOME\n"
            'eval "$($eb_local leave)"\n'
            'test "${EB_LOCAL_DEV_SAVED+x}" != x\n'
            'eval "$($eb_local dev --replace)"\n'
            'test -n "$EB_LOCAL_DEV_SAVED"\n',
            encoding="utf-8",
        )
        env = dict(self.env, SLURM_JOB_ID="", EESSI_VERSION="2026.06",
                   EESSI_SOFTWARE_SUBDIR="x86_64/amd/zen4")
        run = subprocess.run(["bash", str(script)], env=env, cwd=self.root,
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    @unittest.skipUnless(binary.ZIG, "requires the Zig front end")
    @unittest.skipIf(os.geteuid() == 0, "root can read mode-000 files")
    def test_a_mode_000_lmod_initializer_is_not_sourced(self):
        if Path("/etc/profile.d/lmod.sh").exists():
            self.skipTest("/etc/profile.d/lmod.sh is this host's Lmod init")
        host = self.root / "lmod" / "init" / "bash"
        host.parent.mkdir(parents=True)
        host.write_text("echo sourced-unreadable\n")
        host.chmod(0)
        self.addCleanup(host.chmod, 0o644)
        eessi = self.root / "repo" / "versions" / "2026.06" / "init" / "lmod" / "bash"
        eessi.mkdir(parents=True)
        clean = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(self.root),
            "LMOD_PKG": str(self.root / "lmod"),
            "EESSI_CVMFS_REPO": str(self.root / "repo"),
            "EESSI_VERSION": "2026.06",
        }
        run = self.run_wrapper(["env"], SLURM_JOB_ID="", **clean)
        self.assertEqual(run.returncode, 0, run.stderr)
        replay = subprocess.run(
            ["bash", "--noprofile", "--norc", "-c", run.stdout],
            env=clean, capture_output=True, text=True,
        )
        self.assertEqual(replay.returncode, 1, replay.stderr)
        self.assertNotIn("sourced-unreadable", replay.stdout + replay.stderr)

    def test_dev_loads_a_module_once_and_the_build_environment_only_last(self):
        # With the default, dev picks the build environment for the compilers
        # (test_dev_buildenv); a chosen one is loaded last on its own line.
        run = self.run_wrapper(["dev", "--buildenv", "buildenv/default-foss-2026.1",
                                "GSL/2.8-GCC-15.2.0", "buildenv/default-foss-2026.1",
                                "FFTW/3.3.10-GCC-15.2.0", "GSL/2.8-GCC-15.2.0"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        loads = [l for l in run.stdout.splitlines() if l.startswith("module load ")]
        self.assertEqual(loads[-2:], ["module load GSL/2.8-GCC-15.2.0 FFTW/3.3.10-GCC-15.2.0",
                                      "module load buildenv/default-foss-2026.1"], run.stdout)

    def test_a_relative_prefix_is_printed_absolute(self):
        run = self.run_wrapper(["env"], SLURM_JOB_ID="", EB_LOCAL_PREFIX="relative/prefix")
        self.assertIn(f"export EESSI_USER_INSTALL={self.root}/relative/prefix", run.stdout)

    def test_uncreated_project_mkdir_hint_quotes_special_paths(self):
        for name in ("team space", "it's"):
            target = str(self.root / name)
            with self.subTest(name=name):
                run = self.run_wrapper(["--project", target, "env"], SLURM_JOB_ID="")
                q = shlex.quote(target)
                self.assertEqual(
                    (run.returncode, run.stdout, run.stderr),
                    (
                        2,
                        "",
                        f"eb-local: project directory {target} does not exist.\n"
                        "  The project owner creates it once, with the project group and g+s:\n"
                        f"  mkdir -p {q} && chgrp <group> {q} && chmod 2770 {q}\n",
                    ),
                )

    @unittest.skipUnless(binary.ZIG, "--explain is a feature of the Zig build")
    def test_explain_prints_the_build_and_creates_nothing(self):
        run = self.run_wrapper(
            ["--explain", "recipe with space.eb", "--robot"],
            SLURM_JOB_ID="", SLURM_CLUSTER_NAME="cluster",
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        out = run.stdout
        self.assertIn("there is none here, so a build would stop now", out)
        self.assertIn(f"\nset -- EESSI/2026.06 EESSI-extend/2026.06-easybuild EESSI_USER_INSTALL {shlex.quote(str(self.prefix))}"
                      " user 'recipe with space.eb' --robot\nset -eo pipefail\n", out)
        self.assertIn('\nexport EASYBUILD_BUILDPATH="$W/build"\n', out)
        self.assertIn("\nunset EESSI_CVMFS_INSTALL EESSI_SITE_INSTALL EESSI_USER_INSTALL", out)
        self.assertIn("\numask 077\n", out)
        self.assertEqual(out.rstrip().splitlines()[-1], 'exec eb "$@"')
        self.assertFalse(self.prefix.exists())
        self.assertEqual(list(self.job.iterdir()), [])
        self.assertFalse((self.root / "eb.json").exists())

    @unittest.skipUnless(binary.ZIG, "--explain is a feature of the Zig build")
    def test_the_printed_script_runs_as_a_build_runs_it(self):
        explained = self.run_wrapper(["--explain", "recipe with space.eb", "--robot"])
        self.assertEqual(explained.returncode, 0, explained.stderr)
        built = self.run_wrapper(["recipe with space.eb", "--robot"], EB_LOCAL_KEEP_WORK="1")
        self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
        real = json.loads((self.root / "eb.json").read_text())
        (self.root / "eb.json").unlink()
        # By hand, in the workspace the build made, with bash reading the doubles.
        env = {k: v for k, v in self.env.items() if k not in ("LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT")}
        env.update(W=str(self.job / self.workspaces()[0]), PATH=f"{self.root / 'doubles-bin'}:{self.env['PATH']}")
        replay = subprocess.run(["bash", "--noprofile", "--norc", "-c", explained.stdout],
                                env=env, cwd=self.root, capture_output=True, text=True, umask=0o022)
        self.assertEqual(replay.returncode, 0, replay.stderr)
        self.assertEqual(json.loads((self.root / "eb.json").read_text()), real)
        self.assertEqual(real["argv"], ["recipe with space.eb", "--robot"])

    @unittest.skipUnless(binary.ZIG, "--explain is a feature of the Zig build")
    def test_a_build_starts_with_the_command_that_prints_its_script(self):
        run = self.run_wrapper(["recipe with space.eb", "--robot"])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        first = run.stdout.splitlines()[0]
        self.assertEqual(first, "eb-local: what this runs: eb-local --explain 'recipe with space.eb' --robot")
        explained = self.run_wrapper(shlex.split(first.split(": ", 2)[2])[1:])
        self.assertTrue(explained.stdout.startswith("# eb-local --explain: the script a build runs"), explained.stdout)
        self.prefix.chmod(0o2770)
        run = self.run_wrapper(["--project", str(self.prefix), "recipe.eb"])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(run.stdout.splitlines()[0],
                         f"eb-local: what this runs: eb-local --project {shlex.quote(str(self.prefix))} --explain recipe.eb")

    @unittest.skipUnless(binary.ZIG, "--explain is a feature of the Zig build")
    def test_explain_a_project_build_keeps_the_project_umask(self):
        self.prefix.mkdir(parents=True)
        self.prefix.chmod(0o2770)
        run = self.run_wrapper(["--explain", "--project", str(self.prefix), "recipe.eb"])
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("Slurm job 123", run.stdout)
        self.assertIn("\numask 002\n", run.stdout)
        self.assertIn(f"\nset -- EESSI/2026.06 EESSI-extend/2026.06-easybuild EESSI_PROJECT_INSTALL"
                      f" {shlex.quote(str(self.prefix))} project recipe.eb\n", run.stdout)
        self.assertEqual(list(self.job.iterdir()), [])

    @unittest.skipUnless(binary.ZIG, "the shared default prefix is a feature of the Zig build")
    def test_the_default_prefix_is_eessi_extends_and_an_older_install_stays_in_use(self):
        home = self.root / "home"
        home.mkdir()
        self.env = dict(self.env, HOME=str(home), XDG_CONFIG_HOME=str(self.root / "xdg"), SLURM_JOB_ID="")
        self.env.pop("EB_LOCAL_PREFIX")

        def chosen():
            run = self.run_wrapper(["env"])
            self.assertEqual(run.returncode, 0, run.stderr)
            return [l for l in run.stdout.splitlines() if l.startswith("export EESSI_USER_INSTALL=")], run.stderr

        lines, err = chosen()
        self.assertEqual(lines, [f"export EESSI_USER_INSTALL={home}/eessi"])
        self.assertNotIn("before eb-local 3.0", err)
        (home / ".local" / "eessi").mkdir(parents=True)
        lines, err = chosen()
        self.assertEqual(lines, [f"export EESSI_USER_INSTALL={home}/eessi"])
        self.assertNotIn("before eb-local 3.0", err)
        (home / ".local" / "eessi" / "versions").mkdir()
        lines, err = chosen()
        self.assertEqual(lines, [f"export EESSI_USER_INSTALL={home}/.local/eessi"])
        self.assertIn("before eb-local 3.0", err)
        (home / "eessi").mkdir()
        lines, err = chosen()
        self.assertEqual(lines, [f"export EESSI_USER_INSTALL={home}/eessi"])
        self.assertNotIn("before eb-local 3.0", err)

    def test_dev_refuses_a_module_name_that_is_not_one(self):
        for name in ("GSL; touch injected", "$(touch injected)", "../x", "a b", "-x", "GSL/`id`"):
            pos_err = (
                "eb-local: dev does not know the option '-x'\n"
                if name == "-x"
                else f"eb-local: '{name}' is not a module name\n"
            )
            for args, expected_stderr in (
                (["dev", name], pos_err),
                (["dev", "--buildenv", name], f"eb-local: --buildenv: '{name}' is not a module name\n"),
                (["dev", f"--buildenv={name}"], f"eb-local: --buildenv: '{name}' is not a module name\n"),
            ):
                with self.subTest(args=args):
                    run = self.run_wrapper(args, SLURM_JOB_ID="")
                    self.assertEqual((run.returncode, run.stdout, run.stderr), (2, "", expected_stderr))
        self.assertFalse((self.root / "injected").exists())

    def test_dev_buildenv_comes_from_the_option_or_the_configuration(self):
        run = self.run_wrapper(["dev", "--buildenv", "buildenv/default-gompi-2026.1"], SLURM_JOB_ID="")
        self.assertEqual(last_load(run.stdout), "module load buildenv/default-gompi-2026.1", run.stdout)
        self.prefix.mkdir(parents=True)
        self.config.write_text(self.config.read_text() + "dev_buildenv = buildenv/mine\nstack_module = stack/mine\n")
        run = self.run_wrapper(["dev"], SLURM_JOB_ID="")
        self.assertEqual(run.stdout.count("if ! type module >/dev/null 2>&1; then\n"), 1)
        self.assertIn("eb_local_apply() {\n", run.stdout)
        self.assertIn("module load stack/mine\n", run.stdout)
        self.assertIn("if command -v eessi-arch-guard >/dev/null 2>&1; then\n", run.stdout)
        self.assertIn("module load EESSI-extend/2026.06-easybuild\n", run.stdout)
        self.assertEqual(last_load(run.stdout), "module load buildenv/mine", run.stdout)
        replace = self.run_wrapper(["dev", "--replace"], SLURM_JOB_ID="")
        self.assertEqual(
            replace.stdout.count("if ! type module >/dev/null 2>&1; then\n"),
            1,
        )

    def test_legacy_config_checks_all_lines_before_value_validation(self):
        cases = (
            ("caps_key", "node_local_root = /a/\nFoo = 1\n", "line 2: unknown setting 'Foo'"),
            ("empty_key", "node_local_root = /a/\n = 1\n", "line 2: unknown setting ''"),
            ("unknown_key", "node_local_root = /a/\nunknown_key = 1\n", "line 2: unknown setting 'unknown_key'"),
            ("no_equals", "node_local_root = /a/\nbad line\n", "line 2: cannot read the line 'bad line'"),
            # text=True turns the carriage return in the key into a newline.
            ("cr_before_equals", "trash\r= none\n", "line 1: unknown setting 'trash\n'"),
        )
        for name, text, suffix in cases:
            with self.subTest(name=name):
                self.config.write_text(text)
                run = self.run_wrapper(["env"], SLURM_JOB_ID="")
                self.assertEqual(
                    (run.returncode, run.stdout, run.stderr),
                    (2, "", f"eb-local: {self.config}: {suffix}\n"),
                )
        self.config.write_text("node_local_root = /a\r\n")
        ok = self.run_wrapper(["env"], SLURM_JOB_ID="")
        self.assertEqual(ok.returncode, 0, ok.stderr)

    def test_legacy_config_rejects_duplicate_keys(self):
        cases = (
            ("same_after_bad", "node_local_root = /a/\ntrash = rm\nnode_local_root = /b\n", "3: 'storage.node_local_root' is set twice (first on line 1)"),
            ("cross_table", "trash = auto\nnode_local_root = /a\ntrash = none\n", "3: 'clean.trash' is set twice (first on line 1)"),
            ("stack_dup", "stack_module = EESSI/2026.06\nstack_module = EESSI/2026.06\n", "2: 'stack.module' is set twice (first on line 1)"),
        )
        for name, text, suffix in cases:
            with self.subTest(name=name):
                self.config.write_text(text)
                run = self.run_wrapper(["env"], SLURM_JOB_ID="")
                self.assertEqual(
                    (run.returncode, run.stdout, run.stderr),
                    (2, "", f"eb-local: {self.config}:{suffix}\n"),
                )

    def test_legacy_config_validation_matches_zig(self):
        cases = (
            ("root_trail", "# c\nnode_local_root = /local/\n", "2: storage.node_local_root must be one absolute path without a trailing slash"),
            ("mount_no_j", "node_local_root = /local\nnode_local_mount = %u\n", "2: storage.node_local_mount must be one file name of letters, digits, '.', '_', '-', %u (the user) and %j (the job id), with %j in it"),
            ("fstype_empty", "node_local_root = /local\nnode_local_fstype =\n", "2: storage.node_local_fstype is empty"),
            ("fstype_upper", "node_local_root = /local\nnode_local_fstype = XFS\n", "2: storage.node_local_fstype must be a file system type name"),
            ("scratch_trail", "node_local_root = /local\nshared_scratch = /scratch/\n", "2: storage.shared_scratch takes absolute paths without a trailing slash"),
            ("stack_bad", "node_local_root = /local\nstack_module = bad;mod\n", "2: stack.module 'bad;mod' is not a module name"),
            ("extend_empty", "node_local_root = /local\nextend_module =\n", "2: stack.extend '' is not a module name"),
            ("buildenv_bad", "node_local_root = /local\ndev_buildenv = bad;mod\n", "2: dev.buildenv 'bad;mod' is not a module name"),
            ("trash_bad", "node_local_root = /local\ntrash = rm\n", "2: clean.trash is auto, rtrash or none"),
            ("storage_table_first", "node_local_root = /a\ntrash = rm\nnode_local_mount = bad\n", "3: storage.node_local_mount must be one file name of letters, digits, '.', '_', '-', %u (the user) and %j (the job id), with %j in it"),
            ("clean_table_first", "trash = rm\nnode_local_root = /a/\n", "1: clean.trash is auto, rtrash or none"),
        )
        for name, text, suffix in cases:
            with self.subTest(name=name):
                self.config.write_text(text)
                run = self.run_wrapper(["env"], SLURM_JOB_ID="")
                self.assertEqual(
                    (run.returncode, run.stdout, run.stderr),
                    (2, "", f"eb-local: {self.config}:{suffix}\n"),
                )

    def test_configured_module_names_are_checked(self):
        self.config.write_text(self.config.read_text() + "stack_module = EESSI;touch injected\n")
        run = self.run_wrapper(["env"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 2)
        self.assertEqual(run.stdout, "")

    def test_dev_prints_the_shared_cargo_linker_lines(self):
        run = self.run_wrapper(["dev"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        needle = 'export "CARGO_TARGET_${_triple_env}_LINKER=${CC:-gcc}"'
        self.assertIn(needle, run.stdout)
        self.assertIn('export LINKER="${CC:-gcc}"', run.stdout)
        self.assertNotIn('eval "export CARGO_TARGET_${_triple_env}_LINKER=', run.stdout)
        root = Path(__file__).resolve().parents[1]
        snippet = (root / "src" / "cargo-linker.sh").read_text(encoding="utf-8")
        self.assertIn(snippet, run.stdout)
        self.assertEqual(snippet.count(needle), 1)

    def test_dev_warns_about_ld_library_path(self):
        run = self.run_wrapper(["dev"], SLURM_JOB_ID="", LD_LIBRARY_PATH="/somewhere")
        self.assertEqual(run.returncode, 0)
        self.assertIn("LD_LIBRARY_PATH", run.stderr)
        self.assertNotIn("LD_LIBRARY_PATH", run.stdout)

    def assert_subcommand_flag_refusals(self, cases):
        for args, expected_stderr in cases:
            with self.subTest(args=args):
                err = self.run_wrapper(args, SLURM_JOB_ID="")
                self.assertEqual((err.returncode, err.stdout, err.stderr), (2, "", expected_stderr))

    def test_version_is_rejected_after_subcommands(self):
        for args in (["--version"], ["--version", "extra"]):
            with self.subTest(args=args):
                top = self.run_wrapper(args, SLURM_JOB_ID="")
                self.assertEqual(top.returncode, 0, top.stderr)
                self.assertEqual(top.stderr, "")
                self.assertIn("eb-local ", top.stdout)

        self.assert_subcommand_flag_refusals(
            (
                (["--env", "--version"], "eb-local: env takes only --project, --profile, --config and --strict; got '--version'\n"),
                (["env", "--version"], "eb-local: env takes only --project, --profile, --config and --strict; got '--version'\n"),
                (["dev", "--version"], "eb-local: dev does not know the option '--version'\n"),
                (["clean", "--version"], "eb-local: clean does not know '--version'\n"),
            )
        )

        rec = self.run_wrapper(
            ["recipe.eb", "--version"],
            SLURM_JOB_ID="", SLURM_CLUSTER_NAME="cluster",
        )
        self.assertEqual((rec.returncode, rec.stdout), (2, ""), rec.stdout + rec.stderr)
        self.assertIn("not inside a Slurm job", rec.stderr)

    def test_env_flag_after_subcommand_exits_two(self):
        self.assert_subcommand_flag_refusals(
            (
                (["--env", "--env"], "eb-local: env takes only --project, --profile, --config and --strict; got '--env'\n"),
                (["env", "--env"], "eb-local: env takes only --project, --profile, --config and --strict; got '--env'\n"),
                (["dev", "--env"], "eb-local: dev does not know the option '--env'\n"),
                (["clean", "--env", "--dry-run"], "eb-local: clean does not know '--env'\n"),
            )
        )

    @unittest.skipUnless(binary.ZIG, "the lfoss warning is a feature of the Zig build")
    def test_dev_warns_when_an_lfoss_module_meets_the_foss_build_environment(self):
        # With the default, dev picks the build environment for the compilers
        # (test_dev_buildenv); a chosen GCC one is loaded as it is, with a warning.
        run = self.run_wrapper(["dev", "--buildenv", "buildenv/default-foss-2026.1",
                                "ScaLAPACK/2.2.2-lfoss-2026.1-fb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("belongs to the lfoss toolchain", run.stderr)
        self.assertIn("--buildenv", run.stderr)
        self.assertEqual(last_load(run.stdout), "module load buildenv/default-foss-2026.1", run.stdout)
        for argv in (["dev", "FFTW/3.3.10-GCC-15.2.0"],
                     ["dev", "ScaLAPACK/2.2.2-lfoss-2026.1-fb"],
                     ["dev", "--buildenv", "buildenv/default-lfoss-2026.1", "FFTW.MPI/3.3.10-lompi-2026.1"],
                     ["dev", "--buildenv", "buildenv/site-llvm", "FFTW.MPI/3.3.10-lompi-2026.1"]):
            with self.subTest(argv=argv):
                run = self.run_wrapper(argv, SLURM_JOB_ID="")
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertNotIn("toolchain", run.stderr)

    def test_env_subcommand_matches_the_legacy_option(self):
        new = self.run_wrapper(["env"], SLURM_JOB_ID="")
        old = self.run_wrapper(["--env"], SLURM_JOB_ID="")
        self.assertEqual((new.returncode, new.stdout), (0, old.stdout))
        for bad in (["env", "extra"], ["env", "--bogus"]):
            with self.subTest(bad=bad):
                got = self.run_wrapper(bad, SLURM_JOB_ID="")
                self.assertEqual(
                    (got.returncode, got.stdout, got.stderr),
                    (2, "", f"eb-local: env takes only --project, --profile, --config and --strict; got '{bad[1]}'\n"),
                )

    def test_project_flag_before_subcommand_matches_after(self):
        proj = self.root / "proj-order"
        proj.mkdir()
        for sub_args in (["env"], ["dev", "FFTW/3.3.10-GCC-15.2.0"], ["clean", "--dry-run"]):
            with self.subTest(sub_args=sub_args):
                after = self.run_wrapper([*sub_args, "--project", str(proj)], SLURM_JOB_ID="")
                before_sep = self.run_wrapper(["--project", str(proj), *sub_args], SLURM_JOB_ID="")
                before_eq = self.run_wrapper([f"--project={proj}", *sub_args], SLURM_JOB_ID="")
                self.assertEqual(after.returncode, 0, after.stderr)
                self.assertEqual((before_sep.returncode, before_sep.stdout), (0, after.stdout), before_sep.stderr)
                self.assertEqual((before_eq.returncode, before_eq.stdout), (0, after.stdout), before_eq.stderr)

    # -- clean ---------------------------------------------------------------

    def logs(self, *ages_days):
        # EASYBUILD_TMP_LOGDIR is the logs directory itself.
        logs = self.prefix / ".eb-local" / "logs"
        logs.mkdir(parents=True)
        paths = []
        for n, age in enumerate(ages_days):
            p = logs / f"easybuild-{n}.log"
            p.write_text("log\n")
            t = time.time() - age * 86400
            os.utime(p, (t, t))
            paths.append(p)
        return paths

    def test_clean_moves_old_logs_to_the_trash(self):
        self.with_rtrash()
        old, new = self.logs(40, 1)
        run = self.run_wrapper(["clean"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual((self.root / "trashed").read_text().splitlines(), [str(old)])
        self.assertTrue(new.exists())

    def test_clean_without_rtrash_deletes_nothing_unless_asked(self):
        self.env["PATH"] = "/usr/bin:/bin"
        old, = self.logs(40)
        run = self.run_wrapper(["clean"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 1)
        self.assertTrue(old.exists())
        run = self.run_wrapper(["clean", "--delete"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(old.exists())

    @unittest.skipUnless(binary.ZIG, "clean.trash is a setting of the Zig build")
    def test_clean_says_clean_trash_none_keeps_the_logs_with_rtrash_there(self):
        self.with_rtrash()
        old, = self.logs(40)
        run = self.run_wrapper(["clean"], SLURM_JOB_ID="", EB_LOCAL_CLEAN_TRASH="none")
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("clean.trash is none [environment EB_LOCAL_CLEAN_TRASH]; nothing removed", run.stderr)
        self.assertNotIn("rtrash is not installed", run.stderr)
        self.assertTrue(old.exists())
        self.assertFalse((self.root / "trashed").exists())

    def test_clean_dry_run_lists_and_keeps(self):
        self.with_rtrash()
        old, = self.logs(40)
        run = self.run_wrapper(["clean", "--dry-run"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0)
        self.assertIn(str(old), run.stdout)
        self.assertTrue(old.exists())
        self.assertFalse((self.root / "trashed").exists())

    def test_clean_refuses_no_logs_with_logs_older_than(self):
        for args in (
            ["clean", "--no-logs", "--logs-older-than", "7", "--dry-run"],
            ["clean", "--logs-older-than", "7", "--no-logs", "--dry-run"],
        ):
            with self.subTest(args=args):
                err = self.run_wrapper(args, SLURM_JOB_ID="")
                self.assertEqual((err.returncode, err.stdout), (2, ""), err.stdout + err.stderr)
                self.assertIn("clean takes --no-logs or --logs-older-than, not both", err.stderr)

    def test_clean_does_not_follow_a_symlinked_log_directory(self):
        self.with_rtrash()
        outside = self.root / "outside"
        outside.mkdir()
        victim = outside / "important.log"
        victim.write_text("keep\n")
        os.utime(victim, (0, 0))
        (self.prefix / ".eb-local").mkdir(parents=True)
        (self.prefix / ".eb-local" / "logs").symlink_to(outside, target_is_directory=True)
        run = self.run_wrapper(["clean"], SLURM_JOB_ID="")
        self.assertNotEqual(run.returncode, 0)
        self.assertTrue(victim.exists())
        self.assertFalse((self.root / "trashed").exists())

    def test_clean_does_not_follow_a_symlink_inside_the_logs(self):
        self.with_rtrash()
        outside = self.root / "outside.log"
        outside.write_text("keep\n")
        os.utime(outside, (0, 0))
        self.logs(1)
        (self.prefix / ".eb-local" / "logs" / "link.log").symlink_to(outside)
        run = self.run_wrapper(["clean"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue(outside.exists())

    def test_clean_ages_a_directory_in_the_logs_by_its_newest_entry(self):
        # EasyBuild copies a build's easyconfig, easyblocks and hooks into
        # logs/reprod_<time>_<pid>/ with their own, older times: a directory
        # made today stays whole, one with nothing newer than the cutoff goes
        # whole, and a symbolic link inside is never followed.
        self.with_rtrash()
        logs = self.prefix / ".eb-local" / "logs"
        outside = self.root / "outside.py"
        outside.write_text("keep\n")
        os.utime(outside, (0, 0))
        old = time.time() - 40 * 86400
        fresh = logs / "reprod_20261116020851_39056"
        stale = logs / "reprod_20261001120000_1234"
        for reprod in (fresh, stale):
            (reprod / "easyblocks").mkdir(parents=True)
            for name in ("easyblocks/tarball.py", "demo-1.0.eb"):
                (reprod / name).write_text("x\n")
                os.utime(reprod / name, (old, old))
        (stale / "hooks").symlink_to(outside)
        os.utime(stale / "hooks", (old, old), follow_symlinks=False)
        for d in (stale / "easyblocks", stale):
            os.utime(d, (old, old))
        dry = self.run_wrapper(["clean", "--dry-run"], SLURM_JOB_ID="")
        self.assertEqual(dry.returncode, 0, dry.stdout + dry.stderr)
        self.assertIn(f"  {stale}/\n", dry.stdout)
        self.assertNotIn(str(fresh), dry.stdout)
        run = self.run_wrapper(["clean"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual((self.root / "trashed").read_text().splitlines(), [str(stale)])
        self.assertEqual(sorted(p.name for p in fresh.rglob("*")), ["demo-1.0.eb", "easyblocks", "tarball.py"])
        self.assertTrue(outside.exists())

    def test_clean_sources_only_when_asked(self):
        self.with_rtrash()
        sources = self.prefix / ".eb-local" / "sources" / "f"
        sources.mkdir(parents=True)
        tarball = sources / "foo-1.tar.gz"
        tarball.write_text("x")
        self.run_wrapper(["clean"], SLURM_JOB_ID="")
        self.assertTrue(tarball.exists())
        self.run_wrapper(["clean", "--sources"], SLURM_JOB_ID="")
        self.assertFalse(tarball.exists())

    def test_clean_workspaces_removes_only_eb_local_workspaces_of_this_job(self):
        kept = self.run_wrapper(CONTROL_EB_STATUS="5")
        self.assertEqual(kept.returncode, 5)
        mine, = self.workspaces()
        other = self.job / "user-data"
        other.mkdir()
        lookalike = self.job / "eb-local.link"
        lookalike.symlink_to(other, target_is_directory=True)
        run = self.run_wrapper(["clean", "--workspaces", "--no-logs"])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertFalse((self.job / mine).exists())
        self.assertTrue(other.is_dir())
        self.assertTrue(lookalike.is_symlink())

    def test_clean_workspaces_without_an_allocation_checks_recorded_local_roots(self):
        run = self.run_wrapper(["clean", "--workspaces"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0)
        self.assertIn("nothing to clean", run.stdout)

    def test_empty_equals_value_options_are_refused(self):
        for args in (["--project=", "env"], ["dev", "--buildenv="]):
            with self.subTest(args=args):
                run = self.run_wrapper(args, SLURM_JOB_ID="")
                self.assertEqual((run.returncode, run.stdout), (2, ""), run.stdout + run.stderr)
                self.assertIn("needs a", run.stderr)

    def test_clean_accepts_equals_logs_older_than(self):
        self.with_rtrash()
        old, new = self.logs(40, 1)
        dry = self.run_wrapper(["clean", "--logs-older-than=7", "--dry-run"], SLURM_JOB_ID="")
        self.assertEqual(dry.returncode, 0, dry.stdout + dry.stderr)
        self.assertIn(str(old), dry.stdout)
        self.assertNotIn(str(new), dry.stdout)

        for bad, needle in (
            ("--logs-older-than=", "--logs-older-than needs a value"),
            ("--logs-older-than=abc", "--logs-older-than needs a number of days"),
        ):
            with self.subTest(bad=bad):
                err = self.run_wrapper(["clean", bad], SLURM_JOB_ID="")
                self.assertEqual((err.returncode, err.stdout), (2, ""), err.stdout + err.stderr)
                self.assertIn(needle, err.stderr)

    def test_clean_rejects_repeated_logs_older_than(self):
        cases = (
            (["clean", "--logs-older-than", "1", "--logs-older-than", "2", "--dry-run"], "clean takes one --logs-older-than"),
            (["clean", "--logs-older-than=1", "--logs-older-than=2", "--dry-run"], "clean takes one --logs-older-than"),
            (["clean", "--logs-older-than", "1", "--logs-older-than=2", "--dry-run"], "clean takes one --logs-older-than"),
            (["clean", "--logs-older-than=1", "--logs-older-than", "2", "--dry-run"], "clean takes one --logs-older-than"),
            (["clean", "--logs-older-than", "1", "--logs-older-than=abc", "--dry-run"], "clean takes one --logs-older-than"),
            (["clean", "--logs-older-than", "1", "--logs-older-than", "", "--dry-run"], "clean takes one --logs-older-than"),
            (["clean", "--logs-older-than", "1", "--logs-older-than"], "clean takes one --logs-older-than"),
            (["clean", "--logs-older-than", "1", "--logs-older-than="], "--logs-older-than needs a value"),
        )
        for args, msg in cases:
            with self.subTest(args=args):
                err = self.run_wrapper(args, SLURM_JOB_ID="")
                self.assertEqual(
                    (err.returncode, err.stdout, err.stderr),
                    (2, "", f"eb-local: {msg}\n"),
                )

    def test_empty_and_omitted_option_values_match_zig(self):
        cases = (
            (["env"], "--project"),
            (["dev"], "--buildenv"),
            (["clean"], "--logs-older-than"),
        )
        for prefix, opt in cases:
            for tail in ([f"{opt}="], [opt, ""], [opt]):
                argv = [*prefix, *tail]
                with self.subTest(argv=argv):
                    res = self.run_wrapper(argv, SLURM_JOB_ID="")
                    self.assertEqual(
                        (res.returncode, res.stdout, res.stderr),
                        (2, "", f"eb-local: {opt} needs a value\n"),
                    )

    def test_locale_unicode_module_and_days_rejected_under_utf8(self):
        utf8_env = {"LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "SLURM_JOB_ID": ""}
        for mod in ("mod/café", "mod²/1.0", "É/1.0"):
            with self.subTest(mod=mod):
                run = self.run_wrapper(["dev", mod], **utf8_env)
                self.assertEqual(
                    (run.returncode, run.stdout, run.stderr),
                    (2, "", f"eb-local: '{mod}' is not a module name\n"),
                )
        for flag in (["--buildenv=mod/café"], ["--buildenv", "mod/café"]):
            with self.subTest(flag=flag):
                run = self.run_wrapper(["dev", *flag], **utf8_env)
                self.assertEqual((run.returncode, run.stdout), (2, ""), run.stdout + run.stderr)
                self.assertIn("'mod/café' is not a module name\n", run.stderr)
        for tail in (["--logs-older-than", "²"], ["--logs-older-than=²"], ["--logs-older-than", "¹"]):
            with self.subTest(tail=tail):
                run = self.run_wrapper(["clean", *tail, "--dry-run"], **utf8_env)
                self.assertEqual(
                    (run.returncode, run.stdout, run.stderr),
                    (2, "", "eb-local: --logs-older-than needs a number of days\n"),
                )

    def test_legacy_config_rejects_unicode_in_ascii_fields_under_utf8(self):
        utf8_env = {"LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "SLURM_JOB_ID": ""}
        cases = (
            ("fstype_unicode", "node_local_root = /local\nnode_local_fstype = ext⁴\n", "2: storage.node_local_fstype must be a file system type name"),
            ("mount_unicode", "node_local_root = /local\nnode_local_mount = %u.%j-café\n", "2: storage.node_local_mount must be one file name of letters, digits, '.', '_', '-', %u (the user) and %j (the job id), with %j in it"),
            ("stack_unicode", "node_local_root = /local\nstack_module = mod/café\n", "2: stack.module 'mod/café' is not a module name"),
        )
        for name, text, suffix in cases:
            with self.subTest(name=name):
                self.config.write_text(text, encoding="utf-8")
                run = self.run_wrapper(["env"], **utf8_env)
                self.assertEqual(
                    (run.returncode, run.stdout, run.stderr),
                    (2, "", f"eb-local: {self.config}:{suffix}\n"),
                )


if __name__ == "__main__":
    unittest.main()
