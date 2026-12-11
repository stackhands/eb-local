#!/usr/bin/env python3
"""rebind: rewrite the trees that recorded the base directory of a forwarded
module, so that their files name the forwarder.

The trees are those of test_providers_cli. The end-to-end class compiles a
library in two versions and a program whose DT_RPATH names the base copy, and
reads which file the program mapped from /proc/self/maps. It needs a C compiler.
"""
import json
import re
import subprocess
import unittest

import binary
from elffix import elf
from test_forward_reach_cli import APP_C, CC, VAL_C, generation, mapped_identity, strict
from test_forwarders_cli import declared, forward, groups
from test_json_cli import load_schema, validate
from test_providers_cli import Fixture, install


def slashes(data):
    """DATA with each run of `/` as one: a shortened path is padded with them."""
    return re.sub(rb"/+", b"/", data)


@unittest.skipUnless(binary.ZIG, "rebind is a command of the Zig build")
class RebindFixture(Fixture):
    def setUp(self):
        super().setUp()
        self.base = self.provider("zlib", "1.3.1", files={"lib/libz.so.1": ""})
        self.live = forward(self.user, "zlib", "1.3.1", self.base)
        self.app = self.consumer(self.user, "app")

    def consumer(self, prefix, name):
        root = install(prefix, name, "1.0",
                       elfs={"lib/libapp.so": elf(runpath=f"{self.base}/lib", needed=["libz.so.1"])},
                       files={"lib/pkgconfig/app.pc": f"Libs: -L{self.base}/lib -lz\n",
                              "easybuild/build.log": f"linked with {self.base}/lib\n"})
        return root

    def group_of(self, name="app/1.0"):
        found = {}
        for consumers in groups(self.consumers("zlib/1.3.1")).values():
            if name in consumers:
                found[name] = consumers[name][0]
        return found.get(name)


