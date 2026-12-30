#!/usr/bin/env python3
"""Forwarders: a module a local layer provides as a symbolic link to another
provider tree. providers, consumers and doctor understand them; a build
refuses a linked install directory and extends EasyBuild's run-path filter.

Trees are built on disk the way test_providers_cli builds them, with tiny ELF
files from elffix. A forwarder is `software/NAME/VERSION` as a link, with a
module file that names the live path as its root.
"""
import json
from pathlib import Path
import subprocess
import unittest

import binary
from elffix import elf
from test_json_cli import load_schema, validate
from test_providers_cli import Fixture, TARGET, install, tree
from test_storage import DOUBLE, StorageFixture

OTHER_TARGET = "x86_64/amd/zen3"


def forward(prefix, name, version, target, *, link_text=None, module=True, root=None, target_arch=TARGET):
    """`software/NAME/VERSION` as a link to `target`, and its module file."""
    t = tree(prefix, target_arch)
    live = t / "software" / name / version
    live.parent.mkdir(parents=True, exist_ok=True)
    live.symlink_to(link_text if link_text is not None else target)
    if module:
        mod = t / "modules" / "all" / name / f"{version}.lua"
        mod.parent.mkdir(parents=True, exist_ok=True)
        mod.write_text(f'local root = "{root if root is not None else live}"\nprepend_path("PATH", pathJoin(root, "bin"))\n')
    return live


def escaped(path):
    return "".join("\\" + c if c in "\\.+*?()[]{}|^$" else c for c in str(path))


def groups(doc):
    """{provider root: {consumer module: (group, {kind: count})}}"""
    return {
        p["root"]: {c["module"]: (c["group"], {k["kind"]: k["count"] for k in c["kinds"]}) for c in p["consumers"]}
        for p in doc["providers"]
    }


def declared(obj, schema):
    """Every key of OBJ appears in the schema's properties, recursively for objects and arrays."""
    props = schema.get("properties", {})
    if isinstance(obj, dict) and props:
        for key, value in obj.items():
            assert key in props, f"{key} is not in the schema"
            declared(value, props[key])
    elif isinstance(obj, list) and "items" in schema:
        for item in obj:
            declared(item, schema["items"])


@unittest.skipUnless(binary.ZIG, "providers and consumers are commands of the Zig build")
class ForwarderFixture(Fixture):
    def setUp(self):
        super().setUp()
        self.base = self.provider("zlib", "1.3.1", files={"lib/libz.so.1": ""})
        self.live = forward(self.user, "zlib", "1.3.1", self.base)
        self.vendor = self.root / "vendor"
        (self.vendor / "lib").mkdir(parents=True)
        (self.vendor / "lib" / "libz.so.1").write_bytes(b"")

    def lib(self, name, runpath, needed=("libz.so.1",)):
        return install(self.user, name, "1.0", elfs={"lib/lib%s.so" % name: elf(runpath=runpath, needed=list(needed))})


class Providers(ForwarderFixture):
    def test_a_forwarder_is_its_own_kind_on_the_provider_line(self):
        run = self.run_tool("providers", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stderr)
        line = [x for x in run.stdout.splitlines() if str(self.live) in x]
        self.assertEqual(len(line), 1, run.stdout)
        self.assertTrue(line[0].lstrip().startswith("*"), line[0])
        self.assertIn(f"forwarder -> {self.base} (base)", line[0])
        base = [x for x in run.stdout.splitlines() if x.rstrip().endswith(str(self.base))]
        self.assertEqual(len(base), 1, run.stdout)
        self.assertNotIn("forwarder", base[0])

    def test_json_carries_link_target_and_kind(self):
        doc = self.json("providers", "zlib/1.3.1")
        validate(doc, load_schema("providers.schema.json"))
        declared(doc, load_schema("providers.schema.json"))
        rows = doc["modules"][0]["providers"]
        self.assertEqual(rows[0]["forwarder"], {"link": str(self.base), "target": str(self.base), "target_kind": "base"})
        self.assertTrue(rows[0]["active"])
        self.assertIsNone(rows[1]["forwarder"])

    def test_a_generation_is_a_target_in_the_same_tree(self):
        self.live.unlink()
        gen = tree(self.user) / "software" / "zlib" / ".1.3.1.g2"
        (gen / "lib").mkdir(parents=True)
        self.live.symlink_to(".1.3.1.g2")
        rows = self.json("providers", "zlib/1.3.1")["modules"][0]["providers"]
        self.assertEqual(rows[0]["forwarder"], {"link": ".1.3.1.g2", "target": str(gen), "target_kind": "generation"})

    def test_any_other_target_is_other(self):
        self.live.unlink()
        elsewhere = self.root / "elsewhere" / "zlib"
        elsewhere.mkdir(parents=True)
        self.live.symlink_to(elsewhere)
        rows = self.json("providers", "zlib/1.3.1")["modules"][0]["providers"]
        self.assertEqual(rows[0]["forwarder"]["target_kind"], "other")


