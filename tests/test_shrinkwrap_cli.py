#!/usr/bin/env python3
"""shrinkwrap and image-exec against a fixture EESSI tree and stand-in tools.

The fixture's init defines a module command that loads App/1.0, which needs
Dep/2.0, and sets EBROOT*, _LMFILES_ and LOADEDMODULES as Lmod does. The
stand-in cvmfs_shrinkwrap copies what its spec names out of the fixture,
mksquashfs packs that copy as a tar file, and singularity records its
arguments, so each step's input is checked where the real one would read it.
"""
import hashlib
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import unittest

import binary
from test_storage import StorageFixture

TARGET = "x86_64/intel/cascadelake"
T = f"/versions/2026.06/software/linux/{TARGET}"
CLOSURE = [
    "/versions/2026.06/compat/linux/x86_64/*",
    "/versions/2026.06/init/*",
    f"{T}/.lmod/SitePackage.lua",
    f"{T}/.lmod/lmodrc.lua",
    f"{T}/modules/all/App/1.0.lua",
    f"{T}/modules/all/Dep/2.0.lua",
    f"{T}/software/App/1.0/*",
    f"{T}/software/Dep/2.0/*",
]

INIT = r'''
_repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)
_v=2026.06
export EESSI_SOFTWARE_SUBDIR=${EESSI_SOFTWARE_SUBDIR_OVERRIDE:-x86_64/generic}
_t=$_repo/versions/$_v/software/linux/$EESSI_SOFTWARE_SUBDIR
export LOADEDMODULES=EESSI/$_v
export _LMFILES_=$_repo/versions/$_v/init/modules/EESSI/$_v.lua
_add() {
    case ":$LOADEDMODULES:" in *":$1:"*) return ;; esac
    export LOADEDMODULES=$LOADEDMODULES:$1
    export _LMFILES_=$_LMFILES_:$_t/modules/all/$1.lua
    export "EBROOT$2=${3:-$_t/software/$1}"
}
module() {
    [ "$1" = load ] || return 1
    shift
    for m in "$@"; do
        case $m in
            App|App/1.0) _add Dep/2.0 DEP; _add App/1.0 APP ;;
            Dep|Dep/2.0) _add Dep/2.0 DEP ;;
            Mine|Mine/1.0) _add Mine/1.0 MINE /home/alice/eessi/software/Mine/1.0 ;;
            *) echo "Lmod has detected the following error: The following module(s) are unknown: \"$m\"" >&2; return 1 ;;
        esac
    done
}
'''

FAKE_SHRINKWRAP = f'#!{sys.executable}\n' + r'''import os, shutil, sys
from pathlib import Path
args = sys.argv[1:]
log = Path(os.environ["FAKE_LOG"])
log.write_text("\n".join(args) + "\n")
opt = {args[i]: args[i + 1] for i in range(0, len(args) - 1, 2)}
source = Path(os.environ["FAKE_SOURCE"])
dest = Path(opt["-x"]) / opt["-r"]
for line in Path(opt["-t"]).read_text().splitlines():
    tree = line.endswith("/*")
    rel = line[1:-2] if tree else line[1:]
    src, dst = source / rel, dest / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    if tree:
        shutil.copytree(src, dst)
    else:
        shutil.copy2(src, dst)
'''

FAKE_MKSQUASHFS = f'#!{sys.executable}\n' + r'''import sys, tarfile
src, dst = sys.argv[1], sys.argv[2]
with tarfile.open(dst, "w") as t:
    t.add(src, arcname=".")
'''

FAKE_RUNTIME = r'''#!/bin/sh
printf '%s\n' "$@" "override=${EESSI_SOFTWARE_SUBDIR_OVERRIDE-unset}" > "$FAKE_LOG"
exit 7
'''


def tool(path, text):
    path.write_text(text)
    path.chmod(0o755)


