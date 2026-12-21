# shellcheck shell=bash
# Build functions shared by the local and CI scripts. Source it, don't run it.
#
# Adapted from helium-linux's scripts/shared.sh. A release tree is prepared in this order:
#   1. Chromium's source tarball and Helium's extra downloads
#   2. Helium: pruned binaries, its patch series with its chromium/ files, its resources (icons)
#      and its version numbers in chrome/VERSION
#   3. zelium: its patches/series, strictly (patch --fuzz=0), and its chromium/ files, the way
#      zelium's scripts/remote.sh applies them to its development builds, then its logo over
#      Helium's (zelium's scripts/apply_branding.py, for a zelium that has it)
#   4. Helium's domain substitution, then the translations: Helium's and zelium's own through
#      zelium's scripts/apply_i18n.py, or Helium's i18n_apply.py for a zelium without it
#   5. GN args: Helium's flags.gn, helium-linux's flags.linux.gn, then flags.zelium.gn
#
# zelium's patches are written against Chromium's text, so they go in before the domain
# substitution rewrites it. Helium's name substitution (utils/name_substitution.py) is left out on
# purpose: zelium's branding.patch renames the browser where grit writes its strings out, and the
# substitution would also turn chrome:// in strings into helium://, a scheme zelium replaced with
# zelium:// (see zelium's docs/product-name.md and docs/url-scheme.md).

# Each step stamps the tree when it is done, so a failed step must not reach its stamp: the
# commands end in `|| return`, since `set -e` does not reach into a function that is called as
# part of a condition (`step || ...`, `if step`).

if [ -z "${BASH_VERSION:-}" ]; then
    echo "shared.sh needs bash" >&2
    return 1 2>/dev/null || exit 1
fi

__zelium_shared_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

# A command of zelium's CI package (scripts/zelium-ci.sh): retry, gn-args, siso-flags, warm, ...
zelium_ci() {
    bash "${__zelium_shared_dir}/zelium-ci.sh" "$@"
}

# Its ci/ directory, for Python that imports zelium_ci.
zelium_ci_dir() {
    echo "${ZELIUM_CI:-$(cd "${__zelium_shared_dir}/.." >/dev/null 2>&1 && pwd)/zelium/ci}"
}

# zelium_ci retry COMMAND...: tried until it succeeds, RETRY_TIMES times at most (default 4),
# 30 s, 60 s, 90 s... apart. For network operations, which fail now and then on a CI runner
# without anything being wrong: one dropped connection shouldn't end a build that runs for a day.
# COMMAND finds the number of its attempt in RETRY_ATTEMPT.
retry_command() {
    zelium_ci retry --attempts "${RETRY_TIMES:-4}" --linear --delay 30 -- "$@"
}

# Helium's tools import their own modules; keep __pycache__ out of the submodules.
export PYTHONDONTWRITEBYTECODE=1

repo_root() {
    cd "${__zelium_shared_dir}/.." >/dev/null 2>&1 && pwd
}

setup_arch() {
    case "${ARCH:-x86_64}" in
        x86_64|x64|amd64) _build_arch=x64 ;;
        arm64|aarch64) _build_arch=arm64 ;;
        *) echo "unsupported ARCH: ${ARCH}" >&2; return 1 ;;
    esac
}

setup_paths() {
    _root_dir="$(repo_root)"
    _zelium_dir="${_root_dir}/zelium"
    _platform_dir="${_zelium_dir}/helium-linux"
    _main_repo="${_platform_dir}/helium-chromium"
    _build_dir="${_root_dir}/build"
    _dl_cache="${_build_dir}/download_cache"
    _src_dir="${_build_dir}/src"
    _out_dir="${_src_dir}/out/Default"
    _release_info="${_build_dir}/release.env"
    _icons_dir="${_build_dir}/icons"
    _pgo_profile="chrome/build/pgo_profiles/helium.profdata"

    mkdir -p "${_dl_cache}"
}