class Consumers(ForwarderFixture):
    def setUp(self):
        super().setUp()
        self.lib("viaforwarder", f"{self.live}/lib")
        self.lib("viabase", f"{self.base}/lib")
        self.lib("basefirst", f"{self.base}/lib:{self.live}/lib")
        self.lib("localfirst", f"{self.live}/lib:{self.base}/lib")

    def test_the_first_directory_that_holds_the_soname_decides(self):
        doc = self.consumers("zlib/1.3.1")
        validate(doc, load_schema("consumers.schema.json"))
        declared(doc, load_schema("consumers.schema.json"))
        got = groups(doc)
        link = got[str(self.live)]
        base = got[str(self.base)]
        # needed follows the first run-path directory that holds libz.so.1
        self.assertEqual(link["viaforwarder/1.0"], ("path", {"rpath": 1, "needed": 1}))
        self.assertEqual(link["localfirst/1.0"], ("path", {"rpath": 1, "needed": 1}))
        self.assertEqual(link["basefirst/1.0"], ("path", {"rpath": 1}))
        self.assertEqual(base["basefirst/1.0"], ("bypass", {"rpath": 1, "needed": 1}))
        self.assertEqual(base["viabase/1.0"], ("bypass", {"rpath": 1, "needed": 1}))
        # a base entry after a local entry that holds the soname is not a bypass
        self.assertEqual(base["localfirst/1.0"], ("path", {"rpath": 1}))
        self.assertNotIn("viaforwarder/1.0", base)

    def test_a_directory_outside_every_provider_that_holds_the_soname_ends_the_search(self):
        self.lib("vendorfirst", f"{self.vendor}/lib:{self.base}/lib")
        base = groups(self.consumers("zlib/1.3.1"))[str(self.base)]
        self.assertEqual(base["vendorfirst/1.0"][1], {"rpath": 1})

    def test_text_output_names_the_group_first(self):
        run = self.run_tool("consumers", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stderr)
        text = run.stdout
        base_part = text[text.index("[base]"):]
        self.assertIn("bypasses the forwarder (2)", base_part)
        self.assertLess(base_part.index("bypasses the forwarder"), base_part.index("bound by path"))
        self.assertIn(f"forwarder -> {self.base} (base)", text)

    def test_coverage_counts_each_tree_once(self):
        install(self.user, "byname", "1.0", lua='depends_on("zlib/1.3.1")\n')
        install(self.user, "compiledin", "1.0", eb="toolchain = {'name': 'system', 'version': 'system'}\n"
                                                  "dependencies = [('zlib', '1.3.1')]\n")
        doc = self.consumers("zlib/1.3.1")
        self.assertEqual(len(doc["coverage"]), 1)
        cov = doc["coverage"][0]
        self.assertEqual((cov["link"], cov["target"]), (str(self.live), TARGET))
        # through: viaforwarder, localfirst; direct: viabase, basefirst
        self.assertEqual(
            (cov["through_forwarder"], cov["bind_base_directly"], cov["follow_name"], cov["compiled_in"]), (2, 2, 1, 1))
        self.assertIn("plugin of another program", cov["not_determined"])
        run = self.run_tool("consumers", "zlib/1.3.1")
        last = run.stdout.rstrip("\n").splitlines()[-1]
        self.assertTrue(last.startswith(f"Coverage of {self.live}: 2 load it through the forwarder, 2 bind to the base copy "
                                        "directly (a rebuild follows a switch), 1 follow the name only, 1 have it compiled in."), last)
        self.assertIn("Python extensions, MPI components", last)
        self.assertIn("this scan does not determine them.", last)

    def test_a_name_without_a_forwarder_has_no_coverage(self):
        self.provider("bzip2", "1.0.8")
        other = self.consumers("bzip2/1.0.8")
        self.assertEqual(other["coverage"], [])
        run = self.run_tool("consumers", "bzip2/1.0.8")
        self.assertNotIn("Coverage of", run.stdout)

    def test_a_tree_in_a_target_the_forwarder_is_not_in_does_not_bypass(self):
        install(self.user, "elsewhere", "1.0", target=OTHER_TARGET,
                elfs={"lib/libe.so": elf(runpath=f"{self.base}/lib", needed=["libz.so.1"])})
        base = groups(self.consumers("zlib/1.3.1"))[str(self.base)]
        self.assertEqual(base["elsewhere/1.0"][0], "path")


