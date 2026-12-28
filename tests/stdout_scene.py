"""Shared scaffolding for the tests that break standard output on purpose.

A Scene is one temporary tree with an install prefix and a PATH of doubles.
Nothing in it holds the prefix lock, so a command that took the lock before
it had written its plan shows up as a file in the snapshot.
"""

import hashlib
import json
import os
import re
import stat
import subprocess
from pathlib import Path

import binary
import support

REPO = Path(__file__).resolve().parents[1]
BROKEN_SINKS = {
    "dev-full": "No space left on device",
    "closed": "Bad file descriptor",
    "closed-pipe": "Broken pipe",
}


def tool_path():
    path = binary.ZIG or str(binary.BUILT)
    if not os.access(path, os.X_OK):
        raise RuntimeError(f"no eb-local program at {path}; run zig build first")
    return path


def make_front_ends(root):
    """The program itself, and the shell shim over a copy of it."""
    shim_root = root / "shim"
    (shim_root / "zig-out" / "bin").mkdir(parents=True)
    (shim_root / "eb-local").write_bytes((REPO / "eb-local").read_bytes())
    (shim_root / "zig-out" / "bin" / "eb-local").symlink_to(tool_path())
    return {
        "zig": [tool_path()],
        "shell": ["/bin/sh", str(shim_root / "eb-local")],
    }


def run_with_stdout(argv, sink, *, env, cwd):
    common = dict(env=env, cwd=cwd, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=60)
    if sink == "dev-full":
        with open("/dev/full", "wb") as full:
            return subprocess.run(argv, stdout=full, **common)
    if sink == "closed-pipe":
        reader, writer = os.pipe()
        os.close(reader)
        try:
            return subprocess.run(argv, stdout=writer, **common)
        finally:
            os.close(writer)
    if sink == "closed":
        return subprocess.run(
            ["/bin/sh", "-c", 'exec "$@" 1>&-', "sh", *argv], stdout=subprocess.PIPE, **common
        )
    return subprocess.run(argv, stdout=subprocess.PIPE, **common)


# The second, or that second plus the submitting process id after a dot.
EPOCH = re.compile(rb"(?<!\d)1\d{9}(?:\.\d+)?(?!\d)")
LOCK_PID = re.compile(rb"\bpid=\d+\b")


def snapshot(root):
    """Every path below root with its type, mode and content, links unfollowed.

    A job script is named for the second it was made in and the process that
    wrote it, and a double that records the call names it too, so that stamp
    is written as <epoch> and two runs compare equal. Lock files record the
    holding process id (`pid=<n>`), which is normalized to `pid=<pid>`.
    """
    state = {}
    for dirpath, dirnames, filenames in os.walk(root):
        for name in dirnames + filenames:
            path = Path(dirpath) / name
            rel = EPOCH.sub(b"<epoch>", str(path.relative_to(root)).encode()).decode()
            info = path.lstat()
            mode = stat.S_IMODE(info.st_mode)
            if stat.S_ISLNK(info.st_mode):
                state[rel] = ("link", os.readlink(path))
            elif stat.S_ISDIR(info.st_mode):
                state[rel] = ("dir", mode)
            else:
                text = EPOCH.sub(b"<epoch>", path.read_bytes().replace(str(root).encode(), b"<root>"))
                if name in {".lock", ".eb-local.lock"}:
                    text = LOCK_PID.sub(b"pid=<pid>", text)
                state[rel] = ("file", mode, hashlib.sha256(text).hexdigest())
    return state


def write_executable(path, text):
    path.write_text(text, encoding="utf-8")
    path.chmod(0o755)


