#!/usr/bin/env python3
"""Names a site forwards: `[forwarders] names` and `missing`.

A build checks the plan eb prints for a module the base provides, that a
listed entry covers and that has no forwarder for the CPU target; doctor
checks the installed trees of the selected prefix; providers tags the base
copy of a listed module. The tests use the stub eb of test_forwarders_cli
(it prints the plan in plan.txt for `-D` and logs every call) and the trees
of test_providers_cli, with tiny ELF files from elffix.
"""
import json
import unittest

import binary
from elffix import elf
from test_forwarders_cli import PLAN_BUILT, PLAN_UNBUILT, Build, forward
from test_json_cli import load_schema, validate
from test_providers_cli import Fixture, TARGET, install, tree

OTHER_TARGET = "x86_64/amd/zen3"


def plan(*modules, mark="x"):
    return "".join(f" * [{mark}] /ec/{m.replace('/', '-')}.eb (module: {m})\n" for m in modules)


def base_module(repo, module, target=TARGET):
    """A module directory in the base tree for `target`."""
    path = tree(repo, target) / "software" / module
    (path / "lib").mkdir(parents=True, exist_ok=True)
    return path


class Names(Build):
    """A build in a prefix whose site file lists names."""

    def setUp(self):
        super().setUp()
        self.site = self.root / "site.toml"

    def policy(self, names, missing=None):
        """Environment that makes a TOML site file listing NAMES the configuration."""
        body = f'[storage]\nnode_local_root = "{self.nodes}"\nnode_local_fstype = "xfs"\n'
        body += "[forwarders]\nnames = [" + ", ".join(json.dumps(n) for n in names) + "]\n"
        if missing is not None:
            body += f'missing = "{missing}"\n'
        self.site.write_text(body)
        self.site.chmod(0o600)
        return {"EB_LOCAL_CONFIG": str(self.site)}

    def refused(self, run, *modules):
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertIsNone(self.ran())
        for module in modules:
            self.assertIn(f"  {module} (", run.stderr)
        self.assertIn(f"CPU target {TARGET}", run.stderr)
        self.assertIn("would record the base path and never follow a take over", run.stderr)
        self.assertIn("adopted as a forwarder for " + TARGET, run.stderr)
        self.assertIn("nothing was built", run.stderr)


