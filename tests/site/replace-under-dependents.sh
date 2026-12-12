#!/bin/bash
# Replace one shared library under N dependents that are already built, three
# ways: eb-local rebind, patchelf and sed by hand, and Nixpkgs
# replaceDependencies. Prints one CSV line for each run.
#
#   replace-under-dependents.sh EB_LOCAL WORKDIR
#
# Needs cc and patchelf; with nix and <nixpkgs> it also measures Nixpkgs. WORKDIR is created and holds the
# trees; replace-under-dependents.nix is read from beside this script.
set -u
EBL=$1
W=$2
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$W"
now() { date +%s.%N; }
el() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.3f", b-a}'; }
fixture() { # N DIR -> trees built against the base copy
  local N=$1 F=$2
  if [ -d "$F" ]; then chmod -R u+w "$F"; rm -rf "$F"; fi
  REPO=$F/cvmfs/software.eessi.io
  B=$REPO/versions/2026.06/software/linux/x86_64/amd/zen4
  T=$F/projects/alice-materials-prefix/versions/2026.06/software/linux/x86_64/amd/zen4
  mkdir -p "$F/src" "$F/tmp" "$B/software/val/1.0/lib" "$B/software/val/1.0/easybuild" "$B/modules/all/val" "$T/software/val/.1.0.g1/lib" "$T/modules/all/val"
  : > "$F/site.toml"; chmod 600 "$F/site.toml"
  printf 'int val(void) { return 1; }\n' > "$F/src/val1.c"
  printf 'int val(void) { return 2; }\n' > "$F/src/val2.c"
  cc -shared -fPIC -Wl,-soname,libval.so.1 -o "$B/software/val/1.0/lib/libval.so.1" "$F/src/val1.c"
  cc -shared -fPIC -Wl,-soname,libval.so.1 -o "$T/software/val/.1.0.g1/lib/libval.so.1" "$F/src/val2.c"
  printf -- '-- module\n' > "$B/modules/all/val/1.0.lua"
  printf '#include <stdio.h>\nint val(void);\nint main(void) { printf("val %%d\\n", val()); return 0; }\n' > "$F/src/t.c"
  mkdir -p "$F/build"
  cc -o "$F/build/tool" "$F/src/t.c" "$B/software/val/1.0/lib/libval.so.1" -Wl,--disable-new-dtags -Wl,-rpath,"$B/software/val/1.0/lib"
  for i in $(seq 1 "$N"); do
    local r=$T/software/tool$i/1.0
    mkdir -p "$r/bin" "$r/lib/pkgconfig" "$r/easybuild" "$T/modules/all/tool$i"
    cp "$F/build/tool" "$r/bin/tool"
    printf 'Name: tool\nVersion: 1.0\nDescription: tool\nLibs: -L%s/lib -lval\n' "$B/software/val/1.0" > "$r/lib/pkgconfig/tool.pc"
    printf -- '-- module\n' > "$T/modules/all/tool$i/1.0.lua"
  done
  ln -s "$T/software/val/.1.0.g1" "$T/software/val/1.0"
  printf 'local root = "%s"\nprepend_path("LD_LIBRARY_PATH", pathJoin(root, "lib"))\n' "$T/software/val/1.0" > "$T/modules/all/val/1.0.lua"
}
ebl() { env -i PATH=/usr/bin:/bin HOME="$F" TMPDIR="$F/tmp" EB_LOCAL_CONFIG="$F/site.toml" EB_LOCAL_PREFIX="$F/projects/alice-materials-prefix" EESSI_CVMFS_REPO="$REPO" EESSI_VERSION=2026.06 EESSI_SOFTWARE_SUBDIR=x86_64/amd/zen4 "$EBL" "$@"; }
loads2() { local ok=0; for i in $(seq 1 "$1"); do [ "$(env -i "$T/software/tool$i/1.0/bin/tool")" = "val 2" ] && ok=$((ok+1)); done; echo $ok; }
NIX=; command -v nix-build >/dev/null 2>&1 && NIX=1
nixv="no nix; its rows are left out"
[ -n "$NIX" ] && nixv="nix $(nix --version | awk '{print $3}'); nixpkgs $(nix-instantiate --eval -E '(import <nixpkgs> {}).lib.version' | tr -d '"')"
echo "host: $(uname -m), $(nproc) cpus; $($EBL --version); $(patchelf --version); $nixv; $(stat -f -c %T "$W") file system"
echo "method,N,rep,seconds,dependents_that_load_the_replacement,files_written,bytes_written,new_copies_of_dependents"
SALT=$(date +%s)
for N in 10 100 1000; do
  F=$W/fx-$N
  for rep in 1 2 3; do
    fixture "$N" "$F"
    s=$(now); ebl rebind val/1.0 > "$F/rebind.out" 2>&1; rc=$?; e=$(now)
    [ "$rc" -eq 0 ] || head -5 "$F/rebind.out" >&2
    bytes=$(find "$T/software" -path '*/tool*' -type f \( -name tool -o -name tool.pc \) -printf '%s\n' | awk '{s+=$1} END{print s}')
    echo "eb-local rebind (rc $rc),$N,$rep,$(el "$s" "$e"),$(loads2 "$N"),$((2*N)),$bytes,0"
    s=$(now); ln -sfn "$B/software/val/1.0" "$T/software/val/1.0.tmp" && mv -T "$T/software/val/1.0.tmp" "$T/software/val/1.0"; e=$(now)
    back=0; for i in $(seq 1 "$N"); do [ "$(env -i "$T/software/tool$i/1.0/bin/tool")" = "val 1" ] && back=$((back+1)); done
    echo "link switch after rebind (on the base again: $back),$N,$rep,$(el "$s" "$e"),-,1,0,0"
    fixture "$N" "$F"
    s=$(now)
    for i in $(seq 1 "$N"); do
      patchelf --set-rpath "$T/software/val/1.0/lib" "$T/software/tool$i/1.0/bin/tool"
      sed -i "s#$B/software/val/1.0#$T/software/val/1.0#g" "$T/software/tool$i/1.0/lib/pkgconfig/tool.pc"
    done
    e=$(now)
    echo "patchelf and sed by hand,$N,$rep,$(el "$s" "$e"),$(loads2 "$N"),$((2*N)),$bytes,0"
    [ -n "$NIX" ] || continue
    A=(--arg n "$N" --argstr salt "$SALT-$N-$rep")
    nix-build "$HERE/replace-under-dependents.nix" "${A[@]}" -A orig -o "$W/orig-$N" -j 8 > "$W/nix-orig-$N.log" 2>&1
    nix-build "$HERE/replace-under-dependents.nix" "${A[@]}" -A new -o "$W/new-$N" -j 8 >> "$W/nix-orig-$N.log" 2>&1
    s=$(now); nix-build "$HERE/replace-under-dependents.nix" "${A[@]}" -A grafted -o "$W/grafted-$N" -j 8 > "$W/nix-graft-$N.log" 2>&1; rc=$?; e=$(now)
    ok=0; for i in $(seq 0 $((N-1))); do "$W/grafted-$N/tool$i/bin/tool" 2>/dev/null | grep -q '^val 2 ' && ok=$((ok+1)); done
    paths=$(for i in $(seq 0 $((N-1))); do readlink -f "$W/grafted-$N/tool$i"; done | sort -u)
    copies=$(echo "$paths" | wc -l)
    nbytes=$(echo "$paths" | xargs du -sb | awk '{s+=$1} END{print s}')
    nfiles=$(echo "$paths" | xargs -I{} find {} -type f | wc -l)
    echo "nixpkgs replaceDependencies (rc $rc),$N,$rep,$(el "$s" "$e"),$ok,$nfiles,$nbytes,$copies"
  done
done
echo DONE
