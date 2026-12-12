#!/usr/bin/env python3
"""The loader hook and the mount: forward-map, forward-exec, and what doctor,
consumers and env say about the hook.

The trees are those of test_providers_cli. The end-to-end classes compile a
library in two versions, a middle library whose run path names the base copy,
and a program, and read which file the program mapped from /proc/self/maps.
They need a C compiler; the mount tests need unprivileged user namespaces.
"""
import json
import mmap
import os
from pathlib import Path
import shutil
import subprocess
import time
import unittest

import binary
from elffix import elf
from test_forwarders_cli import declared, forward
from test_json_cli import load_schema, validate
from test_providers_cli import Fixture, TARGET, install, tree

OTHER = "x86_64/amd/zen3"
HEADER = "# eb-local forward-map 1\n"
LIB = "libeb-local-forward.so"
CC = shutil.which("cc") or shutil.which("gcc")
NO_USERNS = "does not let an unprivileged user create a user namespace"


def strict():
    return os.environ.get("EB_LOCAL_REQUIRE_TOOLS", "").strip().lower() not in ("", "0", "false")


def generation(prefix, name, version, run_id, target=TARGET):
    """A hidden generation directory beside `software/NAME/VERSION`."""
    gen = tree(prefix, target) / "software" / name / f".{version}.{run_id}"
    (gen / "lib").mkdir(parents=True)
    return gen


@unittest.skipUnless(binary.ZIG, "forward-map and forward-exec are commands of the Zig build")
class HookFixture(Fixture):
    def setUp(self):
        super().setUp()
        self.base = self.provider("zlib", "1.3.1", files={"lib/libz.so.1": ""})
        self.live = forward(self.user, "zlib", "1.3.1", self.base)

    def files(self):
        found = sorted((self.user / ".eb-local" / "forward").glob(f"*/{LIB}"))
        self.assertEqual(len(found), 1, found)
        return found[0], found[0].with_name("forward.map")

    def write(self, *args, **extra):
        run = self.run_tool("forward-map", "--write", *args, **extra)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        return run

    def doctor(self, *needles, **extra):
        run = self.run_tool("doctor", **extra)
        self.assertIn(run.returncode, (0, 1), run.stderr)
        return [x for x in run.stdout.splitlines() if all(n in x for n in needles)]


