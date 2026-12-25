//! Shell replay of the Zig launcher, printed by `--explain`.
//! A build and `eb-local eb` run the Zig launcher.
//! This text is not executed.

const std = @import("std");

/// The first lines of the shell replay `--explain` prints for a build.
pub const build_head =
    \\set -eo pipefail
    \\trap 'trap - INT; kill -s INT "$$"' INT
    \\stack=$1 extend=$2 install_var=$3 prefix=$4 mode=$5
    \\shift 5
    \\keep=(WORKING_DIR TMPDIR TMP TEMP EASYBUILD_BUILDPATH EASYBUILD_TMPDIR XDG_CACHE_HOME CARGO_HOME EASYBUILD_SOURCEPATH EASYBUILD_TMP_LOGDIR)
    \\declare -A saved
    \\for v in "${keep[@]}"; do saved[$v]=${!v}; done
    \\restore() { for v in "${keep[@]}"; do export "$v=${saved[$v]}"; done; }
    \\# A load that works fills stderr with the modules' own messages; one that
    \\# fails leaves Lmod's reason there, so only a failed load shows it.
    \\load() {
    \\    local err line
    \\    err=$(mktemp "${saved[EASYBUILD_TMPDIR]}/module-load.err.XXXXXX") || exit 1
    \\    chmod 600 "$err" || exit 1
    \\    if module load "$1" >/dev/null 2>"$err"; then rm -f "$err"; return; fi
    \\    echo "eb-local: could not load $1:" >&2
    \\    while IFS= read -r line; do echo "${line:+  $line}" >&2; done < "$err"
    \\    rm -f "$err"
    \\    exit 1
    \\}
    \\if ! type module >/dev/null 2>&1; then
    \\    if [ -n "${ZSH_VERSION-}" ]; then
    \\        eb_local_shell=zsh
    \\    elif [ -n "${BASH_VERSION-}" ]; then
    \\        eb_local_shell=bash
    \\    else
    \\        eb_local_shell=sh
    \\    fi
    \\    eb_local_profile_init=
    \\    if [ "$eb_local_shell" = bash ]; then
    \\        eb_local_profile_init=/etc/profile.d/lmod.sh
    \\    fi
    \\    # One path segment. A slash or `..` would source a file outside the repository.
    \\    # The letters are spelled out. A range follows the caller locale and would keep a version Zig refuses.
    \\    eb_local_eessi_ver=${EESSI_VERSION:-2026.06}
    \\    case "$eb_local_eessi_ver" in
    \\        *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]*|*..*|.*) eb_local_eessi_ver= ;;
    \\    esac
    \\    case "${EESSI_CVMFS_REPO-}" in
    \\        *..*) eb_local_eessi_ver= ;;
    \\    esac
    \\    eb_local_eessi_init=
    \\    if [ -n "$eb_local_eessi_ver" ]; then
    \\        eb_local_eessi_init="${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}/versions/${eb_local_eessi_ver}/init/lmod/$eb_local_shell"
    \\    fi
    \\    # An explicit LMOD_PKG is the init the caller named. When it is unset, the
    \\    # repository init comes before the host default, which does not know that
    \\    # repository and would hide it. A package path with `..` is not sourced.
    \\    eb_local_pkg=${LMOD_PKG-}
    \\    case $eb_local_pkg in
    \\        *'
    \\'*|*..*) eb_local_pkg= ;;
    \\    esac
    \\    eb_local_host_init="${eb_local_pkg:-/usr/share/lmod/lmod}/init/$eb_local_shell"
    \\    if [ -n "$eb_local_pkg" ]; then
    \\        eb_local_first="$eb_local_host_init"
    \\        eb_local_second="$eb_local_eessi_init"
    \\    else
    \\        eb_local_first="$eb_local_eessi_init"
    \\        eb_local_second="$eb_local_host_init"
    \\    fi
    \\    eb_local_tried_1=${eb_local_first:-absent}
    \\    eb_local_tried_2=${eb_local_second:-absent}
    \\    eb_local_tried_3=${eb_local_profile_init:-absent}
    \\    for eb_local_init in "$eb_local_first" "$eb_local_second" "$eb_local_profile_init"; do
    \\        # shellcheck source=/dev/null
    \\        if [ -n "$eb_local_init" ] && [ -f "$eb_local_init" ] && [ -r "$eb_local_init" ]; then
    \\            . "$eb_local_init" >/dev/null || :
    \\            type module >/dev/null 2>&1 && break
    \\        fi
    \\    done
    \\    unset eb_local_init eb_local_profile_init eb_local_shell eb_local_eessi_ver eb_local_eessi_init \
    \\        eb_local_pkg eb_local_host_init eb_local_first eb_local_second
    \\fi
    \\type module >/dev/null 2>&1 || {
    \\    echo "eb-local: no module command found; none of ${eb_local_tried_1:-absent}, ${eb_local_tried_2:-absent} or ${eb_local_tried_3:-absent} defined one" >&2
    \\    exit 1
    \\}
    \\unset eb_local_tried_1 eb_local_tried_2 eb_local_tried_3
    \\eb_local_stack=$stack
    \\if ! module is-avail "$eb_local_stack" >/dev/null 2>&1 &&
    \\    [ -d "${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}/init/modules" ]; then
    \\    module use "${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}/init/modules" || :
    \\fi
    \\# EESSI-extend reads the variables when it loads, so it is loaded fresh.
    \\module unload "$extend" >/dev/null 2>&1 || true
;