class Policy(Names):
    def test_fail_stops_before_eb_builds_and_names_the_module_and_the_reason(self):
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "fail"))
        self.refused(run, "zlib/1.3.1")
        self.assertIn(f"base copy {self.base}", run.stderr)
        self.assertIn("forwarders.names entry zlib", run.stderr)
        self.assertIn("no forwarder for it in this prefix or below it", run.stderr)
        self.assertEqual(self.calls(), [["-D", "recipe.eb"]])

    def test_the_message_names_no_command_of_another_tool(self):
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 2, run.stderr)
        for word in ("eb-stack", "staged", "adopt "):
            self.assertNotIn(word, run.stderr)

    def test_warn_prints_the_same_list_and_builds(self):
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "warn"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("warning: this build depends on 1 module(s)", run.stderr)
        self.assertIn("  zlib/1.3.1 (", run.stderr)
        self.assertIn("the build proceeds", run.stderr)
        self.assertEqual(self.ran()["argv"], ["recipe.eb"])
        self.assertEqual(self.calls(), [["-D", "recipe.eb"], ["recipe.eb"]])

    def test_warn_is_the_default(self):
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"]))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("  zlib/1.3.1 (", run.stderr)

    def test_ignore_adds_no_plan_run(self):
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "ignore"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertNotIn("forwarders.names", run.stderr)
        self.assertEqual(self.calls(), [["recipe.eb"]])

    def test_an_empty_list_adds_no_plan_run(self):
        run = self.build(plan=PLAN_BUILT, **self.policy([], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [["recipe.eb"]])

    def test_the_environment_overrides_the_file(self):
        env = self.policy([], "ignore")
        run = self.build(plan=PLAN_BUILT, EB_LOCAL_FORWARDERS_NAMES="zlib", EB_LOCAL_FORWARDERS_MISSING="fail", **env)
        self.refused(run, "zlib/1.3.1")
        # An empty list in the environment empties the file's list.
        env = self.policy(["zlib"], "fail")
        run = self.build(plan=PLAN_BUILT, EB_LOCAL_FORWARDERS_NAMES="", **env)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_a_module_the_plan_installs_is_not_a_finding(self):
        run = self.build(plan=PLAN_UNBUILT, **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_a_listed_module_the_base_does_not_provide_for_this_target_is_not_a_finding(self):
        env = self.policy(["other", "zlib"], "fail")
        run = self.build(plan=plan("other/1.0"), **env)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        # the base has it for another CPU target only
        base_module(self.repo, "other/1.0", OTHER_TARGET)
        run = self.build(plan=plan("other/1.0"), **env)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_a_module_no_entry_covers_is_not_a_finding(self):
        base_module(self.repo, "bzip2/1.0.8")
        run = self.build(plan=plan("bzip2/1.0.8"), **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_each_module_is_listed_once_with_the_others(self):
        base_module(self.repo, "GSL/2.8-GCC-15.2.0")
        run = self.build(plan=plan("zlib/1.3.1", "GSL/2.8-GCC-15.2.0", "zlib/1.3.1"), **self.policy(["zlib", "GSL"], "fail"))
        self.refused(run, "zlib/1.3.1", "GSL/2.8-GCC-15.2.0")
        self.assertIn("2 module(s)", run.stderr)
        self.assertEqual(run.stderr.count("  zlib/1.3.1 ("), 1)

    def test_a_plan_only_run_passes(self):
        run = self.build(["recipe.eb", "-D"], plan=PLAN_BUILT, **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [["recipe.eb", "-D"]])

    def test_the_plan_runs_with_the_arguments_of_the_build(self):
        self.build(["recipe.eb", "--robot"], plan=PLAN_BUILT, **self.policy(["zlib"], "warn"))
        self.assertEqual(self.calls()[0], ["-D", "recipe.eb", "--robot"])

    def test_the_variables_do_not_reach_eb(self):
        (self.root / "ebdouble.py").write_text(
            (self.root / "ebdouble.py").read_text().replace(
                '"argv": sys.argv[1:],', '"argv": sys.argv[1:], "leak": [k for k in os.environ if k.startswith("EB_LOCAL_FWDCHECK")],'))
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "warn"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.ran()["leak"], [])


# A list entry covers a name, a version prefix that ends at `.` or `-`, or a version.
CASES = [
    # (entry, module, covered)
    ("zlib", "zlib/1.3.1", True),
    ("zlib/1.3.1", "zlib/1.3.1", True),
    ("zlib/1.3", "zlib/1.3.1", True),
    ("zlib/1", "zlib/1.3.1", True),
    ("zlib/1.3.1", "zlib/1.3.10", False),
    ("zlib/1.3.1", "zlib/1.3", False),
    ("OpenSSL/3", "OpenSSL/3.5.1", True),
    ("OpenSSL/3", "OpenSSL/3", True),
    ("OpenSSL/3", "OpenSSL/3-GCCcore-15.2.0", True),
    ("OpenSSL/3", "OpenSSL/30.0", False),
    ("OpenSSL/3", "OpenSSL/31", False),
    ("GSL/2.8", "GSL/2.8-GCC-15.2.0", True),
    ("zlib", "zlib2/1.0", False),
    ("zlib", "Zlib/1.0", False),
]


class Matching(Names):
    def test_the_build_check_follows_the_rule(self):
        for entry, module, covered in CASES:
            with self.subTest(entry=entry, module=module):
                base_module(self.repo, module)
                run = self.build(plan=plan(module), **self.policy([entry], "fail"))
                self.assertEqual(run.returncode, 2 if covered else 0, run.stdout + run.stderr)


@unittest.skipUnless(binary.ZIG, "providers is a command of the Zig build")
class MatchingProviders(Fixture):
    def test_providers_tags_by_the_same_rule(self):
        for entry, module, covered in CASES:
            with self.subTest(entry=entry, module=module):
                self.provider(*module.split("/"))
                self.config.write_text(f'[forwarders]\nnames = ["{entry}"]\n')
                run = self.run_tool("providers", module)
                self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
                self.assertEqual("[listed, not forwarded]" in run.stdout, covered, run.stdout)


class Forwarders(Names):
    def test_a_forwarder_in_the_selected_prefix_passes(self):
        self.forwarded()
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [["-D", "recipe.eb"], ["recipe.eb"]])

    def test_a_forwarder_for_another_cpu_target_does_not_count(self):
        forward(self.prefix, "zlib", "1.3.1", self.base, target_arch=OTHER_TARGET)
        self.refused(self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "fail")), "zlib/1.3.1")

    def test_a_forwarder_in_a_layer_below_passes(self):
        site = self.root / "site-tree"
        forward(site, "zlib", "1.3.1", self.base)
        below = site / "versions" / "2026.06" / "software" / "linux" / TARGET
        run = self.build(plan=PLAN_BUILT, EESSI_SITE_SOFTWARE_PATH=str(below), **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_an_install_of_its_own_in_the_prefix_passes(self):
        install(self.prefix, "zlib", "1.3.1")
        run = self.build(plan=PLAN_BUILT, **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_one_plan_run_serves_the_linked_install_guard_and_the_policy(self):
        self.forwarded()
        base_module(self.repo, "GSL/2.8")
        text = plan("zlib/1.3.1", "GSL/2.8")
        run = self.build(plan=text, **self.policy(["zlib", "GSL"], "fail"))
        self.refused(run, "GSL/2.8")
        self.assertNotIn("  zlib/1.3.1 (", run.stderr)
        self.assertEqual(self.calls(), [["-D", "recipe.eb"]])
        (self.root / "eb-calls.log").unlink()
        run = self.build(plan=text, **self.policy(["zlib", "GSL"], "warn"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [["-D", "recipe.eb"], ["recipe.eb"]])

    def test_the_linked_install_guard_still_stops_first(self):
        self.forwarded()
        run = self.build(plan=" * [ ] /ec/zlib-1.3.1.eb (module: zlib/1.3.1)\n", **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertIn("is a symbolic link, and this run would install into it", run.stderr)


class Explain(Names):
    def test_build_explain_shows_the_policy(self):
        run = self.build(["--explain", "recipe.eb"], **self.policy(["zlib", "OpenSSL/3"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("forwarders.names", run.stdout)
        self.assertIn("lists 2 entries and forwarders.missing is fail", run.stdout)
        self.assertIn("export EB_LOCAL_FWDCHECK_NAMES='zlib OpenSSL/3'", run.stdout)
        self.assertIn("export EB_LOCAL_FWDCHECK_MISSING=fail", run.stdout)
        self.assertIn(f"export EB_LOCAL_FWDCHECK_REPO={self.repo}", run.stdout)
        self.assertIn("EB_LOCAL_FWDCHECK_TREES", run.stdout)
        self.assertIsNone(self.ran())

    def test_explain_with_ignore_says_no_plan_is_made(self):
        run = self.build(["--explain", "recipe.eb"], **self.policy(["zlib"], "ignore"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("forwarders.missing is ignore", run.stdout)
        self.assertIn("no plan is made for it", run.stdout)
        self.assertNotIn("export EB_LOCAL_FWDCHECK", run.stdout)

    def test_explain_without_a_list_says_nothing(self):
        run = self.build(["--explain", "recipe.eb"])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        header = run.stdout.split("set --")[0]
        self.assertNotIn("forwarders.names", header)
        self.assertNotIn("EB_LOCAL_FWDCHECK", header)

    def test_eb_explain_carries_the_policy(self):
        run = self.run_wrapper(["--explain", "eb", "recipe.eb"], EESSI_CVMFS_REPO=str(self.repo), **self.policy(["zlib"], "fail"))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("export EB_LOCAL_FWDCHECK_NAMES=zlib", run.stdout)
        self.assertIn("export EB_LOCAL_FWDCHECK_MISSING=fail", run.stdout)
        plain = self.run_wrapper(["--explain", "eb", "recipe.eb"], EESSI_CVMFS_REPO=str(self.repo))
        self.assertNotIn("EB_LOCAL_FWDCHECK", plain.stdout.split("set --")[0])


@unittest.skipUnless(binary.ZIG, "config, doctor and providers are commands of the Zig build")
class ConfigFile(Fixture):
    def test_config_shows_the_list_and_the_policy_with_their_sources(self):
        self.config.write_text('[forwarders]\nnames = ["GSL", "OpenSSL/3"]\nmissing = "fail"\n')
        run = self.run_tool("config")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertRegex(run.stdout, r"forwarders\.names\s+GSL OpenSSL/3\s+\[site .*site\.toml:2\]")
        self.assertRegex(run.stdout, r"forwarders\.missing\s+fail\s+\[site .*site\.toml:3\]")
        self.assertEqual(self.run_tool("config", "--get=forwarders.names").stdout, "GSL\nOpenSSL/3\n")
        self.assertEqual(self.run_tool("config", "--get=forwarders.missing").stdout, "fail\n")
        exported = self.run_tool("config", "--env").stdout
        self.assertRegex(exported, r"export EB_LOCAL_FORWARDERS_NAMES=['\"]GSL OpenSSL/3['\"]\n")
        self.assertIn("export EB_LOCAL_FORWARDERS_MISSING=fail\n", exported)

    def test_defaults(self):
        run = self.run_tool("config")
        self.assertRegex(run.stdout, r"forwarders\.names\s+\(none\)\s+\[default\]")
        self.assertRegex(run.stdout, r"forwarders\.missing\s+warn\s+\[default\]")

    def test_the_environment_overrides(self):
        self.config.write_text('[forwarders]\nnames = ["GSL"]\nmissing = "fail"\n')
        run = self.run_tool("config", EB_LOCAL_FORWARDERS_NAMES="zlib", EB_LOCAL_FORWARDERS_MISSING="ignore")
        self.assertRegex(run.stdout, r"forwarders\.names\s+zlib\s+\[environment EB_LOCAL_FORWARDERS_NAMES\]")
        self.assertRegex(run.stdout, r"forwarders\.missing\s+ignore\s+\[environment EB_LOCAL_FORWARDERS_MISSING\]")

    def test_a_malformed_entry_is_refused_with_file_and_line(self):
        for bad in ("OpenSSL/3.", "OpenSSL/", "/3", "a/b/c", "GSL*", ""):
            with self.subTest(entry=bad):
                self.config.write_text(f'[forwarders]\nnames = ["GSL", {json.dumps(bad)}]\n')
                run = self.run_tool("config")
                self.assertNotEqual(run.returncode, 0)
                self.assertIn("site.toml:2: forwarders.names:", run.stderr)
                self.assertIn("is not NAME, NAME/VERSION-PREFIX or NAME/VERSION", run.stderr)

    def test_a_bad_missing_value_and_a_non_array_are_refused(self):
        self.config.write_text('[forwarders]\nmissing = "loud"\n')
        run = self.run_tool("config")
        self.assertIn("site.toml:2: forwarders.missing is ignore, warn or fail", run.stderr)
        self.config.write_text('[forwarders]\nnames = "GSL"\n')
        run = self.run_tool("config")
        self.assertIn("site.toml:2: forwarders.names must be an array of strings", run.stderr)
        self.config.write_text('[forwarders]\nwho = 1\n')
        run = self.run_tool("config")
        self.assertIn("unknown key forwarders.who", run.stderr)
        self.config.write_text("")
        run = self.run_tool("config", EB_LOCAL_FORWARDERS_NAMES="GSL/")
        self.assertIn("EB_LOCAL_FORWARDERS_NAMES: 'GSL/' is not NAME", run.stderr)
        run = self.run_tool("config", EB_LOCAL_FORWARDERS_MISSING="loud")
        self.assertIn("EB_LOCAL_FORWARDERS_MISSING is ignore, warn or fail", run.stderr)

    def test_a_profile_sets_the_list_too(self):
        self.config.write_text('[profile.big]\nforwarders.names = ["zlib"]\n')
        run = self.run_tool("--profile", "big", "config")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertRegex(run.stdout, r"forwarders\.names\s+zlib\s+\[site profile big, .*site\.toml:2\]")


@unittest.skipUnless(binary.ZIG, "doctor and providers are commands of the Zig build")
class Listed(Fixture):
    def setUp(self):
        super().setUp()
        self.base = self.provider("zlib", "1.3.1", files={"lib/libz.so.1": ""})
        self.config.write_text('[forwarders]\nnames = ["zlib", "OpenSSL/3"]\n')
        self.app = install(self.user, "app", "1.0", elfs={"lib/libapp.so": elf(runpath=f"{self.base}/lib", needed=["libz.so.1"])})

    def lines(self, *needles, **extra):
        run = self.run_tool("doctor", **extra)
        self.assertIn(run.returncode, (0, 1), run.stderr)
        return [x for x in run.stdout.splitlines() if all(n in x for n in needles)]

    def test_doctor_warns_for_a_listed_module_a_tree_binds_to_without_a_forwarder(self):
        found = self.lines("zlib/1.3.1", "forwarders.names")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])
        self.assertIn(TARGET, found[0])
        self.assertIn("(zlib)", found[0])
        self.assertIn(str(self.base), found[0])
        self.assertIn(str(self.app), found[0])
        self.assertIn("1 tree(s)", found[0])

    def test_a_forwarder_silences_it(self):
        forward(self.user, "zlib", "1.3.1", self.base)
        self.assertEqual(self.lines("is in forwarders.names"), [])

    def test_a_forwarder_in_a_layer_below_silences_it(self):
        site = self.root / "site-tree"
        forward(site, "zlib", "1.3.1", self.base)
        below = site / "versions" / "2026.06" / "software" / "linux" / TARGET
        self.assertEqual(self.lines("is in forwarders.names", EESSI_SITE_SOFTWARE_PATH=str(below)), [])

    def test_a_module_nothing_binds_to_is_not_a_finding(self):
        self.base_other = self.provider("zlib", "1.2.13")
        found = self.lines("zlib/1.2.13", "forwarders.names")
        self.assertEqual(found, [])

    def test_an_entry_that_matches_nothing_in_the_base_is_noted(self):
        found = self.lines("OpenSSL/3", "matches no module in the base")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("info"), found[0])
        self.assertIn(TARGET, found[0])
        self.assertIn("check the spelling", found[0])
        self.assertEqual(self.lines("entry zlib ", "matches no module"), [])

    def test_a_target_tree_without_installs_is_not_checked(self):
        tree(self.user, OTHER_TARGET).joinpath("software").mkdir(parents=True)
        found = self.lines("matches no module")
        self.assertEqual([x for x in found if OTHER_TARGET in x], [])

    def test_each_target_tree_with_installs_is_checked_against_its_own_base(self):
        install(self.user, "other", "1.0", target=OTHER_TARGET)
        self.provider("zlib", "1.3.1", target=OTHER_TARGET)
        found = self.lines("matches no module", "OpenSSL/3")
        self.assertEqual(sorted(OTHER_TARGET in x for x in found), [False, True], found)
        self.assertEqual(self.lines("matches no module", "entry zlib "), [])

    def test_ignore_silences_doctor(self):
        self.config.write_text('[forwarders]\nnames = ["zlib", "OpenSSL/3"]\nmissing = "ignore"\n')
        self.assertEqual(self.lines("forwarders.names"), [])

    def test_json_doctor_carries_the_findings(self):
        run = self.run_tool("doctor", "--json")
        self.assertIn(run.returncode, (0, 1), run.stderr)
        doc = json.loads(run.stdout)
        texts = [x["text"] for x in doc["lines"] if "forwarders.names" in x["text"]]
        self.assertEqual(len(texts), 2, texts)
        levels = sorted(x["level"] for x in doc["lines"] if "forwarders.names" in x["text"])
        self.assertEqual(levels, ["info", "warn"])


@unittest.skipUnless(binary.ZIG, "providers is a command of the Zig build")
class ProvidersTag(Fixture):
    def setUp(self):
        super().setUp()
        self.base = self.provider("zlib", "1.3.1", files={"lib/libz.so.1": ""})
        self.provider("bzip2", "1.0.8")
        self.config.write_text('[forwarders]\nnames = ["zlib"]\n')

    def test_a_listed_base_module_without_a_forwarder_carries_the_tag(self):
        run = self.run_tool("providers", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stderr)
        line = [x for x in run.stdout.splitlines() if str(self.base) in x]
        self.assertEqual(len(line), 1, run.stdout)
        self.assertTrue(line[0].endswith("[listed, not forwarded]"), line[0])
        self.assertIn(" base ", line[0])

    def test_json_carries_forward_policy(self):
        doc = self.json("providers", "zlib/1.3.1")
        schema = load_schema("providers.schema.json")
        validate(doc, schema)
        row = doc["modules"][0]["providers"][0]
        self.assertEqual(row["forward_policy"], "listed")
        self.assertIn("forward_policy", schema["properties"]["modules"]["items"]["properties"]["providers"]["items"]["properties"])

    def test_an_unlisted_module_has_no_tag_and_a_null_policy(self):
        run = self.run_tool("providers", "bzip2/1.0.8")
        self.assertNotIn("listed", run.stdout)
        self.assertIsNone(self.json("providers", "bzip2/1.0.8")["modules"][0]["providers"][0]["forward_policy"])

    def test_a_forwarder_in_the_layers_shown_makes_it_forwarded(self):
        live = forward(self.user, "zlib", "1.3.1", self.base)
        run = self.run_tool("providers", "zlib/1.3.1")
        self.assertNotIn("listed", run.stdout)
        rows = self.json("providers", "zlib/1.3.1")["modules"][0]["providers"]
        by_layer = {r["layer"]: r for r in rows}
        self.assertEqual(by_layer["base"]["forward_policy"], "forwarded")
        self.assertIsNone(by_layer["user"]["forward_policy"])
        self.assertEqual(by_layer["user"]["root"], str(live))

    def test_without_a_list_every_policy_is_null(self):
        self.config.write_text("")
        run = self.run_tool("providers", "zlib/1.3.1")
        self.assertNotIn("listed", run.stdout)
        self.assertIsNone(self.json("providers", "zlib/1.3.1")["modules"][0]["providers"][0]["forward_policy"])


if __name__ == "__main__":
    unittest.main()