class ForwardMap(HookFixture):
    def test_a_row_for_each_forwarder_that_has_a_base_copy(self):
        gsl = self.provider("GSL", "2.8")
        gen = generation(self.user, "GSL", "2.8", "g1")
        gsl_live = forward(self.user, "GSL", "2.8", gen)
        run = self.run_tool("forward-map")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout, f"{HEADER}{gsl}\t{gsl_live}\n{self.base}\t{self.live}\n")
        self.assertFalse((self.user / ".eb-local" / "forward").exists())

    def test_target_restricts_the_table_and_is_recorded(self):
        other = install(self.repo, "zlib", "1.3.1", target=OTHER)
        forward(self.user, "zlib", "1.3.1", other, target_arch=OTHER)
        both = self.run_tool("forward-map").stdout
        self.assertEqual(len(both.splitlines()), 3, both)
        run = self.run_tool("forward-map", "--target", "zen4")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout, f"{HEADER}# target: {TARGET}\n{self.base}\t{self.live}\n")

    def test_a_forwarder_without_a_base_copy_is_left_out_and_named(self):
        elsewhere = self.root / "elsewhere" / "tool"
        elsewhere.mkdir(parents=True)
        forward(self.user, "tool", "1.0", elsewhere)
        run = self.run_tool("forward-map")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout, f"{HEADER}{self.base}\t{self.live}\n")
        self.assertIn("left out of the table: tool/1.0", run.stderr)

    def test_a_target_elsewhere_still_stands_in_front_of_the_base_copy(self):
        tool = self.provider("tool", "1.0")
        elsewhere = self.root / "elsewhere" / "tool"
        elsewhere.mkdir(parents=True)
        live = forward(self.user, "tool", "1.0", elsewhere)
        self.assertIn(f"{tool}\t{live}\n", self.run_tool("forward-map").stdout)

    def test_write_puts_the_hook_and_the_table_in_the_layer(self):
        run = self.write()
        lib, table = self.files()
        self.assertEqual(lib.read_bytes()[:4], b"\x7fELF")
        self.assertTrue(os.access(lib, os.X_OK))
        self.assertEqual(table.read_text(), self.run_tool("forward-map").stdout)
        self.assertIn(f"export LD_AUDIT={lib}\n", run.stdout)
        self.assertIn(f"export EB_LOCAL_FORWARD_MAP={table}\n", run.stdout)
        first = lib.stat().st_ino
        self.write()
        self.assertEqual(lib.stat().st_ino, first, "an unchanged hook is not replaced")

    def test_write_for_the_project_layer(self):
        base = self.base
        forward(self.project, "zlib", "1.3.1", base)
        run = self.run_tool("--project", self.project, "forward-map", "--write")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        found = sorted((self.project / ".eb-local" / "forward").glob(f"*/{LIB}"))
        self.assertEqual(len(found), 1)
        self.assertIn(str(tree(self.project) / "software" / "zlib" / "1.3.1"), found[0].with_name("forward.map").read_text())

    def test_explain_shows_the_variables_and_the_flag_and_writes_nothing(self):
        run = self.run_tool("forward-map", "--write", "--explain")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse((self.user / ".eb-local" / "forward").exists())
        self.assertIn("Nothing was written.", run.stdout)
        self.assertIn(f"#   zlib/1.3.1 [{TARGET}]  {self.base} -> {self.live}\n", run.stdout)
        self.assertRegex(run.stdout, r"(?m)^export LD_AUDIT=\S+/" + LIB + "$")
        self.assertRegex(run.stdout, r"(?m)^export EB_LOCAL_FORWARD_MAP=\S+/forward\.map$")
        self.assertRegex(run.stdout, r"(?m)^#   -Wl,--depaudit=\S+/" + LIB + "$")
        self.assertIn("forwarders.hook is off [default]", run.stdout)
        self.assertIn("the hook is missing and the table is missing", run.stdout)
        for line in run.stdout.splitlines():
            self.assertTrue(line.startswith(("#", "export ")), line)

    def test_json_matches_the_schema(self):
        schema = load_schema("forward-map.schema.json")
        doc = self.json("forward-map")
        validate(doc, schema)
        declared(doc, schema)
        self.assertEqual(doc["state"], "missing")
        self.assertFalse(doc["written"])
        self.assertEqual(doc["rows"], [{"module": "zlib/1.3.1", "target": TARGET, "base": str(self.base), "forwarder": str(self.live)}])
        self.assertEqual(doc["linker_flag"], "-Wl,--depaudit=" + doc["hook"])
        written = self.json("forward-map", "--write")
        validate(written, schema)
        self.assertTrue(written["written"])
        self.assertEqual(written["state"], "current")
        self.assertTrue(written["hook_current"])
        self.assertEqual(written["environment"], {"LD_AUDIT": written["hook"], "EB_LOCAL_FORWARD_MAP": written["map"]})

    def test_a_new_forwarder_makes_the_table_stale(self):
        self.write()
        self.assertEqual(self.json("forward-map")["state"], "current")
        gsl = self.provider("GSL", "2.8")
        forward(self.user, "GSL", "2.8", gsl)
        self.assertEqual(self.json("forward-map")["state"], "stale")
        self.write()
        self.assertEqual(self.json("forward-map")["state"], "current")

    def test_usage_errors(self):
        for args, text in ((("forward-map", "extra"), "forward-map takes no argument"),
                           (("forward-map", "--dry-run"), "does not know '--dry-run'"),
                           (("forward-map", "--target", "no such"), "--target no such")):
            run = self.run_tool(*args)
            self.assertEqual(run.returncode, 2, run.stdout)
            self.assertIn(text, run.stderr)