class Doctor(ForwarderFixture):
    def lines(self, *needles):
        run = self.run_tool("doctor")
        self.assertIn(run.returncode, (0, 1), run.stderr)
        return [x for x in run.stdout.splitlines() if all(n in x for n in needles)]

    def test_a_sound_forwarder_has_no_finding(self):
        self.assertEqual(self.lines("forwarder"), [])
        self.assertEqual(self.lines("bypasses"), [])

    def test_a_missing_target_is_a_warning(self):
        self.live.unlink()
        self.live.symlink_to(tree(self.repo) / "software" / "zlib" / "9.9")
        found = self.lines("forwarder zlib/1.3.1", "does not exist")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])

    def test_a_target_that_is_neither_base_nor_generation_is_a_warning(self):
        self.live.unlink()
        elsewhere = self.root / "elsewhere" / "zlib"
        elsewhere.mkdir(parents=True)
        self.live.symlink_to(elsewhere)
        found = self.lines("forwarder zlib/1.3.1", "neither the base repository nor a generation")
        self.assertEqual(len(found), 1, found)
        self.assertIn("whoever can write the target decides what every consumer runs", found[0])

    def test_a_generation_target_is_accepted(self):
        self.live.unlink()
        gen = tree(self.user) / "software" / "zlib" / ".1.3.1.g1"
        gen.mkdir(parents=True)
        self.live.symlink_to(gen)
        self.assertEqual(self.lines("forwarder"), [])

    def test_a_missing_module_file_is_a_warning(self):
        (tree(self.user) / "modules" / "all" / "zlib" / "1.3.1.lua").unlink()
        found = self.lines("forwarder zlib/1.3.1", "no module file")
        self.assertEqual(len(found), 1, found)

    def test_a_module_root_other_than_the_live_path_is_a_warning(self):
        (tree(self.user) / "modules" / "all" / "zlib" / "1.3.1.lua").write_text(f'local root = "{self.base}"\n')
        found = self.lines("forwarder zlib/1.3.1", "names the root")
        self.assertEqual(len(found), 1, found)
        self.assertIn(str(self.base), found[0])
        self.assertIn(str(self.live), found[0])

    def test_a_name_forwarded_in_one_target_and_not_in_another_with_installs(self):
        install(self.user, "app", "1.0", target=OTHER_TARGET)
        found = self.lines("zlib/1.3.1 is forwarded in the", TARGET)
        self.assertEqual(len(found), 1, found)
        self.assertIn(OTHER_TARGET, found[0])
        forward(self.user, "zlib", "1.3.1", self.base, target_arch=OTHER_TARGET)
        self.assertEqual(self.lines("is forwarded in the"), [])

    def test_an_empty_other_target_is_not_a_finding(self):
        tree(self.user, OTHER_TARGET).joinpath("software").mkdir(parents=True)
        self.assertEqual(self.lines("is forwarded in the"), [])

    def test_a_tree_that_bypasses_the_forwarder_is_named_with_the_base_path_it_recorded(self):
        app = install(self.user, "app", "1.0", elfs={"lib/libapp.so": elf(runpath=f"{self.base}/lib", needed=["libz.so.1"])})
        install(self.user, "good", "1.0", elfs={"lib/libgood.so": elf(runpath=f"{self.live}/lib", needed=["libz.so.1"])})
        found = self.lines("bypasses the forwarder")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])
        self.assertIn(str(app), found[0])
        self.assertIn(str(self.base), found[0])
        self.assertIn("zlib/1.3.1", found[0])