setup_environment() {
    setup_paths
    setup_arch
}

# The submodules are only needed to prepare the tree, not to build or package it.
check_sources() {
    local path
    for path in "${_zelium_dir}/patches/series" \
                "${_zelium_dir}/scripts/sync_patches.py" \
                "${_zelium_dir}/scripts/check_patches.py" \
                "${_platform_dir}/downloads.ini" \
                "${_platform_dir}/flags.linux.gn" \
                "${_main_repo}/utils/patches.py"; do
        if [ ! -e "$path" ]; then
            echo "missing $path; run: git submodule update --init --recursive" >&2
            return 1
        fi
    done
}

# Helium's downloads.py retrieve, tried again when it fails (retry_command). It runs curl once per
# file and stops at the first network error, keeping the file's start as <file>.partial for the
# next run to resume (curl -C -). Chromium's tarballs take gigabytes, so that is worth a few tries;
# the tries after the first start from scratch, since a server that ignores ranges refuses every
# resume.
__retrieve() {
    # shellcheck disable=SC2016  # expanded by the inner bash, on each attempt
    retry_command bash -c '
        if [ "${RETRY_ATTEMPT:-1}" -gt 1 ]; then
            rm -f "$1"/*.partial
        fi
        exec python3 "$2/utils/downloads.py" retrieve -c "$1" "${@:3}"
    ' _ "${_dl_cache}" "${_main_repo}" "$@"
}

fetch_sources() {
    local stamp="${_src_dir}/.downloaded.stamp"

    if [ -f "${stamp}" ]; then
        echo "Sources already present, skipping download/unpack"
        return 0
    fi

    __retrieve -i "${_main_repo}/downloads.ini" "${_platform_dir}/downloads.ini" || return
    python3 "${_main_repo}/utils/downloads.py" unpack \
        -i "${_main_repo}/downloads.ini" "${_platform_dir}/downloads.ini" -c "${_dl_cache}" \
        "${_src_dir}" || return

    __retrieve -i "${_main_repo}/deps.ini" || return
    python3 "${_main_repo}/utils/downloads.py" unpack \
        -i "${_main_repo}/deps.ini" -c "${_dl_cache}" "${_src_dir}" || return

    touch "${stamp}"
}

helium_patches() {
    if [ ! -f "${_src_dir}/.helium-patched.stamp" ]; then
        python3 "${_main_repo}/utils/prune_binaries.py" --keep-build-dependencies \
            "${_src_dir}" "${_main_repo}/pruning.list" || return
        # Also copies Helium's chromium/ directory into the tree.
        python3 "${_main_repo}/utils/patches.py" apply "${_src_dir}" "${_main_repo}/patches" || return
        touch "${_src_dir}/.helium-patched.stamp"
    fi
}

helium_resources() {
    python3 "${_main_repo}/utils/generate_resources.py" \
        "${_main_repo}/resources/generate_resources.txt" "${_main_repo}/resources" || return
    python3 "${_main_repo}/utils/replace_resources.py" \
        "${_main_repo}/resources/helium_resources.txt" "${_main_repo}/resources" "${_src_dir}"
}

# Appends Helium's version to chrome/VERSION; it may only run once per tree.
helium_version() {
    if [ ! -f "${_src_dir}/.version.stamp" ]; then
        python3 "${_main_repo}/utils/helium_version.py" \
            --tree "${_main_repo}" \
            --platform-tree "${_platform_dir}" \
            --chromium-tree "${_src_dir}" || return
        touch "${_src_dir}/.version.stamp"
    fi
}

zelium_patches() {
    if [ -f "${_src_dir}/.zelium-patched.stamp" ]; then
        return 0
    fi

    # Fails when zelium's patches drop a line of Helium's that patches/helium-removals doesn't list.
    python3 "${_zelium_dir}/scripts/check_patches.py" || return
    # Applies patches/series with patch --fuzz=0 and keeps a copy in .zelium-applied.
    python3 "${_zelium_dir}/scripts/sync_patches.py" \
        "${_src_dir}" "${_zelium_dir}/patches" "${_src_dir}/.zelium-applied" || return
    # zelium's new source files, copied in next to Helium's.
    if [ -d "${_zelium_dir}/chromium" ]; then
        python3 "${_main_repo}/utils/mount.py" mount -d "${_zelium_dir}/chromium" "${_src_dir}" || return
    fi

    touch "${_src_dir}/.zelium-patched.stamp"
}

# zelium's logo over the one Helium's resources put in (zelium's docs/branding.md), from the list
# in zelium/branding/resources.txt. Without a stamp: helium_resources copies Helium's logo in
# again on every run, and apply_branding.py writes a file only when its content differs, so a run
# that changes nothing rebuilds nothing. The app icon in each size zelium draws (the sizes of
# zelium's scripts/pack, 22 px included) goes to build/icons for scripts/package.sh, which runs
# without the submodules: a panel then shows the drawing made for its size instead of scaling
# down the 256 px one. A zelium without apply_branding.py keeps Helium's logo, and the packages
# the build's product_logo_256.png only.
zelium_branding() {
    local size

    rm -rf "${_icons_dir}" || return
    if [ ! -f "${_zelium_dir}/scripts/apply_branding.py" ]; then
        return 0
    fi

    python3 "${_zelium_dir}/scripts/apply_branding.py" "${_src_dir}" || return

    mkdir -p "${_icons_dir}" || return
    for size in 16 22 24 32 48 64 128 256; do
        cp "${_zelium_dir}/branding/png/product_logo_${size}.png" "${_icons_dir}/" || return
    done
}

apply_domsub() {
    if [ ! -f "${_src_dir}/.domsub.stamp" ]; then
        python3 "${_main_repo}/utils/domain_substitution.py" apply \
            -r "${_main_repo}/domain_regex.list" \
            -f "${_main_repo}/domain_substitution.list" \
            "${_src_dir}" || return
        touch "${_src_dir}/.domsub.stamp"
    fi
}

# Helium's translations and zelium's own, into the tree's .xtb files. A zelium with
# scripts/apply_i18n.py (its docs/translations.md) needs that script: its zelium_strings.grd names
# resources/zelium_strings_<lang>.xtb files that only apply_i18n.py writes, and it files Helium's
# translations under the fingerprints of the tree's own English, which keeps "Chromium". It reads
# Helium's from zelium/helium-linux/helium-chromium (${_main_repo}) and writes to the tree only.
# An older zelium gets Helium's i18n_apply.py, as before.
apply_translations() {
    if [ ! -f "${_src_dir}/.translations.stamp" ]; then
        if [ -f "${_zelium_dir}/scripts/apply_i18n.py" ]; then
            python3 "${_zelium_dir}/scripts/apply_i18n.py" --tree "${_src_dir}" || return
        else
            python3 "${_main_repo}/utils/i18n_apply.py" -t "${_src_dir}" || return
        fi
        touch "${_src_dir}/.translations.stamp"
    fi
}

# An error or warning that GitHub Actions shows on the run's page (_runner_environment is set in
# CI), or a line on stderr elsewhere.
__annotate() {
    local level="$1"
    shift
    if [ -n "${_runner_environment:-}" ]; then
        echo "::${level}::$*"
    else
        echo "${level}: $*" >&2
    fi
}

# Whether $1 is an indexed LLVM profile (llvm/ProfileData/InstrProf.h: IndexedInstrProf::Magic).
__is_profdata() {
    [ -s "$1" ] && [ "$(head -c 8 "$1" | od -An -tx1 | tr -d ' \n')" = ff6c70726f666981 ]
}

# Helium's PGO profile, tried again when it fails (retry_command). pgo_profile.py tries three
# times within seconds, then prints that the profile "could not be fetched" and exits 0, just as
# it exits 0 when Helium has no profile for this Chromium; only the first is worth another try.
# Neither is a crash of the script: the caller falls back to Google's profile then, as before.
__helium_pgo_profile() {
    # shellcheck disable=SC2016  # expanded by the inner bash, on each attempt
    retry_command bash -c '
        if ! output="$(python3 "$1/utils/pgo_profile.py" "${@:2}" 2>&1)"; then
            echo "$output"
            echo "Helium'"'"'s pgo_profile.py failed"
            exit 0
        fi
        echo "$output"
        case "$output" in
            *"could not be fetched"*) exit 1 ;;
        esac
    ' _ "${_main_repo}" "$@"
}

# The PGO profile of a with_pgo=true build, the first of:
#   1. Helium's profile for this architecture (linux-x86_64, linux-arm64) of this Chromium branch.
#      A profile trained on Helium still fits most of zelium: clang skips the functions whose code
#      changed.
#   2. The profile of Google's official Chrome that chrome/build/linux.pgo.txt names, when Helium
#      has none yet (right after a Chromium update) or it can't be fetched. GN uses that one
#      profile for every Linux CPU (build/config/compiler/pgo/BUILD.gn), so arm64 gets it too.
#   3. Neither: the step fails. A release without PGO is slower, so that has to be asked for
#      (with_pgo=false), not happen because a download failed.
# Sets _pgo_data_path, relative to the tree, for write_gn_args; empty builds without PGO.
fetch_pgo_profile() {
    local with_pgo="${1:-false}" helium_id google_name

    _pgo_data_path=''
    rm -f "${_src_dir}/${_pgo_profile}"
    if [ "$with_pgo" != true ]; then
        return 0
    fi

    case "$_build_arch" in
        x64) helium_id=linux-x86_64 ;;
        arm64) helium_id=linux-arm64 ;;
        *) __annotate error "no PGO profile is published for ${_build_arch}"; return 1 ;;
    esac

    # A network error shouldn't swap Google's profile in for Helium's: a few tries, minutes apart.
    RETRY_TIMES=3 __helium_pgo_profile --id "$helium_id" -o "${_src_dir}/${_pgo_profile}" \
        || true
    if __is_profdata "${_src_dir}/${_pgo_profile}"; then
        _pgo_data_path="${_pgo_profile}"
        echo "PGO: Helium's ${helium_id} profile"
        return 0
    fi
    rm -f "${_src_dir}/${_pgo_profile}"

    google_name="$(tr -d '[:space:]' < "${_src_dir}/chrome/build/linux.pgo.txt")" || google_name=''
    if [ -n "$google_name" ] && python3 "${_root_dir}/scripts/google_pgo_profile.py" \
            "$google_name" "${_src_dir}/chrome/build/pgo_profiles/${google_name}"; then
        _pgo_data_path="chrome/build/pgo_profiles/${google_name}"
        __annotate warning "PGO: no usable Helium ${helium_id} profile for this Chromium version;" \
            "building with Google's ${google_name}"
        return 0
    fi

    __annotate error "No PGO profile: neither Helium's ${helium_id} profile nor Google's" \
        "${google_name:-(chrome/build/linux.pgo.txt is missing)} could be fetched." \
        "Retry, or build without PGO (pgo: false in build.yml, scripts/build.sh --no-pgo)."
    return 1
}

write_gn_args() {
    local computed
    computed="$(mktemp)"

    {
        echo "target_cpu=\"${_build_arch}\""

        if [ -n "${_pgo_data_path:-}" ]; then
            echo "pgo_data_path=\"//${_pgo_data_path}\""
        else
            echo "chrome_pgo_phase=0"
        fi

        # The remote compile cache (see siso_cache_flags): siso's config turns every rule local
        # unless GN logs use_remoteexec=true. With the sysroot it changes no compile flag on Linux,
        # and it rules out a cc_wrapper.
        if [ "${_use_remoteexec:-false}" = true ]; then
            echo 'use_remoteexec=true'
        # Only outside Docker: the builder image has neither (see docker/build.Dockerfile).
        elif command -v sccache >/dev/null 2>&1 && env | grep -q '^SCCACHE_'; then
            echo 'cc_wrapper="sccache"'
        elif command -v ccache >/dev/null 2>&1; then
            echo 'cc_wrapper="ccache"'
        fi
    } > "${computed}"

    mkdir -p "${_out_dir}"
    # Later files override earlier ones; an arg moves to where its final value came from.
    zelium_ci gn-args --platform linux \
        "${_main_repo}/flags.gn" \
        "${_platform_dir}/flags.linux.gn" \
        "${_root_dir}/flags.zelium.gn" \
        "${computed}" > "${_out_dir}/args.gn" || return
    rm -f "${computed}"

    cat "${_out_dir}/args.gn"
}

gn_gen() {
    (cd "${_src_dir}" && ./buildtools/linux64/gn gen out/Default --fail-on-unused-args)
}

# The commit checked out in a repository or submodule, or "unknown" when the directory isn't the
# top of one (a plain copy inside another repository would report that repository's commit).
__git_rev() {
    local top
    top="$(git -c safe.directory='*' -C "$1" rev-parse --show-toplevel 2>/dev/null)" \
        && [ "$(cd "$1" && pwd -P)" = "$(cd "$top" && pwd -P)" ] \
        && git -c safe.directory='*' -C "$1" rev-parse HEAD 2>/dev/null \
        || echo unknown
}

# Writes build/release.env, which packaging and the release read, so neither of them needs the
# submodules. The version is Helium's with zelium's revision.txt after it: 0.23.0.1-z1. A build of
# a zelium commit other than the one the submodule pins gets the commit appended: 0.23.0.1-z1.gabc1234.
write_release_info() {
    local helium_version revision zelium_commit pinned suffix='' pinned_build=true

    helium_version="$(python3 "${_main_repo}/utils/helium_version.py" \
        --tree "${_main_repo}" --platform-tree "${_platform_dir}" --print)" || return
    revision="$(tr -dc '0-9' < "${_root_dir}/revision.txt")"
    zelium_commit="$(__git_rev "${_zelium_dir}")"
    pinned="$(git -c safe.directory='*' -C "${_root_dir}" ls-tree HEAD zelium 2>/dev/null \
        | awk '{print $3}')" || pinned=''

    if [ -z "$revision" ]; then
        echo "revision.txt holds no number" >&2
        return 1
    fi

    if [ "$zelium_commit" != unknown ] && [ "$pinned" != "$zelium_commit" ]; then
        suffix=".g${zelium_commit:0:7}"
        pinned_build=false
    fi

    cat > "${_release_info}" <<EOF
ZELIUM_VERSION=${helium_version}-z${revision}${suffix}
ZELIUM_PACKAGE_VERSION=${helium_version}+z${revision}${suffix}
ZELIUM_REVISION=${revision}
ZELIUM_PINNED=${pinned_build}
HELIUM_VERSION=${helium_version}
CHROMIUM_VERSION=$(tr -d '[:space:]' < "${_main_repo}/chromium_version.txt")
ZELIUM_COMMIT=${zelium_commit}
HELIUM_LINUX_COMMIT=$(__git_rev "${_platform_dir}")
HELIUM_CHROMIUM_COMMIT=$(__git_rev "${_main_repo}")
ZELIUM_LINUX_COMMIT=$(__git_rev "${_root_dir}")
TARGET_CPU=${_build_arch}
EOF
    cat "${_release_info}"
}

# Everything before the compile. with_pgo: true builds with a PGO profile (see fetch_pgo_profile)
# and fails without one; false builds without PGO.
prepare_tree() {
    local with_pgo="${1:-true}"

    check_sources || return
    fetch_sources || return
    helium_patches || return
    helium_resources || return
    helium_version || return
    zelium_patches || return
    zelium_branding || return
    apply_domsub || return
    apply_translations || return
    fetch_pgo_profile "$with_pgo" || return
    write_gn_args || return
    gn_gen || return
    write_release_info || return
}

# ---- The cache warm-up (.github/workflows/warm-helium-cache.yml, docs/warm-up.md) ----
#
# A tree of a Helium release that zelium doesn't pin yet, prepared as close to the one that
# zelium's build of it will compile as can be done before anyone ports zelium to it: the same
# steps as prepare_tree, with zelium's patches applied file by file (zelium_ci's `warm apply`)
# instead of all or nothing. Every compile whose inputs come out the same as in that build is
# then a cache hit for it. A step that only fails because zelium isn't ported yet (the branding,
# the translations) warns and goes on; neither changes a compile. The report of what went in is
# build/warm-report.json, and the PGO profile's digest build/warm-pgo.txt.

# gn gen of the tree as it is, with the args write_gn_args wrote.
__warm_gn_ok() {
    (cd "${_src_dir}" && ./buildtools/linux64/gn gen out/Default --fail-on-unused-args) \
        > "${_build_dir}/warm-gn.log" 2>&1 && return 0
    tail -n 30 "${_build_dir}/warm-gn.log"
    return 1
}

# zelium into the tree: all the files whose patches apply, then, when gn gen fails with them,
# all but the build files, then nothing. Before the domain substitution, which zelium's patches
# don't know about; `warm apply` keeps Helium's copies until then, so `warm revert` puts them back.
warm_zelium() {
    local state="${_build_dir}/warm-state" report="${_build_dir}/warm-report.json"

    if [ -f "${_src_dir}/.zelium-warm.stamp" ]; then
        return 0
    fi
    rm -rf "$state"

    zelium_ci warm apply "${_src_dir}" --zelium "${_zelium_dir}" --state "$state" \
        --report "$report" || return
    if __warm_gn_ok; then
        echo "full" > "${_build_dir}/warm-variant"
    else
        __annotate warning "warm-up: gn gen fails with zelium's patches that apply; trying" \
            "again without zelium's changes to build files"
        zelium_ci warm revert "${_src_dir}" "$state" || return
        zelium_ci warm apply "${_src_dir}" --zelium "${_zelium_dir}" --state "$state" \
            --report "$report" --no-build-files || return
        if __warm_gn_ok; then
            echo "no-build-files" > "${_build_dir}/warm-variant"
        else
            __annotate warning "warm-up: gn gen fails even so; warming Helium without zelium"
            zelium_ci warm revert "${_src_dir}" "$state" || return
            rm -f "$report"
            __warm_gn_ok || return
            echo "helium" > "${_build_dir}/warm-variant"
        fi
    fi
    rm -rf "$state"
    touch "${_src_dir}/.zelium-warm.stamp"
}

# prepare_tree for the warm-up, always with PGO: Helium's profile for this Chromium, as the release
# build will fetch it.
prepare_tree_warm() {
    check_sources || return
    fetch_sources || return
    helium_patches || return
    helium_resources || return
    helium_version || return
    fetch_pgo_profile true || return
    sha256sum "${_src_dir}/${_pgo_data_path}" | cut -d' ' -f1 > "${_build_dir}/warm-pgo.txt" \
        || return
    echo "${_pgo_data_path}" >> "${_build_dir}/warm-pgo.txt"
    write_gn_args || return
    warm_zelium || return
    zelium_branding || __annotate warning "warm-up: zelium's branding did not apply"
    apply_domsub || return
    apply_translations || __annotate warning "warm-up: the translations did not apply"
    write_gn_args || return
    gn_gen || return
    write_release_info || return
}

# ---- The development build's cache warm-up (warm-helium-cache.yml with profile dev) ----
#
# The tree of zelium's development build, as zelium's scripts/build makes it (its
# docs/development.md), so that a development build of the same zelium and Helium that reads the
# remote compile cache finds its compiles there. An action's digest covers the build directory's
# name, the compile command and every input, so the tree differs from the official one where
# scripts/build's does: no domain substitution and no PGO profile, zelium's patches all applied
# (zelium has to be on this Helium already), the GN args of scripts/build (Helium's flags.gn,
# helium-linux's flags.linux.gn, then zelium's flags.dev.gn, merged in first-set order as
# name=value) with use_remoteexec=true after them, and out/Dev. use_remoteexec changes no compile
# command on Linux, but siso looks nothing up without it.

_dev_out=out/Dev

# Points _out_dir at the development build's directory.
use_dev_out_dir() {
    _out_dir="${_src_dir}/${_dev_out}"
}

write_gn_args_dev() {
    mkdir -p "${_out_dir}" || return
    zelium_ci gn-args --order first --style compact \
        "${_main_repo}/flags.gn" \
        "${_platform_dir}/flags.linux.gn" \
        "${_zelium_dir}/flags.dev.gn" \
        --set use_remoteexec=true > "${_out_dir}/args.gn" || return
    cat "${_out_dir}/args.gn"
}

prepare_tree_dev() {
    use_dev_out_dir
    check_sources || return
    if [ ! -f "${_zelium_dir}/flags.dev.gn" ]; then
        echo "missing ${_zelium_dir}/flags.dev.gn: this zelium has no development build" >&2
        return 1
    fi
    fetch_sources || return
    helium_patches || return
    helium_resources || return
    helium_version || return
    zelium_patches || return
    zelium_branding || return
    apply_translations || return
    write_gn_args_dev || return
    (cd "${_src_dir}" && ./buildtools/linux64/gn gen "${_dev_out}" --fail-on-unused-args) || return
    echo dev > "${_build_dir}/warm-variant"
    write_release_info || return
}

# siso's flags for the remote compile cache, in the array _siso_flags (zelium_ci's `siso-flags`):
# none unless the tree was generated with use_remoteexec=true (_use_remoteexec=true, see
# write_gn_args). Then
#   _reapi=read|write, _reapi_address=IP:PORT, IP the private address of the Docker bridge's
#   gateway on the runner
#       Cache only, against reapi-trust-proxy (zelium's `cache run`): siso looks its remote rules
#       (the C/C++ compiles) up there and never executes remotely, so a miss, or a hit whose blob
#       is gone or fails its SHA-256 check, builds locally. write also stores what this build
#       compiles.
#   neither: no cache, everything local (--offline).
# Both get an empty -project, so that siso neither takes Chromium's RBE project from
# build/config/siso/.sisoenv nor looks for Google credentials.
siso_cache_flags() {
    local mode="${_reapi:-off}" flags address=()

    case "$mode" in
        read|write) address=(--address "${_reapi_address:-}") ;;
        *) mode=off ;;
    esac
    flags="$(zelium_ci siso-flags --platform linux --mode "$mode" "${address[@]}" \
        --args-gn "${_out_dir}/args.gn")" || return
    _siso_flags=()
    if [ -n "$flags" ]; then
        mapfile -t _siso_flags <<< "$flags"
    fi
    echo "siso cache flags: ${_siso_flags[*]}"
}

# The browser's binary in out/Default: `zelium` since zelium's branding patch of 2026-12-18 (and
# its crash handler zelium_crashpad_handler); Helium's `helium` in a tree of an older zelium or of
# Helium alone (the warm-up's fallback).
browser_binary() {
    if grep -qs '_chrome_output_name = "zelium"' "${_src_dir}/chrome/BUILD.gn"; then
        echo zelium
    else
        echo helium
    fi
}

build() {
    cd "${_src_dir}" || return
    siso_cache_flags || return
    SISO_PATH="${SISO_PATH:-${_src_dir}/third_party/siso/cipd/siso}" \
        python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" \
        chrome chromedriver "$@"
}
