"""The Lmod module stand-in that test_write_close_errors_cli.py imports."""

MODULE = r"""#!/bin/sh
printf '%s|%s|%s\n' "${LMOD_IGNORE_CACHE-unset}" "$LMOD_RC" "$MODULEPATH" >>"$EB_LOCAL_MODULE_LOG"
candidate="$(dirname "$LMOD_RC")/spiderT.lua"
if [ "${LMOD_IGNORE_CACHE-}" = yes ]; then
    printf '%s\n' "$EB_LOCAL_UNCACHED_INVENTORY" >&2
else
    test -s "$candidate" || exit 7
    grep -q 'malformed candidate' "$candidate" && exit 8
    printf '%s\n' "$EB_LOCAL_CACHED_INVENTORY" >&2
fi
"""