PLAN_UNBUILT = " * [ ] /ec/zlib-1.3.1.eb (module: zlib/1.3.1)\n"
PLAN_BUILT = " * [x] /ec/zlib-1.3.1.eb (module: zlib/1.3.1)\n"
PLAN_REBUILT = " * [R] /ec/zlib-1.3.1.eb (module: zlib/1.3.1)\n"
PLAN_FORCED = " * [F] /ec/zlib-1.3.1.eb (module: zlib/1.3.1)\n"

EB_DOUBLE = r'''
import json, os, sys
from pathlib import Path
root = Path(os.environ["CONTROL_ROOT"])
with (root / "eb-calls.log").open("a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\n")
if "-D" in sys.argv[1:]:
    plan = root / "plan.txt"
    # Without a plan of the test's own, the plan of a run that installs the
    # recipe and touches no other module, as eb prints one for every build.
    sys.stdout.write(plan.read_text() if plan.exists() else " * [ ] /ec/recipe.eb (module: recipe/1.0)\n")
    sys.exit(0)
(root / "eb-run.json").write_text(json.dumps({
    "filter": os.environ.get("EASYBUILD_RPATH_FILTER"),
    "add": os.environ.get("EB_LOCAL_RPATH_FILTER_ADD"),
    "argv": sys.argv[1:],
}))
'''


@unittest.skipUnless(binary.ZIG, "builds are a feature of the Zig build")
class Build(StorageFixture):
    def setUp(self):
        super().setUp()
        (self.root / "doubles.sh").write_text(DOUBLE + 'eb() { python3 "$CONTROL_ROOT/ebdouble.py" "$@"; }\nexport -f eb\n')
        (self.root / "ebdouble.py").write_text(EB_DOUBLE)
        self.repo = self.root / "cvmfs" / "software.eessi.io"
        self.base = tree(self.repo) / "software" / "zlib" / "1.3.1"
        (self.base / "lib").mkdir(parents=True)
        mod = tree(self.repo) / "modules" / "all" / "zlib"
        mod.mkdir(parents=True)
        (mod / "1.3.1.lua").write_text("-- zlib\n")

    def build(self, args=None, plan=None, **extra):
        if plan is not None:
            (self.root / "plan.txt").write_text(plan)
        return self.run_wrapper(args or ["recipe.eb"], EESSI_CVMFS_REPO=str(self.repo), **extra)

    def ran(self):
        path = self.root / "eb-run.json"
        return json.loads(path.read_text()) if path.exists() else None

    def calls(self):
        path = self.root / "eb-calls.log"
        return [json.loads(x) for x in path.read_text().splitlines()] if path.exists() else []

    def forwarded(self, target=None):
        return forward(self.prefix, "zlib", "1.3.1", target or self.base)


