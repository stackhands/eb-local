# Forwarders. The base directories of the names this prefix forwards go in
# EasyBuild's run-path filter, so a consumer records the local path whatever
# order a library's own config files put the directories in. A value the
# caller or the module set stays and is extended.
if [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ]; then
    if [ -n "${EASYBUILD_RPATH_FILTER+set}" ]; then
        eb_local_filter=${EASYBUILD_RPATH_FILTER:+$EASYBUILD_RPATH_FILTER,}$EB_LOCAL_RPATH_FILTER_ADD
    else
        eb_local_filter="/lib.*,/usr.*,$EB_LOCAL_RPATH_FILTER_ADD"
    fi
    export EASYBUILD_RPATH_FILTER=$eb_local_filter
    unset eb_local_filter
fi
unset EB_LOCAL_RPATH_FILTER_ADD
# EasyBuild prepares an install directory by cleaning it through the path, so
# one that is a symbolic link would have the tree behind it emptied. When the
# install path holds a link, eb's own plan names what the run would install,
# and a plan that names a linked directory stops the run. The plan marks a
# name it installs with a blank, R (--rebuild) or F (--force), and a name it
# leaves alone with x. A plan-only run installs nothing and passes.
#
# The site's forwarded names (EB_LOCAL_FWDCHECK_*, set when forwarders.names
# has entries and forwarders.missing is not ignore) use the same plan: a name
# the plan marks x, that the base provides for this CPU target, that an entry
# covers and that no forwarder in this prefix or below it covers, would bind a
# consumer to the base path for good. One `eb -D` run serves both checks.
eb_local_linked=
for eb_local_dir in "$installpath"/software/*/*; do
    if [ -L "$eb_local_dir" ]; then
        eb_local_linked=1
        break
    fi
done
# An entry covers a module: a bare NAME covers every version; NAME/V covers
# the version V and each version that starts with V and then `.` or `-`.
eb_local_fwd_covers() {
    local entry=$1 module=$2 want have
    [ "${entry%%/*}" = "${module%%/*}" ] || return 1
    [ "$entry" = "${entry%%/*}" ] && return 0
    want=${entry#*/}
    have=${module#*/}
    [ "$have" = "$want" ] && return 0
    case $have in
        "$want".* | "$want"-*) return 0 ;;
    esac
    return 1
}
eb_local_policy=
[ -n "${EB_LOCAL_FWDCHECK_NAMES:-}" ] && eb_local_policy=1
if [ -n "$eb_local_linked" ] || [ -n "$eb_local_policy" ]; then
    eb_local_plan_only=
    for eb_local_arg in "$@"; do
        case $eb_local_arg in
            -D | --dry-run | --dry-run-short | -x | --extended-dry-run | -h | --help | --version) eb_local_plan_only=1 ;;
        esac
    done
    if [ -z "$eb_local_plan_only" ]; then
        eb_local_plan=$(eb -D "$@" 2>/dev/null) || eb_local_plan=
        eb_local_re='^ \* \[(.)\] .*\(module: ([^)]*)\)'
        if [ -n "$eb_local_linked" ]; then
            while IFS= read -r eb_local_line; do
                [[ $eb_local_line =~ $eb_local_re ]] || continue
                if [ "${BASH_REMATCH[1]}" != x ]; then
                    eb_local_install=$installpath/software/${BASH_REMATCH[2]}
                    if [ -L "$eb_local_install" ]; then
                        echo "eb-local: $eb_local_install is a symbolic link, and this run would install into it. EasyBuild cleans an install directory through the path, which empties the tree behind the link. A forwarded name is rebuilt with the staged-rebuild tool; nothing was built." >&2
                        exit 2
                    fi
                fi
            done <<< "$eb_local_plan"
        fi
        eb_local_target=${EB_LOCAL_CPU_TARGET:-${EESSI_SOFTWARE_SUBDIR:-}}
        eb_local_base=${EB_LOCAL_FWDCHECK_REPO:-}/versions/${EESSI_VERSION:-}/software/linux/$eb_local_target/software
        if [ -n "$eb_local_policy" ] && [ -n "$eb_local_target" ] && [ -n "${EESSI_VERSION:-}" ]; then
            eb_local_trees=("$installpath")
            IFS=: read -r -a eb_local_more <<< "${EB_LOCAL_FWDCHECK_TREES:-}"
            for eb_local_dir in ${eb_local_more[@]+"${eb_local_more[@]}"}; do
                case $eb_local_dir in
                    */software/linux/"$eb_local_target") eb_local_trees+=("$eb_local_dir") ;;
                esac
            done
            eb_local_missing=
            eb_local_count=0
            while IFS= read -r eb_local_line; do
                [[ $eb_local_line =~ $eb_local_re ]] || continue
                [ "${BASH_REMATCH[1]}" = x ] || continue
                eb_local_module=${BASH_REMATCH[2]}
                [ -d "$eb_local_base/$eb_local_module" ] || continue
                case $'\n'$eb_local_missing in *$'\n'"  $eb_local_module "*) continue ;; esac
                eb_local_entry=
                for eb_local_name in $EB_LOCAL_FWDCHECK_NAMES; do
                    if eb_local_fwd_covers "$eb_local_name" "$eb_local_module"; then
                        eb_local_entry=$eb_local_name
                        break
                    fi
                done
                [ -n "$eb_local_entry" ] || continue
                eb_local_have=
                for eb_local_dir in "${eb_local_trees[@]}"; do
                    if [ -L "$eb_local_dir/software/$eb_local_module" ] || [ -d "$eb_local_dir/software/$eb_local_module" ]; then
                        eb_local_have=1
                        break
                    fi
                done
                [ -z "$eb_local_have" ] || continue
                eb_local_missing+=$'\n'"  $eb_local_module (base copy $eb_local_base/$eb_local_module; forwarders.names entry $eb_local_entry; no forwarder for it in this prefix or below it)"
                eb_local_count=$((eb_local_count + 1))
            done <<< "$eb_local_plan"
            if [ "$eb_local_count" -gt 0 ]; then
                if [ "${EB_LOCAL_FWDCHECK_MISSING:-warn}" = fail ]; then
                    echo "eb-local: this build depends on $eb_local_count module(s) the site forwards (forwarders.names) that have no forwarder for CPU target $eb_local_target:$eb_local_missing" >&2
                    echo "A consumer built now would record the base path and never follow a take over. Each name has to be adopted as a forwarder for $eb_local_target first; nothing was built." >&2
                    exit 2
                fi
                echo "eb-local: warning: this build depends on $eb_local_count module(s) the site forwards (forwarders.names) that have no forwarder for CPU target $eb_local_target:$eb_local_missing" >&2
                echo "A consumer built now records the base path and never follows a take over. Each name has to be adopted as a forwarder for $eb_local_target first; the build proceeds." >&2
            fi
        fi
    fi
fi
unset -f eb_local_fwd_covers
unset eb_local_linked eb_local_dir eb_local_plan_only eb_local_arg eb_local_plan eb_local_re eb_local_line eb_local_install eb_local_policy eb_local_target eb_local_base eb_local_trees eb_local_more eb_local_missing eb_local_count eb_local_module eb_local_name eb_local_entry eb_local_have
unset EB_LOCAL_FWDCHECK_NAMES EB_LOCAL_FWDCHECK_MISSING EB_LOCAL_FWDCHECK_REPO EB_LOCAL_FWDCHECK_TREES
