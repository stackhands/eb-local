#!/bin/sh
# eb-local POSIX delegation shim
# Site acceptance for a static link and a cvmfsexec mountrepo mount.
# The builds run inside `cvmfsexec software.eessi.io`. The programs then run
# with env -i, outside that namespace. mountrepo is checked after that, and
# unmounted before the script exits.
#
#   EB_LOCAL_TEST_ROOT=DIR EB_LOCAL_BIN=eb-local CVMFSEXEC=DIR \
#       tests/site/static-dev.sh
#
# CVMFSEXEC is a cvmfsexec checkout whose dist/ was made with the fuse3-libs
# URL pointed at AlmaLinux BaseOS. mountrepo needs fusermount3.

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
    printf '%s\n' "static-dev.sh: cannot resolve the real path of the shell shim $shim" >&2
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
    exec "$target" __site static-dev "$@"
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
    "static-dev.sh: Zig binary not found" \
    "  real script directory: $real_dir" \
    "  Zig build: $zig_bin${searched}" >&2
exit 127