class RunPathFilter(Build):
    def test_the_filter_lists_the_base_root_escaped_after_the_defaults(self):
        self.forwarded()
        run = self.build()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        want = "/lib.*,/usr.*," + escaped(self.base) + "/.*"
        self.assertEqual(self.ran()["filter"], want)
        self.assertIn("software\\.eessi\\.io", want)
        self.assertIn("1\\.3\\.1/.*", want)
        self.assertIn(f"1 forwarded module(s): EASYBUILD_RPATH_FILTER={want}", run.stdout)

    def test_a_plus_in_the_path_is_escaped(self):
        plus = tree(self.repo) / "software" / "gcc++" / "1.0+p1"
        (plus / "lib").mkdir(parents=True)
        forward(self.prefix, "gcc++", "1.0+p1", plus)
        run = self.build()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("gcc\\+\\+/1\\.0\\+p1/.*", self.ran()["filter"])

    def test_a_value_the_caller_set_is_extended_not_replaced(self):
        self.forwarded()
        run = self.build(EASYBUILD_RPATH_FILTER="/opt/.*,/srv/.*")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.ran()["filter"], "/opt/.*,/srv/.*," + escaped(self.base) + "/.*")

    def test_without_a_forwarder_the_environment_is_untouched(self):
        run = self.build()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIsNone(self.ran()["filter"])
        self.assertIsNone(self.ran()["add"])
        run = self.build(EASYBUILD_RPATH_FILTER="/opt/.*")
        self.assertEqual(self.ran()["filter"], "/opt/.*")
        self.assertNotIn("forwarded module", run.stdout)

    def test_a_generation_adopted_from_the_base_filters_the_base_root(self):
        gen = tree(self.prefix) / "software" / "zlib" / ".1.3.1.g1"
        gen.mkdir(parents=True)
        forward(self.prefix, "zlib", "1.3.1", gen)
        run = self.build()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.ran()["filter"], "/lib.*,/usr.*," + escaped(self.base) + "/.*")

    def test_a_target_elsewhere_adds_nothing(self):
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        forward(self.prefix, "zlib", "1.3.1", elsewhere)
        run = self.build()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIsNone(self.ran()["filter"])

    def test_explain_shows_the_value_and_the_export(self):
        self.forwarded()
        run = self.build(["--explain", "recipe.eb"], EASYBUILD_RPATH_FILTER="/opt/.*")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("EASYBUILD_RPATH_FILTER=", run.stdout)
        self.assertIn("/opt/.*," + escaped(self.base) + "/.*", run.stdout)
        self.assertIn("export EB_LOCAL_RPATH_FILTER_ADD=", run.stdout)
        self.assertIn("never replaced", run.stdout)
        self.assertIsNone(self.ran())

    def test_a_command_line_filter_is_named_in_a_warning(self):
        self.forwarded()
        run = self.build(["recipe.eb", "--rpath-filter=/x.*"])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("--rpath-filter=/x.* on the command line replaces", run.stderr)

    def test_a_site_value_the_module_sets_is_extended_too(self):
        self.forwarded()
        loader = DOUBLE.replace(
            'export EASYBUILD_HOOKS=/selected/hooks.py',
            'export EASYBUILD_HOOKS=/selected/hooks.py EASYBUILD_RPATH_FILTER=/site/.*')
        (self.root / "doubles.sh").write_text(loader + 'eb() { python3 "$CONTROL_ROOT/ebdouble.py" "$@"; }\nexport -f eb\n')
        run = self.build()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.ran()["filter"], "/site/.*," + escaped(self.base) + "/.*")