class HookSetting(HookFixture):
    def test_env_exports_the_hook_only_when_the_setting_asks(self):
        self.write()
        lib, table = self.files()
        off = self.run_tool("env")
        self.assertEqual(off.returncode, 0, off.stderr)
        self.assertNotIn("LD_AUDIT=", off.stdout)
        self.assertNotIn("EB_LOCAL_FORWARD_MAP", off.stdout)
        on = self.run_tool("env", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(on.returncode, 0, on.stderr)
        self.assertIn(f"export LD_AUDIT={lib}\nexport EB_LOCAL_FORWARD_MAP={table}\n", on.stdout)
        self.config.write_text('[forwarders]\nhook = "env"\n')
        self.config.chmod(0o600)
        self.assertIn(f"export LD_AUDIT={lib}\n", self.run_tool("env").stdout)
        self.assertEqual(self.run_tool("config", "--get=forwarders.hook").stdout, "env\n")

    def test_env_keeps_the_audit_libraries_the_shell_named_after_the_hook(self):
        self.write()
        lib, _ = self.files()
        other = "/opt/tools/lib/libspy.so"
        for had, want in ((other, f"{lib}:{other}"), (f"{other}:{lib}", f"{lib}:{other}"), (str(lib), str(lib))):
            run = self.run_tool("env", EB_LOCAL_FORWARDERS_HOOK="env", LD_AUDIT=had)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn(f"export LD_AUDIT={want}\n", run.stdout)

    def test_env_without_the_files_sets_nothing_and_names_the_command(self):
        run = self.run_tool("env", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("LD_AUDIT=", run.stdout)
        self.assertIn("so the lines set no LD_AUDIT", run.stderr)
        self.assertIn("eb-local forward-map --write", run.stderr)

    def test_env_warns_about_a_stale_table_and_still_exports(self):
        self.write()
        forward(self.user, "GSL", "2.8", self.provider("GSL", "2.8"))
        run = self.run_tool("env", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertIn("is not what the forwarders of", run.stderr)
        self.assertIn("export LD_AUDIT=", run.stdout)

    def test_a_value_other_than_off_or_env_is_refused(self):
        run = self.run_tool("config", EB_LOCAL_FORWARDERS_HOOK="build")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("EB_LOCAL_FORWARDERS_HOOK is off or env", run.stderr)


class HookTrust(HookFixture):
    """`env` names a hook only when nobody but the caller and root can replace
    it, its table or a directory above them."""

    def setUp(self):
        super().setUp()
        self.write()
        self.lib, self.table = self.files()
        # The directories of a test are removed whatever mode a test left.
        self.addCleanup(lambda: [d.chmod(0o700) for d in (self.user, *self.lib.parents[:3]) if d.is_dir() and not d.is_symlink()])

    def env_lines(self, **extra):
        run = self.run_tool("env", EB_LOCAL_FORWARDERS_HOOK="env", **extra)
        self.assertEqual(run.returncode, 0, run.stderr)
        return run

    def assert_exported(self):
        self.assertIn(f"export LD_AUDIT={self.lib}\nexport EB_LOCAL_FORWARD_MAP={self.table}\n", self.env_lines().stdout)

    def assert_refused(self, *needles):
        run = self.env_lines()
        self.assertNotIn("LD_AUDIT=", run.stdout)
        self.assertNotIn("EB_LOCAL_FORWARD_MAP", run.stdout)
        self.assertIn("so the lines set no LD_AUDIT", run.stderr)
        for needle in needles:
            self.assertIn(needle, run.stderr)
        return run

    def test_the_hook_of_a_prefix_only_the_caller_writes_is_exported(self):
        self.assertEqual(self.lib.parent.stat().st_mode & 0o022, 0)
        self.assertEqual(self.lib.stat().st_mode & 0o022, 0)
        self.assertEqual(self.table.stat().st_mode & 0o022, 0)
        self.assert_exported()
        self.assertEqual(self.doctor("set no LD_AUDIT", EB_LOCAL_FORWARDERS_HOOK="env"), [])

    def test_a_replaced_hook_is_not_exported(self):
        # The same size, the same mode, the same owner: one byte differs.
        raw = bytearray(self.lib.read_bytes())
        raw[-1] ^= 0x01
        self.lib.write_bytes(bytes(raw))
        self.assert_refused(f"{self.lib} is not the hook this eb-local carries", "eb-local forward-map --write")
        found = self.doctor("set no LD_AUDIT", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])
        self.assertIn("is not the hook this eb-local carries", found[0])
        # Writing it again restores the export.
        self.write()
        self.assert_exported()

    def test_a_hook_replaced_through_a_rename_is_not_exported(self):
        other = self.lib.with_name("other.so")
        other.write_bytes(b"\x7fELF" + b"\0" * 64)
        other.chmod(0o755)
        other.replace(self.lib)
        self.assert_refused("is not the hook this eb-local carries")

    def test_a_group_writable_hook_directory_is_not_exported(self):
        for mode in (0o775, 0o757, 0o2775):
            with self.subTest(mode=oct(mode)):
                self.lib.parent.chmod(mode)
                run = self.assert_refused(f"{self.lib.parent} is writable by group or others", "forward-exec")
                self.assertNotIn("forward-map --write", run.stderr)
                found = self.doctor("set no LD_AUDIT", EB_LOCAL_FORWARDERS_HOOK="env")
                self.assertEqual(len(found), 1, found)
                self.assertTrue(found[0].startswith("warn"), found[0])
                self.assertIn("is writable by group or others", found[0])
                self.assertEqual(self.doctor("a current table of", EB_LOCAL_FORWARDERS_HOOK="env")[0][:2], "ok")
        self.lib.parent.chmod(0o700)
        self.assert_exported()

    def test_a_group_writable_directory_above_the_hook_is_not_exported(self):
        for above in (self.lib.parents[1], self.lib.parents[2], self.user):
            with self.subTest(directory=above.name):
                was = above.stat().st_mode & 0o7777
                above.chmod(0o775)
                self.assert_refused(f"{above} is writable by group or others")
                above.chmod(was)
        self.assert_exported()

    def test_a_group_writable_hook_or_table_is_not_exported(self):
        for path in (self.lib, self.table):
            with self.subTest(file=path.name):
                was = path.stat().st_mode & 0o7777
                path.chmod(was | 0o020)
                self.assert_refused(f"{path} is writable by group or others")
                path.chmod(was | 0o002)
                self.assert_refused(f"{path} is writable by group or others")
                path.chmod(was)
        self.assert_exported()

    def test_a_hook_or_a_table_that_is_a_symbolic_link_is_not_exported(self):
        for path in (self.lib, self.table):
            with self.subTest(file=path.name):
                real = path.with_name(path.name + ".real")
                path.rename(real)
                path.symlink_to(real)
                self.assert_refused(str(path), "is not a regular file that can be read")
                path.unlink()
                real.rename(path)
        self.assert_exported()

    def test_consumers_counts_no_cover_from_a_hook_env_does_not_name(self):
        install(self.user, "app", "1.0", elfs={"lib/libapp.so": elf(runpath=f"{self.base}/lib", needed=["libz.so.1"])})
        self.assertEqual(self.consumers("zlib/1.3.1", EB_LOCAL_FORWARDERS_HOOK="env")["coverage"][0]["covered_by_hook"], 1)
        self.lib.parent.chmod(0o775)
        refused = self.consumers("zlib/1.3.1", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertIsNone(refused["hook"])
        self.assertEqual(refused["coverage"][0]["covered_by_hook"], 0)
        # A shell that names the hook by hand loads it, whatever env would do.
        self.assertEqual(self.consumers("zlib/1.3.1", LD_AUDIT=str(self.lib))["coverage"][0]["covered_by_hook"], 1)

    def test_doctor_names_a_hook_in_ld_audit_that_someone_else_can_replace(self):
        self.lib.parent.chmod(0o775)
        found = self.doctor("someone else can replace", LD_AUDIT=str(self.lib))
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])
        self.assertIn("Unset LD_AUDIT", found[0])
        self.lib.parent.chmod(0o700)
        self.assertEqual(self.doctor("someone else can replace", LD_AUDIT=str(self.lib)), [])

    def test_the_hook_of_a_project_prefix_is_written_and_not_exported(self):
        forward(self.project, "zlib", "1.3.1", self.base)
        run = self.run_tool("--project", self.project, "forward-map", "--write", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        found = sorted((self.project / ".eb-local" / "forward").glob(f"*/{LIB}"))
        self.assertEqual(len(found), 1, found)
        self.assertNotEqual(found[0].parent.stat().st_mode & 0o020, 0, "a project directory is group-writable")
        self.assertIn("eb-local env and eb-local dev set no LD_AUDIT", run.stdout)
        self.assertIn(f"{found[0].parent} is writable by group or others", run.stdout)
        self.assertNotIn("export LD_AUDIT and", run.stdout)
        explain = self.run_tool("--project", self.project, "forward-map", "--explain", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(explain.returncode, 0, explain.stderr)
        self.assertIn("eb-local env and eb-local dev set neither variable", explain.stdout)
        self.assertIn("is writable by group or others", explain.stdout)

    def test_write_says_env_exports_the_hook_of_a_user_prefix(self):
        run = self.write(EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertIn("eb-local env and eb-local dev export LD_AUDIT and EB_LOCAL_FORWARD_MAP", run.stdout)
        explain = self.run_tool("forward-map", "--explain", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertIn("eb-local env and eb-local dev export the two variables below", explain.stdout)


class Doctor(HookFixture):
    def test_nothing_written_and_nothing_asked_is_no_line(self):
        self.assertEqual(self.doctor("loader hook"), [])

    def test_a_hook_that_nothing_loads_is_an_info_line(self):
        self.write()
        found = self.doctor("loader hook")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("info"), found[0])
        self.assertIn("nothing loads it", found[0])

    def test_a_sound_hook_is_ok_with_its_rows(self):
        self.write()
        found = self.doctor("loader hook", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("ok"), found[0])
        self.assertIn("a current table of 1 row(s)", found[0])

    def test_a_missing_hook_and_a_missing_table_are_warnings(self):
        found = self.doctor("eb-local forward-map --write", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(len(found), 2, found)
        self.assertTrue(all(x.startswith("warn") for x in found), found)
        self.assertIn(f"{LIB} is missing", found[0])
        self.assertIn("forward.map is missing", found[1])

    def test_a_hook_the_loader_refuses_is_a_warning(self):
        self.write()
        lib, _ = self.files()
        lib.write_bytes(b"not a shared object\n")
        found = self.doctor("cannot be loaded", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])

    def test_a_stale_table_is_a_warning(self):
        self.write()
        forward(self.user, "GSL", "2.8", self.provider("GSL", "2.8"))
        found = self.doctor("is stale", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])

    def test_a_malformed_table_is_a_warning(self):
        self.write()
        _, table = self.files()
        table.write_text("no tab on this line\n")
        found = self.doctor("accepts no table", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])

    def test_ld_audit_with_an_empty_table_is_a_warning(self):
        self.live.unlink()
        self.write()
        lib, table = self.files()
        self.assertEqual(table.read_text(), HEADER)
        found = self.doctor("is empty", LD_AUDIT=str(lib))
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("warn"), found[0])
        self.assertIn("LD_AUDIT loads the loader hook in every process", found[0])
        by_setting = self.doctor("is empty", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertTrue(by_setting[0].startswith("info"), by_setting)

    def test_ld_audit_that_names_a_hook_that_is_gone(self):
        gone = self.root / "gone" / LIB
        found = self.doctor("LD_AUDIT names the loader hook", LD_AUDIT=str(gone))
        self.assertEqual(len(found), 1, found)
        self.assertIn(str(gone), found[0])


class Consumers(HookFixture):
    def setUp(self):
        super().setUp()
        install(self.user, "app", "1.0", elfs={"lib/libapp.so": elf(runpath=f"{self.base}/lib", needed=["libz.so.1"])})

    def test_without_a_hook_a_bypass_is_not_covered(self):
        doc = self.consumers("zlib/1.3.1")
        schema = load_schema("consumers.schema.json")
        validate(doc, schema)
        declared(doc, schema)
        self.assertIsNone(doc["hook"])
        self.assertEqual(doc["coverage"][0]["bind_base_directly"], 1)
        self.assertEqual(doc["coverage"][0]["covered_by_hook"], 0)
        flags = [c["covered_by_hook"] for p in doc["providers"] for c in p["consumers"]]
        self.assertEqual(flags, [False])
        self.assertNotIn("loader hook", self.run_tool("consumers", "zlib/1.3.1").stdout)

    def test_an_active_hook_covers_the_bypass(self):
        self.write()
        lib, _ = self.files()
        for extra in ({"EB_LOCAL_FORWARDERS_HOOK": "env"}, {"LD_AUDIT": str(lib)}):
            doc = self.consumers("zlib/1.3.1", **extra)
            schema = load_schema("consumers.schema.json")
            validate(doc, schema)
            declared(doc, schema)
            self.assertEqual(doc["hook"]["library"], str(lib))
            self.assertEqual(doc["coverage"][0]["bind_base_directly"], 1)
            self.assertEqual(doc["coverage"][0]["covered_by_hook"], 1)
            got = [(c["group"], c["covered_by_hook"]) for p in doc["providers"] for c in p["consumers"]]
            self.assertEqual(got, [("bypass", True)])
            text = self.run_tool("consumers", "zlib/1.3.1", **extra).stdout
            self.assertIn("[covered by the loader hook]", text)
            self.assertIn("The loader hook covers the 1 that bind to the base copy directly", text)

    def test_a_table_without_the_row_covers_nothing(self):
        self.live.unlink()
        self.write()
        forward(self.user, "zlib", "1.3.1", self.base, module=False)
        doc = self.consumers("zlib/1.3.1", EB_LOCAL_FORWARDERS_HOOK="env")
        self.assertEqual(doc["coverage"][0]["covered_by_hook"], 0)


class ForwardExec(HookFixture):
    def setUp(self):
        super().setUp()
        self.gsl = self.provider("GSL", "2.8")
        self.gen = generation(self.user, "GSL", "2.8", "g1")
        forward(self.user, "GSL", "2.8", self.gen)

    def test_dry_run_prints_the_mounts_and_both_equivalents(self):
        for flag in ("--dry-run", "--explain"):
            run = self.run_tool("forward-exec", flag, "--", "prog", "an arg")
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("Nothing was run.", run.stdout)
            self.assertIn(f"# GSL/2.8 [{TARGET}]: {self.gen} over {self.gsl}\n", run.stdout)
            self.assertIn(f"# zlib/1.3.1 [{TARGET}]: points at the base; no mount\n", run.stdout)
            self.assertIn(f"bwrap --dev-bind / / --ro-bind {self.gen} {self.gsl} -- prog 'an arg'\n", run.stdout)
            self.assertIn("unshare --user --map-root-user --mount sh -c 'mount --bind \"$1\" \"$2\" && shift 2 && exec \"$@\"' sh "
                          f"{self.gen} {self.gsl} prog 'an arg'\n", run.stdout)
            self.assertIn("namespace of its own", run.stdout)

    def test_the_share_key_comes_from_the_job_or_the_option(self):
        run = self.run_tool("forward-exec", "--dry-run", "prog", SLURM_JOB_ID="123")
        self.assertIn("share key slurm-123", run.stdout)
        run = self.run_tool("forward-exec", "--dry-run", "prog", PMIX_NAMESPACE="prterun-node@1")
        self.assertIn("share key pmix-prterun-node_1 ", run.stdout)
        run = self.run_tool("forward-exec", "--dry-run", "--share", "mine", "prog", SLURM_JOB_ID="123")
        self.assertIn("share key mine ", run.stdout)
        run = self.run_tool("forward-exec", "--dry-run", "--no-share", "prog", SLURM_JOB_ID="123")
        self.assertIn("namespace of its own", run.stdout)

    def test_target_selects_the_forwarders(self):
        run = self.run_tool("forward-exec", "--dry-run", "--target", OTHER, "prog")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("# 0 forwarder(s)", run.stdout)
        self.assertIn("the command runs as it is:\nprog\n", run.stdout)

    def test_options_after_the_command_are_the_command_s(self):
        run = self.run_tool("forward-exec", "--dry-run", "prog", "--dry-run", "--share")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(" -- prog --dry-run --share\n", run.stdout)

    def test_usage_errors(self):
        for args, text in ((("forward-exec",), "forward-exec takes a command"),
                           (("forward-exec", "--dry-run"), "forward-exec takes a command"),
                           (("forward-exec", "--share", "a/b", "prog"), "--share takes a key"),
                           (("forward-exec", "--share", "k", "--no-share", "prog"), "--share KEY or --no-share, not both"),
                           (("forward-exec", "--write", "prog"), "does not know '--write'")):
            run = self.run_tool(*args)
            self.assertEqual(run.returncode, 2, run.stdout)
            self.assertIn(text, run.stderr)

    def test_with_no_mount_to_make_the_command_runs_as_it_is(self):
        run = self.run_tool("forward-exec", "--target", OTHER, "--", "sh", "-c", "readlink /proc/self/ns/user; echo $1", "sh", "ran")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.splitlines(), [os.readlink("/proc/self/ns/user"), "ran"])

    def test_a_command_that_is_not_there_exits_127(self):
        run = self.run_tool("forward-exec", "--", "no-such-program-here")
        self.assertEqual(run.returncode, 127, run.stdout)
        self.assertIn("no-such-program-here is not on PATH", run.stderr)


VAL_C = "int val(void) { return %d; }\n"
MID_C = "int val(void);\nint mid(void) { return val(); }\n"
APP_C = r'''
#include <stdio.h>
#include <string.h>
int mid(void);
int main(void) {
    char line[4096];
    FILE *f = fopen("/proc/self/maps", "r");
    if (!f) return 3;
    printf("val %d\n", mid());
    while (fgets(line, sizeof line, f))
        if (strstr(line, "libval.so.1") && strstr(line, " r-xp ")) fputs(line, stdout);
    return 0;
}
'''


def mapped_identity(path):
    """The device and inode /proc/self/maps prints for a mapping of PATH."""
    with open(path, "rb") as f, mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ) as m:
        for line in Path("/proc/self/maps").read_text().splitlines():
            fields = line.split(None, 5)
            if len(fields) == 6 and fields[5] == str(path):
                assert len(m) > 0
                return fields[3], fields[4]
    raise AssertionError(f"{path} is not in /proc/self/maps")


