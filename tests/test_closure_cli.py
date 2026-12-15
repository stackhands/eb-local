#!/usr/bin/env python3
"""End-to-end CLI tests for `eb-local closure`."""
from __future__ import annotations

import hashlib
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import tarfile
import tempfile
import textwrap
import unittest
from pathlib import Path

import binary

ROOT = Path(__file__).resolve().parents[1]
SCHEMAS = ROOT / "docs" / "orgmode" / "reference" / "json"
EESSI_VER = "2026.06"
ARCH = platform.machine()
TARGET = f"{ARCH}/amd/zen4"
CLOSURE = ROOT / "src" / "closure.zig"
ACTIONS = ("plan", "have", "export", "verify", "import", "promote", "list", "sign", "exec", "view")


def parsed_action_options(action):
    """Each option the parser of one closure action compares an argument with."""
    fn = "cmdExec" if action in ("exec", "view") else "cmd" + action.capitalize()
    text = CLOSURE.read_text()
    body = text[text.index(f"fn {fn}("):]
    body = body[:body.index("\n}\n")]
    names = re.findall(r'(?:optionValue\(args, &i, |std\.mem\.eql\(u8, x, )"(-[^"]+)"', body)
    return [n for n in dict.fromkeys(names) if n != "--"]


def validate_schema_basic(doc, schema_name):
    schema = json.loads((SCHEMAS / schema_name).read_text())
    for key in schema.get("required", ()):
        if key not in doc:
            raise AssertionError(f"{schema_name}: missing required key {key!r}")
    if "schema_version" in schema.get("properties", {}):
        expect = schema["properties"]["schema_version"]["const"]
        if doc["schema_version"] != expect:
            raise AssertionError(f"{schema_name}: schema_version {doc['schema_version']} != {expect}")
    kind = schema.get("properties", {}).get("kind", {})
    if "const" in kind and doc.get("kind") != kind["const"]:
        raise AssertionError(f"{schema_name}: kind {doc.get('kind')!r} != {kind['const']!r}")


def make_module(
    prefix: Path,
    name: str,
    version: str,
    deps=(),
    category: str | None = None,
    extra_files: dict[str, bytes | str] | None = None,
    eb_text: str | None = None,
    log_text: str | None = None,
):
    tree = prefix / "versions" / EESSI_VER / "software" / "linux" / TARGET
    sw = tree / "software" / name / version
    (sw / "bin").mkdir(parents=True, exist_ok=True)
    (sw / "lib").mkdir(parents=True, exist_ok=True)
    (sw / "easybuild").mkdir(parents=True, exist_ok=True)

    # Script referencing the source prefix (tests text & shebang relocation).
    script = sw / "bin" / f"{name.lower()}-tool"
    script.write_text(f"#!{sw}/bin/env-sh\necho PREFIX={prefix}\n")
    script.chmod(0o755)

    # Stale __pycache__ file embedding old co_filename (must be dropped on relocation).
    pyc_dir = sw / "lib" / "python" / "__pycache__"
    pyc_dir.mkdir(parents=True, exist_ok=True)
    (pyc_dir / "mod.cpython-312.pyc").write_bytes(
        b"\x00\x00\x00\x00" + f"{sw}/lib/python/mod.py\x00".encode()
    )

    # Archived easyconfig and optional build log.
    if eb_text is None:
        eb_text = f"easyblock = 'ConfigureMake'\nname = '{name}'\nversion = '{version}'\n"
    (sw / "easybuild" / f"{name}-{version}.eb").write_text(eb_text)
    if log_text is not None:
        (sw / "easybuild" / f"easybuild-{name}-{version}.log").write_text(log_text)

    if extra_files:
        for rel, content in extra_files.items():
            p = sw / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            if isinstance(content, bytes):
                p.write_bytes(content)
            else:
                p.write_text(content)

    # Lua modulefile.
    mf = tree / "modules" / "all" / name / f"{version}.lua"
    mf.parent.mkdir(parents=True, exist_ok=True)
    dep_lines = "\n".join(f'depends_on("{d}")' for d in deps)
    mf.write_text(
        f'-- EasyBuild modulefile\n'
        f'local root = "{sw}"\n'
        f'prepend_path("PATH", pathJoin(root, "bin"))\n'
        f'{dep_lines}\n'
    )

    if category:
        cat_link = tree / "modules" / category / name / f"{version}.lua"
        cat_link.parent.mkdir(parents=True, exist_ok=True)
        rel_target = os.path.relpath(mf, cat_link.parent)
        if cat_link.is_symlink() or cat_link.exists():
            cat_link.unlink()
        cat_link.symlink_to(rel_target)

    return sw, mf