class LinkedInstallGuard(Build):
    def refused(self, run):
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertIsNone(self.ran())
        link = tree(self.prefix) / "software" / "zlib" / "1.3.1"
        self.assertIn(str(link), run.stderr)
        self.assertIn("symbolic link", run.stderr)
        self.assertIn("empties the tree behind the link", run.stderr)
        self.assertIn("staged-rebuild tool", run.stderr)
        self.assertTrue(self.base.is_dir())
        self.assertEqual(list((self.base / "lib").iterdir()), [])

    def test_a_plan_that_installs_into_a_link_stops_the_build(self):
        self.forwarded()
        self.refused(self.build(plan=PLAN_UNBUILT))
        self.assertEqual(self.calls()[0][0], "-D")

    def test_the_plan_runs_with_the_arguments_of_the_build(self):
        self.forwarded()
        self.build(["recipe.eb", "--robot"], plan=PLAN_UNBUILT)
        self.assertEqual(self.calls()[0], ["-D", "recipe.eb", "--robot"])

    def test_an_installed_name_the_run_skips_passes(self):
        self.forwarded()
        run = self.build(plan=PLAN_BUILT)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.ran()["argv"], ["recipe.eb"])

    def test_rebuild_refuses_the_name_the_plan_marks_rebuilt(self):
        self.forwarded()
        self.refused(self.build(["recipe.eb", "--rebuild"], plan=PLAN_REBUILT))

    def test_force_refuses_the_name_the_plan_marks_forced(self):
        self.forwarded()
        self.refused(self.build(["--force", "recipe.eb"], plan=PLAN_FORCED))

    def test_a_plan_only_run_passes(self):
        self.forwarded()
        run = self.build(["recipe.eb", "-D", "--rebuild"], plan=PLAN_UNBUILT)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_a_prefix_without_a_link_runs_no_plan(self):
        run = self.build(plan=PLAN_UNBUILT)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [["recipe.eb"]])

    def test_a_plain_install_next_to_a_link_passes(self):
        self.forwarded()
        plan = " * [ ] /ec/other-1.0.eb (module: other/1.0)\n"
        run = self.build(plan=plan)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_a_link_at_the_name_level_stops_the_build(self):
        elsewhere = self.root / "elsewhere"
        (elsewhere / "1.3.1").mkdir(parents=True)
        (elsewhere / "1.3.1" / "kept").write_text("kept\n")
        name = tree(self.prefix) / "software" / "zlib"
        name.parent.mkdir(parents=True, exist_ok=True)
        name.symlink_to(elsewhere)
        for args, plan in ((["recipe.eb"], PLAN_UNBUILT), (["recipe.eb", "--rebuild"], PLAN_REBUILT), (["--force", "recipe.eb"], PLAN_FORCED)):
            run = self.build(args, plan=plan)
            self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
            self.assertIsNone(self.ran())
            self.assertIn(f"{name} is a symbolic link", run.stderr)
            self.assertIn("nothing was built", run.stderr)
        self.assertEqual((elsewhere / "1.3.1" / "kept").read_text(), "kept\n")
        self.assertEqual(self.calls()[0][0], "-D")

    def test_a_link_at_the_name_level_of_another_name_passes(self):
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        name = tree(self.prefix) / "software" / "other"
        name.parent.mkdir(parents=True, exist_ok=True)
        name.symlink_to(elsewhere)
        run = self.build(plan=PLAN_UNBUILT)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls()[0][0], "-D")

    def failing_plan(self):
        """An eb whose `-D` run prints part of a plan and ends with status 1."""
        double = EB_DOUBLE.replace("    sys.exit(0)\n", "    sys.exit(1)\n")
        self.assertNotEqual(double, EB_DOUBLE)
        (self.root / "ebdouble.py").write_text(double)

    def test_a_plan_eb_cannot_make_stops_the_build_when_a_link_is_present(self):
        self.forwarded()
        self.failing_plan()
        for plan in (PLAN_BUILT, ""):
            run = self.build(plan=plan)
            self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
            self.assertIsNone(self.ran())
            self.assertIn("eb -D could not make the plan of this run", run.stderr)
            self.assertIn("nothing was built", run.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["-D", "-D"])
        self.assertEqual(list((self.base / "lib").iterdir()), [])

    def test_a_plan_eb_cannot_make_stops_the_build_for_a_link_at_the_name_level(self):
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        name = tree(self.prefix) / "software" / "zlib"
        name.parent.mkdir(parents=True, exist_ok=True)
        name.symlink_to(elsewhere)
        self.failing_plan()
        run = self.build(plan=PLAN_UNBUILT)
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertIsNone(self.ran())

    def test_a_plan_that_names_no_module_stops_the_build_when_a_link_is_present(self):
        self.forwarded()
        for plan in ("", "== Temporary log file in case of crash /tmp/eb.log\nDry run: printing build status of easyconfigs and dependencies\n"):
            run = self.build(plan=plan)
            self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
            self.assertIsNone(self.ran())
            self.assertIn("eb -D printed a plan that names no module", run.stderr)
            self.assertIn("nothing was built", run.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["-D", "-D"])
        self.assertEqual(list((self.base / "lib").iterdir()), [])

    def test_a_plan_eb_cannot_make_is_not_asked_for_without_a_link(self):
        self.failing_plan()
        run = self.build(plan=PLAN_UNBUILT)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [["recipe.eb"]])

    def test_the_guard_is_in_the_explained_replay(self):
        run = self.build(["--explain", "recipe.eb"])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn('__plan-check --guard --installpath "$installpath" -- "$@"', run.stdout)
        self.assertIn("cannot be run, so the forwarder checks cannot be made", run.stdout)


class EbLauncher(Build):
    def test_explain_eb_carries_the_filter_and_the_guard(self):
        self.forwarded()
        run = self.run_wrapper(["--explain", "eb", "recipe.eb"], EESSI_CVMFS_REPO=str(self.repo))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("export EB_LOCAL_RPATH_FILTER_ADD=", run.stdout)
        self.assertIn(escaped(self.base) + "/.*", run.stdout)
        self.assertIn('__plan-check --guard --installpath "$installpath" -- "$@"', run.stdout)
        plain = self.run_wrapper(["--explain", "eb", "recipe.eb"], EESSI_CVMFS_REPO=str(self.repo), EB_LOCAL_PREFIX=str(self.root / "bare"))
        self.assertNotIn("EB_LOCAL_RPATH_FILTER_ADD", plain.stdout.split("set --")[0])


if __name__ == "__main__":
    unittest.main()
