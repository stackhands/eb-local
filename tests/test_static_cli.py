#!/usr/bin/env python3
"""dev --static, check --static, and how doctor names a CernVM-FS mount."""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import struct
import subprocess
import tempfile
import textwrap
import unittest

import binary
import support

GCC = shutil.which("gcc")
ZIG = shutil.which("zig")

# A repeated line, a byte above 127, and shell metacharacters. The restore
# reads `od -v` and decodes it with awk in the C locale.
BYTE_RUN = b"x" * 64
# café-é, the bytes E9 80, and 41 ff e9 80 7f c3 a9. 0xFF is one byte until
# gawk in a UTF-8 locale re-encodes it.
BYTE_HIGH = bytes((
    0x63, 0x61, 0x66, 0xC3, 0xA9, 0x2D, 0xC3, 0xA9,
    0xE9, 0x80,
    0x41, 0xFF, 0xE9, 0x80, 0x7F, 0xC3, 0xA9,
))
BYTE_MARK = b"a'b\nc$(echo pwned)"
_ENV_SKIP = re.compile(
    br"^(SHLVL|PWD|OLDPWD|_|PPID|BASH_.*|SHELLOPTS|BASHOPTS|BASHPID|EPOCHREALTIME)$"
)


_CANNOT_READ = (
    "can't disassemble",
    "architecture unknown",
    "file format not recognized",
)


# ELF `e_machine` for the node `check` runs on. A synthetic object uses it.
_HOST_ELF_MACHINE = {
    "x86_64": 62,
    "amd64": 62,
    "aarch64": 183,
    "arm64": 183,
    "riscv64": 243,
}


def host_elf_machine():
    """The ELF `e_machine` of this node, which `check` compares with."""
    name = os.uname().machine
    machine = _HOST_ELF_MACHINE.get(name)
    if machine is None:
        raise AssertionError(f"no ELF machine number for {name}")
    return machine


def host_tool_text(argv):
    """Return `(stdout, None)` when `argv` reads the object.

    Return `(None, reason)` when the tool is absent or refuses that object.
    Return `(False, text)` when the tool fails for another reason.
    """
    exe = shutil.which(argv[0])
    if exe is None:
        return None, f"{argv[0]} is not on PATH"
    got = subprocess.run([exe, *argv[1:]], text=True, capture_output=True)
    blob = (got.stderr or "") + (got.stdout or "")
    if got.returncode == 0:
        return got.stdout, None
    low = blob.lower()
    if any(needle in low for needle in _CANNOT_READ):
        line = next((ln.strip() for ln in blob.splitlines() if ln.strip()), "")
        return None, line or f"{argv[0]} cannot read this object"
    return False, blob or f"{argv[0]} exited {got.returncode}"


def bash_ansi(data):
    """A bash `$'...'` literal for every byte in `data`."""
    parts = ["$'"]
    for byte in data:
        if byte == 0x27:
            parts.append("\\'")
        elif byte == 0x5C:
            parts.append("\\\\")
        elif byte == 0x0A:
            parts.append("\\n")
        elif 32 <= byte < 127:
            parts.append(chr(byte))
        else:
            parts.append(f"\\x{byte:02x}")
    parts.append("'")
    return "".join(parts)


def env_map(od_text):
    """Names and values from `env -0 | od -An -v -tx1`, volatile names aside."""
    raw = bytes(int(tok, 16) for tok in od_text.split())
    found = {}
    for rec in raw.split(b"\0"):
        if b"=" not in rec:
            continue
        name, val = rec.split(b"=", 1)
        if _ENV_SKIP.fullmatch(name):
            continue
        found[name] = val
    return found


def elf_with_interp(path, interp):
    """A tiny 64-bit executable whose program interpreter is `interp`."""
    text = interp.encode() + b"\0"
    phoff = 64
    off = phoff + 56
    ehdr = bytearray(64)
    ehdr[0:4] = b"\x7fELF"
    ehdr[4] = 2
    ehdr[5] = 1
    ehdr[6] = 1
    struct.pack_into("<H", ehdr, 16, 2)
    struct.pack_into("<H", ehdr, 18, host_elf_machine())
    struct.pack_into("<I", ehdr, 20, 1)
    struct.pack_into("<Q", ehdr, 32, phoff)
    struct.pack_into("<H", ehdr, 52, 64)
    struct.pack_into("<H", ehdr, 54, 56)
    struct.pack_into("<H", ehdr, 56, 1)
    ph = bytearray(56)
    struct.pack_into("<I", ph, 0, 3)
    struct.pack_into("<Q", ph, 8, off)
    struct.pack_into("<Q", ph, 32, len(text))
    path.write_bytes(bytes(ehdr) + bytes(ph) + text)
    path.chmod(0o755)


