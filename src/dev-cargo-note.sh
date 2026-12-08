# Record Cargo linker variables before cargo-linker.sh replaces them.
# eb_local_dev_saved_base is set only for dev --replace.
if [ -n "${eb_local_dev_saved_base+x}" ]; then
    _eb_local_cargo_hex() {
        printf '%s' "$1" | od -v -An -tx1 | tr -d ' \n'
    }
    _eb_local_cargo_note() {
        _eb_local_cargo_name=$1
        # An explicit ASCII set. [A-Z] matches i under a Turkish locale.
        case ${_eb_local_cargo_name} in
            [ABCDEFGHIJKLMNOPQRSTUVWXYZ_][ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*) ;;
            *) return 0 ;;
        esac
        case "
${eb_local_dev_saved_base}
" in
            *"
${_eb_local_cargo_name}:"*)
                return 0
                ;;
        esac
        _eb_local_cargo_present=
        eval "_eb_local_cargo_present=\${${_eb_local_cargo_name}+x}"
        if [ -n "${_eb_local_cargo_present}" ]; then
            _eb_local_cargo_value=
            eval "_eb_local_cargo_value=\"\${${_eb_local_cargo_name}}\""
            _eb_local_cargo_encoded=$(_eb_local_cargo_hex "$_eb_local_cargo_value")
            eb_local_dev_saved_base="${eb_local_dev_saved_base}
${_eb_local_cargo_name}:s${_eb_local_cargo_encoded}"
        else
            eb_local_dev_saved_base="${eb_local_dev_saved_base}
${_eb_local_cargo_name}:u"
        fi
    }
    _eb_local_cargo_saved=$(env | LC_ALL=C awk -F= '/^CARGO_TARGET_[A-Z0-9_]*_(LINKER|RUSTFLAGS)=/{print $1}')
    if [ -n "${_eb_local_cargo_saved}" ]; then
        while IFS= read -r _eb_local_cargo_name; do
            [ -n "${_eb_local_cargo_name}" ] || continue
            _eb_local_cargo_note "${_eb_local_cargo_name}"
        done <<EOF
${_eb_local_cargo_saved}
EOF
    fi
    _eb_local_triple=""
    if _eb_local_host=$(rustc -vV 2>/dev/null); then
        _eb_local_triple=$(printf '%s\n' "$_eb_local_host" | awk '/^host:/{print $2}')
    fi
    # [:lower:] and [:upper:] follow the caller locale. Turkish leaves i as i.
    _eb_local_triple_env=$(printf '%s' "${_eb_local_triple}" | LC_ALL=C tr '[:lower:]-' '[:upper:]_')
    if [ -n "${_eb_local_triple_env}" ]; then
        _eb_local_cargo_note "CARGO_TARGET_${_eb_local_triple_env}_LINKER"
        _eb_local_cargo_note "CARGO_TARGET_${_eb_local_triple_env}_RUSTFLAGS"
    fi
    unset -f _eb_local_cargo_hex _eb_local_cargo_note
    unset _eb_local_cargo_name _eb_local_cargo_present _eb_local_cargo_value _eb_local_cargo_encoded \
        _eb_local_cargo_saved _eb_local_triple _eb_local_host _eb_local_triple_env
fi