/// The last lines of the shell replay `--explain` prints for a build.
pub const build_tail =
    \\if [ ! -r /etc/ssl/certs/ca-certificates.crt ]; then
    \\    for _eb_local_ca in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem; do
    \\        if [ -r "$_eb_local_ca" ]; then
    \\            [ -n "${SSL_CERT_FILE-}" ] || export SSL_CERT_FILE="$_eb_local_ca"
    \\            [ -n "${CARGO_HTTP_CAINFO-}" ] || export CARGO_HTTP_CAINFO="$_eb_local_ca"
    \\            break
    \\        fi
    \\    done
    \\    unset _eb_local_ca
    \\fi
    \\restore
    \\export "$install_var=$prefix"
    \\# Lmod finds every module of a load before it loads any; the extension
    \\# is on MODULEPATH only once the stack is loaded. The extension reads
    \\# WORKING_DIR and EASYBUILD_SOURCEPATH as it loads, so whatever the
    \\# stack module set, the paths go back first.
    \\load "$stack"
    \\restore
    \\# Tasks run with the CPU target eessi-arch-guard selects, which can be
    \\# below the one EESSI detects: on a CPU without a flag GCC enables for the
    \\# detected target, the guard takes the next one. Where the guard is
    \\# installed, the build installs for its target, and a guard that cannot
    \\# select one stops the build. --strict restores in a private directory,
    \\# which the workspace is.
    \\if command -v eessi-arch-guard >/dev/null 2>&1; then
    \\    delta=$(EESSI_ARCH_GUARD_WORKDIR="${saved[EASYBUILD_BUILDPATH]%/build}" eessi-arch-guard --strict --shell) || {
    \\        echo "eb-local: eessi-arch-guard could not select this node's target; nothing was built" >&2
    \\        exit 1
    \\    }
    \\    eval "$delta"
    \\    restore
    \\fi
    \\load "$extend"
    \\restore
    \\# EESSI-extend chose the install path as it loaded. eb-local checked the
    \\# prefix's versions tree, lists it and cleans its logs of secrets, so an
    \\# install path anything else chose stops the build. An install variable
    \\# a load hook sets acts only on the next load.
    \\see='See "Where EESSI-extend installs": https://stackhands.github.io/eb-local/explanation/install-variables.html'
    \\for v in EESSI_USER_INSTALL EESSI_PROJECT_INSTALL EESSI_SITE_INSTALL EESSI_CVMFS_INSTALL; do
    \\    if [ "$v" = "$install_var" ]; then want=set:$prefix; else want=; fi
    \\    [ "${!v+set:${!v}}" = "$want" ] && continue
    \\    if [ -n "${!v+set}" ]; then what="set $v=${!v}"; else what="unset $v"; fi
    \\    echo "eb-local: loading $extend $what; this build still installs into $prefix, but a shell that loads EESSI-extend by hand keeps the change, and its next load installs elsewhere." >&2
    \\    echo "  A site Lmod hook that sets an install variable acts only on the next load. $see" >&2
    \\done
    \\for v in EASYBUILD_INSTALLPATH_SOFTWARE EASYBUILD_INSTALLPATH_MODULES; do
    \\    if [ -n "${!v+set}" ]; then
    \\        echo "eb-local: loading $extend set $v=${!v}, which would put part of the install outside $prefix/versions, the tree eb-local checked; nothing was built." >&2
    \\        echo "  A site Lmod hook or a changed EESSI-extend set it. $see" >&2
    \\        exit 2
    \\    fi
    \\done
    \\installpath=${EASYBUILD_INSTALLPATH-}
    \\if [[ /$installpath/ == */../* || $installpath != "$prefix"/versions/?* ]]; then
    \\    echo "eb-local: loading $extend set the install path to ${installpath:-nothing}, outside $prefix/versions, the tree eb-local checked; nothing was built." >&2
    \\    echo "  $install_var did not choose it: a site Lmod hook, a changed EESSI-extend, or a character such as - in EESSI_CVMFS_REPO, which EESSI-extend matches as a Lua pattern, did. $see" >&2
    \\    exit 2
    \\fi
    \\eb_local_link=$prefix
    \\while [[ -n $eb_local_link && $eb_local_link != / ]]; do
    \\    if [[ -L $eb_local_link ]]; then
    \\        echo "eb-local: the install path ${installpath} or ${prefix} is a symbolic link; nothing was built." >&2
    \\        exit 2
    \\    fi
    \\    eb_local_link=${eb_local_link%/*}
    \\done
    \\eb_local_link=$installpath
    \\while [[ -n $eb_local_link && $eb_local_link != / ]]; do
    \\    if [[ -L $eb_local_link ]]; then
    \\        echo "eb-local: the install path ${installpath} or ${prefix} is a symbolic link; nothing was built." >&2
    \\        exit 2
    \\    fi
    \\    eb_local_link=${eb_local_link%/*}
    \\done
    \\unset eb_local_link
    \\prefix_real=$(readlink -m -- "$prefix" 2>/dev/null || true)
    \\install_real=$(readlink -m -- "$installpath" 2>/dev/null || true)
    \\if [[ -z $prefix_real || -z $install_real || $install_real != "$prefix_real"/versions/?* ]]; then
    \\    echo "eb-local: loading $extend set the install path to ${installpath:-nothing}, outside $prefix/versions, the tree eb-local checked; nothing was built." >&2
    \\    echo "  $install_var did not choose it: a site Lmod hook, a changed EESSI-extend, or a character such as - in EESSI_CVMFS_REPO, which EESSI-extend matches as a Lua pattern, did. $see" >&2
    \\    exit 2
    \\fi
    \\# The hooks of EESSI $EESSI_VERSION accept these toolchains besides foss and lfoss.
    \\if [ -n "${EB_LOCAL_SITE_TOOLCHAINS:-}" ]; then
    \\    [ -n "${EESSI_VERSION:-}" ] || { echo "eb-local: $stack set no EESSI_VERSION; cannot apply build.site_toolchains" >&2; exit 1; }
    \\    export "EESSI_SITE_TOP_LEVEL_TOOLCHAINS_${EESSI_VERSION//./_}=$EB_LOCAL_SITE_TOOLCHAINS"
    \\fi
    \\unset EB_LOCAL_SITE_TOOLCHAINS
    \\echo "eb-local: installing into $prefix ($mode)"
    \\echo "eb-local: target $EESSI_SOFTWARE_SUBDIR${EESSI_ACCELERATOR_TARGET:+ + $EESSI_ACCELERATOR_TARGET}, build space ${saved[EASYBUILD_BUILDPATH]%/build}"
    \\# EasyBuild keeps the umask EESSI-extend sets for the install, 077 and the
    \\# sticky bit for a user one, 002 and the setgid bit for a project.
    \\# eb replaces this shell, so the program eb-local waits for, and passes
    \\# a signal on to, is EasyBuild, which writes the logs it then cleans.
    \\# --variant: a copy of the named easyconfig with the variant's block
    \\# appended, so only that easyconfig is built with the variant's flags and
    \\# its module version ends in the variant's name.
    \\if [ -n "${EB_LOCAL_VARIANT:-}" ]; then
    \\    # The letters are spelled out. A range follows the caller locale and would keep a variant Zig refuses.
    \\    case $EB_LOCAL_VARIANT in
    \\        *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+-]*|""|-*|.*) echo "eb-local: variant name must be one path component" >&2; exit 2 ;;
    \\    esac
    \\    [ "${#EB_LOCAL_VARIANT}" -le 32 ] || { echo "eb-local: variant name must be one path component" >&2; exit 2; }
    \\    vdir="${saved[EASYBUILD_BUILDPATH]%/build}/variant"
    \\    mkdir -p "$vdir"
    \\    ec=$1
    \\    shift
    \\    if [[ $ec == */* ]]; then
    \\        base=$ec
    \\    else
    \\        base="$vdir/base.eb"
    \\        eb --copy-ec "$ec" "$base" >/dev/null || {
    \\            echo "eb-local: eb found no easyconfig $ec to make the $EB_LOCAL_VARIANT variant of; nothing was built" >&2
    \\            exit 1
    \\        }
    \\    fi
    \\    out="$vdir/${ec##*/}"
    \\    out="${out%.eb}-$EB_LOCAL_VARIANT.eb"
    \\    { cat "$base"; printf '\n%s\n' "$EB_LOCAL_VARIANT_BLOCK"; } > "$out"
    \\    echo "eb-local: building the $EB_LOCAL_VARIANT variant from $out; its module version ends in -$EB_LOCAL_VARIANT"
    \\    set -- "$out" "$@"
    \\fi
    \\unset EB_LOCAL_VARIANT EB_LOCAL_VARIANT_BLOCK
    \\# --cpu-target: EasyBuild runs the site's hooks and one more rule (the
    \\# GROMACS SIMD level follows the target). When the build presents another
    \\# CPU, every detector the build uses must name the target before eb starts.
    \\if [ -n "${EB_LOCAL_CPU_TARGET:-}" ]; then
    \\    export EB_LOCAL_BASE_HOOKS=${EASYBUILD_HOOKS-}
    \\    export EASYBUILD_HOOKS=$EB_LOCAL_HOOKS_FILE
    \\    case ${EB_LOCAL_MASK_ROUTE:-} in
    \\        cpuid | kvm | tcg)
    \\            pf_fd=no
    \\            [ -d /dev/fd ] && pf_fd=yes
    \\            pf_ad=$(env -u EESSI_SOFTWARE_SUBDIR_OVERRIDE bash "${EESSI_INIT_DIR_PATH:-${EESSI_PREFIX:-/nonexistent}/init}/eessi_archdetect.sh" cpupath 2>/dev/null) || pf_ad=
    \\            pf_sp=$(python3 -c 'import archspec.cpu as c; print(c.host())' 2>/dev/null) || pf_sp=
    \\            case $EB_LOCAL_CPU_TARGET in
    \\                aarch64/*) pf_flag=-mcpu pf_key=-mcpu= ;;
    \\                *) pf_flag=-march pf_key=-march= ;;
    \\            esac
    \\            pf_gcc=$(gcc "$pf_flag=native" -Q --help=target 2>/dev/null | awk -v k="$pf_key" '$1 == k { v = $2 } END { print v }') || pf_gcc=
    \\            # The cpuid route compiles a probe; a virtual machine's CPUID is the
    \\            # guest's own, so its vendor is what /proc/cpuinfo reports there.
    \\            if [ "$EB_LOCAL_MASK_ROUTE" = cpuid ]; then
    \\                pf_probe=$("${EB_LOCAL_PROBE:-/nonexistent}" 2>/dev/null) || pf_probe=
    \\            else
    \\                pf_probe=vendor=$(sed -n 's/^vendor_id[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | head -n 1)
    \\            fi
    \\            pf_allow=
    \\            [ "${EB_LOCAL_ALLOW_ARCHSPEC:-}" = 1 ] && pf_allow=allow-archspec
    \\            "$EB_LOCAL_SELF" __mask-preflight "$EB_LOCAL_CPU_TARGET" "$EB_LOCAL_MASK_ROUTE" "$pf_fd" "$pf_ad" "$pf_sp" "$pf_gcc" "$pf_probe" ${pf_allow:+"$pf_allow"} || exit 1
    \\            ;;
    \\    esac
    \\fi
    \\eb_local_plan_check=${EB_LOCAL_PLAN_CHECK:-}
    \\if [[ -n $eb_local_plan_check ]]; then
    \\    case "$eb_local_plan_check" in
    \\        /*) ;;
    \\        *) echo "eb-local: EB_LOCAL_PLAN_CHECK must be an absolute path; nothing was built." >&2; exit 2 ;;
    \\    esac
    \\    case "$eb_local_plan_check" in
    \\        *..*) echo "eb-local: EB_LOCAL_PLAN_CHECK must not contain ..; nothing was built." >&2; exit 2 ;;
    \\    esac
    \\fi
    \\readonly eb_local_plan_check
    \\if [ ! -x "${eb_local_plan_check:-}" ]; then
    \\    if [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ] || [ -n "${EB_LOCAL_FWDCHECK_NAMES:-}" ] || [ -d "$installpath/software" ]; then
    \\        eb_local_need=
    \\        [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ] || [ -n "${EB_LOCAL_FWDCHECK_NAMES:-}" ] && eb_local_need=1
    \\        if [ -z "$eb_local_need" ]; then
    \\            for eb_local_dir in "$installpath"/software "$installpath"/modules "$installpath"/software/* "$installpath"/software/*/*; do
    \\                if [ -L "$eb_local_dir" ]; then eb_local_need=1; break; fi
    \\            done
    \\        fi
    \\        if [ -n "$eb_local_need" ]; then
    \\            echo "eb-local: ${EB_LOCAL_PLAN_CHECK:-this eb-local} cannot be run, so the forwarder checks cannot be made; nothing was built." >&2
    \\            exit 2
    \\        fi
    \\    fi
    \\else
    \\    eb_local_filter=$("$eb_local_plan_check" __plan-check --guard --installpath "$installpath" -- "$@") || exit $?
    \\    if [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ]; then
    \\        export EASYBUILD_RPATH_FILTER=$eb_local_filter
    \\    fi
    \\fi
    \\unset eb_local_need eb_local_dir eb_local_filter
    \\unset EB_LOCAL_RPATH_FILTER_ADD EB_LOCAL_PLAN_CHECK EB_LOCAL_FWDCHECK_NAMES EB_LOCAL_FWDCHECK_MISSING EB_LOCAL_FWDCHECK_REPO EB_LOCAL_FWDCHECK_TREES
    \\# An eb from an isolated install (uv tool, pipx) stands beside the only
    \\# python that imports easybuild, and its launcher searches PATH instead.
    \\if [ -z "${EB_PYTHON:-}" ]; then
    \\    eb_launcher=$(command -v eb 2>/dev/null) || eb_launcher=
    \\    if [ -n "$eb_launcher" ]; then
    \\        eb_launcher=$(readlink -f "$eb_launcher" 2>/dev/null) || eb_launcher=
    \\        eb_beside=${eb_launcher%/*}/python
    \\        if [ -n "$eb_launcher" ] && [ -x "$eb_beside" ] && "$eb_beside" -c 'import easybuild.main' 2>/dev/null; then
    \\            export EB_PYTHON=$eb_beside
    \\        fi
    \\    fi
    \\fi
    \\trap - INT
    \\# A take over runs the program EB_LOCAL_RUN_TOOL names, with the arguments given.
    \\if [ -n "${EB_LOCAL_RUN_TOOL:-}" ]; then
    \\    eb_local_run_tool=$EB_LOCAL_RUN_TOOL
    \\    unset EB_LOCAL_RUN_TOOL
    \\    exec "$eb_local_run_tool" "$@"
    \\fi
    \\exec eb "$@"
;

/// The shell replay `--explain` prints for `eb-local eb`.
pub const extend_script =
    \\set -eo pipefail
    \\trap 'trap - INT; kill -s INT "$$"' INT
    \\unset EB_LOCAL_EESSI_EXTEND || true
    \\umask_bits=$1
    \\mode=$2
    \\extend_module=$3
    \\shift 3
    \\repo=${EESSI_CVMFS_REPO:-/cvmfs/software.eessi.io}
    \\while [[ $repo == */ ]]; do repo=${repo%/}; done
    \\ver=${EESSI_VERSION:-2026.06}
    \\# The letters are spelled out. A range follows the caller locale and would keep a version Zig refuses.
    \\case "$ver" in
    \\  *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]*|*..*) echo "eb-local: EESSI_VERSION must be one version segment; eb was not run." >&2; exit 2 ;;
    \\esac
    \\case "$repo" in
    \\  *..*) echo "eb-local: EESSI_CVMFS_REPO must not contain ..; eb was not run." >&2; exit 2 ;;
    \\esac
    \\init=${repo}/versions/${ver}/init/lmod/bash
    \\if [[ ! -e $init ]]; then
    \\  echo "eb-local: missing ${init}, the EESSI init; eb was not run." >&2
    \\  echo "  Set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere." >&2
    \\  exit 2
    \\elif [[ ! -f $init || ! -r $init ]]; then
    \\  echo "eb-local: cannot read ${init}, the EESSI init; eb was not run." >&2
    \\  echo "  Set EESSI_CVMFS_REPO or EESSI_VERSION if EESSI is elsewhere." >&2
    \\  exit 2
    \\elif [[ -L $init ]]; then
    \\  echo "eb-local: ${init} is a symbolic link; eb was not run." >&2
    \\  exit 2
    \\fi
    \\init_real=$(readlink -f -- "$init" 2>/dev/null) || init_real=
    \\if [[ -z $init_real || $init_real != "$init" ]]; then
    \\  echo "eb-local: ${init} does not resolve to itself inside the EESSI repository; eb was not run." >&2
    \\  exit 2
    \\fi
    \\case "$init_real" in
    \\  "$repo"/versions/*/init/lmod/bash) ;;
    \\  *) echo "eb-local: ${init} is not an EESSI init; eb was not run." >&2; exit 2 ;;
    \\esac
    \\# shellcheck disable=SC1090
    \\source "$init"
    \\# The command supplies the configured prefix's durable source directory
    \\# only when the caller did not export one. Set it after the init so an
    \\# initializer cannot send default sources back to /tmp/$USER, but never
    \\# replace an EASYBUILD_SOURCEPATH inherited from the caller.
    \\if [[ -n ${EBLOCAL_EB_SOURCEPATH:-} ]]; then
    \\  if [[ -z ${EASYBUILD_SOURCEPATH+x} ]]; then
    \\    export EASYBUILD_SOURCEPATH=$EBLOCAL_EB_SOURCEPATH
    \\  fi
    \\  unset EBLOCAL_EB_SOURCEPATH
    \\fi
    \\# The module sets EASYBUILD_UMASK (077 and the sticky bit for a user
    \\# prefix, 002 with the setgid bit for a project, 022 for site and
    \\# cvmfs). The process umask matches, for the user prefix created here
    \\# and for files eb creates outside that setting. No --umask is added,
    \\# so the module's value stands, and so do its hooks.
    \\umask "$umask_bits"
    \\# A named user prefix must exist or the module refuses to load. With
    \\# no install variable set, export nothing: the module uses $HOME/eessi
    \\# and does not require that directory yet. An empty value is set, so
    \\# it is not this default, and there is no path to create.
    \\if [[ $mode == user && -n ${EESSI_USER_INSTALL:-} ]]; then
    \\  if [[ -L $EESSI_USER_INSTALL ]]; then
    \\    echo "eb-local: EESSI_USER_INSTALL=${EESSI_USER_INSTALL} is a symbolic link; eb was not run." >&2
    \\    exit 2
    \\  fi
    \\  eb_local_anc=$EESSI_USER_INSTALL
    \\  while [[ -n $eb_local_anc && $eb_local_anc != / ]]; do
    \\    if [[ -L $eb_local_anc ]]; then
    \\      echo "eb-local: EESSI_USER_INSTALL=${EESSI_USER_INSTALL} has a symbolic link at ${eb_local_anc}; eb was not run." >&2
    \\      exit 2
    \\    fi
    \\    eb_local_anc=${eb_local_anc%/*}
    \\  done
    \\  if [[ -e $EESSI_USER_INSTALL && ! -d $EESSI_USER_INSTALL ]]; then
    \\    echo "eb-local: EESSI_USER_INSTALL=${EESSI_USER_INSTALL} is not a directory; eb was not run." >&2
    \\    exit 2
    \\  fi
    \\  if ! mkdir_err=$(mkdir -p -- "$EESSI_USER_INSTALL" 2>&1); then
    \\    echo "eb-local: cannot create EESSI_USER_INSTALL=${EESSI_USER_INSTALL} (${mkdir_err#mkdir: }); eb was not run." >&2
    \\    exit 2
    \\  fi
    \\fi
    \\if [ ! -r /etc/ssl/certs/ca-certificates.crt ]; then
    \\    for _eb_local_ca in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem; do
    \\        if [ -r "$_eb_local_ca" ]; then
    \\            [ -n "${SSL_CERT_FILE-}" ] || export SSL_CERT_FILE="$_eb_local_ca"
    \\            [ -n "${CARGO_HTTP_CAINFO-}" ] || export CARGO_HTTP_CAINFO="$_eb_local_ca"
    \\            break
    \\        fi
    \\    done
    \\    unset _eb_local_ca
    \\fi
    \\unset RUSTC_WRAPPER CARGO_BUILD_RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER RUSTFLAGS CARGO_ENCODED_RUSTFLAGS \
    \\  CMAKE_C_COMPILER_LAUNCHER CMAKE_CXX_COMPILER_LAUNCHER CMAKE_Fortran_COMPILER_LAUNCHER || true
    \\# [A-Z] follows the caller locale. Turkish counts i as uppercase.
    \\_eb_local_cargo_names=$(env | LC_ALL=C awk -F= '/^CARGO_TARGET_[A-Z0-9_]*_(LINKER|RUSTFLAGS)=/{print $1}')
    \\if [ -n "${_eb_local_cargo_names}" ]; then
    \\  while IFS= read -r _eb_local_cargo_name; do
    \\    [ -n "${_eb_local_cargo_name}" ] || continue
    \\    case ${_eb_local_cargo_name} in
    \\      *[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*)
    \\        continue
    \\        ;;
    \\      CARGO_TARGET_*_LINKER|CARGO_TARGET_*_RUSTFLAGS)
    \\        unset "${_eb_local_cargo_name}"
    \\        ;;
    \\    esac
    \\  done <<EOF
    \\${_eb_local_cargo_names}
    \\EOF
    \\fi
    \\unset _eb_local_cargo_names _eb_local_cargo_name
    \\_triple=""
    \\if _host=$(rustc -vV 2>/dev/null); then
    \\  _triple=$(printf '%s\n' "$_host" | awk '/^host:/{print $2}')
    \\fi
    \\# [:lower:] and [:upper:] follow the caller locale. Turkish leaves i as i.
    \\_triple_env=$(printf %s "${_triple}" | LC_ALL=C tr '[:lower:]-' '[:upper:]_')
    \\# musl's CC is several words. Cargo wants one program path, so leave the linker unset.
    \\# CC is quoted. A space or a `$` in the value stays literal, for exec, pie and a dynamic dev.
    \\if [ "${EB_LOCAL_DEV_STATIC-}" = musl ]; then
    \\  unset LINKER
    \\else
    \\  export LINKER="${CC:-gcc}"
    \\  if [ -n "${_triple_env}" ]; then
    \\    export "CARGO_TARGET_${_triple_env}_LINKER=${CC:-gcc}"
    \\  fi
    \\fi
    \\if { [ "${EB_LOCAL_DEV_STATIC-}" = exec ] || [ "${EB_LOCAL_DEV_STATIC-}" = pie ]; } && [ -n "${_triple_env-}" ]; then
    \\  export "CARGO_TARGET_${_triple_env}_RUSTFLAGS=-C target-feature=+crt-static"
    \\fi
    \\_arch=$(uname -m)
    \\export PATH="${EESSI_EPREFIX:-${repo}/versions/${ver}/compat/linux/${_arch}}/usr/bin:${PATH}"
    \\# Where the module installs, read before it loads: below the tree a user
    \\# or project variable names, $HOME/eessi as Lmod's pathJoin makes it
    \\# with none set, the site tree for a site install, the EESSI tree for a
    \\# cvmfs one.
    \\case $mode in
    \\  user)
    \\    home=${HOME-}
    \\    while [[ $home == *//* ]]; do home=${home//\/\//\/}; done
    \\    root=${EESSI_USER_INSTALL:-${home%/}/eessi} from=EESSI_USER_INSTALL ;;
    \\  project) root=$EESSI_PROJECT_INSTALL from=EESSI_PROJECT_INSTALL ;;
    \\  site) root=${EESSI_SITE_SOFTWARE_PATH:-} from=EESSI_SITE_SOFTWARE_PATH ;;
    \\  *) root=${EESSI_SOFTWARE_PATH:-} from=EESSI_SOFTWARE_PATH ;;
    \\esac
    \\while [[ $root == *//* ]]; do root=${root//\/\//\/}; done
    \\[[ $root == / ]] || root=${root%/}
    \\readonly root from
    \\if [[ -n $root && -L $root ]]; then
    \\  echo "eb-local: ${from}=${root} is a symbolic link; eb was not run." >&2
    \\  exit 2
    \\fi
    \\see='See "Where EESSI-extend installs": https://stackhands.github.io/eb-local/explanation/install-variables.html'
    \\for v in EASYBUILD_INSTALLPATH_SOFTWARE EASYBUILD_INSTALLPATH_MODULES; do
    \\  if [[ -n ${!v+set} ]]; then
    \\    echo "eb-local: ${v}=${!v} is set in this shell and would put part of this install outside ${root}; nothing was built." >&2
    \\    echo "  Unset it: EasyBuild installs software and modules below the install path EESSI-extend sets. ${see}" >&2
    \\    exit 2
    \\  fi
    \\done
    \\installs=(EESSI_USER_INSTALL EESSI_PROJECT_INSTALL EESSI_SITE_INSTALL EESSI_CVMFS_INSTALL)
    \\declare -A was
    \\for v in "${installs[@]}"; do was[$v]=${!v+set:${!v}}; done
    \\if [[ -n ${EBLOCAL_EB_SITE_TOOLCHAINS:-} ]]; then
    \\  toolchains_var=EESSI_SITE_TOP_LEVEL_TOOLCHAINS_${ver//./_}
    \\  if [[ -z ${!toolchains_var+x} ]]; then
    \\    export "$toolchains_var=$EBLOCAL_EB_SITE_TOOLCHAINS"
    \\  fi
    \\  unset EBLOCAL_EB_SITE_TOOLCHAINS
    \\fi
    \\eb_frozen_plan=${EB_LOCAL_PLAN_CHECK:-}
    \\if [[ -n $eb_frozen_plan ]]; then
    \\  case "$eb_frozen_plan" in
    \\    /*) ;;
    \\    *) echo "eb-local: EB_LOCAL_PLAN_CHECK must be an absolute path; eb was not run." >&2; exit 2 ;;
    \\  esac
    \\  case "$eb_frozen_plan" in
    \\    *..*) echo "eb-local: EB_LOCAL_PLAN_CHECK must not contain ..; eb was not run." >&2; exit 2 ;;
    \\  esac
    \\fi
    \\readonly eb_frozen_plan
    \\# Load the configured EESSI-extend by its full name, with Lmod's
    \\# default matching: a site that sets LMOD_EXACT_MATCH=yes refuses a
    \\# bare name, and EESSI-extend loads EasyBuild by one.
    \\eb_frozen=
    \\eb_seen=$(command -v eb 2>/dev/null || true)
    \\case "$eb_seen" in
    \\  /*)
    \\    eb_real=$(readlink -f -- "$eb_seen" 2>/dev/null || true)
    \\    if [[ -n $eb_real && -f $eb_real && -x $eb_real ]]; then eb_frozen=$eb_real; fi
    \\    ;;
    \\esac
    \\readonly eb_frozen
    \\export LMOD_EXACT_MATCH=no
    \\module load "$extend_module"
    \\eb_local_plan_check=$eb_frozen_plan
    \\readonly eb_local_plan_check
    \\# An install variable a load hook sets acts only on the next load, so
    \\# this install is not moved by it; a shell that keeps it is.
    \\for v in "${installs[@]}"; do
    \\  [[ ${!v+set:${!v}} == "${was[$v]}" ]] && continue
    \\  if [[ -n ${!v+set} ]]; then what="set $v=${!v}"; else what="unset $v"; fi
    \\  echo "eb-local: loading EESSI-extend ${what}; this install still goes under ${root}, but a shell that loads EESSI-extend by hand keeps the change, and its next load installs elsewhere." >&2
    \\  echo "  A site Lmod hook that sets an install variable acts only on the next load. ${see}" >&2
    \\done
    \\for v in EASYBUILD_INSTALLPATH_SOFTWARE EASYBUILD_INSTALLPATH_MODULES; do
    \\  if [[ -n ${!v+set} ]]; then
    \\    echo "eb-local: loading EESSI-extend set ${v}=${!v}, which would put part of this install outside ${root}; nothing was built." >&2
    \\    echo "  A site Lmod hook or a changed EESSI-extend set it. ${see}" >&2
    \\    exit 2
    \\  fi
    \\done
    \\if [[ -z $root ]]; then
    \\  echo "eb-local: ${from} is empty or not set, so where a ${mode} install goes cannot be checked; nothing was built." >&2
    \\  echo "  The EESSI module that ${init} loads sets it: check that EESSI_CVMFS_REPO and EESSI_VERSION name the EESSI you mean. ${see}" >&2
    \\  exit 2
    \\fi
    \\installpath=${EASYBUILD_INSTALLPATH-}
    \\while [[ $installpath == *//* ]]; do installpath=${installpath//\/\//\/}; done
    \\[[ $installpath == / ]] || installpath=${installpath%/}
    \\root_prefix=${root%/}
    \\if [[ /$installpath/ == */../* || ( $installpath != "$root" && $installpath != "${root_prefix}"/* ) ]]; then
    \\  echo "eb-local: EESSI-extend set the install path to ${installpath:-nothing}, outside ${root}, where a ${mode} install goes; nothing was built." >&2
    \\  echo "  The install variable did not choose it: a site Lmod hook, a changed EESSI-extend, or a character such as - in EESSI_CVMFS_REPO, which EESSI-extend matches as a Lua pattern, did. ${see}" >&2
    \\  exit 2
    \\fi
    \\eb_local_link=$root
    \\while [[ -n $eb_local_link && $eb_local_link != / ]]; do
    \\  if [[ -L $eb_local_link ]]; then
    \\    echo "eb-local: the install path ${installpath} or ${root} is a symbolic link; nothing was built." >&2
    \\    exit 2
    \\  fi
    \\  eb_local_link=${eb_local_link%/*}
    \\done
    \\eb_local_link=$installpath
    \\while [[ -n $eb_local_link && $eb_local_link != / ]]; do
    \\  if [[ -L $eb_local_link ]]; then
    \\    echo "eb-local: the install path ${installpath} or ${root} is a symbolic link; nothing was built." >&2
    \\    exit 2
    \\  fi
    \\  eb_local_link=${eb_local_link%/*}
    \\done
    \\unset eb_local_link
    \\root_real=$(readlink -m -- "$root" 2>/dev/null || true)
    \\install_real=$(readlink -m -- "$installpath" 2>/dev/null || true)
    \\if [[ -z $root_real || -z $install_real || ( $install_real != "$root_real" && $install_real != "$root_real"/* ) ]]; then
    \\  echo "eb-local: the install path ${installpath:-nothing} resolves outside ${root}; nothing was built." >&2
    \\  exit 2
    \\fi
    \\if [ ! -x "${eb_local_plan_check:-}" ]; then
    \\    if [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ] || [ -n "${EB_LOCAL_FWDCHECK_NAMES:-}" ] || [ -d "$installpath/software" ]; then
    \\        eb_local_need=
    \\        [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ] || [ -n "${EB_LOCAL_FWDCHECK_NAMES:-}" ] && eb_local_need=1
    \\        if [ -z "$eb_local_need" ]; then
    \\            for eb_local_dir in "$installpath"/software "$installpath"/modules "$installpath"/software/* "$installpath"/software/*/*; do
    \\                if [ -L "$eb_local_dir" ]; then eb_local_need=1; break; fi
    \\            done
    \\        fi
    \\        if [ -n "$eb_local_need" ]; then
    \\            echo "eb-local: ${EB_LOCAL_PLAN_CHECK:-this eb-local} cannot be run, so the forwarder checks cannot be made; nothing was built." >&2
    \\            exit 2
    \\        fi
    \\    fi
    \\else
    \\    eb_local_filter=$("$eb_local_plan_check" __plan-check --guard --installpath "$installpath" -- "$@") || exit $?
    \\    if [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ]; then
    \\        export EASYBUILD_RPATH_FILTER=$eb_local_filter
    \\    fi
    \\fi
    \\unset eb_local_need eb_local_dir eb_local_filter
    \\unset EB_LOCAL_RPATH_FILTER_ADD EB_LOCAL_PLAN_CHECK EB_LOCAL_FWDCHECK_NAMES EB_LOCAL_FWDCHECK_MISSING EB_LOCAL_FWDCHECK_REPO EB_LOCAL_FWDCHECK_TREES
    \\# An eb from an isolated install (uv tool, pipx) stands beside the only
    \\# python that imports easybuild, and its launcher searches PATH instead.
    \\if [ -z "${EB_PYTHON:-}" ]; then
    \\  eb_launcher=$(command -v eb 2>/dev/null) || eb_launcher=
    \\  if [ -n "$eb_launcher" ]; then
    \\    eb_launcher=$(readlink -f "$eb_launcher" 2>/dev/null) || eb_launcher=
    \\    eb_beside=${eb_launcher%/*}/python
    \\    if [ -n "$eb_launcher" ] && [ -x "$eb_beside" ] && "$eb_beside" -c 'import easybuild.main' 2>/dev/null; then
    \\      export EB_PYTHON=$eb_beside
    \\    fi
    \\  fi
    \\fi
    \\trap - INT
    \\eb_exec=${eb_frozen:-}
    \\if [[ -z $eb_exec ]]; then
    \\  eb_now=$(command -v eb 2>/dev/null || true)
    \\  case "$eb_now" in
    \\    /*)
    \\      eb_real=$(readlink -f -- "$eb_now" 2>/dev/null || true)
    \\      if [[ -n $eb_real && -f $eb_real && -x $eb_real ]]; then
    \\        case "$eb_real" in
    \\          "$root"/*|"$root_real"/*|"$repo"/versions/*) eb_exec=$eb_real ;;
    \\          *) echo "eb-local: eb resolves to ${eb_real}, outside ${root} and the EESSI repository; nothing was built." >&2; exit 2 ;;
    \\        esac
    \\      fi
    \\      ;;
    \\  esac
    \\fi
    \\# eb-local closure publish replaces a published module: the same checked
    \\# install path, with eb-staged-rebuild building beside the live tree.
    \\if [ -n "${EB_LOCAL_STAGED_REBUILD-}" ]; then
    \\  unset EB_LOCAL_STAGED_REBUILD
    \\  exec eb-staged-rebuild run --software "$installpath/software" --modules "$installpath/modules" "$@"
    \\fi
    \\if [[ -n ${eb_exec:-} ]]; then
    \\  exec "$eb_exec" "$@"
    \\fi
    \\exec eb "$@"
;

const ascii_version_class = "[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]";

fn replayFailure(a: std.mem.Allocator, version: []const u8) !struct { code: u8, stderr: []u8 } {
    var env = try std.testing.environ.createMap(a);
    try env.put("LC_ALL", "en_US.UTF-8");
    try env.put("LANG", "en_US.UTF-8");
    try env.put("EESSI_VERSION", version);
    try env.put("EESSI_CVMFS_REPO", "/srv/eessi");
    _ = env.swapRemove("LMOD_PKG");
    _ = env.swapRemove("ZSH_VERSION");
    _ = env.swapRemove("BASH_ENV");
    _ = env.swapRemove("ENV");
    const ran = try std.process.run(a, std.testing.io, .{
        .argv = &.{ "bash", "--noprofile", "--norc", "-c", build_head, "eb-local", "stack", "extend", "EESSI_USER_INSTALL", "/prefix", "user" },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stderr = ran.stderr };
}

fn extendRefusal(a: std.mem.Allocator, version: []const u8) !struct { code: u8, stderr: []u8 } {
    var env = try std.testing.environ.createMap(a);
    try env.put("LC_ALL", "en_US.UTF-8");
    try env.put("LANG", "en_US.UTF-8");
    try env.put("EESSI_VERSION", version);
    try env.put("EESSI_CVMFS_REPO", "/srv/eessi");
    _ = env.swapRemove("BASH_ENV");
    _ = env.swapRemove("ENV");
    const ran = try std.process.run(a, std.testing.io, .{
        .argv = &.{ "bash", "--noprofile", "--norc", "-c", extend_script, "eb-local", "022", "user", "EESSI-extend" },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stderr = ran.stderr };
}

fn hasUtf8Locale() !bool {
    const listed = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "locale", "-a" },
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1024),
    });
    defer std.testing.allocator.free(listed.stdout);
    defer std.testing.allocator.free(listed.stderr);
    return std.mem.indexOf(u8, listed.stdout, "en_US.utf8") != null or std.mem.indexOf(u8, listed.stdout, "en_US.UTF-8") != null;
}

fn hostHasLmodInit() bool {
    for ([_][]const u8{ "/usr/share/lmod/lmod/init/bash", "/etc/profile.d/lmod.sh" }) |path| {
        std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch continue;
        return true;
    }
    return false;
}

test "the extend replay refuses a plan path before it loads EESSI-extend" {
    const load = std.mem.indexOf(u8, extend_script, "module load \"$extend_module\"\n") orelse return error.MissingLoad;
    const check = std.mem.indexOf(u8, extend_script, "EB_LOCAL_PLAN_CHECK must be an absolute path; eb was not run.") orelse return error.MissingCheck;
    try std.testing.expect(check < load);
}

test "the extend replay version class does not follow the caller locale" {
    try std.testing.expect(std.mem.indexOf(u8, extend_script, "[!A-Za-z0-9._-]") == null);
    try std.testing.expect(std.mem.indexOf(u8, extend_script, ascii_version_class) != null);
    if (!try hasUtf8Locale()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "\xC4\xB1", "\xEF\xBC\x91" }) |version| {
        const refused = try extendRefusal(a, version);
        try std.testing.expectEqual(@as(u8, 2), refused.code);
        try std.testing.expect(std.mem.indexOf(u8, refused.stderr, "EESSI_VERSION must be one version segment; eb was not run.") != null);
    }
}

test "the build replay version class does not follow the caller locale" {
    try std.testing.expect(std.mem.indexOf(u8, build_head, "[!A-Za-z0-9._-]") == null);
    try std.testing.expect(std.mem.indexOf(u8, build_head, ascii_version_class) != null);
    if (!try hasUtf8Locale()) return error.SkipZigTest;
    if (hostHasLmodInit()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dotless = try replayFailure(a, "\xC4\xB1");
    try std.testing.expectEqual(@as(u8, 1), dotless.code);
    try std.testing.expect(std.mem.indexOf(u8, dotless.stderr, "none of absent, /usr/share/lmod/lmod/init/bash or /etc/profile.d/lmod.sh defined one") != null);
    const plain = try replayFailure(a, "2026.06");
    try std.testing.expectEqual(@as(u8, 1), plain.code);
    try std.testing.expect(std.mem.indexOf(u8, plain.stderr, "none of /srv/eessi/versions/2026.06/init/lmod/bash, /usr/share/lmod/lmod/init/bash or /etc/profile.d/lmod.sh defined one") != null);
    const leading = try replayFailure(a, ".2026");
    try std.testing.expectEqual(@as(u8, 1), leading.code);
    try std.testing.expect(std.mem.indexOf(u8, leading.stderr, "none of absent, /usr/share/lmod/lmod/init/bash or /etc/profile.d/lmod.sh defined one") != null);
}

fn variantClass(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const open = "    case $EB_LOCAL_VARIANT in\n";
    const close = "    esac\n";
    const start = std.mem.indexOf(u8, build_tail, open) orelse return error.MissingVariantClass;
    const end = std.mem.indexOfPos(u8, build_tail, start, close) orelse return error.MissingVariantClass;
    const script = try std.fmt.allocPrint(a, "EB_LOCAL_VARIANT=$1\n{s}echo keep\n", .{build_tail[start .. end + close.len]});
    var env = try std.testing.environ.createMap(a);
    try env.put("LC_ALL", "en_US.UTF-8");
    try env.put("LANG", "en_US.UTF-8");
    _ = env.swapRemove("BASH_ENV");
    _ = env.swapRemove("ENV");
    const ran = try std.process.run(a, std.testing.io, .{
        .argv = &.{ "bash", "--noprofile", "--norc", "-c", script, "eb-local", name },
        .environ_map = &env,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(1024),
    });
    const code: u8 = switch (ran.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code == 2 and std.mem.indexOf(u8, ran.stderr, "variant name must be one path component") != null) return a.dupe(u8, "refuse\n");
    return ran.stdout;
}

test "the variant replay class does not follow the caller locale" {
    const spelled = "[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+-]";
    try std.testing.expect(std.mem.indexOf(u8, build_tail, "[!A-Za-z0-9._+-]") == null);
    try std.testing.expect(std.mem.indexOf(u8, build_tail, spelled) != null);
    if (!try hasUtf8Locale()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("refuse\n", try variantClass(a, "\xC4\xB1"));
    try std.testing.expectEqualStrings("refuse\n", try variantClass(a, "\xEF\xBC\x91"));
    try std.testing.expectEqualStrings("keep\n", try variantClass(a, "a+b"));
    try std.testing.expectEqualStrings("refuse\n", try variantClass(a, ".hidden"));
}
