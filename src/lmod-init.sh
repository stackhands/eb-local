if ! type module >/dev/null 2>&1; then
    if [ -n "${ZSH_VERSION-}" ]; then
        eb_local_shell=zsh
    elif [ -n "${BASH_VERSION-}" ]; then
        eb_local_shell=bash
    else
        eb_local_shell=sh
    fi
    eb_local_profile_init=
    if [ "$eb_local_shell" = bash ]; then
        eb_local_profile_init=/etc/profile.d/lmod.sh
    fi
    # One path segment. A slash or `..` would source a file outside the repository.
    eb_local_eessi_ver=${EESSI_VERSION:-2026.06}
    case "$eb_local_eessi_ver" in
        *[!A-Za-z0-9._-]*|*..*|.*) eb_local_eessi_ver= ;;
    esac
    case "${EESSI_CVMFS_REPO-}" in
        *..*) eb_local_eessi_ver= ;;
    esac
    eb_local_eessi_init=
    if [ -n "$eb_local_eessi_ver" ]; then
        eb_local_eessi_init="${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}/versions/${eb_local_eessi_ver}/init/lmod/$eb_local_shell"
    fi
    # An explicit LMOD_PKG is the init the caller named. When it is unset, the
    # repository init comes before the host default, which does not know that
    # repository and would hide it. A package path with `..` is not sourced.
    eb_local_pkg=${LMOD_PKG-}
    case $eb_local_pkg in
        *'
'*|*..*) eb_local_pkg= ;;
    esac
    eb_local_host_init="${eb_local_pkg:-/usr/share/lmod/lmod}/init/$eb_local_shell"
    if [ -n "$eb_local_pkg" ]; then
        eb_local_first="$eb_local_host_init"
        eb_local_second="$eb_local_eessi_init"
    else
        eb_local_first="$eb_local_eessi_init"
        eb_local_second="$eb_local_host_init"
    fi
    for eb_local_init in "$eb_local_first" "$eb_local_second" "$eb_local_profile_init"; do
        # shellcheck source=/dev/null
        if [ -n "$eb_local_init" ] && [ -f "$eb_local_init" ] && [ -r "$eb_local_init" ]; then
            . "$eb_local_init" >/dev/null || :
            type module >/dev/null 2>&1 && break
        fi
    done
    unset eb_local_init eb_local_profile_init eb_local_shell eb_local_eessi_ver eb_local_eessi_init \
        eb_local_pkg eb_local_host_init eb_local_first eb_local_second
fi
