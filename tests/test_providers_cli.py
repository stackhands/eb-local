#!/usr/bin/env python3
"""eb-local providers and consumers, the bindings record a build writes, the
shadow notice of env, dev and doctor, and the consumer check of uninstall.

Trees are built on disk the way EESSI-extend lays them out, with tiny ELF
files from elffix; no compiler is needed. The base is a directory named by
EESSI_CVMFS_REPO.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

import binary
import support
from elffix import elf
from test_json_cli import load_schema, validate
from test_storage import StorageFixture, DOUBLE

TARGET = "x86_64/amd/zen4"
NOW = int(time.time())
DAY = 86400


def tree(prefix, target=TARGET, version="2026.06"):
    return Path(prefix) / "versions" / version / "software" / "linux" / target


def install(prefix, name, version, *, files=None, elfs=None, links=None, lua=None, eb=None, mtime=None, target=TARGET):
    """One installed module: module file, software directory, optional contents."""
    t = tree(prefix, target)
    mod = t / "modules" / "all" / name / f"{version}.lua"
    mod.parent.mkdir(parents=True, exist_ok=True)
    mod.write_text(lua if lua is not None else "-- module\n")
    if mtime is not None:
        os.utime(mod, (mtime, mtime))
    root = t / "software" / name / version
    (root / "easybuild").mkdir(parents=True, exist_ok=True)
    for rel, data in (files or {}).items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data)
    for rel, data in (elfs or {}).items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    for rel, target_path in (links or {}).items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.symlink_to(target_path)
    if eb is not None:
        (root / "easybuild" / f"{name}-{version}.eb").write_text(eb)
    return root


@unittest.skipUnless(binary.ZIG, "providers and consumers are commands of the Zig build")
class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="eb-local-providers-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.user = self.root / "user"
        self.project = self.root / "project"
        self.repo = self.root / "cvmfs" / "software.eessi.io"
        self.user.mkdir()
        self.project.mkdir()
        self.config = self.root / "site.toml"
        self.config.write_text("")
        self.config.chmod(0o600)
        self.env = {
            "PATH": support.host_tools(self.root),
            "HOME": str(self.root),
            "EB_LOCAL_CONFIG": str(self.config),
            "EB_LOCAL_PREFIX": str(self.user),
            "EESSI_CVMFS_REPO": str(self.repo),
            "EESSI_VERSION": "2026.06",
            "EESSI_SOFTWARE_SUBDIR": TARGET,
        }

    def run_tool(self, *args, **extra):
        env = dict(self.env, **extra)
        return subprocess.run([binary.ZIG, *map(str, args)], env=env, cwd=self.root, capture_output=True, text=True)

    def json(self, *args, **extra):
        run = self.run_tool(*args, "--json", **extra)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        return json.loads(run.stdout)

    def provider(self, name, version, **kw):
        """A module in the base."""
        return install(self.repo, name, version, **kw)

    def consumers(self, module, *args, **extra):
        return self.json("consumers", module, *args, **extra)

    @staticmethod
    def rows(doc):
        """(group, module, kinds, source) of every consumer of every provider."""
        return [
            (c["group"], c["module"], {k["kind"]: k["count"] for k in c["kinds"]}, c["source"])
            for p in doc["providers"]
            for c in p["consumers"]
        ]


class Consumers(Fixture):
    def test_a_record_without_a_matching_key_is_not_trusted(self):
        zlib = self.provider("zlib", "1.3.1")
        bz2 = self.provider("bzip2", "1.0.8")
        app = install(self.user, "app", "1.0", elfs={"lib/liba.so": elf(rpath=f"{bz2}/lib")})
        record = {
            "schema_version": 1,
            "module": "app/1.0",
            "target": TARGET,
            "identity": "path+module-file-mtime",
            "key": "0" * 64,
            "binds": [{"module": "zlib/1.3.1", "root": str(zlib), "layer": "base", "provider_mtime": None,
                       "kinds": [{"kind": "rpath", "count": 2}]}],
        }
        (app / "easybuild" / "eb-local-bindings.json").write_text(json.dumps(record))
        doc = self.consumers("zlib/1.3.1")
        validate(doc, load_schema("consumers.schema.json"))
        self.assertEqual(self.rows(doc), [])
        found = self.consumers("bzip2/1.0.8")
        self.assertEqual(self.rows(found), [("path", "app/1.0", {"rpath": 1}, "cache")])
        self.assertTrue(found["providers"][0]["consumers"][0]["record_stale"])
        run = self.run_tool("consumers", "bzip2/1.0.8")
        self.assertIn("via: cache (record stale)", run.stdout)

    def test_a_tree_without_a_record_is_scanned_once_and_then_cached(self):
        zlib = self.provider("zlib", "1.3.1")
        install(self.user, "app", "1.0", elfs={"lib/libapp.so": elf(rpath=f"{zlib}/lib")})
        first = self.rows(self.consumers("zlib/1.3.1"))
        self.assertEqual(first, [("path", "app/1.0", {"rpath": 1}, "scan")])
        cached = sorted((self.user / ".eb-local" / "bindings").glob("*.json"))
        self.assertEqual(len(cached), 1)
        second = self.rows(self.consumers("zlib/1.3.1"))
        self.assertEqual(second, [("path", "app/1.0", {"rpath": 1}, "cache")])

    def test_a_changed_tree_is_scanned_again(self):
        zlib = self.provider("zlib", "1.3.1")
        bz2 = self.provider("bzip2", "1.0.8")
        app = install(self.user, "app", "1.0", elfs={"lib/libapp.so": elf(rpath=f"{zlib}/lib")})
        self.consumers("zlib/1.3.1")
        self.assertEqual(self.rows(self.consumers("zlib/1.3.1"))[0][3], "cache")
        (app / "lib" / "libapp.so").write_bytes(elf(rpath=f"{bz2}/lib"))
        self.assertEqual(self.rows(self.consumers("zlib/1.3.1")), [])
        self.assertEqual(self.rows(self.consumers("bzip2/1.0.8")), [("path", "app/1.0", {"rpath": 1}, "cache")])
        # a file added to the tree changes the key as well
        (app / "bin").mkdir()
        (app / "bin" / "tool").write_bytes(elf(rpath=f"{zlib}/lib"))
        self.assertEqual(self.rows(self.consumers("zlib/1.3.1"))[0][3], "scan")

    def test_every_kind_and_its_group(self):
        zlib = self.provider("zlib", "1.3.1")
        py = self.provider("Python", "3.14.2")
        self.provider("static", "2.0")
        self.provider("gzip", "1.0")
        self.provider("xz", "5.8.1")
        lua = 'depends_on("gzip/1.0")\ndepends_on("xz/5.8.1")\n'
        eb = "toolchain = {'name': 'system', 'version': 'system'}\n" \
             "dependencies = [('gzip', '1.0'), ('xz', '5.8.1')]\n" \
             "builddependencies = [('static', '2.0')]\n"
        install(
            self.user, "app", "1.0", lua=lua, eb=eb,
            elfs={
                "lib/liba.so": elf(rpath=f"{zlib}/lib", needed=["libz.so.1"]),
                "bin/prog": elf(interp=f"{py}/lib/ld.so"),
            },
            files={"bin/run": f"#!{py}/bin/python\nprint()\n", "share/app.pc": f"prefix={zlib}\n"},
            links={"lib/libz.so": f"{zlib}/lib/libz.so.1"},
        )
        (zlib / "lib").mkdir()
        (zlib / "lib" / "libz.so.1").write_bytes(b"")
        doc = self.consumers("zlib/1.3.1")
        self.assertEqual(len(self.rows(doc)), 1)
        group, module, kinds, _ = self.rows(doc)[0]
        self.assertEqual((group, module), ("path", "app/1.0"))
        self.assertEqual(kinds["rpath"], 1)
        self.assertEqual(kinds["needed"], 1)
        self.assertEqual(kinds["text"], 2)  # the .pc file and the symlink
        python = self.rows(self.consumers("Python/3.14.2"))
        self.assertEqual(python[0][0], "path")
        self.assertEqual(python[0][2], {"interp": 1, "shebang": 1})
        # by name: the module file loads gzip and xz; the recipe lists static only
        gz = self.rows(self.consumers("gzip/1.0"))
        self.assertEqual(gz, [("name", "app/1.0", {"module": 1}, "cache")])
        built_in = self.rows(self.consumers("static/2.0"))
        self.assertEqual(built_in, [("built_in", "app/1.0", {"declared": 1}, "cache")])
        # --kind keeps the trees that have that kind
        only = self.consumers("zlib/1.3.1", "--kind", "needed")
        self.assertEqual(len(self.rows(only)), 1)
        none = self.consumers("zlib/1.3.1", "--kind", "interp")
        self.assertEqual(self.rows(none), [])

    def test_text_output_groups_consumers(self):
        zlib = self.provider("zlib", "1.3.1")
        self.provider("gzip", "1.0")
        install(self.user, "app", "1.0", elfs={"lib/liba.so": elf(rpath=f"{zlib}/lib")})
        install(self.user, "tool", "2.0", lua='depends_on("zlib/1.3.1")\n')
        run = self.run_tool("consumers", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("bound by path (1)", run.stdout)
        self.assertIn("follows the name (1)", run.stdout)
        self.assertIn("rpath 1", run.stdout)
        self.assertIn("app/1.0", run.stdout)
        self.assertIn("active", run.stdout)

    def test_several_providers_are_reported_one_by_one_and_provider_picks_one(self):
        base = self.provider("zlib", "1.3.1")
        mine = install(self.user, "zlib", "1.3.1")
        install(self.user, "app", "1.0", elfs={"lib/liba.so": elf(rpath=f"{base}/lib")})
        install(self.user, "app2", "1.0", elfs={"lib/liba.so": elf(rpath=f"{mine}/lib")})
        doc = self.consumers("zlib/1.3.1")
        roots = {p["root"]: [c["module"] for c in p["consumers"]] for p in doc["providers"]}
        self.assertEqual(roots, {str(base): ["app/1.0"], str(mine): ["app2/1.0"]})
        self.assertEqual([p["active"] for p in doc["providers"]], [True, False])
        one = self.consumers("zlib/1.3.1", "--provider", mine)
        self.assertEqual([p["root"] for p in one["providers"]], [str(mine)])
        bad = self.run_tool("consumers", "zlib/1.3.1", "--provider", self.root / "elsewhere")
        self.assertEqual(bad.returncode, 2, bad.stdout + bad.stderr)

    def test_a_removed_provider_that_bindings_name_is_reported(self):
        gone = tree(self.repo) / "software" / "zlib" / "1.3.1"
        install(self.user, "app", "1.0", elfs={"lib/liba.so": elf(rpath=f"{gone}/lib")})
        doc = self.consumers("zlib/1.3.1")
        self.assertEqual([p["present"] for p in doc["providers"]], [False])
        self.assertEqual(self.rows(doc)[0][1], "app/1.0")

    def test_prefix_names_another_prefix_to_read(self):
        zlib = self.provider("zlib", "1.3.1")
        install(self.project, "team", "1.0", elfs={"lib/liba.so": elf(rpath=f"{zlib}/lib")})
        self.assertEqual(self.rows(self.consumers("zlib/1.3.1")), [])
        doc = self.consumers("zlib/1.3.1", "--prefix", self.project)
        self.assertEqual([r[1] for r in self.rows(doc)], ["team/1.0"])
        self.assertEqual(doc["providers"][0]["consumers"][0]["layer"], "other")

    def test_usage_errors_exit_two(self):
        for args in (["consumers"], ["consumers", "zlib"], ["consumers", "zlib/1.3.1", "--kind", "nope"],
                     ["consumers", "zlib/1.3.1", "--bogus"], ["providers", "--provider", "x"],
                     ["consumers", "a/1", "b/2"]):
            run = self.run_tool(*args)
            self.assertEqual(run.returncode, 2, f"{args}: {run.stdout}{run.stderr}")

    def test_no_consumers_is_exit_zero(self):
        self.provider("zlib", "1.3.1")
        run = self.run_tool("consumers", "zlib/1.3.1")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("no consumers", run.stdout)


class Providers(Fixture):
    def setUp(self):
        super().setUp()
        self.provider("zlib", "1.3.1", mtime=NOW)
        self.provider("bzip2", "1.0.8", mtime=NOW)
        install(self.user, "zlib", "1.3.1", mtime=NOW - 30 * DAY)
        install(self.project, "zlib", "1.3.1", mtime=NOW - 10 * DAY)
        install(self.user, "solo", "1.0")

    def test_without_names_only_modules_with_several_providers_are_listed(self):
        run = self.run_tool("providers", "--prefix", self.project)
        self.assertEqual(run.returncode, 0, run.stderr)
        first = run.stdout.splitlines()[0]
        self.assertIn("Modules with more than one provider", first)
        self.assertIn("zlib/1.3.1", run.stdout)
        self.assertNotIn("solo/1.0", run.stdout)
        self.assertNotIn("bzip2/1.0.8", run.stdout)
        lines = [line for line in run.stdout.splitlines() if "consumer(s)" in line]
        self.assertEqual([line.split()[0] for line in lines], ["*", "other", "base"])

    def test_layers_are_in_module_path_order_and_the_first_is_active(self):
        doc = self.json("providers", "--prefix", self.project)
        validate(doc, load_schema("providers.schema.json"))
        self.assertTrue(doc["only_multiple"])
        (entry,) = doc["modules"]
        self.assertEqual((entry["module"], entry["target"]), ("zlib/1.3.1", TARGET))
        self.assertEqual([p["layer"] for p in entry["providers"]], ["user", "other", "base"])
        self.assertEqual([p["active"] for p in entry["providers"]], [True, False, False])
        self.assertEqual([p["mtime"] for p in entry["providers"]], [NOW - 30 * DAY, NOW - 10 * DAY, NOW])

    def test_a_named_module_with_one_provider_is_listed(self):
        doc = self.json("providers", "solo", "bzip2/1.0.8")
        self.assertFalse(doc["only_multiple"])
        found = {(m["module"], tuple(p["layer"] for p in m["providers"])) for m in doc["modules"]}
        self.assertEqual(found, {("solo/1.0", ("user",)), ("bzip2/1.0.8", ("base",))})

    def test_consumer_counts_come_from_the_prefixes_read(self):
        base = tree(self.repo) / "software" / "zlib" / "1.3.1"
        install(self.user, "app", "1.0", elfs={"lib/liba.so": elf(rpath=f"{base}/lib")})
        doc = self.json("providers")
        counts = {p["layer"]: p["consumers"] for p in doc["modules"][0]["providers"]}
        self.assertEqual(counts, {"user": 0, "base": 1})

    def test_project_selected_with_the_user_install_variable_orders_user_first(self):
        doc = self.json("providers", EB_LOCAL_PREFIX="", EB_LOCAL_PROJECT=str(self.project), EESSI_USER_INSTALL=str(self.user))
        layers = [p["layer"] for p in doc["modules"][0]["providers"]]
        self.assertEqual(layers, ["user", "project", "base"])

    def test_the_base_is_not_listed_for_names_a_local_layer_lacks(self):
        run = self.run_tool("providers", "--target", TARGET)
        self.assertNotIn("bzip2/1.0.8", run.stdout)


class Shadows(Fixture):
    def setUp(self):
        super().setUp()
        self.provider("zlib", "1.3.1", mtime=NOW)
        self.mine = install(self.user, "zlib", "1.3.1", mtime=NOW - 30 * DAY)
        install(self.user, "solo", "1.0")

    def test_env_says_so_on_stderr_and_still_prints_its_lines(self):
        run = self.run_tool("env")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("1 module(s) in", run.stderr)
        self.assertIn("1 of them with a newer lower copy", run.stderr)
        self.assertIn("eb-local providers", run.stderr)
        self.assertIn("module load", run.stdout)
        self.assertEqual(len([l for l in run.stderr.splitlines() if "shadow" in l]), 1)

    def test_a_shadow_is_found_without_reading_the_trees(self):
        # no file below the software directory can be opened: the check lists directories and stats module files
        os.chmod(self.mine, 0)
        self.addCleanup(os.chmod, self.mine, 0o755)
        run = self.run_tool("env")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("1 module(s) in", run.stderr)

    def test_no_shadow_no_line(self):
        run = self.run_tool("env", EB_LOCAL_PREFIX=str(self.root / "empty"))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("shadow", run.stderr)

    def test_a_user_copy_newer_than_the_lower_one_is_not_called_out(self):
        os.utime(tree(self.user) / "modules" / "all" / "zlib" / "1.3.1.lua", (NOW + DAY, NOW + DAY))
        run = self.run_tool("env")
        self.assertIn("1 module(s) in", run.stderr)
        self.assertIn("0 of them with a newer lower copy", run.stderr)

    def test_the_setting_has_three_values(self):
        ignore = self.run_tool("env", EB_LOCAL_ENV_SHADOWS="ignore")
        self.assertEqual(ignore.returncode, 0, ignore.stderr)
        self.assertNotIn("shadow", ignore.stderr)
        warn = self.run_tool("env", EB_LOCAL_ENV_SHADOWS="warn")
        self.assertEqual(warn.returncode, 0, warn.stderr)
        self.assertIn("1 module(s) in", warn.stderr)
        fail = self.run_tool("env", EB_LOCAL_ENV_SHADOWS="fail")
        self.assertEqual(fail.returncode, 1, fail.stderr)
        self.assertEqual(fail.stdout, "")
        self.assertIn("env.shadows is fail", fail.stderr)
        self.config.write_text('[env]\nshadows = "fail"\n')
        from_file = self.run_tool("env")
        self.assertEqual(from_file.returncode, 1, from_file.stderr)
        got = self.run_tool("config", "--get", "env.shadows")
        self.assertEqual(got.stdout.strip(), "fail")
        bad = self.run_tool("env", EB_LOCAL_ENV_SHADOWS="loud")
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("ignore, warn or fail", bad.stderr)

    def test_env_strict_keeps_its_meaning(self):
        strict = self.run_tool("env", "--strict")
        self.assertEqual(strict.returncode, 0, strict.stderr)
        self.assertIn("mount EESSI with CVMFS", strict.stdout)
        # the shadow setting does not make --strict refuse, and --strict does not make a shadow fatal
        self.assertIn("1 module(s) in", strict.stderr)

    def test_dev_says_so_too(self):
        run = self.run_tool("dev")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("1 module(s) in", run.stderr)
        fail = self.run_tool("dev", EB_LOCAL_ENV_SHADOWS="fail")
        self.assertEqual(fail.returncode, 1, fail.stderr)

    def test_doctor_lists_each_shadow_and_names_a_newer_lower_copy(self):
        run = self.run_tool("doctor")
        shadow = [line for line in run.stdout.splitlines() if "shadows the base copy" in line]
        self.assertEqual(len(shadow), 1, run.stdout)
        self.assertTrue(shadow[0].startswith("warn"), shadow[0])
        self.assertIn("which is newer", shadow[0])
        quiet = self.run_tool("doctor", EB_LOCAL_ENV_SHADOWS="ignore")
        self.assertNotIn("shadows the", quiet.stdout)


class Uninstall(Fixture):
    def setUp(self):
        super().setUp()
        self.zlib = install(self.user, "zlib", "1.3.1")
        install(self.user, "app", "1.0", elfs={"lib/liba.so": elf(rpath=f"{self.zlib}/lib")})
        install(self.user, "plain", "1.0")

    def test_a_provider_with_consumers_is_not_removed(self):
        run = self.run_tool("uninstall", "zlib/1.3.1", "--dry-run")
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)
        self.assertIn("app/1.0", run.stderr)
        self.assertIn("--force-with-consumers", run.stderr)
        self.assertTrue(self.zlib.is_dir())

    def test_the_consumer_in_the_same_command_does_not_block(self):
        run = self.run_tool("uninstall", "zlib/1.3.1", "app/1.0", "--dry-run")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_force_removes_it(self):
        run = self.run_tool("uninstall", "zlib/1.3.1", "--force-with-consumers", "--delete", EB_LOCAL_TRASH="none")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertFalse(self.zlib.exists())

    def test_a_tree_without_consumers_is_removed_as_before(self):
        run = self.run_tool("uninstall", "plain/1.0", "--delete", EB_LOCAL_TRASH="none")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_consumers_in_another_prefix_count_when_it_is_named(self):
        install(self.project, "team", "1.0", elfs={"lib/liba.so": elf(rpath=f"{self.zlib}/lib")})
        run = self.run_tool("uninstall", "plain/1.0", "--dry-run", "--prefix", self.project)
        self.assertEqual(run.returncode, 0, run.stderr)
        install(self.user, "x", "1", elfs={"l.so": elf(rpath=f"{tree(self.user) / 'software' / 'plain' / '1.0'}/lib")})
        refused = self.run_tool("uninstall", "plain/1.0", "--dry-run", "--prefix", self.project)
        self.assertEqual(refused.returncode, 2, refused.stderr)


class BuildRecord(StorageFixture):
    """A build writes the record; its text depends on nothing but the trees."""

    def test_the_build_writes_a_deterministic_record(self):
        repo = self.root / "cvmfs" / "software.eessi.io"
        zlib = tree(repo) / "software" / "zlib" / "1.3.1"
        (zlib / "lib").mkdir(parents=True)
        mod = tree(repo) / "modules" / "all" / "zlib"
        mod.mkdir(parents=True)
        (mod / "1.3.1.lua").write_text("-- zlib\n")
        (self.root / "maker.py").write_text(MAKER)
        (self.root / "doubles.sh").write_text(DOUBLE + 'eb() { python3 "$CONTROL_ROOT/maker.py" "$@"; }\nexport -f eb\n')
        texts = []
        for name in ("one", "two"):
            prefix = self.root / name
            run = self.run_wrapper(["recipe.eb"], EB_LOCAL_PREFIX=str(prefix), BUILD_ZLIB=str(zlib),
                                   EESSI_CVMFS_REPO=str(repo), ELFDIR=str(Path(__file__).resolve().parent))
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            record = tree(prefix) / "software" / "app" / "1.0" / "easybuild" / "eb-local-bindings.json"
            texts.append(record.read_text())
        docs = [json.loads(t) for t in texts]
        # the key follows modification times, which differ between the two prefixes; everything else is the same text
        for d in docs:
            self.assertRegex(d["key"], "^[0-9a-f]{64}$")
        self.assertEqual({k: v for k, v in docs[0].items() if k != "key"}, {k: v for k, v in docs[1].items() if k != "key"})
        self.assertEqual(texts[0].replace(docs[0]["key"], ""), texts[1].replace(docs[1]["key"], ""))
        doc = json.loads(texts[0])
        validate(doc, load_schema("bindings.schema.json"))
        self.assertEqual((doc["module"], doc["target"]), ("app/1.0", TARGET))
        by_root = {b["root"]: b for b in doc["binds"]}
        bind = by_root[str(zlib)]
        self.assertEqual(bind["module"], "zlib/1.3.1")
        self.assertEqual(bind["layer"], "base")
        self.assertEqual({k["kind"]: k["count"] for k in bind["kinds"]}, {"rpath": 1, "needed": 1})
        self.assertIsInstance(bind["provider_mtime"], int)
        names = [(b["module"], b["kinds"][0]["kind"]) for b in doc["binds"] if b["root"] is None]
        self.assertEqual(names, [("zlib/1.3.1", "module")])
        # a consumers query now reads the record
        env = {"PATH": support.host_tools(self.root), "HOME": str(self.root), "EB_LOCAL_CONFIG": str(self.config),
               "EB_LOCAL_PREFIX": str(self.root / "one"), "EESSI_CVMFS_REPO": str(repo)}
        run = subprocess.run([binary.ZIG, "consumers", "zlib/1.3.1", "--json"], capture_output=True, text=True, cwd=self.root, env=env)
        self.assertEqual(run.returncode, 0, run.stderr)
        sources = {(c["source"], c["record_stale"]) for p in json.loads(run.stdout)["providers"] for c in p["consumers"]}
        self.assertEqual(sources, {("file", False)})

        # what happens to an unchanged tree keeps the record: a chmod and a copy that keeps times
        app = tree(self.root / "one") / "software" / "app" / "1.0"
        os.chmod(app / "lib" / "libapp.so", 0o555)
        os.chmod(app / "lib", 0o555)
        self.addCleanup(os.chmod, app / "lib", 0o755)
        self.assertEqual(self.sources(env, "zlib/1.3.1"), {("file", False)})
        copy = self.root / "copy"
        shutil.copytree(self.root / "one", copy, symlinks=True)
        self.assertEqual(self.sources(dict(env, EB_LOCAL_PREFIX=str(copy)), "zlib/1.3.1"), {("file", False)})

        # a run path rewritten in place makes the record stale, and the scan finds the new binding
        other = self.root / "cvmfs" / "software.eessi.io" / "versions" / "2026.06" / "software" / "linux" / TARGET / "software" / "bzip2" / "1.0.8"
        (other / "lib").mkdir(parents=True)
        lib = app / "lib" / "libapp.so"
        os.chmod(app / "lib", 0o755)
        lib.unlink()
        lib.write_bytes(elf(rpath=f"{other}/lib"))
        os.utime(lib, (NOW + 5, NOW + 5))
        # the path bindings to zlib are gone; the module file still loads it by name
        stale = subprocess.run([binary.ZIG, "consumers", "zlib/1.3.1", "--json"], capture_output=True, text=True, cwd=self.root, env=env)
        self.assertEqual(Fixture.rows(json.loads(stale.stdout)), [("name", "app/1.0", {"module": 1}, "scan")])
        self.assertEqual(self.sources(env, "bzip2/1.0.8"), {("cache", True)})
        shown = subprocess.run([binary.ZIG, "consumers", "bzip2/1.0.8"], capture_output=True, text=True, cwd=self.root, env=env)
        self.assertIn("via: cache (record stale)", shown.stdout)

    def sources(self, env, module):
        run = subprocess.run([binary.ZIG, "consumers", module, "--json"], capture_output=True, text=True, cwd=self.root, env=env)
        self.assertEqual(run.returncode, 0, run.stderr)
        return {(c["source"], c["record_stale"]) for p in json.loads(run.stdout)["providers"] for c in p["consumers"]}


MAKER = r'''
import os, sys
sys.path.insert(0, os.environ["ELFDIR"])
from pathlib import Path
from elffix import elf
install = Path(os.environ["EASYBUILD_INSTALLPATH"])
zlib = os.environ["BUILD_ZLIB"]
(install / "modules/all/app").mkdir(parents=True)
(install / "modules/all/app/1.0.lua").write_text('depends_on("zlib/1.3.1")\n')
lib = install / "software/app/1.0/lib"
lib.mkdir(parents=True)
(install / "software/app/1.0/easybuild").mkdir()
(lib / "libapp.so").write_bytes(elf(rpath=zlib + "/lib", needed=[zlib + "/lib/libz.so.1"]))
'''

if __name__ == "__main__":
    unittest.main()
