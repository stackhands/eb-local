unset RUSTC_WRAPPER CARGO_BUILD_RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER RUSTFLAGS CARGO_ENCODED_RUSTFLAGS \
  CMAKE_C_COMPILER_LAUNCHER CMAKE_CXX_COMPILER_LAUNCHER CMAKE_Fortran_COMPILER_LAUNCHER || true
# [A-Z] follows the caller locale. Turkish counts i as uppercase.
_eb_local_cargo_names=$(env | LC_ALL=C awk -F= '/^CARGO_TARGET_[A-Z0-9_]*_(LINKER|RUSTFLAGS)=/{print $1}')
if [ -n "${_eb_local_cargo_names}" ]; then
  while IFS= read -r _eb_local_cargo_name; do
    [ -n "${_eb_local_cargo_name}" ] || continue
    case ${_eb_local_cargo_name} in
      *[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*)
        continue
        ;;
      CARGO_TARGET_*_LINKER|CARGO_TARGET_*_RUSTFLAGS)
        unset "${_eb_local_cargo_name}"
        ;;
    esac
  done <<EOF
${_eb_local_cargo_names}
EOF
fi
unset _eb_local_cargo_names _eb_local_cargo_name
_triple=""
if _host=$(rustc -vV 2>/dev/null); then
  _triple=$(printf '%s\n' "$_host" | awk '/^host:/{print $2}')
fi
# [:lower:] and [:upper:] follow the caller locale. Turkish leaves i as i.
_triple_env=$(printf %s "${_triple}" | LC_ALL=C tr '[:lower:]-' '[:upper:]_')
# musl's CC is several words. Cargo wants one program path, so leave the linker unset.
# CC is quoted. A space or a `$` in the value stays literal, for exec, pie and a dynamic dev.
if [ "${EB_LOCAL_DEV_STATIC-}" = musl ]; then
  unset LINKER
else
  export LINKER="${CC:-gcc}"
  if [ -n "${_triple_env}" ]; then
    export "CARGO_TARGET_${_triple_env}_LINKER=${CC:-gcc}"
  fi
fi
if { [ "${EB_LOCAL_DEV_STATIC-}" = exec ] || [ "${EB_LOCAL_DEV_STATIC-}" = pie ]; } && [ -n "${_triple_env-}" ]; then
  export "CARGO_TARGET_${_triple_env}_RUSTFLAGS=-C target-feature=+crt-static"
fi
