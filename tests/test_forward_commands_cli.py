#!/usr/bin/env python3
"""adopt, takeover and giveback: the commands they hand to eb-staged-rebuild.

A stub eb-staged-rebuild on PATH logs its argv and the variables it got, one
JSON line per call. The trees are those of test_providers_cli.
"""
import json
import os
import subprocess
import unittest

import binary
import support
from test_forwarders_cli import forward
from test_providers_cli import Fixture, TARGET, install, tree

OTHER = "x86_64/amd/zen3"
STUB = r'''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["STUB_LOG"], "a") as f:
    f.write(json.dumps({"argv": sys.argv[1:], "env": {k: v for k, v in os.environ.items()
            if k.startswith(("EASYBUILD_INSTALLPATH", "EESSI_"))}}) + "\n")
sys.exit(int(os.environ.get("STUB_STATUS", "0")))
'''


@unittest.skipUnless(binary.ZIG, "adopt, takeover and giveback are commands of the Zig build")
class Forwarding(Fixture):
    def setUp(self):
        super().setUp()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.stub = self.bin / "eb-staged-rebuild"
        self.stub.write_text(STUB)
        self.stub.chmod(0o755)
        self.log = self.root / "stub.log"
        self.tools = support.private_tools(self.root)
        self.env["PATH"] = f"{self.bin}:{self.tools}"
        self.env["STUB_LOG"] = str(self.log)

    def calls(self):
        return [json.loads(x) for x in self.log.read_text().splitlines()] if self.log.exists() else []

    def base_module(self, name="zlib", version="1.3.1", target=TARGET):
        return install(self.repo, name, version, target=target)

    def argv(self, prefix, module, target=TARGET, reason="r", extra=()):
        t = tree(prefix, target)
        b = tree(self.repo, target)
        return ["forward", "--software", f"{t}/software", "--modules", f"{t}/modules", "--module", module,
                "--to", f"{b}/software/{module}", "--module-file", f"{b}/modules/all/{module}.lua",
                "--base-root", str(self.repo), "--reason", reason, *extra]


class Adopt(Forwarding):
    def test_the_user_layer_arguments(self):
        self.base_module()
        run = self.run_tool("adopt", "zlib/1.3.1", "--reason", "r")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual([c["argv"] for c in self.calls()], [self.argv(self.user, "zlib/1.3.1")])

    def test_the_project_layer_and_another_target(self):
        self.base_module(target=OTHER)
        run = self.run_tool("adopt", "zlib/1.3.1", "--project", self.project, "--target", OTHER,
                            "--reason", "r", "--end-condition", "e")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls()[0]["argv"],
                         self.argv(self.project, "zlib/1.3.1", OTHER, extra=["--end-condition", "e"]))

    def test_dry_run_is_passed_on_and_makes_no_directory(self):
        self.base_module()
        run = self.run_tool("adopt", "zlib/1.3.1", "--dry-run", "--reason", "r")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls()[0]["argv"], self.argv(self.user, "zlib/1.3.1", extra=["--dry-run"]))
        self.assertFalse((tree(self.user) / "software").exists())

    def test_the_base_lacks_the_module(self):
        run = self.run_tool("adopt", "zlib/1.3.1")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn(f"the base stack does not provide zlib/1.3.1 for CPU target {TARGET}", run.stderr)
        self.assertEqual(self.calls(), [])

    def test_a_real_directory_is_refused(self):
        self.base_module()
        install(self.user, "zlib", "1.3.1")
        run = self.run_tool("adopt", "zlib/1.3.1")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("is a real directory", run.stderr)
        self.assertIn("A name is adopted before anything is installed under it", run.stderr)
        self.assertIn("--convert-directory", run.stderr)
        self.assertEqual(self.calls(), [])

    def test_a_forwarder_is_refused_and_says_where_it_points(self):
        base = self.base_module()
        forward(self.user, "zlib", "1.3.1", base)
        run = self.run_tool("adopt", "zlib/1.3.1")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("is already a forwarder", run.stderr)
        self.assertIn(str(base), run.stderr)
        self.assertEqual(self.calls(), [])

    def test_all_listed_selects_listed_modules_that_a_tree_uses_or_that_are_exact(self):
        zlib = self.base_module("zlib", "1.3.1")
        self.base_module("zlib", "1.2.13")
        self.base_module("bzip2", "1.0.8")
        self.base_module("GSL", "2.8")
        from elffix import elf
        install(self.user, "app", "1.0", elfs={"lib/liba.so": elf(rpath=f"{zlib}/lib")})
        self.config.write_text('[forwarders]\nnames = ["zlib", "GSL/2.8"]\n')
        self.config.chmod(0o600)
        run = self.run_tool("adopt", "--all-listed", "--reason", "r")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        got = sorted(c["argv"][c["argv"].index("--module") + 1] for c in self.calls())
        self.assertEqual(got, ["GSL/2.8", "zlib/1.3.1"])
        self.assertIn("adopted zlib/1.3.1", run.stdout)
        self.assertIn("adopted GSL/2.8", run.stdout)

    def test_all_listed_dry_run_prints_the_commands_only(self):
        self.base_module("GSL", "2.8")
        self.config.write_text('[forwarders]\nnames = ["GSL/2.8"]\n')
        self.config.chmod(0o600)
        run = self.run_tool("adopt", "--all-listed", "--dry-run", "--reason", "r")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [])
        self.assertIn("eb-staged-rebuild forward", run.stdout)
        self.assertIn("--module GSL/2.8", run.stdout)

    def test_explain_prints_the_command_and_runs_nothing(self):
        self.base_module()
        run = self.run_tool("adopt", "zlib/1.3.1", "--explain", "--reason", "r")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("eb-staged-rebuild forward --software", run.stdout)
        self.assertIn("environment", run.stdout)
        self.assertEqual(self.calls(), [])

    def test_a_missing_tool_prints_the_command_and_exits_2(self):
        self.base_module()
        self.env["PATH"] = self.tools
        run = self.run_tool("adopt", "zlib/1.3.1", "--reason", "r")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("eb-staged-rebuild is not on PATH", run.stderr)
        self.assertIn("The command that would have run:", run.stderr)
        self.assertIn("eb-staged-rebuild forward --software", run.stderr)

    def test_the_setting_names_the_tool(self):
        self.base_module()
        self.env["PATH"] = self.tools
        run = self.run_tool("adopt", "zlib/1.3.1", "--reason", "r", EB_LOCAL_TOOLS_EB_STAGED_REBUILD=str(self.stub))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls()[0]["argv"], self.argv(self.user, "zlib/1.3.1"))