@unittest.skipUnless(binary.ZIG, "forward-map and forward-exec are commands of the Zig build")
class Mapped(Fixture):
    """A program in the layer that reaches libval only through libmid, a
    library of the base whose DT_RPATH names the base copy of libval."""

    def setUp(self):
        super().setUp()
        if not CC:
            reason = "no C compiler (cc or gcc) on PATH to build the libraries"
            if strict():
                self.fail(f"{reason} (EB_LOCAL_REQUIRE_TOOLS=1)")
            self.skipTest(reason)
        self.src = self.root / "src"
        self.src.mkdir()
        self.val_base = self.provider("val", "1.0")
        self.val_gen = generation(self.user, "val", "1.0", "g1")
        self.mid = self.provider("mid", "1.0")
        self.app_root = install(self.user, "app", "1.0")
        self.v1 = self.library(self.val_base, 1)
        self.v2 = self.library(self.val_gen, 2)
        (self.src / "mid.c").write_text(MID_C)
        (self.mid / "lib").mkdir()
        self.cc("-shared", "-fPIC", "-Wl,-soname,libmid.so.1", "-o", self.mid / "lib" / "libmid.so.1", self.src / "mid.c",
                self.v1, "-Wl,--disable-new-dtags", f"-Wl,-rpath,{self.val_base}/lib")
        (self.src / "app.c").write_text(APP_C)
        (self.app_root / "bin").mkdir()
        self.app = self.app_root / "bin" / "app"
        self.cc("-o", self.app, self.src / "app.c", self.mid / "lib" / "libmid.so.1",
                "-Wl,--disable-new-dtags", f"-Wl,-rpath,{self.mid}/lib", f"-Wl,-rpath-link,{self.val_base}/lib")
        self.live = forward(self.user, "val", "1.0", self.val_gen)
        self.id1 = mapped_identity(self.v1)
        self.id2 = mapped_identity(self.v2)
        self.assertNotEqual(self.id1, self.id2)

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

    def report(self, text):
        """(value, (device, inode)) from what the program printed."""
        lines = text.splitlines()
        self.assertEqual(len(lines), 2, text)
        fields = lines[1].split(None, 5)
        return int(lines[0].split()[1]), (fields[3], fields[4])

    def run_app(self, **extra):
        run = subprocess.run([str(self.app)], env={"PATH": "/usr/bin:/bin", **extra}, capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stderr, "")
        return self.report(run.stdout)

    def hook(self):
        run = self.run_tool("forward-map", "--write")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        lib = next((self.user / ".eb-local" / "forward").glob(f"*/{LIB}"))
        return lib, lib.with_name("forward.map")

    def need_namespace(self, run):
        if NO_USERNS not in run.stderr:
            return
        reason = "this kernel or site refuses unprivileged user namespaces: " + run.stderr.strip().splitlines()[0]
        if strict():
            self.fail(f"{reason} (EB_LOCAL_REQUIRE_TOOLS=1)")
        self.skipTest(reason)