@unittest.skipUnless(binary.ZIG, "shrinkwrap is part of the Zig build")
class Shrinkwrap(StorageFixture):
    def setUp(self):
        super().setUp()
        self.repo = self.root / "cvmfs" / "software.eessi.io"
        v = self.repo / "versions" / "2026.06"
        files = {
            "init/lmod/bash": INIT,
            "init/modules/EESSI/2026.06.lua": "-- EESSI\n",
            "compat/linux/x86_64/lib/ld-linux-x86-64.so.2": "loader\n",
            "compat/linux/aarch64/lib/ld-linux-aarch64.so.1": "loader\n",
            f"software/linux/{TARGET}/.lmod/lmodrc.lua": "-- rc\n",
            f"software/linux/{TARGET}/.lmod/SitePackage.lua": "-- site\n",
            f"software/linux/{TARGET}/.lmod/cache/spiderT.lua": "-- every module\n",
            f"software/linux/{TARGET}/modules/all/App/1.0.lua": "-- App\n",
            f"software/linux/{TARGET}/modules/all/Dep/2.0.lua": "-- Dep\n",
            f"software/linux/{TARGET}/modules/all/Other/3.0.lua": "-- Other\n",
            f"software/linux/{TARGET}/software/App/1.0/bin/app": "app\n",
            f"software/linux/{TARGET}/software/Dep/2.0/lib/libdep.so": "dep\n",
            f"software/linux/{TARGET}/software/Other/3.0/bin/other": "other\n",
            "software/linux/x86_64/amd/zen4/software/App/1.0/bin/app": "zen4 app\n",
        }
        for rel, text in files.items():
            (v / rel).parent.mkdir(parents=True, exist_ok=True)
            (v / rel).write_text(text)
        self.tools = self.root / "tools"
        self.tools.mkdir()
        self.keys = self.root / "keys"
        self.keys.mkdir()
        (self.keys / "eessi.io.pub").write_text("key\n")
        self.out = self.root / "images"
        self.out.mkdir()
        self.image = self.out / "eessi-2026.06-cascadelake-v1.sqfs"
        self.log = self.root / "tool-argv"
        self.env.update(PATH=str(self.tools), EESSI_CVMFS_REPO=str(self.repo),
                        FAKE_SOURCE=str(self.repo), FAKE_LOG=str(self.log))
        for name in ("CVMFS_HTTP_PROXY", "EB_LOCAL_KEEP_WORK", "EESSI_SOFTWARE_SUBDIR_OVERRIDE"):
            self.env.pop(name, None)
        self.env["EB_LOCAL_TEST_CVMFS_CONFIG"] = str(self.root / "no-cvmfs-etc")

    def run_tool(self, args, **extra):
        argv, env = binary.command(self.script, args, dict(self.env, **extra))
        return subprocess.run(argv, env=env, cwd=self.root, capture_output=True, text=True)

    def shrinkwrap(self, *extra, modules=("App/1.0",), **env):
        return self.run_tool(["shrinkwrap", *modules, "--cpu", TARGET, "--out", str(self.image),
                              "--keys-dir", str(self.keys), *extra], **env)

    def with_tools(self):
        tool(self.tools / "cvmfs_shrinkwrap", FAKE_SHRINKWRAP)
        tool(self.tools / "mksquashfs", FAKE_MKSQUASHFS)

    def assertNothingWritten(self):
        self.assertEqual(list(self.out.iterdir()), [])
        self.assertEqual([p.name for p in self.job.iterdir() if p.name.startswith("eb-local.")], [])

    def test_the_spec_is_the_closure_and_nothing_else(self):
        run = self.shrinkwrap("--dry-run")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(run.stdout.splitlines(), CLOSURE)
        for line in CLOSURE:
            rel = line[1:].removesuffix("/*")
            self.assertTrue((self.repo / rel).exists(), line)
        for left_out in ("Other", ".lmod/cache", "zen4", "aarch64"):
            self.assertNotIn(left_out, run.stdout)
        self.assertNothingWritten()

        dep_only = self.run_tool(["shrinkwrap", "Dep", "--cpu", TARGET, "--out", str(self.image), "--dry-run"])
        self.assertEqual(dep_only.returncode, 0, dep_only.stderr)
        self.assertEqual(dep_only.stdout.splitlines(), [line for line in CLOSURE if "App" not in line])

    def test_a_load_that_fails_or_leaves_the_repository_is_refused(self):
        unknown = self.shrinkwrap("--dry-run", modules=("Nope/1.0",))
        self.assertEqual(unknown.returncode, 2, unknown.stdout + unknown.stderr)
        self.assertIn(f"module load Nope/1.0 exited 4 with EESSI_SOFTWARE_SUBDIR_OVERRIDE={TARGET}; nothing was exported", unknown.stderr)
        self.assertIn("module(s) are unknown", unknown.stderr)
        mine = self.shrinkwrap("--dry-run", modules=("App/1.0", "Mine/1.0"))
        self.assertEqual(mine.returncode, 2, mine.stdout + mine.stderr)
        self.assertIn(f"EBROOTMINE=/home/alice/eessi/software/Mine/1.0 is outside {self.repo}", mine.stderr)
        absent = self.run_tool(["shrinkwrap", "App", "--cpu", "aarch64/neoverse_v1", "--out", str(self.image), "--dry-run"])
        self.assertEqual(absent.returncode, 2, absent.stdout + absent.stderr)
        self.assertIn("has no CPU target aarch64/neoverse_v1", absent.stderr)
        unmounted = self.shrinkwrap("--dry-run", EESSI_CVMFS_REPO=str(self.root / "missing"))
        self.assertEqual(unmounted.returncode, 2)
        self.assertIn("is not mounted at", unmounted.stderr)
        self.assertNothingWritten()

    def test_missing_tools_are_named_with_their_package(self):
        run = self.shrinkwrap()
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertIn("cvmfs_shrinkwrap is not on PATH; nothing was exported", run.stderr)
        self.assertIn("cvmfs-shrinkwrap package", run.stderr)
        self.assertIn("eb-local doctor --shrinkwrap", run.stderr)
        tool(self.tools / "cvmfs_shrinkwrap", FAKE_SHRINKWRAP)
        run = self.shrinkwrap()
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertIn("mksquashfs is not on PATH; nothing was exported", run.stderr)
        self.assertIn("squashfs-tools package", run.stderr)
        self.assertFalse(self.log.exists())
        self.assertNothingWritten()

    def test_the_tree_is_never_built_on_shared_storage(self):
        self.with_tools()
        shared = self.shrinkwrap(CONTROL_FSTYPE="nfs")
        self.assertEqual(shared.returncode, 2, shared.stdout + shared.stderr)
        self.assertIn(f"the node-local mount {self.job} is on nfs, not xfs; nothing was exported", shared.stderr)
        self.assertFalse(self.log.exists())
        cache = self.job / "cache"
        local = self.shrinkwrap("--workstation", CONTROL_FSTYPE="nfs", XDG_CACHE_HOME=str(cache))
        self.assertEqual(local.returncode, 2, local.stdout + local.stderr)
        self.assertIn("is on nfs, which is memory-backed, network or shared storage; nothing was exported", local.stderr)
        self.assertFalse(self.log.exists())
        self.assertNothingWritten()

    def test_an_image_and_its_manifest_round_trip(self):
        self.with_tools()
        run = self.shrinkwrap()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        manifest_path = Path(f"{self.image}.manifest")
        self.assertEqual(sorted(p.name for p in self.out.iterdir()), [self.image.name, manifest_path.name])
        manifest = json.loads(manifest_path.read_text())
        data = self.image.read_bytes()
        self.assertEqual(manifest["sha256"], hashlib.sha256(data).hexdigest())
        self.assertEqual(manifest["size"], len(data))
        self.assertEqual(manifest["image"], self.image.name)
        self.assertEqual(manifest["spec"], CLOSURE)
        self.assertEqual(manifest["modules"], ["App/1.0"])
        self.assertEqual(manifest["loaded"], ["EESSI/2026.06", "Dep/2.0", "App/1.0"])
        self.assertEqual((manifest["eessi_version"], manifest["cpu_target"], manifest["repository"]),
                         ("2026.06", TARGET, "software.eessi.io"))
        self.assertIn(f"sha256 {manifest['sha256']}", run.stdout)

        argv = self.log.read_text().splitlines()
        opt = {argv[i]: argv[i + 1] for i in range(0, len(argv) - 1, 2)}
        self.assertEqual(opt["-r"], "software.eessi.io")
        work = Path(opt["-x"]).parent
        self.assertEqual(work.parent, self.job)
        self.assertFalse(work.exists(), "the workspace is removed after a success")

        with tarfile.open(fileobj=io.BytesIO(data)) as t:
            names = set(t.getnames())
        self.assertIn(f".{T}/software/App/1.0/bin/app", names)
        self.assertNotIn(f".{T}/software/Other/3.0/bin/other", names)

        again = self.shrinkwrap()
        self.assertEqual(again.returncode, 2, again.stdout + again.stderr)
        self.assertIn(f"{self.image} exists; nothing was exported", again.stderr)
        self.assertEqual(self.image.read_bytes(), data)

        tool(self.tools / "singularity", FAKE_RUNTIME)
        container = self.root / "client.sif"
        container.write_text("sif\n")
        env = {"EESSI_CVMFS_REPO": ""}
        ran = self.run_tool(["image-exec", str(self.image), "--container", str(container), "--verify",
                             "--", "ninja", "--version"], **env)
        self.assertEqual(ran.returncode, 7, ran.stdout + ran.stderr)
        self.assertEqual(self.log.read_text().splitlines(), [
            "exec", "--bind", f"{self.image}:/cvmfs/software.eessi.io:image-src=/", str(container),
            "ninja", "--version", f"override={TARGET}"])
        chosen = self.run_tool(["image-exec", str(self.image), "--container", str(container), "--", "true"],
                               EESSI_SOFTWARE_SUBDIR_OVERRIDE="x86_64/generic", **env)
        self.assertEqual(chosen.returncode, 7, chosen.stderr)
        self.assertEqual(self.log.read_text().splitlines()[-1], "override=x86_64/generic")

        self.log.unlink()
        with self.image.open("ab") as f:
            f.write(b"x")
        tampered = self.run_tool(["image-exec", str(self.image), "--container", str(container), "--verify",
                                  "--", "true"], **env)
        self.assertEqual(tampered.returncode, 2, tampered.stdout + tampered.stderr)
        self.assertIn(f"records sha256 {manifest['sha256']}", tampered.stderr)
        self.assertFalse(self.log.exists())

    def test_image_exec_says_why_it_cannot_run(self):
        self.image.write_bytes(b"image")
        container = self.root / "client.sif"
        container.write_text("sif\n")
        none = self.run_tool(["image-exec", str(self.image), "--container", str(container), "--", "true"])
        self.assertEqual(none.returncode, 2, none.stdout + none.stderr)
        self.assertIn("neither singularity nor apptainer is on PATH; nothing was run", none.stderr)
        bare = self.run_tool(["image-exec", str(self.image), "--", "true"])
        self.assertEqual(bare.returncode, 2)
        self.assertIn("image-exec needs --container SIF", bare.stderr)
        missing = self.run_tool(["image-exec", str(self.root / "gone.sqfs"), "--container", str(container), "--", "true"])
        self.assertEqual(missing.returncode, 2)
        self.assertIn("gone.sqfs", missing.stderr)
        no_cmd = self.run_tool(["image-exec", str(self.image), "--container", str(container)])
        self.assertEqual(no_cmd.returncode, 2)
        self.assertIn("image-exec needs a command after --", no_cmd.stderr)
        unverified = self.run_tool(["image-exec", str(self.image), "--container", str(container), "--verify", "--", "true"])
        self.assertEqual(unverified.returncode, 2)
        self.assertIn(f"cannot read {self.image}.manifest", unverified.stderr)

    def test_doctor_reports_the_image_tools_only_when_asked(self):
        plain = self.run_tool(["doctor"])
        self.assertNotIn("cvmfs_shrinkwrap", plain.stdout)
        self.with_tools()
        run = self.run_tool(["doctor", "--shrinkwrap"])
        self.assertIn(run.returncode, (0, 1), run.stderr)
        exe = self.tools / "cvmfs_shrinkwrap"
        self.assertIn(f"ok   cvmfs_shrinkwrap is {exe}: eb-local shrinkwrap exports with it", run.stdout)
        self.assertIn(f"ok   mksquashfs is {self.tools / 'mksquashfs'}: eb-local shrinkwrap packs images with it", run.stdout)
        self.assertIn("info squashfuse is not on PATH; an image is mounted only through singularity or apptainer", run.stdout)
        self.assertIn("warn neither singularity nor apptainer is on PATH", run.stdout)
        self.assertRegex(run.stdout, r"(ok   /dev/fuse can be opened|info /dev/fuse cannot be opened)")
        shutil.rmtree(self.tools)
        self.tools.mkdir()
        bare = self.run_tool(["doctor", "--shrinkwrap"])
        self.assertIn("info cvmfs_shrinkwrap is not on PATH; eb-local shrinkwrap needs it: install the cvmfs-shrinkwrap package", bare.stdout)


if __name__ == "__main__":
    unittest.main()