class StaticDev(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        gcc = self.bin / "gcc"
        gcc.write_text(textwrap.dedent("""\
            #!/bin/sh
            if [ "$1" = -print-file-name=libc.a ]; then
                printf '%s\\n' /usr/lib/libc.a
                exit 0
            fi
            printf '%s\\n' "$@" > "$EB_LOCAL_GCC_LOG"
            printf '%s\\n' "$0" > "$EB_LOCAL_GCC_SELF"
            """))
        gcc.chmod(0o755)
        for name in ("g++", "gfortran", "ld"):
            (self.bin / name).write_bytes(gcc.read_bytes())
            (self.bin / name).chmod(0o755)
        self.log = self.root / "gcc-args"
        self.self_log = self.root / "gcc-self"
        self.env = {
            "PATH": f"{self.bin}:{support.host_tools(self.root)}",
            "HOME": str(self.home),
            "EB_LOCAL_GCC_LOG": str(self.log),
            "EB_LOCAL_GCC_SELF": str(self.self_log),
        }

    def tearDown(self):
        self.tmp.cleanup()

    def eb(self, args, **extra):
        env = dict(self.env)
        env.update(extra)
        return subprocess.run([binary.ZIG, *args], env=env, cwd=self.root,
                              text=True, capture_output=True)

    def apply(self, args, trailer="", shell="bash", **extra):
        got = self.eb(args, **extra)
        self.assertEqual(got.returncode, 0, got.stderr)
        script = self.root / "apply.sh"
        script.write_text(
            "set -u\n"
            "module() { return 0; }\n"
            + got.stdout
            + "eb_local_apply\n"
            "printf 'CC=%s\\n' \"${CC-}\"\n"
            "printf 'CXX=%s\\n' \"${CXX-}\"\n"
            "printf 'LDFLAGS=%s\\n' \"${LDFLAGS-}\"\n"
            "printf 'CFLAGS=%s\\n' \"${CFLAGS-}\"\n"
            "printf 'PKG=%s\\n' \"${PKG_CONFIG-}\"\n"
            "printf 'STATIC=%s\\n' \"${EB_LOCAL_DEV_STATIC-}\"\n"
            "printf 'WHICH=%s\\n' \"$(command -v gcc)\"\n"
            + trailer,
            encoding="utf-8",
        )
        env = dict(self.env)
        env.update(extra)
        ran = subprocess.run([shell, str(script)], env=env, cwd=self.root,
                             text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stderr + ran.stdout)
        found = {}
        for line in ran.stdout.splitlines():
            if "=" in line:
                key, value = line.split("=", 1)
                found[key] = value
        return got, found

    def assertRunPathAbsent(self, words, *paths):
        """The whole forwarded line, not one exact element.

        A kept ``-Wl,-rpath=…`` word must fail. ``-rpath-link`` is not a run path.
        Clang's ``-Rpass`` remarks are not either. ``--enable-new-dtags`` is:
        it selects ``DT_RUNPATH``.
        """
        line = "\n".join(words)
        for path in paths:
            self.assertNotIn(path, line, words)
        for word in words:
            self.assertNotIn("RUNPATH", word, words)
            self.assertNotIn("runpath", word.lower(), words)
            if self._runpath_flag(word):
                self.fail(f"{word!r} keeps a run path in {words!r}")

    @staticmethod
    def _runpath_flag(word):
        if word == "-rpath-link" or word.startswith("-rpath-link=") or word.startswith("-rpath-link,"):
            return False
        remark = re.compile(r"^-Rpass(?:-missed|-analysis)?(?:=.*)?$")
        for part in word.split(","):
            if part in ("-rpath", "--rpath", "-R", "--enable-new-dtags"):
                return True
            if part.startswith("-rpath=") or part.startswith("--rpath="):
                return True
            if part.startswith("-R") and remark.fullmatch(part) is None:
                return True
        return False

    def test_exec_uses_the_real_compiler_and_drops_run_paths(self):
        got, found = self.apply(["dev", "--static"], textwrap.dedent("""\
            gcc -c hello.c
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.compile"
            gcc hello.c -Wl,-rpath,/tmp/rpathdir -Wl,--disable-new-dtags -o hello
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.link"
            cp "$EB_LOCAL_GCC_SELF" "$EB_LOCAL_GCC_SELF.link"
            ld -rpath /tmp/rpathdir --enable-new-dtags hello.o
            """))
        self.assertNotIn("rpath-wrappers", got.stdout)
        self.assertEqual(found["CC"], str(self.bin / "gcc"))
        self.assertEqual(found["STATIC"], "exec")
        self.assertIn("-static", found["LDFLAGS"].split())
        self.assertEqual(found["PKG"], "pkg-config --static")
        self.assertTrue(found["WHICH"].endswith("/static-exec/gcc"))
        self.assertIn("EBROOTNVHPC", got.stdout)
        self.assertEqual((self.root / "gcc-args.compile").read_text().splitlines(), ["-c", "hello.c"])
        linked = (self.root / "gcc-args.link").read_text().splitlines()
        self.assertRunPathAbsent(linked, "/tmp/rpathdir")
        self.assertIn("-Wl,--disable-new-dtags", linked)
        self.assertIn("-static", linked)
        ld_args = self.log.read_text().splitlines()
        self.assertRunPathAbsent(ld_args, "/tmp/rpathdir")
        self.assertIn("hello.o", ld_args)
        self.assertEqual((self.root / "gcc-self.link").read_text().strip(), str(self.bin / "gcc"))
        self.assertEqual(self.self_log.read_text().strip(), str(self.bin / "ld"))
        self.assertIn("check --static", got.stderr)

    def test_pie_adds_fpie_and_static_pie_on_a_link_only(self):
        _, found = self.apply(["dev", "--static=pie"], textwrap.dedent("""\
            gcc -c hello.c
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.compile"
            gcc hello.c -o hello
            """))
        self.assertEqual(found["STATIC"], "pie")
        self.assertIn("-fPIE", found["CFLAGS"].split())
        self.assertIn("-static-pie", found["LDFLAGS"].split())
        compiled = (self.root / "gcc-args.compile").read_text().splitlines()
        self.assertEqual(compiled, ["-c", "hello.c"])
        linked = self.log.read_text().splitlines()
        self.assertIn("-fPIE", linked)
        self.assertIn("-static-pie", linked)

    def test_envrc_repeats_the_flag(self):
        got = self.eb(["dev", "--static=pie", "--envrc", "GCCcore/15.2.0"])
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertEqual(got.stdout, "")
        text = (self.root / ".envrc").read_text()
        self.assertIn("--static=pie", text)
        self.assertIn("GCCcore/15.2.0", text)
        self.assertNotIn("check --static", got.stderr)

    def test_a_non_gcc_buildenv_is_refused(self):
        got = self.eb(["dev", "--static", "--buildenv", "buildenv/default-lfoss-2026.1"])
        self.assertEqual(got.returncode, 2, got.stdout)
        self.assertIn("lfoss", got.stderr)
        intel = self.eb(["dev", "--static", "--buildenv", "buildenv/default-intel-2026.1"])
        self.assertEqual(intel.returncode, 2)
        nv = self.eb(["dev", "--static", "--buildenv", "buildenv/default-NVHPC-26.9"])
        self.assertEqual(nv.returncode, 2, nv.stderr)
        self.assertIn("NVHPC", nv.stderr)

    def test_an_unknown_mode_is_refused(self):
        got = self.eb(["dev", "--static=lld"])
        self.assertEqual(got.returncode, 2)
        self.assertIn("exec, pie or musl", got.stderr)
        again = self.eb(["dev", "--static", "--static=pie"])
        self.assertEqual(again.returncode, 2)
        self.assertIn("one --static", again.stderr)

    def test_musl_points_cc_at_zig_and_refuses_rust(self):
        zig = self.bin / "zig"
        zig.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$EB_LOCAL_GCC_LOG\"\n")
        zig.chmod(0o755)
        got, found = self.apply(["dev", "--static=musl"], textwrap.dedent("""\
            gcc -c t.c
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.compile"
            gcc t.c -o t
            """))
        self.assertEqual(found["STATIC"], "musl")
        self.assertIn("zig cc -target", found["CC"])
        self.assertIn("-linux-musl -static", found["CC"])
        self.assertIn("c++", found["CXX"])
        self.assertNotIn("print-file-name=libc.a", got.stdout)
        compiled = (self.root / "gcc-args.compile").read_text().splitlines()
        self.assertEqual(compiled[0], "cc")
        self.assertIn("-target", compiled)
        self.assertIn("-c", compiled)
        self.assertNotIn("-static", compiled)
        linked = self.log.read_text().splitlines()
        self.assertIn("-static", linked)
        rust = self.eb(["dev", "--static=musl", "Rust/1.94.1-GCCcore-15.2.0"])
        self.assertEqual(rust.returncode, 2)
        machine = os.uname().machine
        self.assertIn(f"EESSI Rust has no {machine}-unknown-linux-musl standard library", rust.stderr)

    def test_musl_without_zig_is_refused(self):
        empty = self.root / "no-zig"
        empty.mkdir(exist_ok=True)
        got = self.eb(["dev", "--static=musl"], PATH=str(empty))
        self.assertEqual(got.returncode, 2)
        self.assertIn("needs zig", got.stderr)

    def test_musl_refuses_a_configured_library_and_warns_for_the_flag(self):
        site = self.root / "site.toml"
        site.write_text('[dev]\nstatic = "musl"\nmodules = ["OpenBLAS/0.3.28-GCC-15.2.0"]\n')
        site.chmod(0o644)
        zig = self.bin / "zig"
        zig.write_text("#!/bin/sh\nexit 0\n")
        zig.chmod(0o755)
        refused = self.eb(["--config", str(site), "dev"])
        self.assertEqual(refused.returncode, 2, refused.stderr)
        self.assertIn("refuses OpenBLAS/0.3.28-GCC-15.2.0", refused.stderr)
        warned = self.eb(["dev", "--static=musl", "OpenBLAS/0.3.28-GCC-15.2.0"])
        self.assertEqual(warned.returncode, 0, warned.stderr)
        self.assertIn("was built for glibc", warned.stderr)

    def test_config_shows_the_static_mode(self):
        shown = self.eb(["config"])
        self.assertEqual(shown.returncode, 0, shown.stderr)
        self.assertIn("dev.static", shown.stdout)
        self.assertIn("off", shown.stdout)
        self.assertIn("(zig on PATH)", shown.stdout)
        lines = self.eb(["config", "--env"])
        self.assertIn("export EB_LOCAL_DEV_STATIC=off\n", lines.stdout)
        self.assertNotIn("EB_LOCAL_DEV_ZIG", lines.stdout)
        zig = self.root / "zig"
        zig.write_text("#!/bin/sh\nexit 0\n")
        zig.chmod(0o755)
        forced = self.eb(["config", "--env"], EB_LOCAL_DEV_STATIC="pie", EB_LOCAL_DEV_ZIG=str(zig))
        self.assertEqual(forced.returncode, 0, forced.stderr)
        self.assertIn("export EB_LOCAL_DEV_STATIC=pie\n", forced.stdout)
        self.assertIn(f"export EB_LOCAL_DEV_ZIG={zig}\n", forced.stdout)

    def test_a_shared_list_keeps_every_flag_except_the_run_path(self):
        _, found = self.apply(["dev", "--static"], textwrap.dedent("""\
            gcc hello.c -Wl,-z,now,-rpath,/tmp/rpathdir,-z,relro -Wl,-rpath=/tmp/eq -Wl,-R,/tmp/r -Wl,-R/tmp/rone -Wl,--rpath,/tmp/long -Wl,--rpath=/tmp/longe --enable-new-dtags -rpath-link /keep -o hello
            """))
        self.assertTrue(found["WHICH"].endswith("/static-exec/gcc"))
        linked = self.log.read_text().splitlines()
        self.assertIn("-Wl,-z,now,-z,relro", linked)
        self.assertIn("-rpath-link", linked)
        self.assertIn("/keep", linked)
        self.assertIn("-static", linked)
        self.assertRunPathAbsent(linked, "/tmp/rpathdir", "/tmp/eq", "/tmp/r", "/tmp/rone", "/tmp/long", "/tmp/longe")

    def test_pie_reads_a_response_file_before_it_adds_static_pie(self):
        response = self.root / "link.rsp"
        response.write_text("-Wl,--enable-new-dtags,-rpath,/tmp/fromfile -o hello\n")
        _, found = self.apply(["dev", "--static=pie"], textwrap.dedent(f"""\
            gcc hello.c @{response}
            """))
        self.assertEqual(found["STATIC"], "pie")
        linked = self.log.read_text().splitlines()
        self.assertNotIn(f"@{response}", "\n".join(linked))
        self.assertRunPathAbsent(linked, "/tmp/fromfile")
        self.assertIn("-o", linked)
        self.assertIn("hello", linked)
        self.assertIn("-fPIE", linked)
        self.assertIn("-static-pie", linked)
        self.assertIn("hello.c", linked)

    def test_a_space_or_a_dollar_in_cc_stays_literal(self):
        rustc = self.bin / "rustc"
        rustc.write_text("#!/bin/sh\nprintf '%s\\n' 'rustc 1.0' 'host: x86_64-unknown-linux-gnu'\n")
        rustc.chmod(0o755)
        trailer = (
            "printf 'LINKER=%s\\n' \"${LINKER-}\"\n"
            "printf 'CARGO=%s\\n' \"${CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER-}\"\n"
        )
        for label, dirname in (("space", "bin dir"), ("dollar", "bin$dollar")):
            folder = self.root / dirname
            folder.mkdir()
            gcc = folder / "gcc"
            gcc.write_bytes((self.bin / "gcc").read_bytes())
            gcc.chmod(0o755)
            path = f"{folder}:{self.bin}:{support.host_tools(self.root)}"
            for mode in ("exec", "pie"):
                with self.subTest(mode=mode, label=label):
                    got, found = self.apply(["dev", f"--static={mode}"], trailer, PATH=path)
                    self.assertNotIn('eval "export CARGO_TARGET_${_triple_env}_LINKER=', got.stdout)
                    self.assertIn('export LINKER="${CC:-gcc}"', got.stdout)
                    self.assertEqual(found["CC"], str(gcc))
                    self.assertEqual(found["LINKER"], str(gcc))
                    self.assertEqual(found["CARGO"], str(gcc))
        for cc in ("gcc with space", "gcc$dollar"):
            with self.subTest(mode="dynamic", cc=cc):
                got, found = self.apply(["dev"], trailer, CC=cc)
                self.assertNotIn('eval "export CARGO_TARGET_${_triple_env}_LINKER=', got.stdout)
                self.assertEqual(found["LINKER"], cc)
                self.assertEqual(found["CARGO"], cc)

    def test_off_does_not_request_crt_static_and_musl_sets_no_cargo_linker(self):
        rustc = self.bin / "rustc"
        rustc.write_text("#!/bin/sh\nprintf '%s\\n' 'rustc 1.0' 'host: x86_64-unknown-linux-gnu'\n")
        rustc.chmod(0o755)
        flags = 'printf \'RUST=%s\\n\' "${CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS-unset}"\nprintf \'LINKER=%s\\n\' "${LINKER-unset}"\n'
        _, off = self.apply(["dev"], flags, EB_LOCAL_DEV_STATIC="off")
        self.assertEqual(off["RUST"], "unset")
        self.assertEqual(off["LINKER"], "gcc")
        zig = self.bin / "zig"
        zig.write_text("#!/bin/sh\nexit 0\n")
        zig.chmod(0o755)
        _, musl = self.apply(["dev", "--static=musl"], flags)
        self.assertEqual(musl["STATIC"], "musl")
        self.assertEqual(musl["LINKER"], "unset")
        self.assertEqual(musl["RUST"], "unset")
        _, exe = self.apply(["dev", "--static"], flags)
        self.assertIn("+crt-static", exe["RUST"])

    def test_a_turkish_locale_keeps_cargo_names_in_ascii(self):
        """Both Cargo scripts map the triple with ASCII, not the caller locale."""
        listed = subprocess.run(["locale", "-a"], text=True, capture_output=True, check=True)
        if "tr_TR.utf8" not in listed.stdout.split():
            self.skipTest("tr_TR.utf8 locale is not installed on this host")
        rustc = self.bin / "rustc"
        rustc.write_text("#!/bin/sh\nprintf '%s\\n' 'rustc 1.0' 'host: x86_64-unknown-linux-gnu'\n")
        rustc.chmod(0o755)
        linker = "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER"
        flags = "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS"
        # The byte the Turkish locale leaves behind is i, not I.
        bad = "CARGO_TARGET_X86_64_UNKNOWN_L" + "i" + "NUX_GNU"
        got = self.eb(["dev", "--static=exec", "--replace"])
        self.assertEqual(got.returncode, 0, got.stderr)
        dump = self.root / "tr-env.od"
        script = self.root / "tr.sh"
        script.write_text(
            "set -eu\n"
            "module() { return 0; }\n"
            + got.stdout
            + f"printf 'LINKER=%s\\n' \"${{{linker}-unset}}\"\n"
            + f"printf 'RUST=%s\\n' \"${{{flags}-unset}}\"\n"
            + "printf 'SAVED<<\\n%s\\nSAVED>>\\n' \"$EB_LOCAL_DEV_SAVED\"\n"
            + f"/usr/bin/env -0 | /usr/bin/od -An -v -tx1 > {shlex.quote(str(dump))}\n",
            encoding="utf-8",
        )
        env = dict(self.env, LC_ALL="tr_TR.UTF-8", LANG="tr_TR.UTF-8")
        ran = subprocess.run(["bash", str(script)], env=env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        gcc = str(self.bin / "gcc")
        self.assertIn(f"LINKER={gcc}\n", ran.stdout)
        self.assertIn("RUST=-C target-feature=+crt-static\n", ran.stdout)
        saved = ran.stdout.split("SAVED<<\n", 1)[1].split("\nSAVED>>\n", 1)[0]
        self.assertIn(f"\n{linker}:u\n", saved)
        self.assertIn(f"\n{flags}:u\n", saved)
        self.assertNotIn(bad, saved)
        names = [name for name in env_map(dump.read_text()) if name.startswith(b"CARGO_TARGET_")]
        self.assertIn(linker.encode(), names)
        self.assertIn(flags.encode(), names)
        for name in names:
            self.assertNotIn(b"\x69", name)
        self.assertNotIn(bad.encode() + b"_LINKER", names)
        self.assertNotIn(bad.encode() + b"_RUSTFLAGS", names)

    def test_musl_maps_uname_to_a_zig_arch(self):
        zig = self.bin / "zig"
        zig.write_text("#!/bin/sh\nexit 0\n")
        zig.chmod(0o755)
        uname = self.bin / "uname"
        for machine, arch in (
            ("ppc64le", "powerpc64le"),
            ("i686", "x86"),
            ("i586", "x86"),
            ("i386", "x86"),
            ("armv6l", "arm"),
            ("armv7l", "arm"),
            ("armv8l", "arm"),
            ("x86_64", "x86_64"),
        ):
            uname.write_text(f"#!/bin/sh\nprintf '%s\\n' {machine}\n")
            uname.chmod(0o755)
            _, found = self.apply(["dev", "--static=musl"])
            self.assertIn(f"{arch}-linux-musl", found["CC"])
            self.assertNotIn(f"{machine}-linux-musl", found["CC"]) if machine != arch else self.assertIn(f"{arch}-linux-musl", found["CC"])

    def test_leave_restores_ld_run_path_whether_set_or_unset(self):
        zig = self.bin / "zig"
        zig.write_text("#!/bin/sh\nexit 0\n")
        zig.chmod(0o755)
        eb = shlex.quote(binary.ZIG)
        cases = (
            ("exec", "export LD_RUN_PATH=/keep/run", "RUN=/keep/run"),
            ("exec", "unset LD_RUN_PATH", "RUN=unset"),
            ("pie", "export LD_RUN_PATH=/keep/run", "RUN=/keep/run"),
            ("pie", "unset LD_RUN_PATH", "RUN=unset"),
            ("musl", "export LD_RUN_PATH=/keep/run", "RUN=/keep/run"),
            ("musl", "unset LD_RUN_PATH", "RUN=unset"),
            ("", "export LD_RUN_PATH=/keep/run", "RUN=/keep/run"),
            ("", "unset LD_RUN_PATH", "RUN=unset"),
        )
        for mode, setup, expect in cases:
            flag = f" --static={mode}" if mode else ""
            with self.subTest(mode=mode or "dynamic", setup=setup):
                script = self.root / "runpath.sh"
                script.write_text(textwrap.dedent(f"""\
                    set -eu
                    module() {{ return 0; }}
                    {setup}
                    dev=$({eb} dev{flag} --replace) || exit 1
                    eval "$dev"
                    left=$({eb} leave) || exit 1
                    eval "$left"
                    printf 'RUN=%s\\n' "${{LD_RUN_PATH-unset}}"
                    """))
                ran = subprocess.run(["bash", str(script)], env=self.env, cwd=self.root,
                                     text=True, capture_output=True)
                self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
                self.assertIn(expect, ran.stdout)

    def _link_zig(self):
        zig = shutil.which("zig")
        if zig and not (self.bin / "zig").exists():
            (self.bin / "zig").symlink_to(zig)

    def test_promoted_record_restores_static_names_after_leave(self):
        """A v1, v2 or v3 record, static or plain, restores the shell exactly."""
        self._link_zig()
        names = {
            "v1": (
                "PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS",
                "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT",
            ),
            "v2": (
                "PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS",
                "CMAKE_ARGS", "EB_LOCAL_MESON_INSTALL_RPATH",
                "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT",
            ),
            "v3": (
                "PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS",
                "CMAKE_ARGS", "EB_LOCAL_MESON_INSTALL_RPATH",
                "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT",
                "JULIA_DEPOT_PATH", "R_LIBS_USER", "PYTHONUSERBASE",
                "GOPATH", "GOMODCACHE", "EB_LOCAL_DEV_GO_PREFIX",
            ),
        }
        held = (
            "CMAKE_ARGS=-DKEEP=1",
            "EB_LOCAL_MESON_INSTALL_RPATH=/keep/meson",
            "JULIA_DEPOT_PATH=/keep/julia",
            "R_LIBS_USER=/keep/r",
            "PYTHONUSERBASE=/keep/python",
            "GOPATH=/keep/go",
            "GOMODCACHE=/keep/gomod",
            "EB_LOCAL_DEV_GO_PREFIX=/keep/goprefix",
            "RUSTFLAGS=-Ckeep",
            "RUSTC_WRAPPER=/keep/wrap",
            "EASYBUILD_PREFIX=/keep/prefix",
            "EESSI_USER_INSTALL=/keep/install",
            "LDFLAGS=-L/keep",
            "LD_RUN_PATH=/keep/run",
            "CC=/usr/bin/gcc",
            "EB_LOCAL_DEV_PREFIX=/keep/dev",
        )
        eb = shlex.quote(binary.ZIG)
        for version, fields in names.items():
            field_list = " ".join(fields)
            for mode in ("", "exec", "pie", "musl"):
                flag = f" --static={mode}" if mode else ""
                for preset in ("set", "unset"):
                    with self.subTest(version=version, mode=mode or "dynamic", preset=preset):
                        setup = "\n".join(f"export {item}" for item in held) if preset == "set" else "\n".join(
                            f"unset {item.split('=', 1)[0]}" for item in held
                        )
                        script = self.root / f"promote-{version}-{mode or 'dyn'}-{preset}.sh"
                        before = self.root / f"before-{version}-{mode or 'dyn'}-{preset}"
                        after = self.root / f"after-{version}-{mode or 'dyn'}-{preset}"
                        script.write_text(textwrap.dedent(f"""\
                            set -eu
                            module() {{ return 0; }}
                            unset EB_LOCAL_DEV_STATIC EB_LOCAL_DEV_SAVED
                            {setup}
                            dump() {{
                                env | awk -F= '$1 !~ /^(SHLVL|PWD|OLDPWD|_|PPID|BASH_.*|SHELLOPTS|BASHOPTS|BASHPID|EPOCHREALTIME)$/' | LC_ALL=C sort
                            }}
                            dump > {shlex.quote(str(before))}
                            record=$(printf 'eb-local-dev-{version}\\nprior:')
                            for name in {field_list}; do
                                if [ -n "${{!name+x}}" ]; then
                                    encoded=$(printf '%s' "${{!name}}" | od -v -An -tx1 | tr -d ' \\n')
                                    record=$(printf '%s\\n%s:s%s' "$record" "$name" "$encoded")
                                else
                                    record=$(printf '%s\\n%s:u' "$record" "$name")
                                fi
                            done
                            record=$(printf '%s\\nactive:' "$record")
                            export EB_LOCAL_DEV_SAVED="$record"
                            dev=$({eb} dev{flag} --replace) || exit 1
                            eval "$dev"
                            left=$({eb} leave) || exit 1
                            eval "$left"
                            dump > {shlex.quote(str(after))}
                            printf 'STATIC=%s\\n' "${{EB_LOCAL_DEV_STATIC-unset}}"
                            """))
                        ran = subprocess.run(
                            ["bash", str(script)], env=self.env, cwd=self.root,
                            text=True, capture_output=True,
                        )
                        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
                        self.assertIn("STATIC=unset", ran.stdout)
                        self.assertEqual(before.read_text(), after.read_text(), ran.stdout + ran.stderr)

    def test_failed_static_replace_keeps_the_calling_shell(self):
        """A failed family, gcc or libc probe leaves the calling shell unchanged.

        The module stub records loads and unloads and exports a sentinel and
        LIBRARY_PATH without undoing them. Cache and shim failures still
        return before the prelude. A v4 record comes from dev --replace, and
        its live install, cmake and prefix differ from that record so a later
        leave can still read it. A repeated 64-byte value, bytes above 127,
        a newline, a quote and `$(...)` come back unchanged. mawk and gawk
        each decode the snapshot when that awk is installed.
        """
        self._link_zig()
        ok = self.root / "ok-cache"
        ok.mkdir()
        bare = self.root / "bare-bin"
        bare.mkdir()
        (bare / "gcc").write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = -print-file-name=libc.a ]; then printf '%s\\n' libc.a; exit 0; fi\n"
            "exit 0\n"
        )
        (bare / "gcc").chmod(0o755)
        empty = self.root / "empty-bin"
        empty.mkdir()
        eb = shlex.quote(binary.ZIG)
        orig = shlex.quote(self.env["PATH"])
        tracked = (
            "PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS", "CMAKE_ARGS",
            "EB_LOCAL_MESON_INSTALL_RPATH", "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT",
            "JULIA_DEPOT_PATH", "R_LIBS_USER", "PYTHONUSERBASE", "GOPATH", "GOMODCACHE",
            "EB_LOCAL_DEV_GO_PREFIX", "CC", "CXX", "FC", "F77", "F90", "CFLAGS",
            "CXXFLAGS", "FFLAGS", "FCFLAGS", "LDFLAGS", "LD_RUN_PATH", "PKG_CONFIG",
            "EB_LOCAL_DEV_STATIC", "EB_LOCAL_DEV_ZIG", "LINKER", "EESSI_CVMFS_INSTALL",
            "EESSI_SITE_INSTALL", "EESSI_USER_INSTALL", "EESSI_PROJECT_INSTALL",
            "EESSI_SITE_SOFTWARE_PREFIX", "EESSI_SOFTWARE_SUBDIR_OVERRIDE",
            "EESSI_ACCELERATOR_TARGET_OVERRIDE", "EESSI_OVERRIDE_GPU_CHECK",
            "EASYBUILD_INSTALLPATH", "EASYBUILD_INSTALLPATH_SOFTWARE",
            "EASYBUILD_INSTALLPATH_MODULES", "EASYBUILD_PREFIX", "SSL_CERT_FILE",
            "CARGO_HTTP_CAINFO", "RUSTC_WRAPPER", "CARGO_BUILD_RUSTC_WRAPPER",
            "RUSTC_WORKSPACE_WRAPPER", "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS",
            "CMAKE_C_COMPILER_LAUNCHER", "CMAKE_CXX_COMPILER_LAUNCHER",
            "CMAKE_Fortran_COMPILER_LAUNCHER",
        )
        v3_names = tracked[:14]
        v1_names = (
            "PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS",
            "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT",
        )

        def tracked_value(name):
            if name == "CMAKE_ARGS":
                return "-DLIVE=1"
            if name == "EESSI_USER_INSTALL":
                return "/live/install"
            if name == "EASYBUILD_PREFIX":
                return "/live/prefix"
            if name == "PATH":
                return "/keep/path"
            # A real loader path would stop later commands from starting.
            if name in ("LD_PRELOAD", "LD_AUDIT"):
                return ""
            # The generator rejects any other value, and the mode under test
            # is the flag. off is a real calling-shell value the failure must
            # put back.
            if name == "EB_LOCAL_DEV_STATIC":
                return "off"
            return f"/keep/{name}"

        def record(version, names, values, prior, active):
            lines = [f"eb-local-dev-{version}", f"prior:{prior}"]
            for name in names:
                if name in values and values[name] is not None:
                    lines.append(name + ":s" + values[name].encode().hex())
                else:
                    lines.append(f"{name}:u")
            lines.append(f"active:{active}")
            return "\n".join(lines)

        stub = """
            module() {
                case ${1-} in
                    load)
                        shift
                        for _m in "$@"; do
                            case ":${LOADEDMODULES-}:" in
                                *":${_m}:"*) ;;
                                *)
                                    export LIBRARY_PATH="/from/${_m}"
                                    export EB_LOCAL_MOD_SENTINEL=loaded
                                    if [ -n "${LOADEDMODULES-}" ]; then
                                        LOADEDMODULES="${LOADEDMODULES}:${_m}"
                                    else
                                        LOADEDMODULES="${_m}"
                                    fi
                                    export LOADEDMODULES
                                    printf 'load %s\\n' "$_m" >> "$EB_LOCAL_MOD_LOG"
                                    ;;
                            esac
                        done
                        ;;
                    unload)
                        shift
                        for _m in "$@"; do
                            _old=${LOADEDMODULES-}
                            _new=
                            _rest=$_old
                            while [ -n "$_rest" ]; do
                                case $_rest in
                                    *:*) _one=${_rest%%:*}; _rest=${_rest#*:} ;;
                                    *) _one=$_rest; _rest= ;;
                                esac
                                if [ "$_one" != "$_m" ]; then
                                    _new=${_new:+$_new:}$_one
                                fi
                            done
                            LOADEDMODULES=$_new
                            export LOADEDMODULES
                            printf 'unload %s\\n' "$_m" >> "$EB_LOCAL_MOD_LOG"
                        done
                        ;;
                    *) return 0 ;;
                esac
                return 0
            }
        """
        made = []
        cases = []
        for mode in ("exec", "pie", "musl"):
            early = ("relative", "mode-555")
            probes = ("family",) if mode == "musl" else ("family", "libc", "nogcc")
            for kind in early:
                for replace in (False, True):
                    for preset in ("set", "unset"):
                        cases.append((mode, kind, replace, preset, "none"))
            for kind in probes:
                for replace in (False, True):
                    for preset in ("set", "unset"):
                        for origin in ("none", "v4", "v3", "v1"):
                            # --replace is what publishes and rereads a record.
                            # A first dev --static has no record to keep.
                            if origin != "none" and not replace:
                                continue
                            cases.append((mode, kind, replace, preset, origin))
        awks = []
        for name in ("mawk", "gawk"):
            found = shutil.which(name)
            if found is None:
                continue
            folder = self.root / f"awk-{name}"
            folder.mkdir()
            (folder / "awk").symlink_to(found)
            awks.append((name, folder))
        if not awks:
            awks.append(("awk", None))
        byte_setup = "\n".join((
            f"export EB_LOCAL_BYTE_RUN={bash_ansi(BYTE_RUN)}",
            f"export EB_LOCAL_BYTE_HIGH={bash_ansi(BYTE_HIGH)}",
            f"export EB_LOCAL_BYTE_MARK={bash_ansi(BYTE_MARK)}",
        ))
        try:
            for awk_name, awk_dir in awks:
              for mode, kind, replace, preset, origin in cases:
                with self.subTest(awk=awk_name, mode=mode, kind=kind, replace=replace, preset=preset, origin=origin):
                    tag = f"{awk_name}-{mode}-{kind}-{preset}-{int(replace)}-{origin}"
                    gen_path = shlex.quote(
                        f"{awk_dir}:{self.env['PATH']}" if awk_dir is not None else self.env["PATH"]
                    )
                    if kind == "mode-555":
                        cache_dir = self.root / f"ro-{tag}"
                        cache_dir.mkdir()
                        cache_dir.chmod(0o555)
                        made.append(cache_dir)
                        cache = str(cache_dir)
                    elif kind == "relative":
                        cache = "relative-cache"
                    else:
                        cache = str(ok)
                    probe = ""
                    if kind == "libc":
                        probe = f"export PATH={shlex.quote(str(bare))}"
                    elif kind == "nogcc":
                        probe = f"export PATH={shlex.quote(str(empty))}"
                    family = "export EBROOTNVHPC=/opt/nvhpc" if kind == "family" else "unset EBROOTNVHPC"
                    if preset == "set":
                        setup = "\n".join(
                            f"export {name}={shlex.quote(tracked_value(name))}" for name in tracked
                        )
                        setup += "\nexport LIBRARY_PATH=/keep/lib\nexport EB_LOCAL_MOD_SENTINEL=prior\n"
                        setup += "\n" + byte_setup + "\n"
                    else:
                        setup = "\n".join(
                            f"unset {name}" for name in tracked if name != "PATH"
                        )
                        setup += "\nunset LIBRARY_PATH EB_LOCAL_MOD_SENTINEL\n"
                        setup += byte_setup + "\n"
                    modules = "export LOADEDMODULES=keep/1.0:EESSI-extend/2026.06-easybuild"
                    if origin == "v3":
                        saved = record(
                            "v3", v3_names, {"CMAKE_ARGS": "-DRECORD=1"},
                            "keep/1.0", "buildenv/default-foss-2026.1",
                        )
                        saved_setup = f"export EB_LOCAL_DEV_SAVED={shlex.quote(saved)}\n"
                    elif origin == "v1":
                        saved = record("v1", v1_names, {"PATH": "/record/path"}, "", "Old/1")
                        saved_setup = f"export EB_LOCAL_DEV_SAVED={shlex.quote(saved)}\n"
                    elif origin == "v4":
                        # dev --replace just published the record. Leave it set.
                        saved_setup = ""
                    else:
                        saved_setup = "unset EB_LOCAL_DEV_SAVED\n"
                    enter = ""
                    if origin == "v4":
                        enter = textwrap.dedent(f"""\
                            export CMAKE_ARGS=-DOLD=1
                            export EESSI_USER_INSTALL=/old/install
                            export EASYBUILD_PREFIX=/old/prefix
                            export LOADEDMODULES=keep/1.0
                            unset EB_LOCAL_DEV_SAVED
                            dev0=$(PATH={orig} {eb} dev --replace) || exit 1
                            eval "$dev0"
                            test "${{EB_LOCAL_DEV_SAVED#eb-local-dev-v4}}" != "$EB_LOCAL_DEV_SAVED"
                            : > "$EB_LOCAL_MOD_LOG"
                        """)
                    repl = " --replace" if replace else ""
                    before = self.root / f"fail-before-{tag}"
                    after = self.root / f"fail-after-{tag}"
                    saved_before = self.root / f"fail-saved-before-{tag}"
                    saved_after = self.root / f"fail-saved-after-{tag}"
                    left = self.root / f"fail-left-{tag}"
                    log = self.root / f"fail-mod-{tag}.log"
                    script = self.root / f"fail-{tag}.sh"
                    body = textwrap.dedent(f"""\
                        set -eu
                        export EB_LOCAL_MOD_LOG={shlex.quote(str(log))}
                        : > "$EB_LOCAL_MOD_LOG"
                        {textwrap.dedent(stub)}
                        {enter}
                        {saved_setup}
                        dev=$(PATH={gen_path} {eb} dev --static={mode}{repl}) || exit 1
                        {setup}
                        {modules}
                        {family}
                        {probe}
                        dump() {{
                            /usr/bin/env -0 | /usr/bin/od -An -v -tx1
                        }}
                        dump > {shlex.quote(str(before))}
                        if [ -n "${{EB_LOCAL_DEV_SAVED+x}}" ]; then
                            printf '%s' "$EB_LOCAL_DEV_SAVED" > {shlex.quote(str(saved_before))}
                        else
                            printf unset > {shlex.quote(str(saved_before))}
                        fi
                        : > "$EB_LOCAL_MOD_LOG"
                        set +e
                        eval "$dev"
                        code=$?
                        set -e
                        printf 'EVAL %s\\n' "$code"
                        dump > {shlex.quote(str(after))}
                        if [ -n "${{EB_LOCAL_DEV_SAVED+x}}" ]; then
                            printf '%s' "$EB_LOCAL_DEV_SAVED" > {shlex.quote(str(saved_after))}
                        else
                            printf unset > {shlex.quote(str(saved_after))}
                        fi
                        """)
                    if origin == "none":
                        body += textwrap.dedent(f"""\
                            module() {{ return 0; }}
                            saved_cache=$XDG_CACHE_HOME
                            export XDG_CACHE_HOME={shlex.quote(str(ok))}
                            if [ -d "$saved_cache" ]; then /bin/chmod 755 "$saved_cache" || true; fi
                            dev2=$({eb} dev --replace) || exit 1
                            PATH={shlex.quote(support.host_tools(self.root))}:"$PATH" eval "$dev2"
                            left=$({eb} leave) || exit 1
                            eval "$left"
                            export XDG_CACHE_HOME=$saved_cache
                            dump > {shlex.quote(str(left))}
                            """)
                    else:
                        body += textwrap.dedent(f"""\
                            left=$(PATH={orig} {eb} leave) || exit 1
                            eval "$left"
                            printf 'LEFT_CMAKE=%s\\n' "${{CMAKE_ARGS-unset}}"
                            printf 'LEFT_INST=%s\\n' "${{EESSI_USER_INSTALL-unset}}"
                            printf 'LEFT_PREFIX=%s\\n' "${{EASYBUILD_PREFIX-unset}}"
                            printf 'LEFT_PATH=%s\\n' "${{PATH-unset}}"
                            if [ -n "${{EB_LOCAL_DEV_SAVED+x}}" ]; then
                                printf 'LEFT_SAVED=set\\n'
                            else
                                printf 'LEFT_SAVED=unset\\n'
                            fi
                            """)
                    script.write_text(body)
                    env = dict(
                        self.env, XDG_CACHE_HOME=cache, EB_LOCAL_MOD_LOG=str(log),
                        LC_ALL="en_US.UTF-8",
                    )
                    ran = subprocess.run(
                        ["bash", str(script)], env=env, cwd=self.root,
                        text=True, capture_output=True,
                    )
                    self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
                    self.assertIn("EVAL 2", ran.stdout)
                    before_env = env_map(before.read_text())
                    self.assertEqual(before_env[b"EB_LOCAL_BYTE_RUN"], BYTE_RUN)
                    self.assertEqual(before_env[b"EB_LOCAL_BYTE_HIGH"], BYTE_HIGH)
                    self.assertEqual(before_env[b"EB_LOCAL_BYTE_MARK"], BYTE_MARK)
                    self.assertEqual(before_env, env_map(after.read_text()), ran.stdout + ran.stderr)
                    self.assertEqual(saved_before.read_text(), saved_after.read_text())
                    mod_log = log.read_text()
                    if kind in ("relative", "mode-555"):
                        self.assertEqual(mod_log, "")
                    else:
                        self.assertIn("unload EESSI/2026.06\n", mod_log)
                        self.assertIn("load EESSI-extend/2026.06-easybuild\n", mod_log)
                        self.assertGreater(
                            mod_log.rindex("load EESSI-extend/2026.06-easybuild\n"),
                            mod_log.rindex("unload EESSI/2026.06\n"),
                        )
                    if origin == "none":
                        self.assertEqual(before_env, env_map(left.read_text()), ran.stdout + ran.stderr)
                        self.assertEqual(saved_before.read_text(), "unset")
                    elif origin == "v4":
                        self.assertIn("LEFT_CMAKE=-DOLD=1\n", ran.stdout)
                        self.assertIn("LEFT_INST=/old/install\n", ran.stdout)
                        self.assertIn("LEFT_PREFIX=/old/prefix\n", ran.stdout)
                        self.assertIn("LEFT_SAVED=unset\n", ran.stdout)
                    elif origin == "v3":
                        self.assertIn("LEFT_CMAKE=-DRECORD=1\n", ran.stdout)
                        self.assertIn("LEFT_SAVED=unset\n", ran.stdout)
                    else:
                        self.assertIn("LEFT_PATH=/record/path\n", ran.stdout)
                        self.assertIn("LEFT_SAVED=unset\n", ran.stdout)
        finally:
            for path in made:
                path.chmod(0o755)


    def test_static_edits_follow_the_probes(self):
        """Cache and shims precede the prelude; rpath and the prefix follow the probes."""
        self._link_zig()
        got = self.eb(["dev", "--static"])
        self.assertEqual(got.returncode, 0, got.stderr)
        self._assert_static_order(got.stdout)
        lock = self.root / "eb-local.lock"
        lock.write_text(
            '{"schema_version":1,"kind":"dev-lock","stack":"EESSI/2026.06",'
            '"eessi_version":"","cpu_target":"x86_64/amd/zen2",'
            '"accelerator_target":"","modules":["EESSI/2026.06","buildenv/default-foss-2026.1"]}\n'
        )
        locked = self.eb(["dev", "--locked", "--static"])
        self.assertEqual(locked.returncode, 0, locked.stderr)
        self._assert_static_order(locked.stdout)
        plain = self.eb(["dev"])
        self.assertEqual(plain.returncode, 0, plain.stderr)
        self.assertNotIn("__static-shims", plain.stdout)
        self.assertLess(
            plain.stdout.index("-DCMAKE_SKIP_RPATH=ON"),
            plain.stdout.index("export EB_LOCAL_DEV_PREFIX="),
        )

    def _assert_static_order(self, text):
        cache = text.index("needs an absolute HOME or XDG_CACHE_HOME")
        shims = text.index("__static-shims")
        prelude = text.index("module load ")
        checks = text.index("_eb_local_static_checks")
        skip = text.index("-DCMAKE_SKIP_RPATH=ON")
        prefix = text.index("export EB_LOCAL_DEV_PREFIX=")
        static = text.index("export EB_LOCAL_DEV_STATIC=")
        self.assertLess(cache, shims)
        self.assertLess(shims, prelude)
        self.assertLess(prelude, checks)
        self.assertLess(checks, skip)
        self.assertLess(skip, prefix)
        self.assertLess(prefix, static)
        self.assertLess(prefix, text.rindex("EB_LOCAL_MESON_INSTALL_RPATH=\n"))

    def test_shim_fault_names_what_was_found(self):
        cache = self.root / "shim-cache"
        static = cache / "eb-local" / "static-exec"
        static.parent.mkdir(parents=True)
        static.write_text("not a directory")
        got = self.eb(["__static-shims"], XDG_CACHE_HOME=str(cache), EB_LOCAL_DEV_STATIC="exec")
        self.assertNotEqual(got.returncode, 0)
        self.assertIn("found a regular file", got.stderr)
        self.assertNotIn("symlink or a directory", got.stderr)
        static.unlink()
        static.symlink_to("missing-target")
        got = self.eb(["__static-shims"], XDG_CACHE_HOME=str(cache), EB_LOCAL_DEV_STATIC="exec")
        self.assertNotEqual(got.returncode, 0)
        self.assertIn("found a symlink", got.stderr)
        self.assertNotIn("symlink or a directory", got.stderr)
        static.unlink()
        static.mkdir()
        (static / "ld").mkdir()
        got = self.eb(["__static-shims"], XDG_CACHE_HOME=str(cache), EB_LOCAL_DEV_STATIC="exec")
        self.assertNotEqual(got.returncode, 0)
        self.assertIn("found a directory", got.stderr)
        self.assertNotIn("symlink or a directory", got.stderr)

    def test_fchmodat_failure_is_an_io_error(self):
        # Probe `unshare -r -m` and skip with the reason when that probe fails.
        unshare = shutil.which("unshare")
        if not unshare:
            self.skipTest("unshare unavailable")
        try:
            probe = subprocess.run(
                [unshare, "-r", "-m", "true"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=10,
            )
        except subprocess.TimeoutExpired:
            self.skipTest("user-namespace bind mounts unavailable")
        if probe.returncode != 0:
            detail = (probe.stderr or probe.stdout).strip()
            self.skipTest(detail or "user-namespace bind mounts unavailable")
        cache = self.root / "rofs-cache"
        target = cache / "eb-local" / "static-exec"
        target.mkdir(parents=True)
        script = "mount --bind -o ro " + shlex.quote(str(target)) + " " + shlex.quote(str(target)) + " || exit 99\n"
        script += shlex.quote(binary.ZIG) + " __static-shims\n"
        env = dict(self.env, XDG_CACHE_HOME=str(cache), EB_LOCAL_DEV_STATIC="exec")
        ran = subprocess.run(
            ["unshare", "-r", "-m", "bash", "-c", script],
            env=env, cwd=self.root, text=True, capture_output=True,
        )
        self.assertEqual(ran.returncode, 2, ran.stdout + ran.stderr)
        self.assertIn("cannot write the static shims ([Errno 30] Read-only file system)", ran.stderr)
        self.assertNotIn("symlink", ran.stderr)

    def test_musl_cpu_is_one_uname_can_run(self):
        real = ZIG or shutil.which("zig")
        self.assertIsNotNone(real, "zig is required to check the object")
        (self.bin / "zig").symlink_to(real)
        uname = self.bin / "uname"
        src = self.root / "cpu.c"
        src.write_text("int pick(int a, int b) { return a < b ? a : b; }\n"
                       "float addf(float a, float b) { return a + b; }\n")
        rows = (
            ("armv6l", "arm", "arm1176jzf_s"),
            ("armv7l", "arm", "cortex_a9-neon-d32+vfp3d16"),
            ("i386", "x86", "i586"),
            ("i586", "x86", "i586"),
            ("i686", "x86", "i686"),
            ("armv8l", "arm", ""),
            ("x86_64", "x86_64", ""),
            ("aarch64", "aarch64", ""),
            ("ppc64le", "powerpc64le", ""),
        )
        for machine, arch, mcpu in rows:
            with self.subTest(machine=machine):
                uname.write_text(f"#!/bin/sh\nprintf '%s\\n' {machine}\n")
                uname.chmod(0o755)
                _, found = self.apply(["dev", "--static=musl"])
                self.assertIn(f"-target {arch}-linux-musl", found["CC"])
                if machine in ("armv6l", "armv7l", "i386", "i586", "i686"):
                    obj = self.root / f"{machine}.o"
                    cmd = found["CC"].split() + ["-c", "-O1", str(src), "-o", str(obj)]
                    built = subprocess.run(cmd, text=True, capture_output=True)
                    self.assertEqual(built.returncode, 0, built.stderr)
                    # `readelf -A` runs only for arm objects. `objdump -d` runs
                    # only for i386, i586 and i686. A tool that cannot read the
                    # object names that error, and the CPU checks stop.
                    if arch == "arm":
                        text, reason = host_tool_text(["readelf", "-A", str(obj)])
                        if text is False:
                            self.fail(reason)
                        elif reason:
                            print(f"{machine}: {reason}", flush=True)
                        else:
                            self.assertNotIn("NEON", text)
                            self.assertNotIn("Advanced_SIMD", text)
                            if machine == "armv6l":
                                self.assertIn("Tag_CPU_arch: v6", text)
                                self.assertIn("Tag_FP_arch: VFPv2", text)
                            else:
                                self.assertIn("Tag_FP_arch: VFPv3-D16", text)
                    else:
                        text, reason = host_tool_text(["objdump", "-d", str(obj)])
                        if text is False:
                            self.fail(reason)
                        elif reason:
                            print(f"{machine}: {reason}", flush=True)
                        else:
                            self.assertNotIn("movss", text)
                            if machine != "i686":
                                self.assertNotIn("cmov", text)
                if mcpu:
                    self.assertIn(f"-mcpu={mcpu}", found["CC"])
                else:
                    self.assertNotIn("-mcpu=", found["CC"])

    def test_cargo_names_are_unset_without_eval(self):
        linker = "CARGO_TARGET_EXTRA_LINKER"
        flags = "CARGO_TARGET_EXTRA_RUSTFLAGS"
        other = "CARGO_TARGET_EXTRA_CC"
        lower = "CARGO_TARGET_lower_LINKER"
        trailer = (
            f"printf 'L=%s\\n' \"${{{linker}-unset}}\"\n"
            f"printf 'F=%s\\n' \"${{{flags}-unset}}\"\n"
            f"printf 'O=%s\\n' \"${{{other}-unset}}\"\n"
            f"printf 'W=%s\\n' \"${{{lower}-unset}}\"\n"
        )
        got, found = self.apply(
            ["dev"],
            trailer,
            **{linker: "/old/link", flags: "-C link-arg=x", other: "stay", lower: "stay"},
        )
        self.assertNotIn('print "unset "', got.stdout)
        self.assertNotIn('eval "$(env', got.stdout)
        self.assertEqual(found["L"], "unset")
        self.assertEqual(found["F"], "unset")
        self.assertEqual(found["O"], "stay")
        self.assertEqual(found["W"], "stay")

    def test_replace_then_leave_restores_the_calling_environment(self):
        zig = self.bin / "zig"
        zig.write_text("#!/bin/sh\nexit 0\n")
        zig.chmod(0o755)
        rustc = self.bin / "rustc"
        rustc.write_text("#!/bin/sh\nprintf '%s\\n' 'rustc 1.0' 'host: x86_64-unknown-linux-gnu'\n")
        rustc.chmod(0o755)
        for mode in ("exec", "pie", "musl"):
            with self.subTest(mode=mode):
                script = self.root / f"restore-{mode}.sh"
                eb = shlex.quote(binary.ZIG)
                script.write_text(textwrap.dedent(f"""\
                    set -eu
                    module() {{ return 0; }}
                    dump() {{
                        env | awk -F= 'BEGIN {{ n["SHLVL"]=1; n["PWD"]=1; n["OLDPWD"]=1; n["_"]=1 }}
                            !($1 in n) && $1 !~ /^BASH/ {{ print }}' | sort
                    }}
                    dump > "$EB_LOCAL_GCC_LOG.before"
                    dev=$({eb} dev --static={mode} --replace) || exit 1
                    eval "$dev"
                    left=$({eb} leave) || exit 1
                    eval "$left"
                    dump > "$EB_LOCAL_GCC_LOG.after"
                    cmp "$EB_LOCAL_GCC_LOG.before" "$EB_LOCAL_GCC_LOG.after"
                    eval "$({eb} dev)"
                    test -z "${{EB_LOCAL_DEV_STATIC+x}}"
                    """))
                ran = subprocess.run(["bash", str(script)], env=self.env, cwd=self.root,
                                     text=True, capture_output=True)
                self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)


    def test_each_shim_is_a_posix_script_that_execve_can_run(self):
        for name in ("cc", "c++"):
            (self.bin / name).write_bytes((self.bin / "gcc").read_bytes())
            (self.bin / name).chmod(0o755)
        _, found = self.apply(["dev", "--static"])
        shim = Path(found["WHICH"])
        for name in ("gcc", "g++", "cc", "c++", "gfortran", "ld"):
            path = shim.parent / name
            lines = path.read_text().splitlines()
            self.assertEqual(lines[0], "#!/bin/sh", name)
            self.assertIn(f"__static-link {name}", lines[1])
            pid = os.fork()
            if pid == 0:
                try:
                    os.execve(str(path), [name, "-c", "t.c"], self.env)
                except OSError as err:
                    os._exit(err.errno or 127)
            _, status = os.waitpid(pid, 0)
            self.assertNotEqual(os.waitstatus_to_exitcode(status), 8, name)

    def test_make_through_dash_drops_a_run_path(self):
        (self.root / "hello.c").write_text("int main(void){return 0;}\n")
        (self.root / "Makefile").write_text(
            "SHELL=/bin/sh\nall:\n\tgcc hello.c -Wl,-rpath,/tmp/LEAK -o hello\n")
        self.apply(["dev", "--static"], 'make -C "$PWD"\n')
        linked = self.log.read_text().splitlines()
        self.assertIn("hello.c", linked)
        self.assertRunPathAbsent(linked, "/tmp/LEAK")

    def test_nested_response_files_and_linker_lists_are_filtered(self):
        inner = self.root / "inner.rsp"
        outer = self.root / "outer.rsp"
        inner.write_text("-Wl,-rpath,/tmp/LEAK\n")
        outer.write_text(f"@{inner}\nhello.o\n")
        wl = self.root / "ld.rsp"
        wl.write_text("-rpath\n/tmp/LEAK2\n-z\nnow\n")
        quoted = self.root / "q.rsp"
        quoted.write_bytes(b"'has space.o' it\\'s.o \"foo\\bar.o\" 'keep\\slash.o'\n")
        empty = self.root / "empty.rsp"
        empty.write_bytes(b"")
        self.apply(["dev", "--static"], textwrap.dedent(f"""\
            gcc @{outer}
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.nest"
            gcc hello.c -Wl,@{wl} -o hello
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.wl"
            gcc @{quoted}
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.quote"
            gcc hello.c @{empty} -o hello
            """))
        nest = (self.root / "gcc-args.nest").read_text().splitlines()
        self.assertIn("hello.o", nest)
        self.assertRunPathAbsent(nest, "/tmp/LEAK")
        self.assertFalse(any(word.startswith("@") for word in nest))
        wl_args = (self.root / "gcc-args.wl").read_text().splitlines()
        self.assertRunPathAbsent(wl_args, "/tmp/LEAK2")
        self.assertTrue(any("now" in word for word in wl_args), wl_args)
        quote = (self.root / "gcc-args.quote").read_text().splitlines()
        self.assertIn("has space.o", quote)
        self.assertIn("it's.o", quote)
        self.assertIn("foo\\bar.o", quote)
        self.assertIn("keep\\slash.o", quote)
        final = self.log.read_text().splitlines()
        self.assertNotIn("", final)
        self.assertIn("hello.c", final)

    def test_xlinker_keeps_the_option_after_a_run_path(self):
        self.apply(["dev", "--static"], textwrap.dedent("""\
            gcc hello.c -Xlinker -rpath -Xlinker /tmp/LEAK -Xlinker --disable-new-dtags -Rpass -R/tmp/gone -o hello
            """))
        linked = self.log.read_text().splitlines()
        self.assertRunPathAbsent(linked, "/tmp/LEAK", "/tmp/gone")
        self.assertTrue(any("--disable-new-dtags" in word for word in linked), linked)
        self.assertIn("-Rpass", linked)

    def test_split_wl_forms_drop_the_operand(self):
        self.apply(["dev", "--static"], textwrap.dedent("""\
            gcc hello.c -Wl,-rpath -Wl,/tmp/LEAK -Wl,--rpath -Wl,/tmp/LONG \\
                -Wl,-R -Wl,/tmp/RDIR -Wl,-rpath -Xlinker /tmp/MIX \\
                -Wl,-rpath,/tmp/COMBINED -Xlinker -rpath -Xlinker /tmp/PURE \\
                -o hello
            """))
        linked = self.log.read_text().splitlines()
        self.assertIn("hello.c", linked)
        self.assertIn("-static", linked)
        self.assertIn("-o", linked)
        self.assertRunPathAbsent(
            linked, "/tmp/LEAK", "/tmp/LONG", "/tmp/RDIR", "/tmp/MIX", "/tmp/COMBINED", "/tmp/PURE")

    def test_a_bare_rpath_consumes_a_linker_operand(self):
        self.apply(["dev", "--static"], textwrap.dedent("""\
            ld -rpath -Wl,/tmp/BARE -rpath -Xlinker /tmp/XBARE hello.o
            """))
        linked = self.log.read_text().splitlines()
        self.assertIn("hello.o", linked)
        self.assertRunPathAbsent(linked, "/tmp/BARE", "/tmp/XBARE")
        self.assertNotIn("-static", linked)

    def test_response_lines_nul_and_a_continued_rpath_are_absent(self):
        lines = self.root / "lines.rsp"
        lines.write_bytes(b"-Wl,-rpath\n/tmp/LINELEAK\nhello.o\n")
        cont = self.root / "cont.rsp"
        cont.write_bytes(b"-rpa\\\nth\n/tmp/CONTLEAK\nkeep.o\n")
        nul = self.root / "nul.rsp"
        nul.write_bytes(b"-rpath\x00junk\n/tmp/NULLEAK\nsecret.o\n")
        self.apply(["dev", "--static"], textwrap.dedent(f"""\
            gcc @{lines}
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.lines"
            gcc @{cont}
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.cont"
            gcc @{nul}
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.nul"
            """))
        line_args = (self.root / "gcc-args.lines").read_text().splitlines()
        self.assertIn("hello.o", line_args)
        self.assertRunPathAbsent(line_args, "/tmp/LINELEAK")
        cont_args = (self.root / "gcc-args.cont").read_text().splitlines()
        self.assertIn("keep.o", cont_args)
        self.assertRunPathAbsent(cont_args, "/tmp/CONTLEAK")
        nul_text = (self.root / "gcc-args.nul").read_text()
        self.assertNotIn("/tmp/NULLEAK", nul_text)
        self.assertNotIn("secret.o", nul_text)
        self.assertNotIn("junk", nul_text)

    def test_a_long_line_drops_a_continued_rpath_before_it_is_repacked(self):
        blob = "x" * 40000
        rsp = self.root / "long.rsp"
        rsp.write_bytes(b"-rpa\\\nth\n/tmp/PACKLEAK\n" + blob.encode() + b"\nhello.o\n")
        self.apply(["dev", "--static"], f"gcc @{rsp}\n")
        logged = self.log.read_text()
        self.assertNotIn("/tmp/PACKLEAK", logged)
        self.assertNotIn("-rpath", logged)
        for line in logged.splitlines():
            if line.startswith("@"):
                body = Path(line[1:]).read_text(errors="surrogateescape")
                self.assertNotIn("/tmp/PACKLEAK", body)
                self.assertNotIn("-rpath", body)
                self.assertIn("hello.o", body)

    def test_gfortran_link_drops_the_run_path_and_passes_static(self):
        _, found = self.apply(["dev", "--static"], textwrap.dedent("""\
            gfortran hello.f -Wl,-rpath -Wl,/tmp/FLEAK -o hello
            printf 'GFORTRAN=%s\\n' "$(command -v gfortran)"
            """))
        self.assertTrue(found["GFORTRAN"].endswith("/static-exec/gfortran"))
        linked = self.log.read_text().splitlines()
        self.assertIn("hello.f", linked)
        self.assertIn("-static", linked)
        self.assertRunPathAbsent(linked, "/tmp/FLEAK")
        shim = Path(found["GFORTRAN"])
        self.assertIn("__static-link gfortran", shim.read_text())
        parent = shim.parent
        self.assertFalse((parent / "f77").exists())
        self.assertFalse((parent / "f95").exists())

    def test_gcc_keeps_clang_remarks_and_ld_drops_every_R(self):
        self.apply(["dev", "--static"], textwrap.dedent("""\
            gcc hello.c -Rpass -Rpass=inline -Rpass-missed -Rpass-missed=x \\
                -Rpass-analysis -Rpass-analysis=y -Rfile -Rfiles/lib -Rpass/lib \\
                -Wl,-Rfiles/lib -o hello
            cp "$EB_LOCAL_GCC_LOG" "$EB_LOCAL_GCC_LOG.gcc"
            ld -Rpass -Rpass=inline -Rfile/secret/lib -Rpass/lib hello.o
            """))
        gcc_args = (self.root / "gcc-args.gcc").read_text().splitlines()
        for kept in ("-Rpass", "-Rpass=inline", "-Rpass-missed", "-Rpass-missed=x",
                     "-Rpass-analysis", "-Rpass-analysis=y", "hello.c"):
            self.assertIn(kept, gcc_args)
        self.assertRunPathAbsent(gcc_args, "-Rfile", "-Rfiles/lib", "-Rpass/lib", "/lib")
        ld_args = self.log.read_text().splitlines()
        self.assertIn("hello.o", ld_args)
        self.assertRunPathAbsent(ld_args, "-Rpass", "-Rfile/secret/lib", "-Rpass/lib", "/secret")

    def test_real_gcc_split_rpath_has_no_dt_runpath(self):
        readelf = shutil.which("readelf")
        if GCC is None or readelf is None:
            self.skipTest("needs gcc and readelf")
        (self.root / "hello.c").write_text("int main(void){return 0;}\n")
        out = self.root / "hello"
        self.apply(
            ["dev", "--static"],
            f"gcc hello.c -Wl,-rpath -Wl,/tmp/LEAKDIR -Wl,--rpath -Wl,/tmp/LEAK2 -o {out}\n",
            PATH=support.host_tools(self.root),
        )
        self.assertTrue(out.is_file())
        info = subprocess.run([readelf, "-d", str(out)], text=True, capture_output=True, check=False)
        text = info.stdout + info.stderr
        self.assertNotIn("/tmp/LEAKDIR", text)
        self.assertNotIn("/tmp/LEAK2", text)
        self.assertNotIn("RUNPATH", text)
        self.assertNotIn("RPATH", text)

    def test_a_directory_response_file_exits_2(self):
        got = self.eb(["dev", "--static"])
        self.assertEqual(got.returncode, 0, got.stderr)
        script = self.root / "dir.sh"
        script.write_text("set -u\nmodule() { return 0; }\n" + got.stdout + f"gcc @{self.root}\n")
        ran = subprocess.run(["bash", str(script)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 2, ran.stdout + ran.stderr)
        self.assertIn("directory", ran.stderr)

    def test_a_symlink_or_directory_shim_is_not_followed(self):
        got = self.eb(["dev", "--static"])
        self.assertEqual(got.returncode, 0, got.stderr)
        once = self.root / "once.sh"
        once.write_text("set -u\nmodule() { return 0; }\n" + got.stdout + "printf '%s\\n' \"$(command -v gcc)\"\n")
        ran = subprocess.run(["bash", str(once)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stderr + ran.stdout)
        shim = Path([ln for ln in ran.stdout.splitlines() if ln.startswith("/")][-1])
        victim = self.root / "victim"
        victim.write_text("SAFE\n")
        shim.unlink()
        shim.symlink_to(victim)
        again = self.root / "again.sh"
        again.write_text("set -u\nmodule() { return 0; }\n" + got.stdout)
        ran2 = subprocess.run(["bash", str(again)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran2.returncode, 2, ran2.stdout + ran2.stderr)
        self.assertEqual(victim.read_text(), "SAFE\n")
        shim.unlink()
        shim.mkdir()
        ran3 = subprocess.run(["bash", str(again)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran3.returncode, 2, ran3.stderr)
        self.assertTrue(shim.is_dir() and not any(shim.iterdir()))
        cache = shim.parent
        shutil.rmtree(cache)
        outside = self.root / "outside"
        outside.mkdir()
        cache.symlink_to(outside)
        ran4 = subprocess.run(["bash", str(again)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran4.returncode, 2, ran4.stderr)
        self.assertFalse((outside / "gcc").exists())

    def test_repeated_cargo_bytes_and_a_module_linker_restore_the_caller(self):
        rustc = self.bin / "rustc"
        rustc.write_text("#!/bin/sh\nprintf '%s\\n' 'rustc 1.0' 'host: x86_64-unknown-linux-gnu'\n")
        rustc.chmod(0o755)
        value = "a" * 48
        name = "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER"
        got = self.eb(["dev", "--replace"], **{name: value})
        self.assertEqual(got.returncode, 0, got.stderr)
        eb = shlex.quote(binary.ZIG)
        script = self.root / "cargo.sh"
        script.write_text(
            "set -eu\nmodule() { return 0; }\n"
            + f"dev=$({eb} dev --replace) || exit 1\n"
            + "eval \"$dev\"\n"
            + f"left=$({eb} leave) || exit 1\n"
            + "eval \"$left\"\n"
            + f"printf 'RESTORED=%s\\n' \"${{{name}-unset}}\"\n")
        env = dict(self.env)
        env[name] = value
        ran = subprocess.run(["bash", str(script)], env=env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn(f"RESTORED={value}", ran.stdout)
        module = self.root / "module.sh"
        module.write_text(
            "set -eu\n"
            f"module() {{ export {name}=/module/link; return 0; }}\n"
            + f"dev=$({eb} dev --replace) || exit 1\n"
            + "eval \"$dev\"\n"
            + f"left=$({eb} leave) || exit 1\n"
            + "eval \"$left\"\n"
            + f"printf 'RESTORED=%s\\n' \"${{{name}-unset}}\"\n")
        env[name] = "/caller/link"
        ran = subprocess.run(["bash", str(module)], env=env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn("RESTORED=/caller/link", ran.stdout)

    def test_an_old_record_survives_replace_and_leave_keeps_new_names(self):
        names = [
            "PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS", "CMAKE_ARGS",
            "EB_LOCAL_MESON_INSTALL_RPATH", "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT",
            "JULIA_DEPOT_PATH", "R_LIBS_USER", "PYTHONUSERBASE", "GOPATH", "GOMODCACHE",
            "EB_LOCAL_DEV_GO_PREFIX",
        ]
        old_path = str(self.root / "old-path")
        lines = ["eb-local-dev-v3", "prior:"]
        for item in names:
            lines.append("PATH:s" + old_path.encode().hex() if item == "PATH" else f"{item}:u")
        lines.append("active:")
        eb = shlex.quote(binary.ZIG)
        script = self.root / "v3.sh"
        script.write_text(
            "set -eu\nmodule() { return 0; }\n"
            + f"dev=$({eb} dev --replace) || exit 1\n"
            + "eval \"$dev\"\n"
            + f"left=$({eb} leave) || exit 1\n"
            + "eval \"$left\"\n"
            + "printf 'PATH=%s\\n' \"$PATH\"\n"
            + "printf 'CFLAGS=%s\\n' \"${CFLAGS-unset}\"\n")
        env = dict(self.env)
        env["EB_LOCAL_DEV_SAVED"] = "\n".join(lines)
        env["CFLAGS"] = "keep-cflags"
        ran = subprocess.run(["bash", str(script)], env=env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn(f"PATH={old_path}", ran.stdout)
        self.assertIn("CFLAGS=keep-cflags", ran.stdout)
        v1_names = ["PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS", "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT"]
        v1 = ["eb-local-dev-v1", "prior:"]
        for item in v1_names:
            v1.append("PATH:s" + old_path.encode().hex() if item == "PATH" else f"{item}:u")
        v1.append("active:")
        leave = self.root / "v1.sh"
        leave.write_text(
            "set -eu\nmodule() { return 0; }\n"
            + f"left=$({eb} leave) || exit 1\n"
            + "eval \"$left\"\n"
            + "printf 'CFLAGS=%s\\n' \"${CFLAGS-unset}\"\n"
            + "printf 'CC=%s\\n' \"${CC-unset}\"\n"
            + "printf 'PKG=%s\\n' \"${PKG_CONFIG-unset}\"\n"
            + "printf 'RUST=%s\\n' \"${RUSTFLAGS-unset}\"\n"
            + "printf 'INST=%s\\n' \"${EESSI_USER_INSTALL-unset}\"\n"
            + "printf 'CMAKE=%s\\n' \"${CMAKE_ARGS+set}\"\n")
        env["EB_LOCAL_DEV_SAVED"] = "\n".join(v1)
        env["CC"] = "keep-cc"
        env["PKG_CONFIG"] = "keep-pkg"
        env["RUSTFLAGS"] = "keep-rust"
        env["EESSI_USER_INSTALL"] = "/keep/install"
        env["CMAKE_ARGS"] = "keep-cmake"
        ran = subprocess.run(["bash", str(leave)], env=env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn("CFLAGS=keep-cflags", ran.stdout)
        self.assertIn("CC=keep-cc", ran.stdout)
        self.assertIn("PKG=keep-pkg", ran.stdout)
        self.assertIn("RUST=keep-rust", ran.stdout)
        self.assertIn("INST=/keep/install", ran.stdout)
        self.assertIn("CMAKE=\n", ran.stdout + "\n")

    def test_replace_of_a_v3_record_restores_the_live_cc(self):
        """Promotion samples every name the script assigns before it runs.

        Unloading the module during the script changes CC, CFLAGS and
        RUSTFLAGS. leave puts back the values from before that script, which
        is what the promoted record stored.
        """
        names = [
            "PATH", "EB_LOCAL_DEV_PREFIX", "EB_LOCAL_RPATH_WRAPPERS", "CMAKE_ARGS",
            "EB_LOCAL_MESON_INSTALL_RPATH", "LD_LIBRARY_PATH", "LD_PRELOAD", "LD_AUDIT",
            "JULIA_DEPOT_PATH", "R_LIBS_USER", "PYTHONUSERBASE", "GOPATH", "GOMODCACHE",
            "EB_LOCAL_DEV_GO_PREFIX",
        ]
        old_path = str(self.root / "old-path")
        lines = ["eb-local-dev-v3", "prior:"]
        for item in names:
            lines.append("PATH:s" + old_path.encode().hex() if item == "PATH" else f"{item}:u")
        lines.append("active:Demo/1.0")
        eb = shlex.quote(binary.ZIG)
        script = self.root / "module-cc.sh"
        script.write_text(
            "set -eu\n"
            "module() {\n"
            "  if [ \"$1\" = unload ]; then\n"
            "    CC=from-caller\n"
            "    export CC\n"
            "    CFLAGS=from-caller\n"
            "    export CFLAGS\n"
            "    RUSTFLAGS=from-caller\n"
            "    export RUSTFLAGS\n"
            "  fi\n"
            "  return 0\n"
            "}\n"
            + f"dev=$({eb} dev --replace) || exit 1\n"
            + "eval \"$dev\"\n"
            + f"left=$({eb} leave) || exit 1\n"
            + "eval \"$left\"\n"
            + "printf 'CC=%s\\n' \"${CC-unset}\"\n"
            + "printf 'CFLAGS=%s\\n' \"${CFLAGS-unset}\"\n"
            + "printf 'RUST=%s\\n' \"${RUSTFLAGS-unset}\"\n")
        env = dict(self.env)
        env["EB_LOCAL_DEV_SAVED"] = "\n".join(lines)
        env["LOADEDMODULES"] = "Demo/1.0"
        env["CC"] = "from-module"
        env["CFLAGS"] = "from-module"
        env["RUSTFLAGS"] = "keep-rust"
        ran = subprocess.run(["bash", str(script)], env=env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn("CC=from-module", ran.stdout)
        self.assertIn("CFLAGS=from-module", ran.stdout)
        self.assertIn("RUST=keep-rust", ran.stdout)

    def test_a_trailing_comma_rpath_does_not_consume_the_next_word(self):
        self.apply(["dev", "--static"], "gcc hello.o -Wl,-rpath, -o hello\n")
        linked = self.log.read_text().splitlines()
        self.assertEqual(linked, ["hello.o", "-o", "hello", "-static"])

    def test_a_dangling_rpath_keeps_an_option_and_drops_a_forwarded_operand(self):
        self.apply(["dev", "--static"], "gcc hello.o -Wl,-rpath -o x\n")
        self.assertEqual(self.log.read_text().splitlines(), ["hello.o", "-o", "x", "-static"])
        self.apply(["dev", "--static"], "gcc hello.o -Wl,-rpath -L/d -o hello\n")
        self.assertEqual(self.log.read_text().splitlines(), ["hello.o", "-L/d", "-o", "hello", "-static"])
        self.apply(["dev", "--static"], "gcc hello.o -Wl,-rpath /path -o hello\n")
        self.assertEqual(self.log.read_text().splitlines(), ["hello.o", "-o", "hello", "-static"])
        self.apply(["dev", "--static"], "gcc hello.o -Wl,-rpath -lx -o hello\n")
        self.assertEqual(self.log.read_text().splitlines(), ["hello.o", "-o", "hello", "-static"])
        self.apply(["dev", "--static"], "gcc hello.o -Xlinker -rpath -o x\n")
        self.assertEqual(self.log.read_text().splitlines(), ["hello.o", "-o", "x", "-static"])

    def test_an_empty_rpath_keeps_the_object_and_a_following_linker_word(self):
        self.apply(["dev", "--static"], "gcc -Wl,-rpath, hello.o\n")
        self.assertEqual(self.log.read_text().splitlines(), ["hello.o", "-static"])
        self.apply(["dev", "--static"], "gcc -Wl,-rpath, -Wl,/tmp/OBJ\n")
        linked = self.log.read_text().splitlines()
        self.assertEqual(linked, ["-Wl,/tmp/OBJ", "-static"])

    def test_a_command_substitution_in_cflags_stays_literal(self):
        marker = self.root / "cflags-ran"
        payload = f"$(touch {marker})"
        got, found = self.apply(["dev", "--static=pie"], CFLAGS=payload)
        self.assertFalse(marker.exists())
        self.assertEqual(found["CFLAGS"], f"{payload} -fPIE")
        self.assertIn('CFLAGS="${CFLAGS:+$CFLAGS }-fPIE"', got.stdout)
        self.assertNotIn('eval "$_eb_local_pie_name=', got.stdout)
        cargo = 'eval "_eb_local_cargo_value=\\"\\${${_eb_local_cargo_name}}\\""'
        replaced = self.eb(["dev", "--replace"])
        self.assertEqual(replaced.returncode, 0, replaced.stderr)
        self.assertIn(cargo, replaced.stdout)

    def test_pie_with_ld_run_path_has_no_dt_runpath(self):
        readelf = shutil.which("readelf")
        if GCC is None or readelf is None:
            self.skipTest("needs gcc and readelf")
        (self.root / "hello.c").write_text("int main(void){return 0;}\n")
        out = self.root / "hello-pie"
        leak = "/tmp/leak-run-path"
        got, found = self.apply(
            ["dev", "--static=pie"],
            f"LD_RUN_PATH={leak} gcc hello.c -o {out}\n"
            "printf 'RUN=%s\\n' \"${LD_RUN_PATH-unset}\"\n",
            PATH=support.host_tools(self.root),
            LD_RUN_PATH=leak,
        )
        self.assertIn("unset LD_RUN_PATH\n", got.stdout)
        self.assertEqual(found["RUN"], "unset")
        self.assertTrue(out.is_file(), "pie link produced no binary")
        info = subprocess.run([readelf, "-d", str(out)], text=True, capture_output=True, check=False)
        text = info.stdout + info.stderr
        self.assertNotIn("RUNPATH", text)
        self.assertNotIn(leak, text)

    def test_a_newline_in_a_link_argument_exits_2(self):
        got = self.eb(["dev", "--static"])
        self.assertEqual(got.returncode, 0, got.stderr)
        script = self.root / "newline.sh"
        script.write_text(
            "set -u\nmodule() { return 0; }\n" + got.stdout
            + "gcc $'hello.o\\n-rpath=/tmp/evil'\n",
            encoding="utf-8",
        )
        ran = subprocess.run(["bash", str(script)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 2, ran.stdout + ran.stderr)
        self.assertIn("a link argument contains a newline", ran.stderr)
        self.assertNotIn("/tmp/evil", ran.stderr)
        self.assertNotIn("hello.o", ran.stderr)

    def test_a_fifo_response_file_exits_2(self):
        fifo = self.root / "args.fifo"
        os.mkfifo(fifo)
        got = self.eb(["dev", "--static"])
        self.assertEqual(got.returncode, 0, got.stderr)
        script = self.root / "fifo.sh"
        script.write_text("set -u\nmodule() { return 0; }\n" + got.stdout + f"gcc @{fifo}\n")
        ran = subprocess.run(["bash", str(script)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 2, ran.stdout + ran.stderr)
        self.assertIn("a response file is not a regular file", ran.stderr)
        self.assertNotIn(str(fifo), ran.stderr)

    def test_an_unreadable_response_file_exits_2(self):
        hidden = self.root / "hidden.rsp"
        hidden.write_text("-rpath /tmp/leak\n")
        hidden.chmod(0)
        got = self.eb(["dev", "--static"])
        self.assertEqual(got.returncode, 0, got.stderr)
        script = self.root / "hidden.sh"
        script.write_text("set -u\nmodule() { return 0; }\n" + got.stdout + f"gcc @{hidden}\n")
        ran = subprocess.run(["bash", str(script)], env=self.env, cwd=self.root, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 2, ran.stdout + ran.stderr)
        self.assertIn("a response file could not be read", ran.stderr)
        self.assertNotIn(str(hidden), ran.stderr)
        self.assertNotIn("/tmp/leak", ran.stderr)


@unittest.skipUnless(binary.ZIG and GCC, "needs the Zig build and gcc")

class StaticCheck(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.env = {"PATH": support.host_tools(self.root), "HOME": str(self.root)}
        (self.root / "hello.c").write_text("int main(void) { return 0; }\n")
        (self.root / "net.c").write_text(
            "#include <netdb.h>\n"
            "int main(void) { struct addrinfo *p = 0; getaddrinfo(\"localhost\", \"80\", 0, &p); return 0; }\n")

    def tearDown(self):
        self.tmp.cleanup()

    def build(self, src, out, *flags):
        subprocess.run([GCC, *flags, str(self.root / src), "-o", str(self.root / out)],
                       check=True, cwd=self.root)

    def check(self, *args):
        return subprocess.run([binary.ZIG, "check", *args], env=self.env, cwd=self.root,
                              text=True, capture_output=True)

    def test_a_static_executable_and_a_static_pie_pass(self):
        self.build("hello.c", "exec", "-O2", "-static")
        self.build("hello.c", "pie", "-O2", "-fPIE", "-static-pie")
        exe = self.check("--static", str(self.root / "exec"))
        self.assertEqual(exe.returncode, 0, exe.stdout + exe.stderr)
        self.assertIn("static: no loader, no libraries and no run path", exe.stdout)
        pie = self.check("--static", str(self.root / "pie"))
        self.assertEqual(pie.returncode, 0, pie.stdout + pie.stderr)
        self.assertIn("static: no loader, no libraries and no run path", pie.stdout)

    def test_a_run_path_or_a_loader_fails(self):
        self.build("hello.c", "pie-rpath", "-O2", "-fPIE", "-static-pie",
                   "-Wl,-rpath,/tmp/rpathdir", "-Wl,--disable-new-dtags")
        self.build("hello.c", "dyn", "-O2")
        bad = self.check("--static", str(self.root / "pie-rpath"))
        self.assertEqual(bad.returncode, 1, bad.stdout)
        self.assertIn("DT_RPATH", bad.stdout)
        dyn = self.check("--static", str(self.root / "dyn"))
        self.assertEqual(dyn.returncode, 1, dyn.stdout)
        self.assertTrue("PT_INTERP" in dyn.stdout or "DT_NEEDED" in dyn.stdout)

    def test_symbols_warn_and_a_stripped_file_says_the_check_was_not_possible(self):
        self.build("net.c", "net", "-O2", "-static")
        warned = self.check("--static", str(self.root / "net"))
        self.assertEqual(warned.returncode, 0, warned.stdout + warned.stderr)
        self.assertIn("the symbol getaddrinfo is present", warned.stdout)
        self.build("hello.c", "stripped", "-O2", "-static", "-s")
        bare = self.check("--static", str(self.root / "stripped"))
        self.assertEqual(bare.returncode, 0, bare.stdout + bare.stderr)
        self.assertIn("the symbol check was not possible", bare.stdout)

    def test_symbols_past_64_mib_are_read(self):
        path = self.root / "wide"
        shoff = 64 * 1024 * 1024 + 64
        shnum, shentsize = 4, 64
        shstr = b"\x00.shstrtab\x00.strtab\x00.symtab\x00"
        strs = b"\x00getaddrinfo\x00"
        shstr_at = shoff + shnum * shentsize
        str_at = shstr_at + len(shstr)
        sym_at = str_at + len(strs)
        tail = bytearray(sym_at - shoff + 48)
        tail[shstr_at - shoff:shstr_at - shoff + len(shstr)] = shstr
        tail[str_at - shoff:str_at - shoff + len(strs)] = strs
        struct.pack_into("<I", tail, sym_at - shoff + 24, 1)

        def put(index, name, kind, offset, size, link, entsize):
            at = index * 64
            struct.pack_into("<I", tail, at, name)
            struct.pack_into("<I", tail, at + 4, kind)
            struct.pack_into("<Q", tail, at + 24, offset)
            struct.pack_into("<Q", tail, at + 32, size)
            struct.pack_into("<I", tail, at + 40, link)
            struct.pack_into("<Q", tail, at + 56, entsize)

        put(1, 1, 3, shstr_at, len(shstr), 0, 0)
        put(2, 11, 3, str_at, len(strs), 0, 0)
        put(3, 19, 2, sym_at, 48, 2, 24)
        eh = bytearray(64)
        eh[0:4] = b"\x7fELF"
        eh[4] = 2
        eh[5] = 1
        eh[6] = 1
        struct.pack_into("<H", eh, 16, 2)
        struct.pack_into("<H", eh, 18, host_elf_machine())
        struct.pack_into("<I", eh, 20, 1)
        struct.pack_into("<Q", eh, 40, shoff)
        struct.pack_into("<H", eh, 52, 64)
        struct.pack_into("<H", eh, 54, 56)
        struct.pack_into("<H", eh, 58, shentsize)
        struct.pack_into("<H", eh, 60, shnum)
        struct.pack_into("<H", eh, 62, 1)
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.ftruncate(fd, shoff + len(tail))
            os.pwrite(fd, eh, 0)
            os.pwrite(fd, tail, shoff)
        finally:
            os.close(fd)
        got = self.check("--static", str(path))
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("the symbol getaddrinfo is present", got.stdout)
        self.assertNotIn("the symbol check was not possible", got.stdout)

    def test_json_carries_static_and_warnings(self):
        self.build("hello.c", "exec", "-O2", "-static")
        self.build("hello.c", "dyn", "-O2")
        got = self.check("--static", "--json", str(self.root / "exec"), str(self.root / "dyn"))
        self.assertIn(got.returncode, (0, 1), got.stderr)
        report = json.loads(got.stdout)
        self.assertEqual(report["kind"], "check")
        by_name = {Path(item["path"]).name: item for item in report["files"]}
        self.assertIs(by_name["exec"]["static"], True)
        self.assertIsInstance(by_name["exec"]["warnings"], list)
        self.assertIs(by_name["dyn"]["static"], False)
        self.assertGreater(report["problem_count"], 0)

    def test_every_class_reports_a_loader_a_needed_library_and_a_clean_file(self):
        interp = self.root / "elf32-le"
        write_elf32_interp(interp, b"/lib/ld-linux.so.2")
        got = self.check("--static", str(interp))
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertIn("PT_INTERP", got.stdout)
        self.assertIn("/lib/ld-linux.so.2", got.stdout)

        needed = self.root / "elf64-be"
        write_elf64_be_needed(needed, b"libc.so.6")
        got = self.check("--static", str(needed))
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertIn("DT_NEEDED", got.stdout)
        self.assertIn("libc.so.6", got.stdout)

        for bits, big, name in (
            (32, False, "clean32le"),
            (32, True, "clean32be"),
            (64, False, "clean64le"),
            (64, True, "clean64be"),
        ):
            path = self.root / name
            write_clean_elf(path, bits, big)
            got = self.check("--static", str(path))
            self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
            self.assertIn("static: no loader, no libraries and no run path", got.stdout)

    def test_a_huge_section_offset_exits_2(self):
        # Program headers are valid, so the failure is the section arithmetic.
        buf = bytearray(192)
        buf[0:4] = b"\x7fELF"
        buf[4] = 2
        buf[5] = 1
        struct.pack_into("<H", buf, 18, host_elf_machine())
        struct.pack_into("<H", buf, 54, 56)
        struct.pack_into("<Q", buf, 40, 64)
        struct.pack_into("<H", buf, 58, 64)
        struct.pack_into("<H", buf, 60, 2)
        struct.pack_into("<I", buf, 128 + 4, 2)
        struct.pack_into("<Q", buf, 128 + 24, 2**64 - 1 - 8)
        struct.pack_into("<Q", buf, 128 + 32, 32)
        struct.pack_into("<Q", buf, 128 + 56, 24)
        buf[6] = 1
        path = self.root / "hostile"
        path.write_bytes(buf)
        got = self.check("--static", str(path))
        self.assertEqual(got.returncode, 2, got.stdout + got.stderr)
        self.assertIn("cannot read", got.stderr)
        self.assertIn("Damaged", got.stderr)

        # The same bytes with EI_VERSION 0 are refused before any arithmetic.
        buf[6] = 0
        path.write_bytes(buf)
        got = self.check("--static", str(path))
        self.assertEqual(got.returncode, 2, got.stdout + got.stderr)
        self.assertIn("is not a supported ELF file", got.stderr)
        self.assertNotIn("Damaged", got.stderr)

    def test_more_than_4096_sections_are_read(self):
        path = self.root / "many-sections"
        write_many_sections(path, 5013)
        got = self.check("--static", str(path))
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("getaddrinfo", got.stdout)
        self.assertNotIn("Damaged", got.stderr)

    def test_an_unreadable_section_count_exits_2(self):
        buf = bytearray(64)
        buf[0:4] = b"\x7fELF"
        buf[4] = 2
        buf[5] = 1
        struct.pack_into("<H", buf, 18, host_elf_machine())
        struct.pack_into("<H", buf, 54, 56)
        struct.pack_into("<H", buf, 56, 0)
        struct.pack_into("<Q", buf, 40, 64)
        struct.pack_into("<H", buf, 58, 64)
        struct.pack_into("<H", buf, 60, 0)
        buf[6] = 1
        path = self.root / "shnum0"
        path.write_bytes(buf)
        got = self.check("--static", str(path))
        self.assertEqual(got.returncode, 2, got.stdout + got.stderr)
        self.assertIn("Damaged", got.stderr)

        # The same bytes with EI_VERSION 0 are not a supported ELF file.
        buf[6] = 0
        path.write_bytes(buf)
        got = self.check("--static", str(path))
        self.assertEqual(got.returncode, 2, got.stdout + got.stderr)
        self.assertIn("is not a supported ELF file", got.stderr)
        self.assertNotIn("Damaged", got.stderr)


def write_many_sections(path, count):
    """An ELF64 with `count` section headers and a symtab naming getaddrinfo."""
    shentsize = 64
    shoff = 64
    strs = b"\x00getaddrinfo\x00"
    table = shoff + count * shentsize
    str_off = table
    sym_off = str_off + len(strs)
    buf = bytearray(sym_off + 48)
    buf[0:4] = b"\x7fELF"
    buf[4] = 2
    buf[5] = 1
    buf[6] = 1
    struct.pack_into("<H", buf, 16, 2)
    struct.pack_into("<H", buf, 18, host_elf_machine())
    struct.pack_into("<I", buf, 20, 1)
    struct.pack_into("<H", buf, 52, 64)
    struct.pack_into("<H", buf, 54, 56)
    struct.pack_into("<H", buf, 56, 0)
    struct.pack_into("<Q", buf, 40, shoff)
    struct.pack_into("<H", buf, 58, shentsize)
    struct.pack_into("<H", buf, 60, count)
    buf[str_off:str_off + len(strs)] = strs
    struct.pack_into("<I", buf, sym_off + 24, 1)

    def put(index, kind, offset, size, link, entsize):
        at = shoff + index * 64
        struct.pack_into("<I", buf, at + 4, kind)
        struct.pack_into("<Q", buf, at + 24, offset)
        struct.pack_into("<Q", buf, at + 32, size)
        struct.pack_into("<I", buf, at + 40, link)
        struct.pack_into("<Q", buf, at + 56, entsize)

    put(1, 3, str_off, len(strs), 0, 0)
    put(2, 2, sym_off, 48, 1, 24)
    path.write_bytes(buf)


def write_clean_elf(path, bits, big):
    eh = 64 if bits == 64 else 52
    buf = bytearray(eh)
    buf[0:4] = b"\x7fELF"
    buf[4] = 2 if bits == 64 else 1
    buf[5] = 2 if big else 1
    buf[6] = 1
    endian = ">" if big else "<"
    struct.pack_into(endian + "H", buf, 16, 2)
    struct.pack_into(endian + "H", buf, 18, host_elf_machine())
    struct.pack_into(endian + "I", buf, 20, 1)
    if bits == 64:
        struct.pack_into(endian + "H", buf, 52, 64)
        struct.pack_into(endian + "H", buf, 54, 56)
        struct.pack_into(endian + "H", buf, 56, 0)
    else:
        struct.pack_into(endian + "H", buf, 40, 52)
        struct.pack_into(endian + "H", buf, 42, 32)
        struct.pack_into(endian + "H", buf, 44, 0)
    path.write_bytes(buf)


def write_elf32_interp(path, interp):
    text = interp + b"\0"
    eh, ph, off = 52, 32, 52 + 32
    buf = bytearray(off + len(text))
    buf[0:4] = b"\x7fELF"
    buf[4] = 1
    buf[5] = 1
    buf[6] = 1
    struct.pack_into("<H", buf, 16, 2)
    struct.pack_into("<H", buf, 18, host_elf_machine())
    struct.pack_into("<I", buf, 20, 1)
    struct.pack_into("<I", buf, 28, eh)
    struct.pack_into("<H", buf, 40, 52)
    struct.pack_into("<H", buf, 42, 32)
    struct.pack_into("<H", buf, 44, 1)
    struct.pack_into("<I", buf, eh, 3)
    struct.pack_into("<I", buf, eh + 4, off)
    struct.pack_into("<I", buf, eh + 16, len(text))
    buf[off:off + len(text)] = text
    path.write_bytes(buf)


def write_elf64_be_needed(path, needed):
    text = b"\0" + needed + b"\0"
    eh, ph = 64, 56
    nph = 2
    dyn_step = 16
    ndyn = 4
    phoff = eh
    dyn_off = phoff + nph * ph
    str_off = dyn_off + ndyn * dyn_step
    total = str_off + len(text)
    buf = bytearray(total)
    buf[0:4] = b"\x7fELF"
    buf[4] = 2
    buf[5] = 2
    buf[6] = 1
    struct.pack_into(">H", buf, 16, 2)
    struct.pack_into(">H", buf, 18, host_elf_machine())
    struct.pack_into(">I", buf, 20, 1)
    struct.pack_into(">Q", buf, 32, phoff)
    struct.pack_into(">H", buf, 52, 64)
    struct.pack_into(">H", buf, 54, 56)
    struct.pack_into(">H", buf, 56, nph)
    def put_ph(index, kind, offset, filesz):
        at = eh + index * ph
        struct.pack_into(">I", buf, at, kind)
        struct.pack_into(">Q", buf, at + 8, offset)
        struct.pack_into(">Q", buf, at + 16, offset)
        struct.pack_into(">Q", buf, at + 32, filesz)
    put_ph(0, 1, str_off, len(text))
    put_ph(1, 2, dyn_off, ndyn * dyn_step)
    buf[str_off:str_off + len(text)] = text
    def put_dyn(index, tag, val):
        at = dyn_off + index * dyn_step
        struct.pack_into(">Q", buf, at, tag)
        struct.pack_into(">Q", buf, at + 8, val)
    put_dyn(0, 1, 1)
    put_dyn(1, 5, str_off)
    put_dyn(2, 10, len(text))
    put_dyn(3, 0, 0)
    path.write_bytes(buf)


class MountKinds(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        modules = self.root / "init" / "modules"
        (modules / "EESSI").mkdir(parents=True)
        (modules / "EESSI" / "2026.06.lua").write_text("-- module\n")
        self.env = {
            "PATH": support.host_tools(self.root),
            "HOME": str(self.home),
            "LMOD_CMD": "/usr/share/lmod/lmod/libexec/lmod",
            "MODULEPATH": str(modules),
            "EB_LOCAL_TEST_CVMFS_ERRNO": "OK",
            "EESSI_CVMFS_REPO": "/cvmfs/software.eessi.io",
        }

    def tearDown(self):
        self.tmp.cleanup()

    def doctor(self, mountinfo, uid_map="0 0 4294967295\n", **extra):
        table = self.root / "mountinfo"
        table.write_text(mountinfo)
        ids = self.root / "uid_map"
        ids.write_text(uid_map)
        env = dict(self.env)
        env["EB_LOCAL_TEST_MOUNTINFO"] = str(table)
        env["EB_LOCAL_TEST_UID_MAP"] = str(ids)
        env.update(extra)
        return subprocess.run([binary.ZIG, "doctor", "--cvmfs"], env=env, cwd=self.root,
                              text=True, capture_output=True)

    def test_the_four_mount_kinds(self):
        system = self.doctor("")
        self.assertIn("CernVM-FS mount kind is system", system.stdout)
        absent = self.doctor("", **{"EB_LOCAL_TEST_CVMFS_ERRNO": "ABSENT"})
        self.assertIn("CernVM-FS mount kind is absent", absent.stdout)
        info = "36 35 0:35 / /cvmfs/software.eessi.io rw - fuse cvmfs2 rw\n"
        named = self.doctor(
            info, "1000 0 1\n",
            CVMFSMOUNT="/opt/cvmfsexec/mountrepo",
            CVMFSUMOUNT="/opt/cvmfsexec/umountrepo",
            CVMFSEXEC_CMDFD="3")
        self.assertIn("CernVM-FS mount kind is a cvmfsexec namespace", named.stdout)
        host = self.doctor(
            info, "0 0 4294967295\n",
            CVMFSMOUNT="/opt/cvmfsexec/mountrepo",
            CVMFSUMOUNT="/opt/cvmfsexec/umountrepo",
            CVMFSEXEC_CMDFD="3")
        self.assertIn("CernVM-FS mount kind is system", host.stdout)
        self.assertNotIn("cvmfsexec namespace", host.stdout)
        at = self.root / "dist" / "cvmfs" / "software.eessi.io"
        at.mkdir(parents=True)
        repo_line = f"40 1 0:40 / {at} rw - fuse /dev/fuse rw\n"
        mounted = self.doctor(repo_line, **{"EB_LOCAL_TEST_CVMFS_ERRNO": "ABSENT"})
        self.assertIn("CernVM-FS mount kind is mountrepo outside /cvmfs", mounted.stdout)
        self.assertIn(str(at), mounted.stdout)

    def test_mountrepo_without_the_interpreter_is_refused(self):
        at = self.root / "dist" / "cvmfs" / "software.eessi.io"
        bash = at / "versions" / "2026.06" / "compat" / "linux" / os.uname().machine / "bin"
        bash.mkdir(parents=True)
        missing = "/no/such/eb-local-interpreter"
        elf_with_interp(bash / "bash", missing)
        table = self.root / "mountinfo"
        table.write_text(f"40 1 0:40 / {at} rw - fuse /dev/fuse rw\n")
        env = dict(self.env)
        env["EB_LOCAL_TEST_CVMFS_ERRNO"] = "ABSENT"
        env["EB_LOCAL_TEST_MOUNTINFO"] = str(table)
        for command in (["env"], ["dev"], ["eb"], ["--explain", "eb"]):
            got = subprocess.run([binary.ZIG, *command], env=env, cwd=self.root,
                                 text=True, capture_output=True)
            self.assertEqual(got.returncode, 2, (command, got.stdout, got.stderr))
            self.assertIn(f"EESSI is mounted at {at}", got.stderr)
            self.assertIn("cvmfsexec software.eessi.io", got.stderr)
            self.assertIn(missing, got.stderr)
        doctor = subprocess.run([binary.ZIG, "doctor", "--cvmfs"], env=env, cwd=self.root,
                                text=True, capture_output=True)
        self.assertIn("mount kind is mountrepo", doctor.stdout)
        self.assertIn(missing, doctor.stdout)
        self.assertIn("warn EESSI is mounted at", doctor.stdout)

    def test_a_missing_mountinfo_still_reports_a_kind(self):
        missing = self.root / "no-such-mountinfo"
        env = dict(self.env)
        env["EB_LOCAL_TEST_MOUNTINFO"] = str(missing)
        env["EB_LOCAL_TEST_UID_MAP"] = str(self.root / "no-such-uid")
        got = subprocess.run([binary.ZIG, "doctor", "--cvmfs"], env=env, cwd=self.root,
                             text=True, capture_output=True)
        self.assertIn("CernVM-FS mount kind is system", got.stdout)
        self.assertNotEqual(got.returncode, 2, got.stderr)
        self.assertNotIn("cannot read", got.stderr)

    def test_an_unreadable_mountinfo_in_a_job_still_reports_a_kind(self):
        site = self.root / "site.toml"
        site.write_text('[storage]\nnode_local_root = "/tmp/node-local"\n')
        missing = self.root / "no-such-mountinfo-job"
        env = dict(self.env)
        env["SLURM_JOB_ID"] = "12345"
        env["EB_LOCAL_TEST_MOUNTINFO"] = str(missing)
        env["EB_LOCAL_TEST_UID_MAP"] = str(self.root / "no-such-uid")
        got = subprocess.run(
            [binary.ZIG, "--config", str(site), "doctor", "--cvmfs"],
            env=env, cwd=self.root, text=True, capture_output=True)
        self.assertNotEqual(got.returncode, 2, got.stderr)
        self.assertIn("mount kind", got.stdout)
        self.assertNotIn("cannot read", got.stderr)


if __name__ == "__main__":
    unittest.main()
