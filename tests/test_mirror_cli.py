#!/usr/bin/env python3
"""mirror: the plan from a stand-in Lmod, the checks of sync, and exec in a namespace."""
import json
import os
import platform
import shlex
import signal
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

import binary

VERSION = "2026.06"
ARCH = platform.machine()
TARGET = f"{ARCH}/intel/icelake"

# A stand-in for EESSI's Lmod in python mode. Loading EESSI/<version> puts the
# target's tree on MODULEPATH; a later run loads modules from that tree only,
# as the real Lmod reads MODULEPATH once per run.
LMOD = textwrap.dedent('''\
    #!/usr/bin/env python3
    import os, sys
    shell, action, *names = sys.argv[1:]
    assert (shell, action) == ("python", "load"), sys.argv
    repo = os.environ["EESSI_CVMFS_REPO"]
    target = os.environ["EESSI_SOFTWARE_SUBDIR_OVERRIDE"]
    tree = f"{repo}/versions/{os.environ['EESSI_VERSION']}/software/linux/{target}"
    files = [f for f in os.environ.get("_LMFILES_", "").split(":") if f]
    out = ["import os"]
    for name in names:
        if name.startswith("EESSI/"):
            out.append(f'os.environ["MODULEPATH"] = "{tree}/modules/all";')
            files.append(f"{repo}/init/modules/{name}.lua")
            continue
        if os.environ.get("MODULEPATH") != f"{tree}/modules/all":
            sys.stderr.write(f'Lmod has detected the following error: "{name}" cannot be loaded\\n')
            out.append('os.environ["__LMOD_LAST_ERROR"] = "cannot\\\\\\nload";')
            print("\\n".join(out)); sys.exit(1)
        base = name.split("/")[0]
        out.append(f'os.environ["EBROOT{base.upper()}"] = "{tree}/software/{name}";')
        files.append(f"{tree}/modules/all/{name}.lua")
    out.append(f'os.environ["_LMFILES_"] = "{":".join(files)}";')
    out.append('del os.environ["UNSET_ME"];')
    print("\\n".join(out))
''')


def tool(args, env, cwd=None):
    return subprocess.run([binary.ZIG, "mirror", *args], env=env, cwd=cwd, capture_output=True, text=True)


def children_named(pid, name):
    """The pids of the processes named `name` whose parent is `pid`."""
    found = []
    for q in filter(str.isdigit, os.listdir("/proc")):
        try:
            stat = Path(f"/proc/{q}/stat").read_text()
        except OSError:
            continue
        comm, rest = stat[stat.index("(") + 1:stat.rindex(")")], stat[stat.rindex(")") + 2:].split()
        if comm == name and rest[1] == str(pid):
            found.append(int(q))
    return found


def user_namespaces():
    probe = subprocess.run(["unshare", "--user", "--map-root-user", "--mount", "true"], capture_output=True)
    return probe.returncode == 0


