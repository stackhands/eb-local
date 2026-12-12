#!/bin/bash
# One library replaced under N built dependents with a Guix graft.
#   guix-graft-under-dependents.sh WORKDIR [N...]
# Needs a working guix (daemon running). guix-bench.scm is read from beside this script.
set -u
W=$1; shift
SIZES=("$@"); [ "${#SIZES[@]}" -gt 0 ] || SIZES=(10 100 1000)
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$W"
now() { date +%s.%N; }
el() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.3f", b-a}'; }
echo "host: $(uname -m), $(nproc) cpus; $(guix --version | head -1); $(guix describe 2>/dev/null | tr '\n' ' ')"
echo "method,N,rep,seconds,dependents_that_load_the_replacement,files_in_new_outputs,bytes_in_new_outputs,new_copies_of_dependents"
SALT0=$(date +%s)
for N in "${SIZES[@]}"; do
  for rep in 1 2 3; do
    export BENCH_N=$N BENCH_SALT="$SALT0-$N-$rep"
    # Originals, and the replacement library with everything its graft needs, built before the clock starts.
    if ! guix build --no-grafts -f "$HERE/guix-bench.scm" > "$W/orig-$N-$rep.out" 2> "$W/orig-$N-$rep.log"; then
      echo "originals failed"; tail -20 "$W/orig-$N-$rep.log"; exit 1; fi
    BENCH_N=1 BENCH_GRAFT=1 guix build -f "$HERE/guix-bench.scm" > /dev/null 2> "$W/warm-$N-$rep.log" || true
    # BENCH_N=1 grafts tool0 only, which also builds the replacement library; the timed run grafts all N
    # (tool0's graft is then already in the store, so N-1 new outputs are made inside the timed span).
    s=$(now)
    BENCH_GRAFT=1 guix build -f "$HERE/guix-bench.scm" > "$W/graft-$N-$rep.out" 2> "$W/graft-$N-$rep.log"; rc=$?
    e=$(now)
    ok=0; files=0; bytes=0; copies=0
    while read -r p; do
      [ -d "$p" ] || continue
      grep -qxF "$p" "$W/orig-$N-$rep.out" && continue
      copies=$((copies+1))
      [ "$(env -i "$p/bin/tool" 2>/dev/null)" = "val 2" ] && ok=$((ok+1))
      files=$((files + $(find "$p" -type f | wc -l)))
      bytes=$((bytes + $(du -sb "$p" | cut -f1)))
    done < "$W/graft-$N-$rep.out"
    echo "guix graft (rc $rc),$N,$rep,$(el "$s" "$e"),$ok,$files,$bytes,$copies"
  done
done
echo DONE