class Rebind(RebindFixture):
    def test_a_tree_that_bound_to_the_base_copy_names_the_forwarder_afterwards(self):
        self.assertEqual(self.group_of(), "bypass")
        size = (self.app / "lib" / "libapp.so").stat().st_size
        run = self.run_tool("rebind", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("rewrote 1 ELF file(s), 0 other binary file(s), 1 text file(s)", run.stdout)
        self.assertIn("rebound 1 of 1 tree(s)", run.stdout)
        data = (self.app / "lib" / "libapp.so").read_bytes()
        self.assertEqual(len(data), size, "the file keeps its size")
        self.assertNotIn(str(self.base).encode(), data)
        self.assertIn(f"{self.live}/lib".encode() + b"\0", slashes(data))
        self.assertEqual((self.app / "lib" / "pkgconfig" / "app.pc").read_text(), f"Libs: -L{self.live}/lib -lz\n")
        self.assertEqual(self.group_of(), "path")

    def test_the_build_log_keeps_what_the_build_did(self):
        self.run_tool("rebind", "zlib/1.3.1")
        self.assertEqual((self.app / "easybuild" / "build.log").read_text(), f"linked with {self.base}/lib\n")

    def test_a_second_run_finds_nothing_to_do(self):
        self.assertEqual(self.run_tool("rebind", "zlib/1.3.1").returncode, 0)
        run = self.run_tool("rebind", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("nothing to rebind", run.stdout)

    def test_dry_run_counts_the_files_and_changes_nothing(self):
        before = (self.app / "lib" / "libapp.so").read_bytes()
        run = self.run_tool("rebind", "zlib/1.3.1", "--dry-run")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("would rewrite 1 ELF file(s)", run.stdout)
        self.assertIn("would rebind 1 of 1 tree(s)", run.stdout)
        self.assertEqual((self.app / "lib" / "libapp.so").read_bytes(), before)
        self.assertEqual(self.group_of(), "bypass")

    def test_only_restricts_the_trees(self):
        other = self.consumer(self.user, "other")
        run = self.run_tool("rebind", "zlib/1.3.1", "--only", "other/1.0")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("rebound 1 of 1 tree(s)", run.stdout)
        self.assertNotIn(str(self.base).encode(), (other / "lib" / "libapp.so").read_bytes())
        self.assertIn(str(self.base).encode(), (self.app / "lib" / "libapp.so").read_bytes())
        self.assertEqual(self.group_of("other/1.0"), "path")
        self.assertEqual(self.group_of("app/1.0"), "bypass")

    def test_json_matches_the_schema(self):
        schema = load_schema("rebind.schema.json")
        for args, state in ((("--dry-run",), "would-rebind"), ((), "rebound")):
            doc = self.json("rebind", "zlib/1.3.1", *args)
            validate(doc, schema)
            declared(doc, schema)
            self.assertEqual(doc["kind"], "rebind")
            self.assertEqual((doc["forwarder"], doc["base"]), (str(self.live), str(self.base)))
            self.assertEqual([(t["module"], t["state"], t["elf_files"], t["text_files"]) for t in doc["trees"]],
                             [("app/1.0", state, 1, 1)])
        self.assertEqual(self.json("rebind", "zlib/1.3.1")["trees"], [])

    def long_prefix(self):
        """A user prefix whose paths are longer than the base paths, with the forwarder and a consumer."""
        long_user = self.root / ("u" * 40)
        long_user.mkdir()
        live = forward(long_user, "zlib", "1.3.1", self.base)
        return long_user, live, self.consumer(long_user, "app")

    def test_a_longer_forwarder_path_gets_a_run_path_relative_to_the_file(self):
        long_user, live, app = self.long_prefix()
        self.assertGreater(len(str(live)), len(str(self.base)))
        size = (app / "lib" / "libapp.so").stat().st_size
        doc = self.json("rebind", "zlib/1.3.1", "--dry-run", EB_LOCAL_PREFIX=str(long_user))
        self.assertEqual([(t["state"], t["run_path"]) for t in doc["trees"]], [("would-rebind", "origin")])
        run = self.run_tool("rebind", "zlib/1.3.1", EB_LOCAL_PREFIX=str(long_user))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("relative to each file ($ORIGIN)", run.stdout)
        data = (app / "lib" / "libapp.so").read_bytes()
        self.assertEqual(len(data), size, "the file keeps its size")
        self.assertNotIn(str(self.base).encode(), data)
        self.assertIn(b"$ORIGIN/../../../zlib/1.3.1/lib\0", slashes(data))
        self.assertEqual((app / "lib" / "pkgconfig" / "app.pc").read_text(), f"Libs: -L{live}/lib -lz\n")
        again = self.run_tool("rebind", "zlib/1.3.1", EB_LOCAL_PREFIX=str(long_user))
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertIn("nothing to rebind", again.stdout)

    def test_a_longer_path_is_refused_when_a_binary_names_the_base_outside_a_run_path(self):
        long_user, _, app = self.long_prefix()
        (app / "share").mkdir()
        (app / "share" / "table.bin").write_bytes(b"\0\1" + str(self.base).encode() + b"/share\0")
        before = (app / "lib" / "libapp.so").read_bytes()
        run = self.run_tool("rebind", "zlib/1.3.1", EB_LOCAL_PREFIX=str(long_user))
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("refused: the forwarder path is", run.stdout)
        self.assertIn("binary and not ELF", run.stdout)
        self.assertIn("eb-local forward-map --write", run.stdout)
        self.assertEqual((app / "lib" / "libapp.so").read_bytes(), before)
        self.assertEqual((app / "lib" / "pkgconfig" / "app.pc").read_text(), f"Libs: -L{self.base}/lib -lz\n")

    def test_a_longer_path_is_refused_when_an_elf_file_names_the_base_in_its_data(self):
        long_user, _, app = self.long_prefix()
        lib = app / "lib" / "libapp.so"
        lib.write_bytes(lib.read_bytes() + b"\0" + str(self.base).encode() + b"/share/data\0")
        before = lib.read_bytes()
        run = self.run_tool("rebind", "zlib/1.3.1", EB_LOCAL_PREFIX=str(long_user))
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("outside its run path", run.stdout)
        self.assertEqual(lib.read_bytes(), before)

    def test_a_tree_of_another_prefix_is_named_and_left_alone(self):
        forward(self.project, "zlib", "1.3.1", self.base)
        app = self.consumer(self.project, "papp")
        before = (app / "lib" / "libapp.so").read_bytes()
        run = self.run_tool("rebind", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual((app / "lib" / "libapp.so").read_bytes(), before)

    def test_dry_run_takes_no_lock_and_a_run_leaves_none_held(self):
        self.assertEqual(self.run_tool("rebind", "zlib/1.3.1", "--dry-run").returncode, 0)
        self.assertFalse((self.user / ".eb-local" / ".lock").exists())
        self.assertEqual(self.run_tool("rebind", "zlib/1.3.1").returncode, 0)
        again = self.run_tool("rebind", "zlib/1.3.1", EB_LOCAL_LOCK_TIMEOUT_MS="1000")
        self.assertEqual(again.returncode, 0, again.stderr)

    def test_usage_errors(self):
        for args, text in ((("rebind",), "rebind takes NAME/VERSION"),
                           (("rebind", "zlib"), "rebind takes NAME/VERSION; got 'zlib'"),
                           (("rebind", "zlib/1.3.1", "--write"), "rebind does not know '--write'"),
                           (("rebind", "GSL/2.8"), "is not a forwarder"),
                           (("rebind", "zlib/1.3.1", "--only", "none/1.0"), "--only none/1.0: no such tree")):
            run = self.run_tool(*args)
            self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
            self.assertIn(text, run.stderr)


TOOL_C = APP_C.replace("int mid(void);", "int val(void);").replace("mid()", "val()")


@unittest.skipUnless(binary.ZIG, "rebind is a command of the Zig build")
class Mapped(Fixture):
    """A program of the layer whose DT_RPATH names the base copy of libval."""

    def setUp(self):
        super().setUp()
        if not CC:
            reason = "no C compiler (cc or gcc) on PATH to build the libraries"
            if strict():
                self.fail(f"{reason} (EB_LOCAL_REQUIRE_TOOLS=1)")
            self.skipTest(reason)
        self.src = self.root / "src"
        self.src.mkdir()
        self.place_user()
        self.val_base = self.provider("val", "1.0")
        self.val_gen = generation(self.user, "val", "1.0", "g1")
        self.v1 = self.library(self.val_base, 1)
        self.v2 = self.library(self.val_gen, 2)
        self.tool_root = install(self.user, "tool", "1.0")
        (self.src / "tool.c").write_text(TOOL_C)
        (self.tool_root / "bin").mkdir()
        self.tool = self.tool_root / "bin" / "tool"
        self.cc("-o", self.tool, self.src / "tool.c", self.v1, "-Wl,--disable-new-dtags", f"-Wl,-rpath,{self.val_base}/lib")
        self.live = forward(self.user, "val", "1.0", self.val_gen)
        self.id1 = mapped_identity(self.v1)
        self.id2 = mapped_identity(self.v2)

    def place_user(self):
        """The prefix of the class; a subclass moves it."""

    def cc(self, *args):
        run = subprocess.run([CC, *map(str, args)], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)

    def library(self, root, value):
        source = self.src / f"val{value}.c"
        source.write_text(VAL_C % value)
        (root / "lib").mkdir(exist_ok=True)
        out = root / "lib" / "libval.so.1"
        self.cc("-shared", "-fPIC", "-Wl,-soname,libval.so.1", "-o", out, source)
        return out

    def run_tool_program(self):
        run = subprocess.run([str(self.tool)], env={"PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        lines = run.stdout.splitlines()
        self.assertEqual(len(lines), 2, run.stdout)
        fields = lines[1].split(None, 5)
        return int(lines[0].split()[1]), (fields[3], fields[4])

    def test_the_program_loads_the_forwarder_copy_after_a_rebind_and_follows_a_switch(self):
        self.assertEqual(self.run_tool_program(), (1, self.id1))
        mode = self.tool.stat().st_mode
        run = self.run_tool("rebind", "val/1.0")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.tool.stat().st_mode, mode)
        self.assertEqual(self.run_tool_program(), (2, self.id2))
        self.live.unlink()
        self.live.symlink_to(self.val_base)
        self.assertEqual(self.run_tool_program(), (1, self.id1))

    def test_a_read_only_tree_is_rewritten_and_left_read_only(self):
        for path in (self.tool, self.tool.parent, self.tool_root):
            path.chmod(0o555)
        self.addCleanup(lambda: [p.chmod(0o755) for p in (self.tool_root, self.tool.parent, self.tool)])
        run = self.run_tool("rebind", "val/1.0")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.tool.parent.stat().st_mode & 0o777, 0o555)
        self.assertEqual(self.tool.stat().st_mode & 0o777, 0o555)
        self.assertEqual(self.run_tool_program(), (2, self.id2))



class MappedLongPrefix(Mapped):
    """The same program in a prefix whose paths are longer than the base paths."""

    def place_user(self):
        self.user = self.root / ("u" * 60)
        self.user.mkdir()
        self.env["EB_LOCAL_PREFIX"] = str(self.user)

    def test_the_run_path_is_relative_to_the_program(self):
        self.assertGreater(len(str(self.live)), len(str(self.val_base)))
        run = self.run_tool("rebind", "val/1.0")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(b"$ORIGIN/../../../val/1.0/lib\0", slashes(self.tool.read_bytes()))
        self.assertEqual(self.run_tool_program(), (2, self.id2))


if __name__ == "__main__":
    unittest.main()