@unittest.skipUnless(binary.ZIG, "mirror is part of the Zig build")
class MirrorPlan(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        versions = self.repo / "versions" / VERSION
        (versions / "init").mkdir(parents=True)
        lmod = versions / "compat" / "linux" / ARCH / "usr" / "share" / "Lmod" / "libexec" / "lmod"
        lmod.parent.mkdir(parents=True)
        lmod.write_text(LMOD)
        lmod.chmod(0o755)
        compat = versions / "compat" / "linux" / ARCH
        for kept in ("var/db/pkg/sys-libs", "usr/lib64", "usr/share/man/man1"):
            (compat / kept).mkdir(parents=True)
        (compat / "var" / "db" / "repos" / "gentoo").mkdir(parents=True)
        (compat / "var" / "db" / ".pkg.portage_lockfile").write_text("")
        (compat / "bin").mkdir()
        tree = versions / "software" / "linux" / TARGET
        (tree / "modules" / "all" / "EESSI-extend").mkdir(parents=True)
        (tree / ".lmod" / "cache").mkdir(parents=True)
        (tree / ".lmod" / "lmodrc.lua").write_text("-- rc\n")
        (self.repo / "host_injections").symlink_to("/opt/eessi")
        (self.repo / "defaults" / "compat" / "etc").mkdir(parents=True)
        (self.repo / "defaults" / "compat" / "etc" / "resolv.conf").symlink_to("/etc/resolv.conf")
        self.env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(self.root),
                    "EESSI_CVMFS_REPO": str(self.repo), "EESSI_VERSION": VERSION}

    def tearDown(self):
        self.tmp.cleanup()

    def test_plan_lists_the_paths_the_loaded_modules_need(self):
        run = tool(["plan", "--target", TARGET, "--module", "foss/2026.1", "--module=FFTW/3.3.10"], self.env)
        self.assertEqual(run.returncode, 0, run.stderr)
        tree = f"versions/{VERSION}/software/linux/{TARGET}"
        self.assertEqual(run.stdout.splitlines(), sorted([
            "defaults",
            "host_injections",
            f"init/modules/EESSI/{VERSION}.lua",
            f"versions/{VERSION}/compat/linux/{ARCH}/bin",
            f"versions/{VERSION}/compat/linux/{ARCH}/usr/lib64",
            f"versions/{VERSION}/compat/linux/{ARCH}/usr/share/Lmod",
            f"versions/{VERSION}/compat/linux/{ARCH}/var/db/pkg",
            f"versions/{VERSION}/init",
            f"{tree}/.lmod/lmodrc.lua",
            f"{tree}/modules/all/EESSI-extend",
            f"{tree}/modules/all/FFTW/3.3.10.lua",
            f"{tree}/modules/all/foss/2026.1.lua",
            f"{tree}/software/FFTW/3.3.10",
            f"{tree}/software/foss/2026.1",
        ]))
        self.assertIn("14 paths for 1 target(s)", run.stderr)
        self.assertNotIn("repos", run.stdout)
        self.assertNotIn("portage_lockfile", run.stdout)
        self.assertNotIn("share/man", run.stdout)

    def test_plan_writes_the_output_file(self):
        run = tool(["plan", "--target", TARGET, "--output", "out.plan"], self.env, cwd=self.root)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout, "")
        self.assertIn(f"versions/{VERSION}/init\n", (self.root / "out.plan").read_text())

    def test_plan_reports_a_module_lmod_cannot_load(self):
        env = dict(self.env, EESSI_VERSION="2026.06")
        lmod = self.repo / "versions" / VERSION / "compat" / "linux" / ARCH / "usr" / "share" / "Lmod" / "libexec" / "lmod"
        lmod.write_text(LMOD.replace('if name.startswith("EESSI/"):', 'if False:'))
        run = tool(["plan", "--target", TARGET, "--module", "foss/2026.1"], env)
        self.assertEqual(run.returncode, 125)
        self.assertIn("Lmod could not load", run.stderr)
        self.assertEqual(run.stdout, "")

    def test_plan_refuses_a_missing_target_and_a_bad_one(self):
        run = tool(["plan", "--target", f"{ARCH}/amd/zen9"], self.env)
        self.assertEqual(run.returncode, 2)
        self.assertIn("has no target", run.stderr)
        run = tool(["plan", "--target", "icelake"], self.env)
        self.assertEqual(run.returncode, 2)
        self.assertIn("is a path such as", run.stderr)
        run = tool(["plan"], self.env)
        self.assertEqual(run.returncode, 2)

    def test_plan_needs_the_repository(self):
        run = tool(["plan", "--target", TARGET], dict(self.env, EESSI_CVMFS_REPO=str(self.root / "absent")))
        self.assertEqual(run.returncode, 2)
        self.assertIn("run plan where EESSI", run.stderr)


