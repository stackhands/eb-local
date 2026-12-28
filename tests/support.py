"""Shared helpers for evaluating emitted shell code in real caller shells."""

import os
import shutil
import subprocess
from pathlib import Path


def available_shells():
    """Yield supported caller shells installed on this host."""
    for name in ("bash", "zsh"):
        path = shutil.which(name)
        if path:
            yield name, path


def run_shell(name, executable, script, *, env, cwd):
    """Run script in a clean interactive-shell-compatible process."""
    args = [executable]
    if name == "bash":
        args += ["--noprofile", "--norc"]
    else:
        args += ["-f"]
    return subprocess.run(
        args + ["-c", script],
        check=False,
        env=env,
        cwd=cwd,
        text=True,
        capture_output=True,
    )


MISSING_EESSI_REPO = "/nonexistent/eb-local-eessi"


def isolated_env(base=None, **overrides):
    """Return a copy of BASE with EESSI_CVMFS_REPO set to a missing path."""
    env = dict(base) if base is not None else {}
    env["EESSI_CVMFS_REPO"] = MISSING_EESSI_REPO
    env.update(overrides)
    return env

PRIVATE_TOOLS = ("bash", "env", "chmod", "sh", "rm", "mkdir", "cat", "stat", "python3",
                 "touch", "awk", "tr", "uname", "readlink")

# Compilers and core utilities a fixture may link. pigz, eessi-arch-guard, rtrash, eb-keep-logs, eb-staged-rebuild, rustc and module stay off this list.
HOST_TOOLS = (
    "cp", "mv", "ln", "ls", "sleep", "ps", "kill", "grep", "sed", "mktemp", "head", "od",
    "zsh", "true", "false", "id", "date", "sort", "uniq", "wc", "tee", "dirname", "basename",
    "gzip", "tar", "install", "diff", "realpath", "which", "locale", "getconf", "perl",
    "gcc", "cc", "c++", "g++", "gfortran", "ld", "as", "ar", "ranlib", "readelf", "objdump",
    "cmake", "make", "pkg-config", "git", "find", "xargs", "cut", "paste", "file", "dash",
    "nice", "timeout", "setsid", "hostname", "whoami", "getent", "strip", "nm", "strings",
    "nproc", "lscpu", "clang", "clang++", "bzip2", "xz", "unzip", "patch", "ninja",
    "cmp", "unshare", "mount",
)


def private_tools(root, names=PRIVATE_TOOLS, optional=()):
    """Return ROOT/private-tools holding links to NAMES found on the caller's PATH."""
    tools = Path(root) / "private-tools"
    tools.mkdir(exist_ok=True)
    for name in (*names, *optional):
        target = shutil.which(name)
        if target is None:
            if name in optional:
                continue
            raise FileNotFoundError(name)
        link = tools / name
        if not link.is_symlink():
            os.symlink(os.path.abspath(target), link)
    return str(tools)


def host_tools(root):
    """Return ROOT/private-tools linking the fixture tools and this host's compilers and core utilities, and not pigz, eessi-arch-guard, rtrash, eb-keep-logs, eb-staged-rebuild, rustc or module."""
    return private_tools(root, optional=HOST_TOOLS)