class LoaderHook(Mapped):
    def test_without_the_hook_the_base_copy_is_mapped(self):
        self.assertEqual(self.run_app(), (1, self.id1))

    def test_with_ld_audit_the_forwarder_copy_is_mapped(self):
        lib, table = self.hook()
        self.assertEqual(self.run_app(LD_AUDIT=str(lib), EB_LOCAL_FORWARD_MAP=str(table)), (2, self.id2))

    def test_the_hook_reads_the_table_beside_it_without_the_variable(self):
        lib, _ = self.hook()
        self.assertEqual(self.run_app(LD_AUDIT=str(lib)), (2, self.id2))

    def test_after_the_link_is_retargeted_to_the_base_the_base_copy_is_mapped_again(self):
        lib, table = self.hook()
        before = table.read_text()
        self.assertEqual(self.run_app(LD_AUDIT=str(lib)), (2, self.id2))
        self.live.unlink()
        self.live.symlink_to(self.val_base)
        self.assertEqual(self.run_tool("forward-map").stdout, before, "a retarget does not change the table")
        self.assertEqual(self.run_app(LD_AUDIT=str(lib)), (1, self.id1))
        self.live.unlink()
        self.live.symlink_to(self.val_gen)
        self.assertEqual(self.run_app(LD_AUDIT=str(lib)), (2, self.id2))

    def test_a_sibling_directory_with_a_longer_name_is_not_rewritten(self):
        lib, table = self.hook()
        table.write_text(f"{str(self.val_base)[:-1]}\t{self.live}\n")
        self.assertEqual(self.run_app(LD_AUDIT=str(lib)), (1, self.id1))

    def test_a_malformed_or_missing_table_leaves_every_load_as_it_was(self):
        lib, table = self.hook()
        other = self.root / "other.map"
        for text in ("not a table\n", f"{self.val_base}\t{self.live}\nrelative\t/x\n", "x" * 70000):
            other.write_text(text)
            self.assertEqual(self.run_app(LD_AUDIT=str(lib), EB_LOCAL_FORWARD_MAP=str(other)), (1, self.id1))
        self.assertEqual(self.run_app(LD_AUDIT=str(lib), EB_LOCAL_FORWARD_MAP=str(self.root / "absent.map")), (1, self.id1))
        table.unlink()
        self.assertEqual(self.run_app(LD_AUDIT=str(lib)), (1, self.id1))

    def test_a_program_linked_with_depaudit_needs_no_variable(self):
        lib, _ = self.hook()
        linked = self.app_root / "bin" / "app-depaudit"
        self.cc("-o", linked, self.src / "app.c", self.mid / "lib" / "libmid.so.1", "-Wl,--disable-new-dtags",
                f"-Wl,-rpath,{self.mid}/lib", f"-Wl,-rpath-link,{self.val_base}/lib", f"-Wl,--depaudit={lib}")
        run = subprocess.run([str(linked)], env={"PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.report(run.stdout), (2, self.id2))

    def test_the_hook_exports_the_two_audit_functions_only(self):
        nm = shutil.which("nm")
        if not nm:
            reason = "no nm on PATH to list the hook's symbols"
            if strict():
                self.fail(f"{reason} (EB_LOCAL_REQUIRE_TOOLS=1)")
            self.skipTest(reason)
        lib, _ = self.hook()
        run = subprocess.run([nm, "-D", "--defined-only", str(lib)], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(sorted(line.split()[-1] for line in run.stdout.splitlines()), ["la_objsearch", "la_version"])
        needed = subprocess.run([shutil.which("readelf") or "readelf", "-d", str(lib)], capture_output=True, text=True)
        self.assertNotIn("(NEEDED)", needed.stdout)


class Mount(Mapped):
    def exec(self, *args, **extra):
        return self.run_tool("forward-exec", *args, XDG_RUNTIME_DIR=str(self.runtime), **extra)

    def setUp(self):
        super().setUp()
        self.runtime = self.root / "run"
        self.runtime.mkdir(mode=0o700)

    def test_inside_forward_exec_a_program_that_names_the_base_path_maps_the_target(self):
        self.assertEqual(self.run_app(), (1, self.id1))
        run = self.exec("--", self.app)
        self.need_namespace(run)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.report(run.stdout), (2, self.id2))
        self.assertEqual(self.run_app(), (1, self.id1), "nothing changed outside the namespace")

    def test_the_mount_is_read_only_and_the_command_keeps_its_user_and_directory(self):
        run = self.exec("--", "sh", "-c", f"id -u; pwd; touch {self.val_base}/new 2>/dev/null; echo touch=$?")
        self.need_namespace(run)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.splitlines(), [str(os.getuid()), str(self.root), "touch=1"])
        self.assertFalse((self.val_gen / "new").exists())

    def test_a_forwarder_that_points_at_the_base_makes_no_namespace(self):
        self.live.unlink()
        self.live.symlink_to(self.val_base)
        run = self.exec("--", "readlink", "/proc/self/ns/user")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), os.readlink("/proc/self/ns/user"))

    def test_the_exit_status_is_the_command_s(self):
        run = self.exec("--", "sh", "-c", "exit 7")
        self.need_namespace(run)
        self.assertEqual(run.returncode, 7, run.stderr)

    def spawn(self, key, seconds):
        argv = [binary.ZIG, "forward-exec", *(["--share", key] if key else ["--no-share"]), "--", "sh", "-c",
                f"readlink /proc/self/ns/user /proc/self/ns/mnt; {self.app}; sleep {seconds}"]
        env = dict(self.env, XDG_RUNTIME_DIR=str(self.runtime))
        return subprocess.Popen(argv, env=env, cwd=self.root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def finish(self, procs):
        out = []
        for p in procs:
            stdout, stderr = p.communicate(timeout=60)
            self.need_namespace(subprocess.CompletedProcess(p.args, p.returncode, stdout, stderr))
            self.assertEqual(p.returncode, 0, stderr)
            self.assertEqual(stderr, "")
            lines = stdout.splitlines()
            self.assertEqual(self.report("\n".join(lines[2:])), (2, self.id2))
            out.append(tuple(lines[:2]))
        return out

    def test_two_processes_with_one_key_share_one_namespace(self):
        first = self.spawn("job-1", 4)
        deadline = time.time() + 30
        while not list(self.runtime.glob("eb-local-forward/job-1@*.ns")) and first.poll() is None and time.time() < deadline:
            time.sleep(0.05)
        time.sleep(0.3)
        second = self.spawn("job-1", 0)
        got = self.finish([first, second])
        self.assertEqual(got[0], got[1])
        here = (os.readlink("/proc/self/ns/user"), os.readlink("/proc/self/ns/mnt"))
        self.assertNotEqual(got[0][0], here[0])
        self.assertNotEqual(got[0][1], here[1])

    def test_processes_that_start_together_share_one_namespace(self):
        got = self.finish([self.spawn("job-2", 3) for _ in range(6)])
        self.assertEqual(len(set(got)), 1, got)

    def test_another_key_and_no_share_are_other_namespaces(self):
        got = self.finish([self.spawn("job-3", 3), self.spawn("job-4", 3), self.spawn(None, 3)])
        self.assertEqual(len({x[0] for x in got}), 3, got)

    def test_a_retargeted_link_makes_a_new_namespace_under_the_same_key(self):
        first = self.spawn("job-5", 4)
        deadline = time.time() + 30
        while not list(self.runtime.glob("eb-local-forward/job-5@*.ns")) and first.poll() is None and time.time() < deadline:
            time.sleep(0.05)
        time.sleep(0.3)
        gen2 = generation(self.user, "val", "1.0", "g2")
        shutil.copy(self.v2, gen2 / "lib" / "libval.so.1")
        self.live.unlink()
        self.live.symlink_to(gen2)
        run = self.exec("--share", "job-5", "--", "sh", "-c", f"readlink /proc/self/ns/user; cat /proc/self/mountinfo | grep -c '{gen2.name} '")
        self.need_namespace(run)
        self.assertEqual(run.returncode, 0, run.stderr)
        got = self.finish([first])
        self.assertNotEqual(run.stdout.splitlines()[0], got[0][0])

    def test_a_state_file_whose_members_are_gone_is_replaced(self):
        run = self.exec("--share", "job-6", "--", "readlink", "/proc/self/ns/user")
        self.need_namespace(run)
        self.assertEqual(run.returncode, 0, run.stderr)
        again = self.exec("--share", "job-6", "--", "readlink", "/proc/self/ns/user")
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertEqual(again.stderr, "")
        states = list(self.runtime.glob("eb-local-forward/*.ns"))
        self.assertEqual(len(states), 1, states)
        text = states[0].read_text()
        self.assertTrue(text.startswith("eb-local forward-exec 1\ndigest "), text)
        self.assertEqual(text.count("\nmember "), 1, text)

    def test_no_share_with_an_mpi_launcher_warns_once(self):
        run = self.exec("--no-share", "--", "true", PMIX_RANK="0")
        self.need_namespace(run)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stderr.count("\n"), 1, run.stderr)
        self.assertIn("loses its shared-memory transport between the ranks of a node", run.stderr)
        self.assertIn("eb-local forward-map --explain", run.stderr)
        quiet = self.exec("--no-share", "--", "true")
        self.assertEqual(quiet.stderr, "")


if __name__ == "__main__":
    unittest.main()