@unittest.skipUnless(binary.ZIG, "mirror is part of the Zig build")
class MirrorMissing(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.copy = self.root / "copy"
        (self.copy / "versions" / "v" / "init").mkdir(parents=True)
        (self.copy / "host_injections").symlink_to("/opt/absent-on-purpose")
        self.plan = self.root / "full.plan"
        self.plan.write_text("defaults\nhost_injections\nversions/v/init\nversions/v/software/Rust\n")
        self.env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}

    def tearDown(self):
        self.tmp.cleanup()

    def test_missing_lists_what_the_copy_lacks_in_plan_order(self):
        run = tool(["missing", "--plan", str(self.plan), "--mirror", str(self.copy)], self.env)
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertEqual(run.stdout.splitlines(), ["defaults", "versions/v/software/Rust"])
        self.assertIn("2 of 4 paths", run.stderr)

    def test_a_dangling_link_counts_as_held(self):
        run = tool(["missing", "--plan", str(self.plan), "--mirror", str(self.copy)], self.env)
        self.assertNotIn("host_injections", run.stdout)

    def test_a_complete_copy_exits_0_and_lists_nothing(self):
        (self.copy / "defaults").mkdir()
        (self.copy / "versions" / "v" / "software" / "Rust").mkdir(parents=True)
        run = tool(["missing", "--plan", str(self.plan)], dict(self.env, EB_LOCAL_MIRROR=str(self.copy)))
        self.assertEqual((run.returncode, run.stdout), (0, ""), run.stderr)
        self.assertIn("0 of 4 paths", run.stderr)

    def test_the_output_file_is_a_plan_sync_reads(self):
        run = tool(["missing", "--plan", str(self.plan), "--mirror", str(self.copy), "--output", "topup.plan"],
                   self.env, cwd=self.root)
        self.assertEqual((run.returncode, run.stdout), (1, ""), run.stderr)
        self.assertEqual((self.root / "topup.plan").read_text(), "defaults\nversions/v/software/Rust\n")

    def test_missing_refuses_without_a_plan_or_a_copy(self):
        run = tool(["missing", "--mirror", str(self.copy)], self.env)
        self.assertEqual(run.returncode, 2)
        run = tool(["missing", "--plan", str(self.plan)], self.env)
        self.assertEqual(run.returncode, 2)
        self.assertIn("EB_LOCAL_MIRROR", run.stderr)
        run = tool(["missing", "--plan", str(self.plan), "--mirror", str(self.root / "absent")], self.env)
        self.assertEqual(run.returncode, 2)
        bad = self.root / "bad.plan"
        bad.write_text("../etc\n")
        run = tool(["missing", "--plan", str(bad), "--mirror", str(self.copy)], self.env)
        self.assertEqual(run.returncode, 2)
        self.assertIn("not a path inside the repository", run.stderr)