class Giveback(Forwarding):
    def test_the_coverage_line_comes_before_the_switch(self):
        base = self.base_module()
        forward(self.user, "zlib", "1.3.1", base)
        run = self.run_tool("giveback", "zlib/1.3.1", "--reason", "r", "--expect-lib-change")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("Coverage of ", run.stdout)
        self.assertEqual(self.calls()[-1]["argv"], self.argv(self.user, "zlib/1.3.1", extra=["--expect-lib-change"]))

    def test_not_a_forwarder_is_refused(self):
        self.base_module()
        run = self.run_tool("giveback", "zlib/1.3.1")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("is not a forwarder", run.stderr)
        self.assertEqual(self.calls(), [])

    def test_the_base_lacks_the_module(self):
        run = self.run_tool("giveback", "zlib/1.3.1")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("the base stack does not provide zlib/1.3.1", run.stderr)

    def test_a_missing_tool_still_prints_the_coverage_and_the_command(self):
        base = self.base_module()
        forward(self.user, "zlib", "1.3.1", base)
        self.env["PATH"] = self.tools
        run = self.run_tool("giveback", "zlib/1.3.1", "--reason", "r")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("Coverage of ", run.stdout)
        self.assertIn("The command that would have run:", run.stderr)


class Takeover(Forwarding):
    def test_explain_shows_the_run_in_the_build_environment(self):
        run = self.run_tool("takeover", "recipe.eb", "--explain", "--run-id", "g1", "--end-condition", "e", "--", "--backend", "local")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("EB_LOCAL_RUN_TOOL=", run.stdout)
        self.assertIn(str(self.stub), run.stdout)
        self.assertEqual(self.calls(), [])

    def test_a_missing_easyconfig_argument_is_refused(self):
        run = self.run_tool("takeover")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("takeover takes one EASYCONFIG.eb", run.stderr)

    def test_json_is_not_a_takeover_option(self):
        run = self.run_tool("takeover", "recipe.eb", "--json")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("does not know '--json'", run.stderr)


if __name__ == "__main__":
    unittest.main()
