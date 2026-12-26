#!/bin/sh
# eb-local POSIX delegation shim
# Site acceptance: the development tasks of the how-to "Compile your code
# against EESSI" (C with FFTW and OpenMP, MPI, CMake against GSL, a Python
# venv, setuptools, meson-python and scikit-build-core extensions, R
# packages), done with eb-local on EESSI 2026.06.
#
#   EB_LOCAL_TEST_ROOT=DIR [EB_LOCAL_BIN=eb-local] tests/site/dev-tasks.sh
#
# DIR holds eb-local.conf (the site configuration) and receives eessi/ and
# work/; remove it afterwards. Each task runs in a fresh subshell from a purged
# module environment. Every program is then run with env -i (no modules, no
# LD_LIBRARY_PATH), and its run path must point into EESSI, so a pass cannot
# come from host libraries. Needs network access for pip and CRAN.

case $0 in
    */*) shim=$0 ;;
    *)
        if [ -e "./$0" ] || [ -L "./$0" ]; then
            shim=./$0
        else
            shim=$(command -v -- "$0" 2>/dev/null)
        fi
        ;;
esac

if [ -x /usr/bin/readlink ]; then
    readlink_cmd=/usr/bin/readlink
elif [ -x /bin/readlink ]; then
    readlink_cmd=/bin/readlink
else
    readlink_cmd=$(command -v readlink 2>/dev/null)
fi
real_shim=$("$readlink_cmd" -f -- "$shim" 2>/dev/null) || {
    printf '%s\n' "dev-tasks.sh: cannot resolve the real path of the shell shim $shim" >&2
    exit 127
}
real_dir=${real_shim%/*}
root=$("$readlink_cmd" -f -- "$real_dir/../.." 2>/dev/null) || root=$real_dir/../..
zig_bin=$root/zig-out/bin/eb-local

is_delegation_shim()
{
    marker_lines=0
    while IFS= read -r marker_line; do
        [ "$marker_line" = "# eb-local POSIX delegation shim" ] && return 0
        marker_lines=$((marker_lines + 1))
        [ "$marker_lines" -lt 4 ] || break
    done < "$1"
    return 1
}

delegate()
{
    EB_LOCAL_SITE_SHIM=$real_shim
    export EB_LOCAL_SITE_SHIM
    target=$1
    shift
    exec "$target" __site dev-tasks "$@"
}

if [ -x "$zig_bin" ] && [ ! -d "$zig_bin" ]; then
    delegate "$zig_bin" "$@"
fi

for named in "${EB_LOCAL_SITE_BIN-}" "${EB_LOCAL_BIN-}"; do
    if [ -n "$named" ] && [ -x "$named" ] && [ ! -d "$named" ]; then
        delegate "$named" "$@"
    fi
done

searched=
path_left=${PATH-}
while :; do
    case $path_left in
        *:*) dir=${path_left%%:*}; path_left=${path_left#*:}; last=false ;;
        *) dir=$path_left; path_left=; last=true ;;
    esac
    [ -n "$dir" ] || dir=.
    if absolute_dir=$(unset CDPATH; cd -P -- "$dir" 2>/dev/null && pwd); then
        :
    else
        case $dir in
            /*) absolute_dir=$dir ;;
            *) absolute_dir=$PWD/$dir ;;
        esac
    fi
    searched="${searched}
  PATH directory: $absolute_dir"
    candidate=$absolute_dir/eb-local
    if [ -x "$candidate" ] && [ ! -d "$candidate" ] &&
        ! is_delegation_shim "$candidate"; then
        delegate "$candidate" "$@"
    fi
    [ "$last" = false ] || break
done

printf '%s\n' \
    "dev-tasks.sh: Zig binary not found" \
    "  real script directory: $real_dir" \
    "  Zig build: $zig_bin${searched}" >&2
exit 127
