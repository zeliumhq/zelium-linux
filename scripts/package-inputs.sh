# shellcheck shell=bash
# Used both to transport a finished build and to package it. The symbols archive
# needs the original, unstripped binaries alongside the other runtime files.
package_inputs() {
    local out="$1" file
    _binary=helium
    if [ -e "$out/zelium" ]; then
        _binary=zelium
    fi
    _runtime_files=("$_binary" "${_binary}_crashpad_handler")
    while read -r file; do
        case "$file" in
            ''|'#'*) continue ;;
        esac
        _runtime_files+=("$file")
    done < "$(dirname "${BASH_SOURCE[0]}")/../package/runtime-files.txt"
}