@unittest.skipUnless(binary.ZIG, "mirror is part of the Zig build")
class MirrorSync(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        (self.repo / "versions" / "v" / "init").mkdir(parents=True)
        (self.repo / "versions" / "v" / "init" / "bash").write_text("init\n")
        (self.repo / "secret").write_text("not listed\n")
        self.env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "EESSI_CVMFS_REPO": str(self.repo)}

    def tearDown(self):
        self.tmp.cleanup()

    def plan(self, text):
        path = self.root / "p.plan"
        path.write_text(text)
        return str(path)

    def test_a_plan_line_outside_the_repository_is_refused(self):
        for line in ("/etc/passwd", "versions/../../etc", "versions//v", "./versions"):
            run = tool(["sync", "--plan", self.plan(line + "\n"), str(self.root / "out")], self.env)
            self.assertEqual(run.returncode, 2, line)
            self.assertIn("not a path inside the repository", run.stderr)
        self.assertFalse((self.root / "out").exists())

    def test_the_tar_stream_holds_only_the_listed_paths(self):
        run = subprocess.run([binary.ZIG, "mirror", "sync", "--plan", self.plan("versions/v/init\n"), "-"],
                             env=self.env, capture_output=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        tar = self.root / "out.tar"
        tar.write_bytes(run.stdout)
        with tarfile.open(tar) as t:
            names = t.getnames()
        self.assertIn("versions/v/init/bash", names)
        self.assertNotIn("secret", names)

    def test_a_plan_line_tar_would_read_as_an_option_is_refused(self):
        other = self.root / "other"
        other.mkdir()
        (other / "key").write_text("private\n")
        for line in (f"--directory={other}", "-C", "--files-from=/etc/hostname", "-versions"):
            for dest in ("-", str(self.root / "out")):
                run = subprocess.run([binary.ZIG, "mirror", "sync", "--plan", self.plan(f"{line}\nkey\n"), dest],
                                     env=self.env, capture_output=True)
                self.assertEqual(run.returncode, 2, line)
                self.assertEqual(run.stdout, b"", line)
                self.assertIn(b"not a path inside the repository", run.stderr)
            run = tool(["missing", "--plan", self.plan(line + "\n"), "--mirror", str(self.repo)], self.env)
            self.assertEqual(run.returncode, 2, line)
        self.assertFalse((self.root / "out").exists())
        # A dash inside a path is a name like any other.
        (self.repo / "versions" / "v" / "-dash").mkdir()
        (self.repo / "versions" / "v" / "-dash" / "file").write_text("x\n")
        run = subprocess.run([binary.ZIG, "mirror", "sync", "--plan", self.plan("versions/v/-dash\n"), "-"],
                             env=self.env, capture_output=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        tar = self.root / "dash.tar"
        tar.write_bytes(run.stdout)
        with tarfile.open(tar) as t:
            self.assertIn("versions/v/-dash/file", t.getnames())

    def stand_in(self, name):
        """An environment with a stand-in for `name` first on PATH, which
        records its arguments and the list of files it is given."""
        bindir = self.root / "bin"
        bindir.mkdir(exist_ok=True)
        tool_path = bindir / name
        tool_path.write_text(textwrap.dedent(f"""\
            #!{sys.executable}
            import json, sys
            args = sys.argv[1:]
            lists = [a.split("=", 1)[1] for a in args if a.startswith("--files-from=")]
            if "-T" in args:
                lists.append(args[args.index("-T") + 1])
            json.dump({{"args": args, "list": lists[0], "lines": open(lists[0]).read()}},
                      open({str(self.root / "seen.json")!r}, "w"))
        """))
        tool_path.chmod(0o755)
        return dict(self.env, PATH=f"{bindir}:{self.env['PATH']}")

    def test_tar_and_rsync_read_the_checked_lines_and_not_the_plan_file(self):
        plan = self.plan("versions/v/init\nversions/v\n")
        for name, dest in (("tar", "-"), ("rsync", str(self.root / "out"))):
            with self.subTest(program=name):
                run = tool(["sync", "--plan", plan, dest], self.stand_in(name))
                self.assertEqual(run.returncode, 0, run.stderr)
                seen = json.loads((self.root / "seen.json").read_text())
                self.assertEqual(seen["lines"], "versions/v/init\nversions/v\n")
                self.assertNotEqual(seen["list"], plan)
                self.assertNotIn(plan, " ".join(seen["args"]))
                self.assertRegex(seen["list"], r"^/proc/self/fd/\d+$")
                if name == "tar":
                    # The option comes before the list it applies to.
                    self.assertLess(seen["args"].index("--verbatim-files-from"), seen["args"].index("-T"))

    def test_sync_needs_a_plan_and_one_destination(self):
        self.assertEqual(tool(["sync", "out"], self.env).returncode, 2)
        self.assertEqual(tool(["sync", "--plan", self.plan("versions\n")], self.env).returncode, 2)
        self.assertEqual(tool(["sync", "--plan", self.plan("versions\n"), "a", "b"], self.env).returncode, 2)
        self.assertEqual(tool(["sync", "--plan", self.plan("\n"), "a"], self.env).returncode, 2)


@unittest.skipUnless(binary.ZIG, "mirror is part of the Zig build")
@unittest.skipUnless(user_namespaces(), "this host does not allow unprivileged user namespaces")
class MirrorExec(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.mirror = self.root / "mirror"
        (self.mirror / "versions" / "v").mkdir(parents=True)
        (self.mirror / "versions" / "v" / "hello").write_text("from the mirror\n")
        # A top-level name no host has, so the test needs no /cvmfs.
        self.repo = "/eb-local-mirror-test/software.eessi.io"
        self.env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(self.root),
                    "EESSI_CVMFS_REPO": self.repo, "TMPDIR": str(self.root)}

    def tearDown(self):
        self.tmp.cleanup()

    def run_in(self, *command, cwd=None):
        return tool(["exec", "--mirror", str(self.mirror), "--", *command], self.env, cwd=cwd)

    def test_the_mirror_is_read_only_at_the_repository_path(self):
        run = self.run_in("cat", f"{self.repo}/versions/v/hello")
        self.assertEqual((run.returncode, run.stdout), (0, "from the mirror\n"), run.stderr)
        run = self.run_in("touch", f"{self.repo}/versions/v/new")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("Read-only", run.stderr)
        self.assertFalse((self.mirror / "versions" / "v" / "new").exists())

    def test_the_command_keeps_uid_directory_and_status(self):
        self.assertEqual(self.run_in("id", "-u").stdout.strip(), str(os.getuid()))
        self.assertEqual(self.run_in("pwd", cwd=self.root).stdout.strip(), str(self.root))
        self.assertEqual(self.run_in("sh", "-c", "exit 7").returncode, 7)
        self.assertEqual(self.run_in("sh", "-c", "kill -TERM $$").returncode, 128 + 15)

    def test_the_host_tree_is_unchanged_and_nothing_is_left(self):
        run = self.run_in("ls", "-A", "/")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(set(run.stdout.split()), set(os.listdir("/")) | {"eb-local-mirror-test"})
        self.assertFalse(Path("/eb-local-mirror-test").exists())
        self.assertEqual(self.staging(), [])

    def test_an_empty_mount_point_at_the_repository_path_is_covered(self):
        # A CernVM-FS client that does not mount this repository leaves an
        # empty directory there; the copy goes over it.
        empty = self.root / "empty-mount-point"
        empty.mkdir()
        run = tool(["exec", "--mirror", str(self.mirror), "--", "cat", f"{empty}/versions/v/hello"],
                   dict(self.env, EESSI_CVMFS_REPO=str(empty)))
        self.assertEqual((run.returncode, run.stdout), (0, "from the mirror\n"), run.stderr)
        self.assertEqual(list(empty.iterdir()), [])

    def staging(self):
        return [p for p in self.root.iterdir() if p.name.startswith("eb-local-mirror.")]

    def test_the_staging_directory_is_empty_from_inside(self):
        # The new root binds the host's TMPDIR whole; the staging tmpfs under
        # it must not show up there as a second, writable view of the root.
        run = self.run_in("sh", "-c", f'for d in {self.root}/eb-local-mirror.*; do ls -A "$d"; done')
        self.assertEqual((run.returncode, run.stdout), (0, ""), run.stderr)

    def test_a_term_to_exec_reaches_the_command_and_is_cleaned_up(self):
        child = subprocess.Popen([binary.ZIG, "mirror", "exec", "--mirror", str(self.mirror), "--", "sleep", "60"],
                                 env=self.env, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 30
            while not children_named(child.pid, "sleep") and time.monotonic() < deadline:
                time.sleep(0.05)
            child.send_signal(signal.SIGTERM)
            self.assertEqual(child.wait(timeout=30), 128 + signal.SIGTERM, child.stderr.read())
        finally:
            child.kill()
            child.wait()
            child.stderr.close()
        self.assertEqual(self.staging(), [])

    def test_a_symlinked_ancestor_of_the_repository_is_followed(self):
        real = self.root / "realparent"
        real.mkdir()
        (real / "note").write_text("noted\n")
        link = self.root / "linkparent"
        link.symlink_to(real.name)
        repo = link / "software.eessi.io"
        # The staging directory is not a sibling of the link, so this is the
        # open of the symlink and not the bind of the staging tmpfs.
        vard = self.root / "vartmp"
        vard.mkdir()
        env = dict(self.env, EESSI_CVMFS_REPO=str(repo), TMPDIR=str(vard))
        run = tool(["exec", "--mirror", str(self.mirror), "--", "cat", f"{repo}/versions/v/hello"], env)
        self.assertEqual((run.returncode, run.stdout), (0, "from the mirror\n"), run.stderr)

    def test_a_repository_under_tmpdir_keeps_the_other_entries(self):
        (self.root / "sibling.txt").write_text("sib\n")
        (self.root / "other").mkdir()
        (self.root / "other" / "f").write_text("f\n")
        repo = self.root / "repo"
        env = dict(self.env, EESSI_CVMFS_REPO=str(repo), TMPDIR=str(self.root))
        run = tool(["exec", "--mirror", str(self.mirror), "--", "sh", "-c",
                    f"cat {repo}/versions/v/hello; echo ---; cat {self.root}/sibling.txt; echo ---; cat {self.root}/other/f"],
                   env)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout, "from the mirror\n---\nsib\n---\nf\n")

    def test_a_term_at_spawn_leaves_no_staging_directory(self):
        for _ in range(20):
            child = subprocess.Popen(
                [binary.ZIG, "mirror", "exec", "--mirror", str(self.mirror), "--", "sleep", "60"],
                env=self.env, stderr=subprocess.DEVNULL)
            child.send_signal(signal.SIGTERM)
            try:
                child.wait(timeout=30)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
            self.assertEqual(self.staging(), [])

    def test_a_background_sleep_is_gone_when_exec_returns(self):
        pidfile = self.root / "sleep.pid"
        run = self.run_in("sh", "-c", f"sleep 30 & echo $! > {pidfile}")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("error while loading shared libraries", run.stderr)
        pid = int(pidfile.read_text().strip())
        self.assertFalse(Path(f"/proc/{pid}").exists())
        self.assertEqual(self.staging(), [])

    def test_term_reaches_a_shell_and_leaves_no_sleep(self):
        child = subprocess.Popen(
            [binary.ZIG, "mirror", "exec", "--mirror", str(self.mirror), "--", "sh", "-c", "sleep 30; true"],
            env=self.env, stderr=subprocess.DEVNULL)
        sleeps = []
        try:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                sleeps = []
                for sh in children_named(child.pid, "sh"):
                    sleeps.extend(children_named(sh, "sleep"))
                if sleeps:
                    break
                time.sleep(0.05)
            self.assertTrue(sleeps, "sleep did not start")
            child.send_signal(signal.SIGTERM)
            self.assertEqual(child.wait(timeout=30), 128 + signal.SIGTERM)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        for pid in sleeps:
            self.assertFalse(Path(f"/proc/{pid}").exists(), pid)
        self.assertEqual(self.staging(), [])

    def test_a_removed_working_directory_is_refused(self):
        gone = self.root / "gone"
        gone.mkdir()
        back = os.getcwd()
        os.chdir(gone)
        subprocess.run(["rmdir", str(gone)], check=True)
        try:
            marker = self.root / "ran"
            run = tool(["exec", "--mirror", str(self.mirror), "--", "sh", "-c", f"echo ran > {marker}"], self.env)
            self.assertEqual(run.returncode, 125, run.stderr)
            self.assertIn("cannot enter", run.stderr)
            self.assertIn(str(gone), run.stderr)
            self.assertIn("No such file", run.stderr)
            self.assertFalse(marker.exists())
        finally:
            os.chdir(back)

    def test_a_submount_of_the_mirror_is_read_only(self):
        extra = self.mirror / "versions" / "with space"
        extra.mkdir()
        repo_file = f"{self.repo}/versions/with space/f"
        repo_new = f"{self.repo}/versions/with space/new"
        inner = "cat {file}; touch {new}; echo TOUCH:$?".format(
            file=shlex.quote(repo_file), new=shlex.quote(repo_new))
        script = "\n".join([
            "set +e",
            f"mkdir -p {shlex.quote(str(extra))}",
            f"mount -t tmpfs t {shlex.quote(str(extra))}",
            "if test $? -ne 0; then echo NOMOUNT; exit 0; fi",
            f"echo secret > {shlex.quote(str(extra / 'f'))}",
            f"export PATH=/usr/bin:/bin HOME={shlex.quote(str(self.root))}",
            f"export EESSI_CVMFS_REPO={shlex.quote(self.repo)} TMPDIR={shlex.quote(str(self.root))}",
            f"{shlex.quote(binary.ZIG)} mirror exec --mirror {shlex.quote(str(self.mirror))} -- sh -c {shlex.quote(inner)}",
            "echo EXEC:$?",
        ])
        run = subprocess.run(["unshare", "-Urm", "bash", "-c", script], capture_output=True, text=True)
        if "NOMOUNT" in run.stdout:
            self.skipTest("this host does not let an unprivileged user mount in a user namespace")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("secret", run.stdout)
        self.assertIn("Read-only", run.stderr)
        self.assertIn("TOUCH:1", run.stdout)
        self.assertFalse((extra / "new").exists())

    def test_eb_local_mirror_names_the_copy_and_the_option_wins(self):
        run = tool(["exec", "--", "cat", f"{self.repo}/versions/v/hello"],
                   dict(self.env, EB_LOCAL_MIRROR=str(self.mirror)))
        self.assertEqual((run.returncode, run.stdout), (0, "from the mirror\n"), run.stderr)
        run = tool(["exec", "--mirror", str(self.mirror), "--", "cat", f"{self.repo}/versions/v/hello"],
                   dict(self.env, EB_LOCAL_MIRROR=str(self.root / "absent")))
        self.assertEqual(run.returncode, 0, run.stderr)
        run = tool(["exec", "--", "true"], self.env)
        self.assertEqual(run.returncode, 2)
        self.assertIn("EB_LOCAL_MIRROR", run.stderr)

    def test_exec_refuses_a_missing_mirror_and_a_mounted_repository(self):
        run = tool(["exec", "--mirror", str(self.root / "absent"), "--", "true"], self.env)
        self.assertEqual(run.returncode, 2)
        run = tool(["exec", "--mirror", str(self.root), "--", "true"], self.env)
        self.assertIn("holds no versions directory", run.stderr)
        live = self.root / "live"
        (live / "versions" / "v" / "init").mkdir(parents=True)
        run = tool(["exec", "--mirror", str(self.mirror), "--", "true"],
                   dict(self.env, EESSI_CVMFS_REPO=str(live), EESSI_VERSION="v"))
        self.assertEqual(run.returncode, 2)
        self.assertIn("already present", run.stderr)
        run = tool(["exec", "--mirror", str(self.mirror)], self.env)
        self.assertIn("name a command", run.stderr)


if __name__ == "__main__":
    unittest.main()
