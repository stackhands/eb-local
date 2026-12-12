#!/bin/bash
# One library replaced under N built dependents with an explicit Spack splice.
#   spack-splice-under-dependents.sh WORKDIR [N...]
# Give one N for each WORKDIR: the install tree is kept between sizes, and a
# dependent spliced for a smaller N is not spliced again for a larger one.
# Spack keeps its configuration and caches under WORKDIR, so the user's own
# Spack settings are neither read nor changed.
set -u
W=$1
shift
SIZES=("$@")
[ "${#SIZES[@]}" -gt 0 ] || SIZES=(10 100)
mkdir -p "$W"
# Spack resolves a relative SPACK_USER_CONFIG_PATH against its own etc/spack,
# not against the working directory, and then never reads the splice below.
W=$(cd "$W" && pwd -P)
now() { date +%s.%N; }
el() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.3f", b-a}'; }
[ -d "$W/spack" ] || git clone -q --depth 1 --branch v1.2.2 https://github.com/spack/spack "$W/spack"
export SPACK_USER_CONFIG_PATH=$W/config SPACK_USER_CACHE_PATH=$W/cache
spack() { "$W/spack/bin/spack" "$@"; }
R=$W/repo/spack_repo/bench
if [ ! -d "$R" ]; then
  spack repo create "$W/repo" bench >/dev/null
  spack repo add "$R" >/dev/null
fi
MAX=0
for n in "${SIZES[@]}"; do [ "$n" -gt "$MAX" ] && MAX=$n; done
mkdir -p "$R/packages/benchval"
cat > "$R/packages/benchval/package.py" <<'PY'
import os

from spack_repo.builtin.build_systems.generic import Package

from spack.package import *


class Benchval(Package):
    """A library with one function, in two versions with one interface."""

    homepage = "https://example.org"
    has_code = False

    version("1.1")
    version("1.0")

    depends_on("c", type="build")

    def install(self, spec, prefix):
        value = "2" if spec.satisfies("@1.1") else "1"
        with open("v.c", "w") as f:
            f.write("int val(void) { return %s; }\n" % value)
        mkdirp(prefix.lib)
        cc = Executable(os.environ["CC"])
        cc("-shared", "-fPIC", "-Wl,-soname,libval.so.1", "-o", join_path(prefix.lib, "libval.so.1"), "v.c")
        symlink("libval.so.1", join_path(prefix.lib, "libval.so"))
PY
for i in $(seq 0 $((MAX - 1))); do
  mkdir -p "$R/packages/benchtool$i"
  cat > "$R/packages/benchtool$i/package.py" <<PY
import os

from spack_repo.builtin.build_systems.generic import Package

from spack.package import *


class Benchtool$i(Package):
    """A program that calls the library."""

    homepage = "https://example.org"
    has_code = False

    version("1.0")

    depends_on("c", type="build")
    depends_on("benchval")

    def install(self, spec, prefix):
        with open("t.c", "w") as f:
            f.write('#include <stdio.h>\\nint val(void);\\nint main(void) { printf("val %d\\\\n", val()); return 0; }\\n')
        mkdirp(prefix.bin)
        mkdirp(join_path(prefix.lib, "pkgconfig"))
        cc = Executable(os.environ["CC"])
        cc("-o", join_path(prefix.bin, "tool"), "t.c", "-L" + spec["benchval"].prefix.lib, "-lval")
        with open(join_path(prefix.lib, "pkgconfig", "tool.pc"), "w") as f:
            f.write("Name: tool\\nVersion: 1.0\\nDescription: tool\\nLibs: -L%s -lval\\n" % spec["benchval"].prefix.lib)
PY
done
spack compiler find >/dev/null 2>&1
echo "host: $(uname -m), $(nproc) cpus; spack $(spack --version)"
# One command for both versions fails: Spack concretizes the roots of a command together.
if ! { spack install -j 8 benchval@1.0 && spack install -j 8 benchval@1.1; } > "$W/install-val.log" 2>&1; then
  echo "library install failed"
  tail -20 "$W/install-val.log"
  exit 1
fi
NEW=$(spack find --format '{hash}' benchval@1.1 | head -1)
echo "method,N,seconds,dependents_that_load_the_replacement,files_in_new_prefixes,bytes_in_new_prefixes,new_copies_of_dependents"
for N in "${SIZES[@]}"; do
  rm -f "$SPACK_USER_CONFIG_PATH/concretizer.yaml"
  specs=()
  tools=()
  for i in $(seq 0 $((N - 1))); do
    specs+=("benchtool$i^benchval@1.0")
    tools+=("benchtool$i")
  done
  if ! spack install -j 8 "${specs[@]}" > "$W/install-$N.log" 2>&1; then
    echo "dependents install failed"
    tail -20 "$W/install-$N.log"
    exit 1
  fi
  mkdir -p "$SPACK_USER_CONFIG_PATH"
  printf 'concretizer:\n  splice:\n    explicit:\n    - target: benchval@1.0\n      replacement: benchval@1.1/%s\n' "$NEW" > "$SPACK_USER_CONFIG_PATH/concretizer.yaml"
  s=$(now)
  spack install -j 8 "${tools[@]}" > "$W/splice-$N.log" 2>&1
  rc=$?
  e=$(now)
  ok=0
  files=0
  bytes=0
  copies=0
  for i in $(seq 0 $((N - 1))); do
    p=$(spack find --format '{prefix}' "benchtool$i ^benchval@1.1" 2>/dev/null | head -1)
    if [ -z "$p" ] || [ ! -d "$p" ]; then continue; fi
    copies=$((copies + 1))
    [ "$(env -i "$p/bin/tool" 2>/dev/null)" = "val 2" ] && ok=$((ok + 1))
    files=$((files + $(find "$p" -type f | wc -l)))
    bytes=$((bytes + $(du -sb "$p" | cut -f1)))
  done
  echo "spack explicit splice (rc $rc),$N,$(el "$s" "$e"),$ok,$files,$bytes,$copies"
  s=$(now)
  spack spec "${tools[@]}" > /dev/null 2>&1
  e=$(now)
  echo "spack concretization alone for the same specs,$N,$(el "$s" "$e"),-,0,0,0"
done
echo DONE
