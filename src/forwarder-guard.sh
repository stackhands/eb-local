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
# and a plan that names a linked directory stops the run. With --rebuild or
# --force the plan marks a name it rebuilds as installed, so every name in it
# counts. A plan-only run installs nothing and passes.
eb_local_linked=
for eb_local_dir in "$installpath"/software/*/*; do
    if [ -L "$eb_local_dir" ]; then
        eb_local_linked=1
        break
    fi
done
if [ -n "$eb_local_linked" ]; then
    eb_local_force=
    eb_local_plan_only=
    for eb_local_arg in "$@"; do
        case $eb_local_arg in
            --rebuild | --force | -f) eb_local_force=1 ;;
            -D | --dry-run | --dry-run-short | -x | --extended-dry-run | -h | --help | --version) eb_local_plan_only=1 ;;
        esac
    done
    if [ -z "$eb_local_plan_only" ]; then
        eb_local_plan=$(eb -D "$@" 2>/dev/null) || eb_local_plan=
        eb_local_re='^ \* \[(.)\] .*\(module: ([^)]*)\)'
        while IFS= read -r eb_local_line; do
            [[ $eb_local_line =~ $eb_local_re ]] || continue
            if [ "${BASH_REMATCH[1]}" = " " ] || [ -n "$eb_local_force" ]; then
                eb_local_install=$installpath/software/${BASH_REMATCH[2]}
                if [ -L "$eb_local_install" ]; then
                    echo "eb-local: $eb_local_install is a symbolic link, and this run would install into it. EasyBuild cleans an install directory through the path, which empties the tree behind the link. A forwarded name is rebuilt with the staged-rebuild tool; nothing was built." >&2
                    exit 2
                fi
            fi
        done <<< "$eb_local_plan"
    fi
fi
unset eb_local_linked eb_local_dir eb_local_force eb_local_plan_only eb_local_arg eb_local_plan eb_local_re eb_local_line eb_local_install
