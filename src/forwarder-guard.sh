# Forwarders. The base directories of the names this prefix forwards go in
# EasyBuild's run-path filter, so a consumer records the local path whatever
# order a library's own config files put the directories in. A value the
# caller or the module set stays and is extended. The decisions are
# `eb-local __plan-check`, the program that wrote this script; EB_LOCAL_PLAN_CHECK
# holds its path.
#
# EasyBuild prepares an install directory by cleaning it through the path, so
# one that is a symbolic link would have the tree behind it emptied. When the
# install path holds a link, at software/NAME/VERSION or at software/NAME,
# eb's own plan names what the run would install, and a plan that names a
# directory that is a link, or that a linked software/NAME leads to, stops the
# run. The site's forwarded
# names (EB_LOCAL_FWDCHECK_*, set when forwarders.names has entries and
# forwarders.missing is not ignore) read the same plan. One `eb -D` run serves
# both checks, and a plan-only run installs nothing and passes. When the
# install path holds a link and `eb -D` fails, or ends well with a plan that
# names no module, the run stops: nothing then says the run stays out of the
# link. When `eb -D` fails and only the forwarded names ask for the plan, the
# plan is empty, the run goes on and eb reports its own error; that rule warns
# about a later take over and guards no tree.
# A take over (EB_LOCAL_RUN_TOOL names the program that runs in place of eb)
# builds into a hidden generation and swaps the link itself, so it makes no plan.
eb_local_linked=
for eb_local_dir in "$installpath"/software/* "$installpath"/software/*/*; do
    if [ -L "$eb_local_dir" ]; then
        eb_local_linked=1
        break
    fi
done
eb_local_policy=
[ -n "${EB_LOCAL_FWDCHECK_NAMES:-}" ] && eb_local_policy=1
if [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ] || [ -n "$eb_local_linked" ] || [ -n "$eb_local_policy" ]; then
    if [ ! -x "${EB_LOCAL_PLAN_CHECK:-}" ]; then
        echo "eb-local: ${EB_LOCAL_PLAN_CHECK:-the eb-local that wrote this script} cannot be run, so the forwarder checks cannot be made; nothing was built." >&2
        exit 2
    fi
fi
if [ -n "${EB_LOCAL_RPATH_FILTER_ADD:-}" ]; then
    eb_local_filter=$("$EB_LOCAL_PLAN_CHECK" __plan-check --filter-add "$EB_LOCAL_RPATH_FILTER_ADD") || exit 2
    export EASYBUILD_RPATH_FILTER=$eb_local_filter
fi
if [ -z "${EB_LOCAL_RUN_TOOL:-}" ] && { [ -n "$eb_local_linked" ] || [ -n "$eb_local_policy" ]; }; then
    eb_local_plan_only=
    for eb_local_arg in "$@"; do
        case $eb_local_arg in
            -D | --dry-run | --dry-run-short | -x | --extended-dry-run | -h | --help | --version) eb_local_plan_only=1 ;;
        esac
    done
    if [ -z "$eb_local_plan_only" ]; then
        eb_local_plan=$(eb -D "$@" 2>/dev/null) || {
            if [ -n "$eb_local_linked" ]; then
                echo "eb-local: eb -D could not make the plan of this run, and $installpath/software holds a symbolic link, so nothing says the run stays out of the tree behind it. Run eb -D with the same arguments to see its error; nothing was built." >&2
                exit 2
            fi
            eb_local_plan=
        }
        if [ -n "$eb_local_linked" ]; then
            case $eb_local_plan in
                *' * ['*) ;;
                *)
                    echo "eb-local: eb -D printed a plan that names no module, and $installpath/software holds a symbolic link, so nothing says the run stays out of the tree behind it. Run eb -D with the same arguments to see what it prints; nothing was built." >&2
                    exit 2
                    ;;
            esac
        fi
        eb_local_status=0
        eb_local_out=$(printf '%s\n' "$eb_local_plan" | "$EB_LOCAL_PLAN_CHECK" __plan-check \
            --installpath "$installpath" \
            --target "${EB_LOCAL_CPU_TARGET:-${EESSI_SOFTWARE_SUBDIR:-}}" \
            --eessi-version "${EESSI_VERSION:-}" \
            --repo "${EB_LOCAL_FWDCHECK_REPO:-}" \
            --trees "${EB_LOCAL_FWDCHECK_TREES:-}" \
            --names "${EB_LOCAL_FWDCHECK_NAMES:-}" \
            --missing "${EB_LOCAL_FWDCHECK_MISSING:-warn}") || eb_local_status=$?
        if [ "$eb_local_status" -eq 3 ]; then
            echo "eb-local: ${eb_local_out} is a symbolic link, and this run would install into it. EasyBuild cleans an install directory through the path, which empties the tree behind the link. A forwarded name is rebuilt with the staged-rebuild tool; nothing was built." >&2
            exit 2
        fi
        [ "$eb_local_status" -eq 0 ] || exit "$eb_local_status"
    fi
fi
unset eb_local_linked eb_local_dir eb_local_policy eb_local_filter eb_local_plan_only eb_local_arg eb_local_plan eb_local_status eb_local_out
unset EB_LOCAL_RPATH_FILTER_ADD EB_LOCAL_PLAN_CHECK EB_LOCAL_FWDCHECK_NAMES EB_LOCAL_FWDCHECK_MISSING EB_LOCAL_FWDCHECK_REPO EB_LOCAL_FWDCHECK_TREES