class Scene:
    """One temporary tree: an install prefix, a PATH of doubles, a site file."""

    def __init__(self, root, *, site="[storage]\n", make_prefix=True):
        self.root = root
        self.prefix = root / "prefix"
        self.bins = root / "bin"
        self.marker = root / "doubles.calls"
        self.bins.mkdir(parents=True)
        if make_prefix:
            self.prefix.mkdir()
        site_file = root / "site.toml"
        site_file.write_text(site, encoding="utf-8")
        site_file.chmod(0o600)
        self.env = {
            "PATH": f"{self.bins}:{support.host_tools(self.root)}",
            "HOME": str(root),
            "XDG_CACHE_HOME": str(root / "cache"),
            "EB_LOCAL_CONFIG": str(site_file),
            "EB_LOCAL_PREFIX": str(self.prefix),
            "SLURM_JOB_ID": "",
            "LC_ALL": "C.UTF-8",
            "PYTHONUTF8": "1",
        }

    def in_a_job(self):
        """Run as Slurm job 42 with a node-local mount of its own, as `clean --workspaces` needs."""
        local = self.root / "local"
        (local / "42").mkdir(parents=True)
        mountinfo = self.root / "mountinfo"
        mountinfo.write_text(
            "1 0 0:1 / / rw - ext4 /dev/root rw\n"
            f"2 1 0:2 / {local / '42'} rw,relatime - xfs /dev/node rw\n",
            encoding="utf-8",
        )
        site = self.root / "site.toml"
        site.write_text(
            f'[storage]\nnode_local_root = "{local}"\nnode_local_mount = "%j"\n',
            encoding="utf-8",
        )
        self.env.update({"SLURM_JOB_ID": "42", "EB_LOCAL_TEST_MOUNTINFO": str(mountinfo)})
        return local / "42"

    def stale_workspace_root(self):
        """A workstation workspace root the prefix recorded and that is gone; returns its record."""
        registry = self.prefix / ".eb-local" / f"workspace-roots-{os.getuid()}"
        registry.mkdir(parents=True)
        registry.chmod(0o700)
        record = registry / "stale"
        record.write_text(str(self.root / "gone-root"), encoding="utf-8")
        record.chmod(0o600)
        return record

    def building(self, *, secret=None):
        """A job that can run `build recipe.eb` through to the end.

        The test build gives the Zig launcher a prelude, which gives it
        `module`; the `eb` double writes a log. With a SECRET the site file
        names it, and the double writes it to the log for `build` to redact.
        """
        job = self.in_a_job()
        prelude = self.root / "prelude.sh"
        prelude.write_text(
            "module() {\n"
            '    [ "$1" = load ] || return 0\n'
            '    case "$2" in EESSI-extend/*)\n'
            "        export EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen4 EESSI_ACCELERATOR_TARGET= EESSI_VERSION=2026.06\n"
            '        export EASYBUILD_INSTALLPATH="$EESSI_USER_INSTALL/versions/2026.06/software/linux/x86_64/amd/zen4";;\n'
            "    esac\n"
            "}\n"
            "export -f module\n",
            encoding="utf-8",
        )
        self.write_double(
            "eb",
            "printf 'building with %s\\n' \"${BUILD_SECRET-nothing}\" > \"$EASYBUILD_TMP_LOGDIR/easybuild-test.log\"\n"
            # A log made in the second the build started can carry the kernel's coarse time
            # of the second before, and build then takes it for an older log and keeps the secret.
            "touch -d '+1 hour' \"$EASYBUILD_TMP_LOGDIR/easybuild-test.log\"\n"
            f"printf 'eb\\n' >> '{self.marker}'\n",
        )
        self.env["EB_LOCAL_TEST_PRELUDE"] = str(prelude)
        (self.root / "recipe.eb").write_text("name = 'Demo'\n", encoding="utf-8")
        if secret:
            with open(self.root / "site.toml", "a", encoding="utf-8") as site:
                site.write('[secrets]\nBUILD_SECRET = "env:BUILD_SECRET"\n')
            self.env["BUILD_SECRET"] = secret
        return job

    def old_log(self):
        logs = self.prefix / ".eb-local" / "logs"
        logs.mkdir(parents=True, exist_ok=True)
        log = logs / "easybuild-old.log"
        log.write_text("log\n", encoding="utf-8")
        os.utime(log, (1_000_000_000, 1_000_000_000))
        return log

    def demo_install(self):
        """Demo/1.0 for one CPU target, as EasyBuild leaves it: read-only."""
        target = self.prefix / "versions" / "2023.06" / "software" / "linux" / "x86_64" / "amd" / "zen4"
        tree = target / "software" / "Demo" / "1.0"
        module = target / "modules" / "all" / "Demo" / "1.0.lua"
        (tree / "bin").mkdir(parents=True)
        (tree / "bin" / "demo").write_text("#!/bin/sh\n", encoding="utf-8")
        (tree / "bin" / "demo").chmod(0o555)
        module.parent.mkdir(parents=True)
        module.write_text("-- lua\n", encoding="utf-8")
        for directory in (tree / "bin", tree):
            directory.chmod(0o555)
        return tree, module

    def trashed_install(self, *, lists_once=False):
        """Restored/1.0 in the trash, and an rtrash that lists it and records restores.

        With LISTS_ONCE the trash is empty by the time it is listed a second time.
        """
        target = self.prefix / "versions" / "2023.06" / "software" / "linux" / "x86_64" / "intel" / "skylake_avx512"
        (target / "software").mkdir(parents=True)
        (target / "modules" / "all").mkdir(parents=True)
        listing = json.dumps(
            [
                {"original": str(target / "software" / "Restored" / "1.0"), "trash_dir": str(self.root / "trash")},
                {"original": str(target / "modules" / "all" / "Restored" / "1.0.lua"), "trash_dir": str(self.root / "trash")},
            ]
        )
        write_executable(
            self.bins / "rtrash",
            "#!/bin/sh\n"
            + (
                f"if [ \"$1\" = list ] && [ -e '{self.root / 'listed'}' ]; then printf '[]\\n'; exit 0; fi\n"
                f"if [ \"$1\" = list ]; then : > '{self.root / 'listed'}'; printf '%s\\n' '{listing}'; exit 0; fi\n"
                if lists_once
                else f"if [ \"$1\" = list ]; then printf '%s\\n' '{listing}'; exit 0; fi\n"
            )
            + f"printf '%s\\n' \"$*\" >> '{self.marker}'\n"
            "exit 0\n",
        )

    def write_double(self, name, body):
        """A program of that name that runs BODY, a few lines of sh."""
        write_executable(self.bins / name, "#!/bin/sh\n" + body + "exit 0\n")

    def recorder(self, name):
        """A program of that name that records its call in the marker and does nothing."""
        write_executable(
            self.bins / name,
            f"#!/bin/sh\nprintf '%s\\n' \"{name} $*\" >> '{self.marker}'\nexit 0\n",
        )

    def rtrash_recorder(self):
        self.recorder("rtrash")

    def calls(self):
        text = self.marker.read_text(encoding="utf-8") if self.marker.exists() else ""
        return EPOCH.sub(b"<epoch>", text.encode()).decode().splitlines()
