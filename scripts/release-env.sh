# shellcheck shell=bash
# build/release.env (write_release_info in scripts/shared.sh) as data: it comes out of the build
# container along with the tree, and that container runs the code it builds (a zelium-ref may be
# any branch). Packaging and the release read it with this, never with `source` or eval. Source it,
# don't run it.
#
#   read_release_env FILE   sets the variables of release_env_keys from FILE, which must hold
#                           exactly these keys, once each, as KEY=VALUE lines with values of
#                           [A-Za-z0-9._+-] only; returns 1 (and sets nothing) on anything else
#   write_release_env       prints them back in that form

release_env_keys=(ZELIUM_VERSION ZELIUM_PACKAGE_VERSION ZELIUM_REVISION ZELIUM_PINNED
                  HELIUM_VERSION CHROMIUM_VERSION ZELIUM_COMMIT HELIUM_LINUX_COMMIT
                  HELIUM_CHROMIUM_COMMIT ZELIUM_LINUX_COMMIT TARGET_CPU)

read_release_env() {
    local file="$1" line key n=0
    local -A values=()

    if [ -L "$file" ] || [ ! -f "$file" ]; then
        echo "${file}: not a regular file" >&2
        return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        if [ "$n" -gt ${#release_env_keys[@]} ]; then
            echo "${file}: more than ${#release_env_keys[@]} lines" >&2
            return 1
        fi
        if ! [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._+-]+)$ ]]; then
            echo "${file}:${n}: not KEY=VALUE with a value of letters, digits and ._+- only" >&2
            return 1
        fi
        key="${BASH_REMATCH[1]}"
        if ! [[ " ${release_env_keys[*]} " == *" ${key} "* ]]; then
            echo "${file}:${n}: unknown key ${key}" >&2
            return 1
        fi
        if [ -n "${values[$key]+set}" ]; then
            echo "${file}:${n}: ${key} twice" >&2
            return 1
        fi
        values[$key]="${BASH_REMATCH[2]}"
    done < "$file"
    for key in "${release_env_keys[@]}"; do
        if [ -z "${values[$key]+set}" ]; then
            echo "${file}: no ${key}" >&2
            return 1
        fi
    done
    case "${values[ZELIUM_PINNED]}" in
        true|false) ;;
        *) echo "${file}: ZELIUM_PINNED is neither true nor false" >&2; return 1 ;;
    esac

    for key in "${release_env_keys[@]}"; do
        printf -v "$key" '%s' "${values[$key]}"
    done
}

write_release_env() {
    local key
    for key in "${release_env_keys[@]}"; do
        printf '%s=%s\n' "$key" "${!key}"
    done
}