def build_tiny_elf(out_bin: Path, rpath: str) -> bool:
    """Compile a tiny host ELF binary embedding `rpath` in DT_RUNPATH/DT_RPATH."""
    cc = shutil.which("cc") or shutil.which("gcc")
    zig = os.environ.get("EB_LOCAL_TEST_ZIG") or shutil.which("zig")
    if cc:
        cmd_base = [cc]
    elif zig:
        cmd_base = [zig, "cc"]
    else:
        return False

    src = out_bin.with_suffix(".c")
    src.write_text(
        f'#include <stdio.h>\n'
        f'int main(void) {{ printf("hello-from-elf\\n"); return 0; }}\n'
    )
    cmd = [
        *cmd_base,
        str(src),
        "-o",
        str(out_bin),
        f"-Wl,-rpath,{rpath}",
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    src.unlink(missing_ok=True)
    if r.returncode != 0:
        return False
    out_bin.chmod(0o755)
    return True


@unittest.skipUnless(binary.ZIG, "closure is part of the Zig build")
class ClosureCliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        # Use a long source prefix so shorter destination tests always fit!
        self.src_prefix = self.root / "source_long_prefix_for_relocation_tests"
        self.src_prefix.mkdir(parents=True)
        self.site_cfg = self.root / "site.toml"
        self.site_cfg.write_text("")
        self.site_cfg.chmod(0o644)

    def tearDown(self):
        self.tmp.cleanup()

    def run_eb(self, args, prefix=None, extra_env=None, site_cfg=None):
        env = {
            "HOME": str(self.home),
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "TMPDIR": str(self.root),
            "EB_LOCAL_PREFIX": str(prefix or self.src_prefix),
        }
        if extra_env:
            env.update(extra_env)
        cfg = site_cfg or self.site_cfg
        return subprocess.run(
            [binary.ZIG, "--config", str(cfg), *args],
            env=env,
            cwd=str(self.root),
            capture_output=True,
            text=True,
        )

    def test_plan_have_export_verify_import_and_list_roundtrip(self):
        # Create a 2-module transitive closure (App -> LibA) plus a base EESSI dep.
        base_cvmfs = self.root / "fake_cvmfs"
        base_mod = base_cvmfs / "versions" / EESSI_VER / "software" / "linux" / TARGET / "modules" / "all" / "GCCcore" / "15.2.0.lua"
        base_mod.parent.mkdir(parents=True)
        base_mod.write_text("-- base\n")

        make_module(self.src_prefix, "LibA", "1.0-GCCcore-15.2.0", deps=("GCCcore/15.2.0",), category="lib")
        sw_app, _ = make_module(
            self.src_prefix,
            "App",
            "2.0-GCCcore-15.2.0",
            deps=("LibA/1.0-GCCcore-15.2.0",),
            category="tools",
            log_text="build log with token ghp_0123456789abcdef0123456789abcdef0123 and https://bob:secretpass@git.example/r\n",
        )
        # Also include a real ELF binary when a compiler is available.
        elf_bin = sw_app / "bin" / "app-elf"
        has_elf = build_tiny_elf(elf_bin, f"{self.src_prefix}/versions/{EESSI_VER}/software/linux/{TARGET}/software/LibA/1.0-GCCcore-15.2.0/lib")

        # 1. Plan resolves transitive local dep + separates base EESSI ref.
        plan_r = self.run_eb(
            ["closure", "plan", "App/2.0-GCCcore-15.2.0", "--json"],
            extra_env={"EESSI_CVMFS_REPO": str(base_cvmfs)},
        )
        self.assertEqual(plan_r.returncode, 0, plan_r.stderr)
        plan_doc = json.loads(plan_r.stdout.strip())
        validate_schema_basic(plan_doc, "closure-plan.schema.json")
        self.assertEqual([m["id"] for m in plan_doc["modules"]], ["LibA/1.0-GCCcore-15.2.0", "App/2.0-GCCcore-15.2.0"])
        self.assertEqual([b["module"] for b in plan_doc["eessi_base_refs"]], ["GCCcore/15.2.0"])
        if has_elf:
            self.assertTrue(plan_doc["modules"][1]["has_binary_prefix_refs"])
            self.assertGreaterEqual(plan_doc["modules"][1]["elf_files"], 1)

        # 2. Export to .tar.gz and verify deterministic manifest + log omission.
        arc1 = self.root / "app1.tar.gz"
        arc2 = self.root / "app2.tar.gz"
        exp1 = self.run_eb(
            ["closure", "export", "App/2.0-GCCcore-15.2.0", "-o", str(arc1), "--json"],
            extra_env={"EESSI_CVMFS_REPO": str(base_cvmfs)},
        )
        self.assertEqual(exp1.returncode, 0, exp1.stderr)
        exp1_doc = json.loads(exp1.stdout.strip())
        self.assertEqual(exp1_doc["module_count"], 2)

        exp2 = self.run_eb(
            ["closure", "export", "App/2.0-GCCcore-15.2.0", "-o", str(arc2), "--json"],
            extra_env={"EESSI_CVMFS_REPO": str(base_cvmfs)},
        )
        self.assertEqual(exp2.returncode, 0, exp2.stderr)
        exp2_doc = json.loads(exp2.stdout.strip())
        self.assertEqual(exp1_doc["closure_id"], exp2_doc["closure_id"])

        # Inspect tar entry 0 = closure-manifest.json and confirm log excluded by default.
        with tarfile.open(arc1, "r:gz") as tf:
            names = tf.getnames()
            self.assertEqual(names[0], "closure-manifest.json")
            manifest = json.loads(tf.extractfile(names[0]).read().decode())
            validate_schema_basic(manifest, "closure-manifest.schema.json")
            self.assertFalse(any(n.endswith(".log") for n in names))

        # 3. Export with --include-logs scrubs built-in tokens & URL credentials.
        arc_logs = self.root / "app-logs.tar.gz"
        exp_logs = self.run_eb(
            ["closure", "export", "App/2.0-GCCcore-15.2.0", "-o", str(arc_logs), "--include-logs"],
            extra_env={"EESSI_CVMFS_REPO": str(base_cvmfs)},
        )
        self.assertEqual(exp_logs.returncode, 0, exp_logs.stderr)
        with tarfile.open(arc_logs, "r:gz") as tf:
            log_members = [m for m in tf.getmembers() if m.name.endswith(".log")]
            self.assertEqual(len(log_members), 1)
            body = tf.extractfile(log_members[0]).read().decode()
            self.assertNotIn("ghp_0123456789", body)
            self.assertNotIn("secretpass", body)
            self.assertIn("redacted by eb-local", body)

        # 4. Verify archive succeeds (including --expect) and tampering / mismatch is caught.
        ver = self.run_eb(["closure", "verify", str(arc1), "--expect", f"sha256:{exp1_doc['closure_id']}", "--json"])
        self.assertEqual(ver.returncode, 0, ver.stderr)
        ver_doc = json.loads(ver.stdout.strip())
        validate_schema_basic(ver_doc, "closure-verify.schema.json")
        self.assertTrue(ver_doc["ok"])
        self.assertTrue(ver_doc["expect_verified"])
        self.assertEqual(ver_doc["closure_id"], exp1_doc["closure_id"])

        ver_mismatch = self.run_eb(["closure", "verify", str(arc1), "--expect", "sha256:" + "0" * 64, "--json"])
        self.assertEqual(ver_mismatch.returncode, 1)
        self.assertEqual(json.loads(ver_mismatch.stdout.strip())["error_code"], "ExpectDigestMismatch")

        tampered = self.root / "tampered.tar.gz"
        raw = bytearray(arc1.read_bytes())
        raw[-10] ^= 0xFF
        tampered.write_bytes(bytes(raw))
        ver_bad = self.run_eb(["closure", "verify", str(tampered), "--json"])
        self.assertNotEqual(ver_bad.returncode, 0)
        self.assertFalse(json.loads(ver_bad.stdout.strip())["ok"])

        # 5. Unverified import without --expect or allowed_signers MUST be refused (exit 2).
        short_dst = self.root / "dst"
        short_dst.mkdir()
        unverified = self.run_eb(["closure", "import", str(arc1)], prefix=short_dst)
        self.assertEqual(unverified.returncode, 2)
        self.assertIn("--expect", unverified.stderr)

        # Import with --expect sha256:ID into a SHORTER destination prefix -> rewrites text, drops __pycache__, relocates ELF!
        imp = self.run_eb(
            ["closure", "import", str(arc1), "--expect", f"sha256:{exp1_doc['closure_id']}", "--json"],
            prefix=short_dst,
        )
        self.assertEqual(imp.returncode, 0, imp.stderr)
        imp_doc = json.loads(imp.stdout.strip())
        validate_schema_basic(imp_doc, "closure-import.schema.json")
        self.assertEqual(imp_doc["mode_used"], "rewrite")
        self.assertEqual(imp_doc["imported"], ["LibA/1.0-GCCcore-15.2.0", "App/2.0-GCCcore-15.2.0"])
        self.assertGreaterEqual(imp_doc["pycache_removed"], 2)

        dst_tree = short_dst / "versions" / EESSI_VER / "software" / "linux" / TARGET
        # Text script and Lua modulefile rewritten to short_dst.
        dst_script = (dst_tree / "software/App/2.0-GCCcore-15.2.0/bin/app-tool").read_text()
        self.assertIn(str(short_dst), dst_script)
        self.assertNotIn(str(self.src_prefix), dst_script)
        dst_lua = (dst_tree / "modules/all/App/2.0-GCCcore-15.2.0.lua").read_text()
        self.assertIn(str(short_dst), dst_lua)
        self.assertNotIn(str(self.src_prefix), dst_lua)
        # Category symlink preserved.
        self.assertTrue((dst_tree / "modules/tools/App/2.0-GCCcore-15.2.0.lua").is_symlink())
        # Stale __pycache__ removed.
        self.assertFalse((dst_tree / "software/App/2.0-GCCcore-15.2.0/lib/python/__pycache__/mod.cpython-312.pyc").exists())
        # Relocated ELF runs cleanly!
        if has_elf:
            self.assertGreaterEqual(imp_doc["elfs_checked"], 1)
            run_elf = subprocess.run([str(dst_tree / "software/App/2.0-GCCcore-15.2.0/bin/app-elf")], capture_output=True, text=True)
            self.assertEqual(run_elf.returncode, 0, run_elf.stderr)
            self.assertIn("hello-from-elf", run_elf.stdout)

        # 6a. Idempotency: importing the exact same relocated archive twice does nothing!
        imp_again = self.run_eb(
            ["closure", "import", str(arc1), "--expect", f"sha256:{exp1_doc['closure_id']}", "--json"],
            prefix=short_dst,
        )
        self.assertEqual(imp_again.returncode, 0, imp_again.stderr)
        again_doc = json.loads(imp_again.stdout.strip())
        self.assertEqual(again_doc["imported"], [])
        self.assertEqual(again_doc["skipped"], ["LibA/1.0-GCCcore-15.2.0", "App/2.0-GCCcore-15.2.0"])

        # 6b. Collision with a DIFFERENT closure without --force is refused; --force swaps atomically!
        (sw_app / "bin" / "extra-marker").write_text("v2\n")
        arc_v2 = self.root / "app-v2.tar.gz"
        exp_v2 = self.run_eb(
            ["closure", "export", "App/2.0-GCCcore-15.2.0", "-o", str(arc_v2), "--json"],
            extra_env={"EESSI_CVMFS_REPO": str(base_cvmfs)},
        )
        self.assertEqual(exp_v2.returncode, 0, exp_v2.stderr)
        v2_id = json.loads(exp_v2.stdout.strip())["closure_id"]
        self.assertNotEqual(v2_id, exp1_doc["closure_id"])

        imp_col = self.run_eb(["closure", "import", str(arc_v2), "--expect", f"sha256:{v2_id}"], prefix=short_dst)
        self.assertEqual(imp_col.returncode, 2)
        imp_force = self.run_eb(
            ["closure", "import", str(arc_v2), "--expect", f"sha256:{v2_id}", "--force", "--json"],
            prefix=short_dst,
        )
        self.assertEqual(imp_force.returncode, 0, imp_force.stderr)
        self.assertTrue((dst_tree / "software/App/2.0-GCCcore-15.2.0/bin/extra-marker").exists())

        # 6c. `closure verify` rechecks an installed import and catches post-import tampering!
        ver_inst = self.run_eb(["closure", "verify", "--installed", v2_id, "--json"], prefix=short_dst)
        self.assertEqual(ver_inst.returncode, 0, ver_inst.stderr)
        vinst_doc = json.loads(ver_inst.stdout.strip())
        validate_schema_basic(vinst_doc, "closure-verify.schema.json")
        self.assertTrue(vinst_doc["ok"])
        self.assertTrue(vinst_doc["installed"])

        ver_noarg = self.run_eb(["closure", "verify", "--json"], prefix=short_dst)
        self.assertEqual(ver_noarg.returncode, 0, ver_noarg.stderr)
        self.assertTrue(json.loads(ver_noarg.stdout.strip())["ok"])

        # Remove a modulefile to verify installed check catches tampering!
        mf_dst = dst_tree / "modules/all/App/2.0-GCCcore-15.2.0.lua"
        mf_backup = mf_dst.read_text()
        mf_dst.unlink()
        ver_broken = self.run_eb(["closure", "verify", "--installed", v2_id, "--json"], prefix=short_dst)
        self.assertEqual(ver_broken.returncode, 1)
        self.assertFalse(json.loads(ver_broken.stdout.strip())["ok"])
        mf_dst.write_text(mf_backup)

        # 7. Closure list reports receipts matching closure-list.schema.json.
        lst = self.run_eb(["closure", "list", "--json"], prefix=short_dst)
        self.assertEqual(lst.returncode, 0, lst.stderr)
        lst_doc = json.loads(lst.stdout.strip())
        validate_schema_basic(lst_doc, "closure-list.schema.json")
        self.assertGreaterEqual(len(lst_doc["closures"]), 1)
        self.assertIn(v2_id, [c["closure_id"] for c in lst_doc["closures"]])

        # 8. Longer destination prefix with ELF binary prefix refs is refused in --mode rewrite!
        if has_elf:
            long_dst = self.root / ("x" * (len(self.src_prefix.name) + 40))
            long_dst.mkdir()
            imp_long = self.run_eb(
                ["closure", "import", str(arc1), "--expect", f"sha256:{exp1_doc['closure_id']}", "--mode", "rewrite"],
                prefix=long_dst,
            )
            self.assertEqual(imp_long.returncode, 2)
            self.assertIn("longer than source prefix", imp_long.stderr)

    def test_delta_have_export_and_import(self):
        make_module(self.src_prefix, "LibBase", "1.0")
        make_module(self.src_prefix, "TopApp", "2.0", deps=("LibBase/1.0",))

        # Populate destination at a DIFFERENT prefix with LibBase/1.0 — cross-prefix
        # normalized tree_sha256 must match src_prefix's LibBase/1.0 so delta export skips it.
        dst_have_prefix = self.root / "dst_have_other"
        make_module(dst_have_prefix, "LibBase", "1.0")

        have_file = self.root / "have.json"
        hv = self.run_eb(["closure", "have", "-o", str(have_file), "--json"], prefix=dst_have_prefix)
        self.assertEqual(hv.returncode, 0, hv.stderr)
        hv_doc = json.loads(hv.stdout.strip())
        validate_schema_basic(hv_doc, "closure-have.schema.json")
        self.assertEqual([e["module"] for e in hv_doc["entries"]], ["LibBase/1.0"])

        delta_arc = self.root / "delta.tar.gz"
        exp = self.run_eb(["closure", "export", "TopApp/2.0", "--have", str(have_file), "-o", str(delta_arc), "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        exp_doc = json.loads(exp.stdout.strip())
        self.assertEqual(exp_doc["module_count"], 1)
        self.assertEqual(exp_doc["delta_skipped"], 1)

        # Importing delta into an EMPTY destination must fail because LibBase/1.0 prerequisite is missing!
        delta_id = exp_doc["closure_id"]
        empty_dst = self.root / "empty_dst"
        empty_dst.mkdir()
        fail_imp = self.run_eb(["closure", "import", str(delta_arc), "--expect", f"sha256:{delta_id}"], prefix=empty_dst)
        self.assertEqual(fail_imp.returncode, 2)
        self.assertIn("delta prerequisite", fail_imp.stderr)

        # Importing delta into dst_have_prefix (which satisfies LibBase/1.0) succeeds!
        ok_imp = self.run_eb(["closure", "import", str(delta_arc), "--expect", f"sha256:{delta_id}", "--json"], prefix=dst_have_prefix)
        self.assertEqual(ok_imp.returncode, 0, ok_imp.stderr)
        self.assertEqual(json.loads(ok_imp.stdout.strip())["imported"], ["TopApp/2.0"])

    @unittest.skipUnless(shutil.which("ssh-keygen"), "ssh-keygen required for SSHSIG test")
    def test_ssh_sign_verify_and_restricted_grant(self):
        make_module(self.src_prefix, "ORCA", "6.0.1", eb_text="name = 'ORCA'\nversion = '6.0.1'\nmanual_download = True\n")

        # Generate real Ed25519 SSH keypair.
        key = self.root / "id_ed25519"
        kg = subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(key), "-q"], capture_output=True, text=True)
        self.assertEqual(kg.returncode, 0, kg.stderr)
        pub_line = (self.root / "id_ed25519.pub").read_text().strip()
        parts = pub_line.split()
        allowed = self.root / "allowed_signers"
        allowed.write_text(f"admin@site.example {parts[0]} {parts[1]}\n")

        # Restricted package refused without --grant.
        arc = self.root / "orca.tar.gz"
        ref = self.run_eb(["closure", "export", "ORCA/6.0.1", "-o", str(arc)])
        self.assertEqual(ref.returncode, 2)
        self.assertIn("restricted package", ref.stderr)

        # Sign a valid grant with ssh-keygen -Y sign under eb-local-closure-grant-v1!
        payload_file = self.root / "grant_payload.txt"
        payload_file.write_text("closure-grant-v1\ngrantee=alice@site.example\nexpires_at=2099-01-01T00:00:00Z\npackages=ORCA\n")
        sg = subprocess.run(
            ["ssh-keygen", "-Y", "sign", "-f", str(key), "-n", "eb-local-closure-grant-v1", str(payload_file)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(sg.returncode, 0, sg.stderr)
        grant_sig = (self.root / "grant_payload.txt.sig").read_text()

        grant_file = self.root / "grant.json"
        grant_file.write_text(json.dumps({
            "schema_version": 1,
            "kind": "closure-grant",
            "grantee": "alice@site.example",
            "packages": ["ORCA"],
            "expires_at": "2099-01-01T00:00:00Z",
            "issuer": "admin@site.example",
            "signature": grant_sig,
        }))

        # Export with valid signed --grant and --sign succeeds!
        site_cfg = self.root / "site_restricted.toml"
        site_cfg.write_text(f'[closure]\nallowed_signers = "{allowed}"\n')
        site_cfg.chmod(0o644)
        exp = self.run_eb(
            ["closure", "export", "ORCA/6.0.1", "-o", str(arc), "--grant", str(grant_file), "--sign", str(key), "--json"],
            site_cfg=site_cfg,
        )
        self.assertEqual(exp.returncode, 0, exp.stderr)
        self.assertTrue(Path(f"{arc}.sig").exists())

        # Pure-Zig verify validates the real ssh-keygen SSHSIG signature against allowed_signers!
        ver = self.run_eb(["closure", "verify", str(arc), "--json"], site_cfg=site_cfg)
        self.assertEqual(ver.returncode, 0, ver.stderr)
        vdoc = json.loads(ver.stdout.strip())
        self.assertTrue(vdoc["ok"])
        self.assertTrue(vdoc["sig_verified"])
        self.assertEqual(vdoc["signer"], "admin@site.example")

        # Signed import succeeds with allowed_signers even without --expect!
        signed_dst = self.root / "dst_signed"
        signed_dst.mkdir()
        imp_signed = self.run_eb(["closure", "import", str(arc), "--json"], prefix=signed_dst, site_cfg=site_cfg)
        self.assertEqual(imp_signed.returncode, 0, imp_signed.stderr)
        self.assertEqual(json.loads(imp_signed.stdout.strip())["imported"], ["ORCA/6.0.1"])

    def test_promote_to_project_dir_and_refuse_world_writable(self):
        make_module(self.src_prefix, "ToolX", "3.1")
        proj = self.root / "proj"
        proj.mkdir()
        os.chmod(proj, 0o2770)

        pro = self.run_eb(["closure", "promote", "ToolX/3.1", "--to", str(proj), "--json"])
        self.assertEqual(pro.returncode, 0, pro.stderr)
        pdoc = json.loads(pro.stdout.strip())
        self.assertEqual(pdoc["kind"], "closure-promote")
        self.assertEqual(pdoc["imported"], ["ToolX/3.1"])
        self.assertTrue((proj / "versions" / EESSI_VER / "software" / "linux" / TARGET / "modules/all/ToolX/3.1.lua").exists())

        # `--project DIR` alias works identically and is idempotent on re-promote!
        proj2 = self.root / "proj2"
        proj2.mkdir()
        os.chmod(proj2, 0o2770)
        pro2 = self.run_eb(["closure", "promote", "ToolX/3.1", "--project", str(proj2), "--json"])
        self.assertEqual(pro2.returncode, 0, pro2.stderr)
        self.assertEqual(json.loads(pro2.stdout.strip())["imported"], ["ToolX/3.1"])
        pro2_again = self.run_eb(["closure", "promote", "ToolX/3.1", "--project", str(proj2), "--json"])
        self.assertEqual(pro2_again.returncode, 0, pro2_again.stderr)
        self.assertEqual(json.loads(pro2_again.stdout.strip())["imported"], [])

        # World-writable project directory must be refused.
        bad_proj = self.root / "bad_proj"
        bad_proj.mkdir()
        os.chmod(bad_proj, 0o777)
        bad = self.run_eb(["closure", "promote", "ToolX/3.1", "--to", str(bad_proj)])
        self.assertEqual(bad.returncode, 2)
        self.assertIn("world-writable", bad.stderr)

    def test_publish_promotes_first_and_asks_for_the_recipe_to_replace(self):
        make_module(self.src_prefix, "ToolP", "2.0")
        proj = self.root / "pub"
        proj.mkdir()
        os.chmod(proj, 0o2770)

        first = self.run_eb(["closure", "publish", "ToolP/2.0", "--to", str(proj), "--json"])
        self.assertEqual(first.returncode, 0, first.stderr)
        doc = json.loads(first.stdout.strip())
        self.assertEqual(doc["kind"], "closure-promote")
        self.assertEqual(doc["imported"], ["ToolP/2.0"])
        live = proj / "versions" / EESSI_VER / "software" / "linux" / TARGET / "modules/all/ToolP/2.0.lua"
        self.assertTrue(live.exists())

        # Published already: a replacement is a rebuild, which needs the recipe.
        again = self.run_eb(["closure", "publish", "ToolP/2.0", "--to", str(proj)])
        self.assertEqual(again.returncode, 2)
        self.assertIn("already published", again.stderr)
        self.assertIn("give the recipe after --", again.stderr)

        # A module the prefix does not hold, or a target it was not built for, is named.
        missing = self.run_eb(["closure", "publish", "NoSuch/1.0", "--to", str(proj)])
        self.assertEqual(missing.returncode, 2)
        self.assertIn("NoSuch/1.0 is not installed under", missing.stderr)
        other = self.run_eb(["closure", "publish", "ToolP/2.0", "--to", str(proj), "--target", "aarch64/neoverse_v1"])
        self.assertEqual(other.returncode, 2)
        self.assertIn("for aarch64/neoverse_v1", other.stderr)

        helped = self.run_eb(["closure", "publish", "--help"])
        self.assertEqual(helped.returncode, 0)
        self.assertIn("eb-staged-rebuild", helped.stdout)

    def test_three_graph_resolution_restricted_sources_and_no_flags(self):
        # 1. Graph 2 (easybuild/*.eb) dependency edge when Lua modulefile omits depends_on!
        make_module(self.src_prefix, "EbDep", "1.0-GCCcore-15.2.0")
        # 2. Graph 3 (ELF DT_RUNPATH) dependency edge when Lua + .eb both omit it!
        make_module(self.src_prefix, "ElfDep", "1.0-GCCcore-15.2.0")
        sw_top, _ = make_module(
            self.src_prefix,
            "TopThree",
            "3.0-GCCcore-15.2.0",
            deps=(),
            eb_text=(
                "easyblock = 'ConfigureMake'\n"
                "name = 'TopThree'\n"
                "version = '3.0'\n"
                "dependencies = [('EbDep', '1.0')]\n"
                "sources = ['topthree-3.0.tar.gz']\n"
                "source_urls = ['https://example.invalid/topthree']\n"
            ),
        )
        elf_dep_lib = (
            self.src_prefix
            / "versions"
            / EESSI_VER
            / "software"
            / "linux"
            / TARGET
            / "software"
            / "ElfDep"
            / "1.0-GCCcore-15.2.0"
            / "lib"
        )
        ext_dir = self.root / "ext_vendor_lib"
        ext_dir.mkdir()
        has_elf = build_tiny_elf(sw_top / "bin" / "top-bin", f"{elf_dep_lib}:{ext_dir}")

        plan_r = self.run_eb(["closure", "plan", "TopThree/3.0-GCCcore-15.2.0", "--no-sources", "--no-logs", "--json"])
        self.assertEqual(plan_r.returncode, 0, plan_r.stderr)
        pdoc = json.loads(plan_r.stdout.strip())
        validate_schema_basic(pdoc, "closure-plan.schema.json")
        mod_ids = [m["id"] for m in pdoc["modules"]]
        self.assertIn("EbDep/1.0-GCCcore-15.2.0", mod_ids)
        self.assertIn("TopThree/3.0-GCCcore-15.2.0", mod_ids)
        if has_elf:
            self.assertIn("ElfDep/1.0-GCCcore-15.2.0", mod_ids)
            self.assertEqual([e["path"] for e in pdoc["external_deps"]], [str(ext_dir)])

        # 3. Export with --no-sources --no-logs succeeds and records prefix_offsets in manifest!
        arc = self.root / "three.tar.gz"
        exp = self.run_eb(["closure", "export", "TopThree/3.0-GCCcore-15.2.0", "-o", str(arc), "--no-sources", "--no-logs", "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        exp_doc = json.loads(exp.stdout.strip())
        with tarfile.open(arc, "r:gz") as tf:
            manifest = json.loads(tf.extractfile("closure-manifest.json").read().decode())
            validate_schema_basic(manifest, "closure-manifest.schema.json")
            has_offsets = any(len(e.get("prefix_offsets", [])) > 0 for e in manifest["entries"])
            self.assertTrue(has_offsets)

        # 4. External path missing at destination refuses import unless --force!
        if has_elf:
            ext_dir.rmdir()
            dst_ext = self.root / "dst_ext"
            dst_ext.mkdir()
            ref_ext = self.run_eb(
                ["closure", "import", str(arc), "--expect", f"sha256:{exp_doc['closure_id']}"],
                prefix=dst_ext,
            )
            self.assertEqual(ref_ext.returncode, 2)
            self.assertIn("external path", ref_ext.stderr)

        # 5. download_instructions triggers restricted gating, and missing source_urls skips source bundling!
        make_module(
            self.src_prefix,
            "RestrictedDI",
            "1.0",
            eb_text="name = 'RestrictedDI'\nversion = '1.0'\ndownload_instructions = 'Fetch from vendor portal'\n",
        )
        ref_di = self.run_eb(["closure", "export", "RestrictedDI/1.0", "-o", str(self.root / "di.tar.gz")])
        self.assertEqual(ref_di.returncode, 2)
        self.assertIn("restricted package", ref_di.stderr)

        make_module(
            self.src_prefix,
            "NoUrlSrc",
            "1.0",
            eb_text="name = 'NoUrlSrc'\nversion = '1.0'\nsources = ['secret.tar.gz']\n",
        )
        src_ball = self.src_prefix / "sources" / "n" / "NoUrlSrc" / "secret.tar.gz"
        src_ball.parent.mkdir(parents=True, exist_ok=True)
        src_ball.write_bytes(b"proprietary-source")
        plan_src = self.run_eb(["closure", "plan", "NoUrlSrc/1.0", "--include-sources", "--json"])
        self.assertEqual(plan_src.returncode, 0, plan_src.stderr)
        self.assertEqual(json.loads(plan_src.stdout.strip())["sources"], [])

    def test_config_closure_keys_and_site_only_enforcement(self):
        # User file trying to set site-only closure.restricted_packages must fail.
        user_cfg = self.home / ".config" / "eb-local" / "config.toml"
        user_cfg.parent.mkdir(parents=True)
        user_cfg.write_text('[closure]\nrestricted_packages = ["ORCA"]\n')
        bad = self.run_eb(["config"])
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("site", bad.stderr.lower())

        user_cfg.write_text('[closure]\nformat = "tar.gz"\nimport_mode = "rewrite"\n')
        ok_get = self.run_eb(["config", "--get", "closure.format"])
        self.assertEqual(ok_get.returncode, 0, ok_get.stderr)
        self.assertEqual(ok_get.stdout.strip(), "tar.gz")
        ok_env = self.run_eb(["config", "--env"])
        self.assertEqual(ok_env.returncode, 0, ok_env.stderr)
        self.assertIn("export EB_LOCAL_CLOSURE_FORMAT=tar.gz", ok_env.stdout)

    @unittest.skipUnless(shutil.which("zstd"), "zstd required for .tar.zst test")
    def test_zstd_archive_roundtrip_and_standalone_sign(self):
        make_module(self.src_prefix, "ZstMod", "1.0")
        arc = self.root / "zstmod.tar.zst"
        exp = self.run_eb(["closure", "export", "ZstMod/1.0", "-o", str(arc), "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        self.assertEqual(json.loads(exp.stdout.strip())["format"], "tar.zst")

        ver = self.run_eb(["closure", "verify", str(arc), "--json"])
        self.assertEqual(ver.returncode, 0, ver.stderr)
        vdoc = json.loads(ver.stdout.strip())
        self.assertTrue(vdoc["ok"])
        self.assertEqual(vdoc["format"], "zst")

        if shutil.which("ssh-keygen"):
            key = self.root / "zst_ed25519"
            subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(key), "-q"], check=True)
            sgn = self.run_eb(["closure", "sign", str(arc), "--key", str(key), "--json"])
            self.assertEqual(sgn.returncode, 0, sgn.stderr)
            pub_parts = (self.root / "zst_ed25519.pub").read_text().strip().split()
            allowed = self.root / "zst_allowed"
            allowed.write_text(f"ci@site.example {pub_parts[0]} {pub_parts[1]}\n")
            ver2 = self.run_eb(["closure", "verify", str(arc), "--allowed-signers", str(allowed), "--json"])
            self.assertEqual(ver2.returncode, 0, ver2.stderr)
            self.assertEqual(json.loads(ver2.stdout.strip())["signer"], "ci@site.example")

    def flipped(self, arc, offset, name):
        """A copy of `arc` with one bit of the byte at `offset` flipped."""
        raw = bytearray(arc.read_bytes())
        raw[offset] ^= 0x01
        out = self.root / name
        out.write_bytes(bytes(raw))
        return out

    def assert_verify_fails(self, arc, code):
        js = self.run_eb(["closure", "verify", str(arc), "--json"])
        self.assertEqual(js.returncode, 1, js.stdout + js.stderr)
        doc = json.loads(js.stdout.strip())
        self.assertFalse(doc["ok"])
        self.assertEqual(doc["error_code"], code)
        text = self.run_eb(["closure", "verify", str(arc)])
        self.assertEqual(text.returncode, 1, text.stdout + text.stderr)
        self.assertNotIn("OK", text.stdout)
        self.assertIn(f"FAILED for {arc} ({code})", text.stderr)

    def test_verify_without_a_trust_option_checks_the_gzip_trailer(self):
        make_module(self.src_prefix, "GzMod", "1.0")
        arc = self.root / "gzmod.tar.gz"
        exp = self.run_eb(["closure", "export", "GzMod/1.0", "-o", str(arc), "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        ok = self.run_eb(["closure", "verify", str(arc)])
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("sig=unsigned", ok.stdout)
        # The last eight bytes are the CRC-32 and the length of the content.
        for offset in (-1, -4, -5, -8):
            self.assert_verify_fails(self.flipped(arc, offset, f"gz{-offset}.tar.gz"), "ChecksumMismatch")

    def test_verify_without_a_trust_option_checks_the_end_of_a_plain_tar(self):
        make_module(self.src_prefix, "TarMod", "1.0")
        arc = self.root / "tarmod.tar"
        exp = self.run_eb(["closure", "export", "TarMod/1.0", "-o", str(arc), "--format", "tar", "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        ok = self.run_eb(["closure", "verify", str(arc)])
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("sig=unsigned", ok.stdout)
        self.assert_verify_fails(self.flipped(arc, -1, "end.tar"), "InvalidArchive")

    @unittest.skipUnless(shutil.which("zstd"), "zstd required for .tar.zst test")
    def test_verify_without_a_trust_option_checks_the_zstd_content_checksum(self):
        make_module(self.src_prefix, "ZstMod", "1.0")
        arc = self.root / "zstmod.tar.zst"
        exp = self.run_eb(["closure", "export", "ZstMod/1.0", "-o", str(arc), "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        ok = self.run_eb(["closure", "verify", str(arc)])
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("sig=unsigned", ok.stdout)
        # The last four bytes are the content checksum of the frame.
        for offset in (-1, -4):
            bad = self.flipped(arc, offset, f"zst{-offset}.tar.zst")
            self.assertNotEqual(subprocess.run(["zstd", "-t", "-q", str(bad)], capture_output=True).returncode, 0)
            self.assert_verify_fails(bad, "ChecksumMismatch")
        # An import with the closure_id, which the flip leaves alone, is refused too.
        closure_id = json.loads(exp.stdout.strip())["closure_id"]
        dst = self.root / "dst"
        dst.mkdir()
        imp = self.run_eb(["closure", "import", str(bad), "--expect", f"sha256:{closure_id}"], prefix=dst)
        self.assertNotEqual(imp.returncode, 0, imp.stdout + imp.stderr)

    def edited_manifest(self, arc, name, edit):
        """A copy of the plain tar `arc` whose manifest `edit` has changed.

        The manifest is entry 0 under a ustar header: the copy carries the
        new size and header checksum and leaves every payload entry alone.
        """
        raw = arc.read_bytes()
        header = bytearray(raw[:512])
        self.assertEqual(header[:21], b"closure-manifest.json")
        size = int(header[124:135], 8)
        manifest = json.loads(raw[512:512 + size])
        edit(manifest)
        body = (json.dumps(manifest, indent=2) + "\n").encode()
        header[124:136] = b"%011o\0" % len(body)
        header[148:156] = b" " * 8
        header[148:156] = b"%06o\0 " % sum(header)
        rest = raw[512 + (size + 511) // 512 * 512:]
        out = self.root / name
        out.write_bytes(bytes(header) + body + b"\0" * (-len(body) % 512) + rest)
        return out

    def export_plain_tar(self, module, name):
        arc = self.root / name
        exp = self.run_eb(["closure", "export", module, "-o", str(arc), "--format", "tar", "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        return arc, json.loads(exp.stdout.strip())["closure_id"]

    def test_an_unedited_copy_of_the_manifest_still_verifies(self):
        # The control for the tests below: what they refuse is the edit, not the rewrite.
        make_module(self.src_prefix, "PathMod", "1.0")
        arc, cid = self.export_plain_tar("PathMod/1.0", "pathmod.tar")
        same = self.edited_manifest(arc, "same.tar", lambda m: None)
        ver = self.run_eb(["closure", "verify", str(same), "--expect", f"sha256:{cid}"])
        self.assertEqual(ver.returncode, 0, ver.stdout + ver.stderr)
        dst = self.root / "dst"
        dst.mkdir()
        imp = self.run_eb(["closure", "import", str(same), "--expect", f"sha256:{cid}", "--json"], prefix=dst)
        self.assertEqual(imp.returncode, 0, imp.stdout + imp.stderr)
        self.assertEqual(json.loads(imp.stdout.strip())["imported"], ["PathMod/1.0"])
        self.assertTrue((dst / "versions" / EESSI_VER / "software" / "linux" / TARGET / "modules/all/PathMod/1.0.lua").is_file())

    def test_a_manifest_path_field_that_leaves_the_prefix_is_refused_by_every_reader(self):
        make_module(self.src_prefix, "PathMod", "1.0")
        arc, cid = self.export_plain_tar("PathMod/1.0", "pathmod.tar")
        outside = self.root / "outside"
        expect = ["--expect", f"sha256:{cid}"]

        def module_field(key, value):
            def edit(m):
                m["modules"][0][key] = value
            return edit

        def top_field(key, value):
            def edit(m):
                m[key] = value
            return edit

        def tree_root(m):
            m["trees"][0]["rel_root"] = "versions/../../outside"

        def delta(m):
            m["delta_required"] = [{
                "eessi_version": EESSI_VER, "target": TARGET, "module": "PathMod/../../x",
                "tree_sha256": "0" * 64, "rel_tree": "",
            }]

        def external(m):
            m["external_deps"] = [{"module": "PathMod/1.0", "file": "bin/x", "path": "relative/lib"}]

        cases = [
            ("modules[0].name", module_field("name", "../../../../../outside")),
            ("modules[0].name", module_field("name", "-PathMod")),
            ("modules[0].name", module_field("name", "Path/Mod")),
            ("modules[0].version", module_field("version", "..")),
            ("modules[0].version", module_field("version", ".1.0")),
            ("modules[0].rel_tree", module_field("rel_tree", str(outside))),
            ("modules[0].rel_tree", module_field("rel_tree", "versions/./x")),
            ("modules[0].id", module_field("id", "Other/1.0")),
            ("trees[0].rel_root", tree_root),
            ("source_prefix", top_field("source_prefix", "relative/prefix")),
            ("source_prefix", top_field("source_prefix", "/")),
            ("source_prefix", top_field("source_prefix", str(self.src_prefix) + "/../x")),
            ("easystack_path", top_field("easystack_path", "../easystack.yml")),
            ("delta_required[0].module", delta),
            ("external_deps[0].path", external),
        ]
        for number, (field, edit) in enumerate(cases):
            with self.subTest(field=field, number=number):
                bad = self.edited_manifest(arc, f"bad{number}.tar", edit)
                dst = self.root / f"dst{number}"
                dst.mkdir()
                runs = {
                    "verify": self.run_eb(["closure", "verify", str(bad), *expect]),
                    "import": self.run_eb(["closure", "import", str(bad), *expect], prefix=dst),
                    "import --dry-run": self.run_eb(["closure", "import", str(bad), *expect, "--dry-run"], prefix=dst),
                    "exec": self.run_eb(["closure", "exec", *expect, str(bad), "--", "/bin/true"]),
                    "view": self.run_eb(["closure", "view", *expect, str(bad), "--", "/bin/true"]),
                }
                for action, run in runs.items():
                    self.assertEqual(run.returncode, 1, f"{action}: {run.stdout}{run.stderr}")
                    self.assertIn(f"eb-local: closure: manifest field {field} must be ", run.stderr, action)
                    self.assertIn("UnsafeManifestField", run.stderr, action)
                self.assertFalse((dst / "versions").exists())
                self.assertFalse((dst / ".eb-local").exists())
                js = self.run_eb(["closure", "verify", str(bad), "--json"])
                self.assertEqual(js.returncode, 1, js.stdout + js.stderr)
                self.assertEqual(json.loads(js.stdout.strip())["error_code"], "UnsafeManifestField")
        self.assertFalse(outside.exists())

    def test_export_and_promote_refuse_a_module_name_no_reader_accepts(self):
        make_module(self.src_prefix, "-dash", "1.0")
        arc = self.root / "dash.tar"
        exp = self.run_eb(["closure", "export", "-o", str(arc), "--format", "tar"])
        self.assertEqual(exp.returncode, 1, exp.stdout + exp.stderr)
        self.assertIn("eb-local: closure: export: manifest field modules[0].name must be ", exp.stderr)
        self.assertFalse(arc.exists())
        proj = self.root / "proj"
        proj.mkdir()
        os.chmod(proj, 0o2770)
        pro = self.run_eb(["closure", "promote", "--to", str(proj)])
        self.assertEqual(pro.returncode, 1, pro.stdout + pro.stderr)
        self.assertIn("manifest field modules[0].name must be ", pro.stderr)
        self.assertIn("UnsafeManifestField", pro.stderr)
        self.assertFalse((proj / "versions").exists())
        self.assertFalse((proj / ".eb-local").exists())

    def test_verify_installed_refuses_a_receipt_that_names_a_path_outside_the_prefix(self):
        make_module(self.src_prefix, "RecMod", "1.0")
        arc, cid = self.export_plain_tar("RecMod/1.0", "recmod.tar")
        dst = self.root / "dst"
        dst.mkdir()
        imp = self.run_eb(["closure", "import", str(arc), "--expect", f"sha256:{cid}"], prefix=dst)
        self.assertEqual(imp.returncode, 0, imp.stdout + imp.stderr)
        ok = self.run_eb(["closure", "verify", "--installed"], prefix=dst)
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        receipt = dst / ".eb-local" / "closures" / f"{cid}.json"
        doc = json.loads(receipt.read_text())
        doc["trees"][0]["rel_root"] = "../outside"
        receipt.write_text(json.dumps(doc) + "\n")
        bad = self.run_eb(["closure", "verify", "--installed"], prefix=dst)
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
        self.assertIn(f"/.eb-local/closures/{cid}.json names a tree or module", bad.stderr)
        js = self.run_eb(["closure", "verify", "--installed", "--json"], prefix=dst)
        self.assertEqual(json.loads(js.stdout.strip())["error_code"], "UnsafeReceiptField")

    def with_symlink_member(self, arc, name, path, target):
        """A copy of the plain tar `arc` in which the member `path` is a
        symbolic link to `target`, with the manifest row and the closure_id
        such an archive has; returns the copy and that id."""
        raw = arc.read_bytes()
        with tarfile.open(arc) as tf:
            member = tf.getmember(path)
        end = member.offset_data + (member.size + 511) // 512 * 512
        link = tarfile.TarInfo(path)
        link.type = tarfile.SYMTYPE
        link.linkname = target
        link.mode = 0o777
        staged = self.root / f"{name}.members"
        staged.write_bytes(raw[:member.offset] + link.tobuf(tarfile.PAX_FORMAT) + raw[end:])
        ids = []

        def edit(m):
            row = next(e for e in m["entries"] if e["path"] == path)
            row.update(kind="symlink", mode=0o777, size=0, linkname=target, prefix_offsets=[],
                       sha256=hashlib.sha256(target.encode()).hexdigest())
            h = hashlib.sha256(b"eb-local-closure-v1\n")
            for e in m["entries"]:
                line = f"{e['kind']}\t{e['mode']:o}\t{e['size']}\t{e['path']}\t{e['sha256']}"
                if e.get("linkname"):
                    line += "\t" + e["linkname"]
                h.update(line.encode() + b"\n")
            m["closure_id"] = h.hexdigest()
            ids.append(m["closure_id"])

        return self.edited_manifest(staged, name, edit), ids[0]

    def test_import_copies_no_file_through_a_module_file_that_is_a_symlink(self):
        make_module(self.src_prefix, "LinkMod", "1.0")
        arc, cid = self.export_plain_tar("LinkMod/1.0", "linkmod.tar")
        secret = self.root / "id_private"
        secret.write_text("PRIVATE KEY\n")
        secret.chmod(0o600)
        rel_tree = f"versions/{EESSI_VER}/software/linux/{TARGET}"
        mf = f"{rel_tree}/modules/all/LinkMod/1.0.lua"
        bad, bad_id = self.with_symlink_member(arc, "linked.tar", mf, str(secret))
        self.assertNotEqual(bad_id, cid)
        # The archive is consistent with its own manifest: only import objects.
        ver = self.run_eb(["closure", "verify", str(bad), "--expect", f"sha256:{bad_id}"])
        self.assertEqual(ver.returncode, 0, ver.stdout + ver.stderr)
        for extra in ([], ["--dry-run"], ["--mode", "rewrite"]):
            dst = self.root / ("dst" + "".join(extra).replace("-", ""))
            dst.mkdir()
            imp = self.run_eb(["closure", "import", str(bad), "--expect", f"sha256:{bad_id}", *extra], prefix=dst)
            self.assertEqual(imp.returncode, 1, imp.stdout + imp.stderr)
            self.assertIn(f"import: the module file {mf} of LinkMod/1.0 is not a regular file in the archive", imp.stderr)
            self.assertIn("ModuleFileNotRegular", imp.stderr)
            self.assertFalse((dst / mf).exists())
            self.assertFalse((dst / rel_tree).exists())
            self.assertFalse((dst / ".eb-local").exists())

    def test_import_refuses_an_installation_that_is_a_symlink(self):
        make_module(self.src_prefix, "LinkTree", "1.0")
        arc, _ = self.export_plain_tar("LinkTree/1.0", "linktree.tar")
        outside = self.root / "outside"
        outside.mkdir()
        rel_tree = f"versions/{EESSI_VER}/software/linux/{TARGET}"
        sw = f"{rel_tree}/software/LinkTree/1.0"
        bad, bad_id = self.with_symlink_member(arc, "linkedtree.tar", sw, str(outside))
        dst = self.root / "dst"
        dst.mkdir()
        imp = self.run_eb(["closure", "import", str(bad), "--expect", f"sha256:{bad_id}"], prefix=dst)
        self.assertEqual(imp.returncode, 1, imp.stdout + imp.stderr)
        self.assertIn(f"import: the installation {sw} of LinkTree/1.0 is not a directory in the archive", imp.stderr)
        self.assertFalse((dst / rel_tree).exists())
        self.assertEqual(list(outside.iterdir()), [])

    def staging_names(self, prefix):
        return sorted(p.name for p in (prefix / ".eb-local").iterdir() if p.name.startswith("staging"))

    def test_import_stages_in_a_directory_only_the_caller_writes(self):
        make_module(self.src_prefix, "StageMod", "1.0")
        arc, cid = self.export_plain_tar("StageMod/1.0", "stagemod.tar")
        expect = ["--expect", f"sha256:{cid}"]
        mf = Path("versions") / EESSI_VER / "software" / "linux" / TARGET / "modules/all/StageMod/1.0.lua"

        # A new prefix gets a staging directory of mode 0700, empty afterwards.
        fresh = self.root / "fresh"
        fresh.mkdir()
        imp = self.run_eb(["closure", "import", str(arc), *expect], prefix=fresh)
        self.assertEqual(imp.returncode, 0, imp.stdout + imp.stderr)
        staging = fresh / ".eb-local" / "staging"
        self.assertEqual(stat.S_IMODE(staging.stat().st_mode) & 0o077, 0)
        self.assertEqual(list(staging.iterdir()), [])
        self.assertEqual(self.staging_names(fresh), ["staging"])
        self.assertTrue((fresh / mf).is_file())

        # A staging directory the group writes is left as it is and not used.
        shared = self.root / "shared"
        (shared / ".eb-local" / "staging").mkdir(parents=True)
        (shared / ".eb-local" / "staging").chmod(0o2775)
        imp = self.run_eb(["closure", "import", str(arc), *expect], prefix=shared)
        self.assertEqual(imp.returncode, 0, imp.stdout + imp.stderr)
        self.assertEqual(stat.S_IMODE((shared / ".eb-local" / "staging").stat().st_mode), 0o2775)
        self.assertEqual(list((shared / ".eb-local" / "staging").iterdir()), [])
        self.assertEqual(self.staging_names(shared), ["staging"])
        self.assertTrue((shared / mf).is_file())

        # A staging name that is a link to another directory is not followed.
        linked = self.root / "linked"
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        (linked / ".eb-local").mkdir(parents=True)
        (linked / ".eb-local" / "staging").symlink_to(elsewhere)
        imp = self.run_eb(["closure", "import", str(arc), *expect], prefix=linked)
        self.assertEqual(imp.returncode, 0, imp.stdout + imp.stderr)
        self.assertEqual(list(elsewhere.iterdir()), [])
        self.assertTrue((linked / ".eb-local" / "staging").is_symlink())
        self.assertEqual(self.staging_names(linked), ["staging"])
        self.assertTrue((linked / mf).is_file())

        # promote stages the same way in the project directory.
        proj = self.root / "proj"
        proj.mkdir()
        os.chmod(proj, 0o2770)
        pro = self.run_eb(["closure", "promote", "StageMod/1.0", "--to", str(proj)])
        self.assertEqual(pro.returncode, 0, pro.stdout + pro.stderr)
        self.assertEqual(stat.S_IMODE((proj / ".eb-local" / "staging").stat().st_mode) & 0o077, 0)
        self.assertEqual(list((proj / ".eb-local" / "staging").iterdir()), [])
        self.assertTrue((proj / mf).is_file())

    def test_a_rebuild_stages_where_nobody_else_can_rename_the_recipe(self):
        make_module(self.src_prefix, "RebuildMod", "1.0")
        arc, cid = self.export_plain_tar("RebuildMod/1.0", "rebuildmod.tar")
        bindir = self.root / "ebbin"
        bindir.mkdir()
        log = self.root / "eb-args.json"
        eb = bindir / "eb"
        eb.write_text(textwrap.dedent(f"""\
            #!/usr/bin/env python3
            import json, os, sys
            args = sys.argv[1:]
            paths = [a.split("=", 1)[1] if a.startswith("--") and "=" in a else a for a in args if a != "--force"]
            json.dump({{"args": args, "present": [os.path.exists(p) for p in paths[:1]]}}, open({str(log)!r}, "w"))
        """))
        eb.chmod(0o755)
        path = f"{bindir}:{os.environ.get('PATH', '/usr/bin:/bin')}"
        command = ["closure", "import", str(arc), "--expect", f"sha256:{cid}", "--mode", "rebuild"]

        # A temporary directory others can write, without the sticky bit, is refused.
        loose = self.root / "loose-tmp"
        loose.mkdir()
        loose.chmod(0o777)
        dst = self.root / "dst"
        dst.mkdir()
        bad = self.run_eb(command, prefix=dst, extra_env={"PATH": path, "TMPDIR": str(loose)})
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
        self.assertIn(f"import --mode rebuild: {loose} is writable by others and not sticky", bad.stderr)
        self.assertFalse(log.exists())
        self.assertEqual(list(loose.iterdir()), [])

        # A sticky one, as /tmp is, holds the stage directory; nothing is staged under the prefix.
        loose.chmod(0o1777)
        run = self.run_eb(command, prefix=dst, extra_env={"PATH": path, "TMPDIR": str(loose)})
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        seen = json.loads(log.read_text())
        self.assertEqual(seen["present"], [True])
        staged = [a for a in seen["args"] if str(loose) in a]
        self.assertGreaterEqual(len(staged), 2, seen["args"])
        for arg in seen["args"]:
            if "sourcepath" in arg or arg.endswith(".eb") or "easystack" in arg:
                self.assertIn(f"{loose}/eb-local-import.", arg)
            self.assertNotIn("/.eb-local/", arg)
        self.assertEqual(list(loose.iterdir()), [])
        self.assertEqual(self.staging_names(dst), [])

    def bound_by(self, arc, *options):
        """What `closure verify` reports as binding the manifest, from the
        JSON document and from the text line, which must agree."""
        js = self.run_eb(["closure", "verify", str(arc), *options, "--json"])
        self.assertEqual(js.returncode, 0, js.stdout + js.stderr)
        doc = json.loads(js.stdout.strip())
        validate_schema_basic(doc, "closure-verify.schema.json")
        text = self.run_eb(["closure", "verify", str(arc), *options])
        self.assertEqual(text.returncode, 0, text.stdout + text.stderr)
        self.assertTrue(text.stdout.rstrip().endswith(f" manifest={doc['manifest_bound_by'] or 'unbound'}"), text.stdout)
        return doc["manifest_bound_by"]

    def test_verify_and_import_say_whether_the_manifest_is_bound(self):
        make_module(self.src_prefix, "BindMod", "1.0")
        arc, cid = self.export_plain_tar("BindMod/1.0", "bindmod.tar")
        sha = hashlib.sha256(arc.read_bytes()).hexdigest()
        self.assertNotEqual(sha, cid)
        self.assertIsNone(self.bound_by(arc))
        self.assertIsNone(self.bound_by(arc, "--expect", f"sha256:{cid}"))
        self.assertEqual(self.bound_by(arc, "--expect", f"sha256:{sha}"), "expect")

        # An edit of the manifest keeps the closure_id and changes the digest of the file.
        def move(m):
            m["source_prefix"] = "/opt/another/prefix"

        moved = self.edited_manifest(arc, "moved.tar", move)
        self.assertIsNone(self.bound_by(moved, "--expect", f"sha256:{cid}"))
        mismatch = self.run_eb(["closure", "verify", str(moved), "--expect", f"sha256:{sha}", "--json"])
        self.assertEqual(mismatch.returncode, 1)
        self.assertEqual(json.loads(mismatch.stdout.strip())["error_code"], "ExpectDigestMismatch")
        dst = self.root / "dst"
        dst.mkdir()
        refused = self.run_eb(["closure", "import", str(moved), "--expect", f"sha256:{sha}"], prefix=dst)
        self.assertEqual(refused.returncode, 1, refused.stdout + refused.stderr)
        self.assertIn("ExpectDigestMismatch", refused.stderr)
        self.assertFalse((dst / "versions").exists())

        # Import on the closure_id goes on, and says what that id leaves open.
        note = f"note: import: the closure_id covers the payload entries, not the manifest; --expect sha256:{sha} accepts this archive file only"
        by_id = self.run_eb(["closure", "import", str(arc), "--expect", f"sha256:{cid}"], prefix=dst)
        self.assertEqual(by_id.returncode, 0, by_id.stdout + by_id.stderr)
        self.assertIn(note, by_id.stderr)
        dst2 = self.root / "dst2"
        dst2.mkdir()
        by_file = self.run_eb(["closure", "import", str(arc), "--expect", f"sha256:{sha}"], prefix=dst2)
        self.assertEqual(by_file.returncode, 0, by_file.stdout + by_file.stderr)
        self.assertNotIn("note:", by_file.stderr)
        self.assertNotIn("covers the payload entries", by_file.stderr)

        # promote expects the file it wrote itself.
        proj = self.root / "proj"
        proj.mkdir()
        os.chmod(proj, 0o2770)
        pro = self.run_eb(["closure", "promote", "BindMod/1.0", "--to", str(proj)])
        self.assertEqual(pro.returncode, 0, pro.stdout + pro.stderr)
        self.assertNotIn("covers the payload entries", pro.stderr)

        # A signature of an allowed signer is over the file, manifest included.
        key = self.root / "bind_ed25519"
        subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(key), "-q"], check=True)
        sgn = self.run_eb(["closure", "sign", str(arc), "--key", str(key)])
        self.assertEqual(sgn.returncode, 0, sgn.stderr)
        pub = (self.root / "bind_ed25519.pub").read_text().split()
        allowed = self.root / "bind_allowed"
        allowed.write_text(f"ci@site.example {pub[0]} {pub[1]}\n")
        self.assertEqual(self.bound_by(arc, "--allowed-signers", str(allowed)), "signature")
        # Without allowed signers the signature names no one the caller trusts.
        self.assertIsNone(self.bound_by(arc))
        dst3 = self.root / "dst3"
        dst3.mkdir()
        signed = self.run_eb(["closure", "import", str(arc), "--allowed-signers", str(allowed)], prefix=dst3)
        self.assertEqual(signed.returncode, 0, signed.stdout + signed.stderr)
        self.assertNotIn("covers the payload entries", signed.stderr)
        # The signature does not verify over the edited copy.
        shutil.copy(f"{arc}.sig", f"{moved}.sig")
        bad = self.run_eb(["closure", "verify", str(moved), "--allowed-signers", str(allowed)])
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)

    def test_closure_exec_userns_when_available(self):
        probe = subprocess.run(["unshare", "--user", "--map-root-user", "--mount", "true"], capture_output=True)
        if probe.returncode != 0:
            self.skipTest("unprivileged user namespaces unavailable on this kernel")
        make_module(self.src_prefix, "ExecMod", "1.0")
        arc = self.root / "execmod.tar.gz"
        exp = self.run_eb(["closure", "export", "ExecMod/1.0", "-o", str(arc), "--json"])
        self.assertEqual(exp.returncode, 0, exp.stderr)
        cid = json.loads(exp.stdout.strip())["closure_id"]
        # Remove the original source prefix so only the namespace bind mount provides it!
        shutil.rmtree(self.src_prefix)
        probe_file = f"{self.src_prefix}/versions/{EESSI_VER}/software/linux/{TARGET}/modules/all/ExecMod/1.0.lua"
        # #486 trust invariant: unverified closure exec must be refused.
        refused = self.run_eb(["closure", "exec", str(arc), "--", "/bin/sh", "-c", "true"])
        self.assertEqual(refused.returncode, 2, refused.stderr)
        self.assertIn("refusing unverified archive", refused.stderr)
        # Verified closure exec with --expect sha256:<closure_id> succeeds.
        run = self.run_eb(["closure", "exec", "--expect", f"sha256:{cid}", str(arc), "--", "/bin/sh", "-c", f"test -f '{probe_file}' && echo mounted-ok"])
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("mounted-ok", run.stdout)

    def test_each_action_help_prints_its_options_and_exits_0(self):
        for action in ACTIONS:
            for flag in ("--help", "-h"):
                with self.subTest(action=action, flag=flag):
                    run = self.run_eb(["closure", action, flag])
                    self.assertEqual(run.returncode, 0, run.stderr)
                    self.assertEqual(run.stderr, "")
                    self.assertTrue(run.stdout.startswith(f"usage: eb-local closure {action} "), run.stdout)
                    missing = [o for o in parsed_action_options(action)
                               if not re.search(rf"(?<![\w-]){re.escape(o)}(?![\w-])", run.stdout)]
                    self.assertEqual(missing, [], run.stdout)

    def test_the_closure_usage_names_every_action(self):
        run = self.run_eb(["closure", "--help"])
        self.assertEqual(run.returncode, 0, run.stderr)
        for action in ACTIONS:
            self.assertRegex(run.stdout, rf"(?m)^  {action} ")
        self.assertIn("eb-local closure ACTION --help", run.stdout)

    def test_view_errors_name_view(self):
        bad = self.run_eb(["closure", "view", "--bogus"])
        self.assertEqual(bad.returncode, 2, bad.stderr)
        self.assertIn("eb-local: closure: view: unknown option '--bogus'", bad.stderr)
        self.assertNotIn("exec", bad.stderr)
        missing = self.run_eb(["closure", "view"])
        self.assertEqual(missing.returncode, 2, missing.stderr)
        self.assertIn("eb-local: closure: view: archive path is required", missing.stderr)
        no_command = self.run_eb(["closure", "view", str(self.root / "a.tar.gz")])
        self.assertEqual(no_command.returncode, 2, no_command.stderr)
        self.assertIn("eb-local: closure: view: name a command to run", no_command.stderr)
        # exec keeps its own name.
        bad_exec = self.run_eb(["closure", "exec", "--bogus"])
        self.assertIn("eb-local: closure: exec: unknown option '--bogus'", bad_exec.stderr)


if __name__ == "__main__":
    unittest.main()
