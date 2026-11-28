#!/bin/bash
# Site acceptance for a static link and a cvmfsexec mountrepo mount.
# The builds run inside `cvmfsexec software.eessi.io`. The programs then run
# with env -i, outside that namespace. mountrepo is checked after that, and
# unmounted before the script exits.
#
#   EB_LOCAL_TEST_ROOT=DIR EB_LOCAL_BIN=eb-local CVMFSEXEC=DIR \
#       bash tests/site/static-dev.sh
#
# CVMFSEXEC is a cvmfsexec checkout whose dist/ was made with the fuse3-libs
# URL pointed at AlmaLinux BaseOS. mountrepo needs fusermount3.
set -o pipefail
T=${EB_LOCAL_TEST_ROOT:?set EB_LOCAL_TEST_ROOT to a scratch directory}
EL=${EB_LOCAL_BIN:?set EB_LOCAL_BIN to the eb-local program}
CV=${CVMFSEXEC:?set CVMFSEXEC to a cvmfsexec checkout}
export CVMFS_HTTP_PROXY="${CVMFS_HTTP_PROXY:-DIRECT}"
W=$T/work
rm -rf "$W"
mkdir -p "$W/src/hello-rs/src"
cat > "$W/src/hello.c" << 'EOF'
#include <stdio.h>
int main(void) { puts("hello-c"); return 0; }
EOF
cat > "$W/src/hello.cc" << 'EOF'
#include <iostream>
int main() { std::cout << "hello-cxx\n"; return 0; }
EOF
cat > "$W/src/hello-rs/Cargo.toml" << 'EOF'
[package]
name = "hello"
version = "0.1.0"
edition = "2021"
EOF
cat > "$W/src/hello-rs/src/main.rs" << 'EOF'
fn main() { println!("hello-rs"); }
EOF
pass=0
fail=0
task() {
    local name="$1"
    shift
    if "$@" > "$W/$name.log" 2>&1; then
        echo "PASS $name"
        pass=$((pass + 1))
    else
        echo "FAIL $name (see $W/$name.log)"
        tail -8 "$W/$name.log" | sed 's/^/    /'
        fail=$((fail + 1))
    fi
}
ns() {
    (cd "$CV" && ./cvmfsexec software.eessi.io -- "$@")
}

task c-exec ns bash -c "
eval \"\$($EL dev --static GCCcore/15.2.0)\" || exit 1
set -e
gcc -O2 -o '$W/hello-c' '$W/src/hello.c'
g++ -O2 -o '$W/hello-cxx' '$W/src/hello.cc'
$EL check --static '$W/hello-c' '$W/hello-cxx'
"
task c-pie ns bash -c "
eval \"\$($EL dev --static=pie GCCcore/15.2.0)\" || exit 1
set -e
gcc -O2 -o '$W/hello-pie' '$W/src/hello.c'
$EL check --static '$W/hello-pie'
"
task rust ns bash -c "
eval \"\$($EL dev --static Rust/1.94.1-GCCcore-15.2.0)\" || exit 1
set -e
cd '$W/src/hello-rs'
cargo build --release
cp -f target/release/hello '$W/hello-rs'
$EL check --static '$W/hello-rs'
"
task doctor-namespace ns bash -c "set -e; $EL doctor --cvmfs | grep -F 'mount kind is a cvmfsexec namespace'"
task outside-runs bash -c "
set -e
cd '$W'
for b in hello-c hello-cxx hello-pie hello-rs; do
  readelf -lW \$b | grep -E 'INTERP|Requesting' && exit 1
  readelf -dW \$b | grep -E 'NEEDED|RPATH|RUNPATH' && exit 1
  env -i PATH=/usr/bin:/bin ./\$b >/dev/null
done
"
task mountrepo bash -c "
set -e
cd '$CV'
trap './umountrepo software.eessi.io || true; ./umountrepo cvmfs-config.cern.ch || true' EXIT
./mountrepo cvmfs-config.cern.ch
./mountrepo software.eessi.io
repo='$CV/dist/cvmfs/software.eessi.io'
EESSI_CVMFS_REPO=\$repo $EL doctor --cvmfs | grep -F 'mount kind is mountrepo'
set +e
EESSI_CVMFS_REPO=\$repo $EL env >/dev/null
ec=\$?
set -e
test \$ec -eq 2
set +e
EESSI_CVMFS_REPO=\$repo $EL dev GCCcore/15.2.0 >/dev/null
ec=\$?
set -e
test \$ec -eq 2
"

echo "$pass passed, $fail failed"
test "$fail" -eq 0
