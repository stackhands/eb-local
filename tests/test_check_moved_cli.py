#!/usr/bin/env python3
"""eb-local check: which copy of a module each needed library comes from.

A module can be installed in the user prefix, the site tree and the base. A
program records a path when it is built, and `module load` picks a name when
it runs, so the two can name different copies. The trees are built on disk the
way test_providers_cli builds them, with tiny ELF files from elffix; the site
tree has no CPU target in its path, and the base is a directory named by
EESSI_CVMFS_REPO.
"""
import json
import platform
import struct
import unittest

import binary
from elffix import elf
from test_forwarders_cli import declared, forward
from test_json_cli import load_schema, validate
from test_providers_cli import Fixture, TARGET, install, tree

EM = {"aarch64": 183, "x86_64": 62}


def host_elf(**kw):
    """An elffix file for the machine the tests run on, so its architecture is no problem."""
    raw = bytearray(elf(**kw))
    struct.pack_into("<H", raw, 18, EM.get(platform.machine(), 62))
    return bytes(raw)


LIB = "libdemo.so.1"


@unittest.skipUnless(binary.ZIG, "check is a command of the Zig build")
class Moved(Fixture):
    def setUp(self):
        super().setUp()
        self.site = self.root / "sw" / "arch" / "2026"
        (self.site / "modules" / "all").mkdir(parents=True)
        (self.site / "software").mkdir()
        self.env["EESSI_SITE_SOFTWARE_PATH"] = str(self.site)
        self.base = self.provider("Demo", "1.0", elfs={f"lib/{LIB}": host_elf()})

    def site_install(self, name, version, lib):
        mod = self.site / "modules" / "all" / name / f"{version}.lua"
        mod.parent.mkdir(parents=True, exist_ok=True)
        mod.write_text("-- module\n")
        root = self.site / "software" / name / version
        (root / "lib").mkdir(parents=True)
        (root / "lib" / lib).write_bytes(host_elf())
        return root

    def program(self, rpath, needed=(LIB,), name="prog"):
        prog = self.root / name
        prog.write_bytes(host_elf(needed=list(needed), rpath=str(rpath)))
        return prog

    def check(self, *args, **extra):
        return self.run_tool("check", *args, **extra)

    def findings(self, *args):
        run = self.check(*args, "--json")
        doc = json.loads(run.stdout)
        schema = load_schema("check.schema.json")
        validate(doc, schema)
        declared(doc, schema)
        return run, doc

    def test_a_library_of_the_copy_module_load_gives_has_no_finding(self):
        site = self.site_install("Demo", "1.0", LIB)
        plain = self.root / "plain" / "lib"
        plain.mkdir(parents=True)
        (plain / "libplain.so.1").write_bytes(host_elf())
        prog = self.program(f"{site}/lib:{plain}", needed=(LIB, "libplain.so.1"))
        run = self.check(prog)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(f"  needs    {LIB} => {site}/lib/{LIB}   [RPATH]\n", run.stdout)
        for word in ("warning:", "note:", "fix:"):
            self.assertNotIn(word, run.stdout)
        self.assertTrue(run.stdout.endswith("eb-local check: no problems\n"), run.stdout)

        quiet = self.check(prog, "--quiet")
        self.assertEqual((quiet.returncode, quiet.stdout), (0, "eb-local check: no problems\n"), quiet.stderr)

        run, doc = self.findings(prog)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(doc["warning_count"], 0)
        self.assertEqual(doc["files"][0]["findings"], [])

    def test_a_library_of_the_base_copy_that_the_site_replaced_is_a_warning(self):
        # Case B: the site built its own Demo/1.0; a program built before that
        # keeps the base library, and exits 0.
        site = self.site_install("Demo", "1.0", LIB)
        prog = self.program(self.base / "lib")
        warning = (
            f"{LIB}: this file runs the base copy of Demo/1.0, {self.base}, "
            f"while module load Demo/1.0 gives the site copy, {site}"
        )
        run = self.check(prog)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(
            f"  needs    {LIB} => {self.base}/lib/{LIB}   [RPATH]\n"
            f"  warning: {warning}\n"
            "  fix: build it again with Demo/1.0 loaded\n"
            "eb-local check: no problems, 1 warning(s)\n",
            run.stdout,
        )

        # --quiet still names the file and the warning.
        quiet = self.check(prog, "--quiet")
        self.assertEqual(quiet.returncode, 0, quiet.stdout + quiet.stderr)
        self.assertIn(f"{prog}: ", quiet.stdout)
        self.assertIn(f"  warning: {warning}\n", quiet.stdout)
        self.assertNotIn("needs", quiet.stdout)

        # --strict makes it a problem.
        strict = self.check(prog, "--strict")
        self.assertEqual(strict.returncode, 1, strict.stdout + strict.stderr)
        self.assertIn(f"  problem: {warning}\n  fix: build it again with Demo/1.0 loaded\n", strict.stdout)
        self.assertTrue(strict.stdout.endswith("eb-local check: 1 problem(s)\n"), strict.stdout)

        run, doc = self.findings(prog)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual((doc["problem_count"], doc["warning_count"]), (0, 1))
        self.assertEqual(doc["files"][0]["problems"], [])
        self.assertEqual(doc["files"][0]["findings"], [{
            "library": LIB,
            "kind": "old-copy",
            "module": "Demo/1.0",
            "root": str(self.base),
            "layer": "base",
            "other_root": str(site),
            "other_layer": "site",
            "forwarder": None,
            "fix": "build it again with Demo/1.0 loaded",
            "text": warning,
        }])
        run, doc = self.findings(prog, "--strict")
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertEqual((doc["problem_count"], doc["warning_count"]), (1, 0))
        self.assertEqual(doc["files"][0]["problems"], [warning])
        self.assertEqual(doc["files"][0]["findings"][0]["kind"], "old-copy")

    def test_a_copy_in_the_user_prefix_hides_the_base_copy_too(self):
        mine = install(self.user, "Demo", "1.0", elfs={f"lib/{LIB}": host_elf()})
        run = self.check(self.program(self.base / "lib"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(
            f"  warning: {LIB}: this file runs the base copy of Demo/1.0, {self.base}, "
            f"while module load Demo/1.0 gives the user copy, {mine}\n"
            "  fix: build it again with Demo/1.0 loaded\n",
            run.stdout,
        )
        # The copy that hides it has no finding.
        own = self.check(self.program(mine / "lib", name="own"))
        self.assertEqual(own.returncode, 0, own.stdout + own.stderr)
        self.assertNotIn("warning:", own.stdout)
        self.assertTrue(own.stdout.endswith("eb-local check: no problems\n"), own.stdout)

    def test_a_run_path_into_a_copy_the_site_removed_names_where_the_module_is(self):
        # Case A: the site removed its Demo/1.0 because the base ships it.
        gone = self.site / "software" / "Demo" / "1.0"
        prog = self.program(gone / "lib")
        note = f"{LIB}: Demo/1.0 moved; {gone} is gone, and the base copy is {self.base}"
        run = self.check(prog)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(
            f"  needs    {LIB} => not found\n"
            f"  problem: NEEDED library {LIB} cannot be resolved for {prog}\n"
            f"  note: {note}\n"
            "  fix: build it again with Demo/1.0 loaded\n"
            "eb-local check: 1 problem(s)\n",
            run.stdout,
        )

        quiet = self.check(prog, "--quiet")
        self.assertEqual(quiet.returncode, 1, quiet.stdout + quiet.stderr)
        self.assertIn(f"  note: {note}\n  fix: build it again with Demo/1.0 loaded\n", quiet.stdout)

        run, doc = self.findings(prog)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertEqual((doc["problem_count"], doc["warning_count"]), (1, 0))
        found = doc["files"][0]["findings"]
        self.assertEqual(len(found), 1)
        self.assertEqual(
            (found[0]["kind"], found[0]["module"], found[0]["root"], found[0]["other_root"], found[0]["other_layer"]),
            ("moved", "Demo/1.0", str(gone), str(self.base), "base"),
        )
        self.assertEqual(found[0]["fix"], "build it again with Demo/1.0 loaded")

    def test_a_module_no_layer_has_is_said_to_be_gone(self):
        gone = self.site / "software" / "Lost" / "3.0"
        prog = self.program(gone / "lib64", needed=("liblost.so.3",))
        run = self.check(prog)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(
            f"  problem: NEEDED library liblost.so.3 cannot be resolved for {prog}\n"
            f"  note: liblost.so.3: {gone} is gone, and no layer this invocation knows has Lost/3.0\n"
            "eb-local check: 1 problem(s)\n",
            run.stdout,
        )
        self.assertNotIn("fix:", run.stdout)

    def test_adopt_is_the_fix_when_the_missing_path_is_the_live_path_of_the_prefix(self):
        live = tree(self.user) / "software" / "Demo" / "1.0"
        prog = self.program(live / "lib")
        run = self.check(prog)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(
            f"  note: {LIB}: Demo/1.0 moved; {live} is gone, and the base copy is {self.base}\n"
            "  fix: eb-local adopt Demo/1.0\n",
            run.stdout,
        )
        # For another CPU target than the shell's, the command names it.
        other = self.check(prog, EESSI_SOFTWARE_SUBDIR="x86_64/amd/zen3")
        self.assertEqual(other.returncode, 1, other.stdout + other.stderr)
        self.assertIn(f"  fix: eb-local adopt Demo/1.0 --target {TARGET}\n", other.stdout)

    def test_a_library_that_loads_through_a_forwarder_says_where_it_points(self):
        live = forward(self.user, "Demo", "1.0", self.base)
        prog = self.program(live / "lib")
        note = f"{LIB} loads through the forwarder {live} -> {self.base} (base)"
        run = self.check(prog)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(
            f"  needs    {LIB} => {live}/lib/{LIB}   [RPATH]\n"
            f"  note: {note}\n"
            "eb-local check: no problems\n",
            run.stdout,
        )
        self.assertNotIn("fix:", run.stdout)

        # It changes nothing about what loads, so --quiet leaves it out.
        quiet = self.check(prog, "--quiet")
        self.assertEqual((quiet.returncode, quiet.stdout), (0, "eb-local check: no problems\n"), quiet.stderr)

        run, doc = self.findings(prog)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(doc["warning_count"], 0)
        found = doc["files"][0]["findings"]
        self.assertEqual([f["kind"] for f in found], ["forwarder"])
        self.assertEqual(found[0]["forwarder"], {"link": str(self.base), "target": str(self.base), "target_kind": "base"})
        self.assertEqual((found[0]["root"], found[0]["layer"], found[0]["text"]), (str(live), "user", note))

    def test_a_file_that_names_the_base_copy_behind_a_forwarder_is_told_how_to_follow_it(self):
        live = forward(self.user, "Demo", "1.0", self.base)
        note = (
            f"{LIB}: this file names the base copy of Demo/1.0, {self.base}, and not the forwarder "
            f"module load Demo/1.0 gives, {live}; it keeps this copy when the forwarder is switched"
        )
        # A tree of the selected prefix is what rebind rewrites.
        app = install(self.user, "app", "1.0", elfs={"bin/app": host_elf(needed=[LIB], rpath=f"{self.base}/lib")})
        run = self.check(app / "bin" / "app")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(f"  note: {note}\n  fix: eb-local rebind Demo/1.0\neb-local check: no problems\n", run.stdout)
        # A program outside every tree is built again.
        loose = self.check(self.program(self.base / "lib"))
        self.assertEqual(loose.returncode, 0, loose.stdout + loose.stderr)
        self.assertIn(f"  note: {note}\n  fix: build it again with Demo/1.0 loaded\n", loose.stdout)

        # Once the forwarder leads to another copy, the base copy is an old one.
        gen = live.parent / ".1.0.g1"
        (gen / "lib").mkdir(parents=True)
        (gen / "lib" / LIB).write_bytes(host_elf())
        live.unlink()
        live.symlink_to(".1.0.g1")
        taken = self.check(app / "bin" / "app")
        self.assertEqual(taken.returncode, 0, taken.stdout + taken.stderr)
        self.assertIn(
            f"  warning: {LIB}: this file runs the base copy of Demo/1.0, {self.base}, "
            f"while module load Demo/1.0 gives the user copy, {live}\n"
            "  fix: eb-local rebind Demo/1.0\n"
            "eb-local check: no problems, 1 warning(s)\n",
            taken.stdout,
        )

    def test_a_forwarder_whose_target_is_gone_is_named(self):
        live = forward(self.user, "Demo", "1.0", self.base, link_text=".1.0.g9")
        prog = self.program(live / "lib")
        run = self.check(prog)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(
            f"  note: {LIB}: the forwarder {live} leads to {live.parent}/.1.0.g9, which does not exist\n",
            run.stdout,
        )

    def test_strict_does_not_go_with_static(self):
        run = self.check(self.program(self.base / "lib"), "--static", "--strict")
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertEqual(run.stdout, "")
        self.assertIn("check takes --static or --strict, not both", run.stderr)


if __name__ == "__main__":
    unittest.main()
