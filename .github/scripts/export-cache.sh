#!/bin/bash
# Packs the build directory for the next job.
#
#   export-cache.sh ARCHIVE
#
# writes ARCHIVE (build-cache-$ARCH.tar.zst in the directory the build composite uploads and
# hashes; .github/cache/build-cache-$ARCH.tar.zst without an argument).
#
# siso keeps the build's state in out/Default/.siso_fs_state, with every file's mtime in
# nanoseconds, and forgets an output (so it builds it again) whose mtime on disk no longer
# matches. tar's default (GNU) format keeps whole seconds only, so every part after the first
# rebuilt the tree from scratch. The POSIX (pax) format keeps nanoseconds; atime and ctime,
# which siso doesn't use, are left out of its headers.
#
# The marker's mtime, written down next to it, lets import-cache.sh check that the next job
# unpacked the tree with the same mtimes.
#
# By default tar deletes each file once it is packed: nothing reads the tree after this (the runner is
# discarded), and the disk then never has to hold
# the whole tree and its tarball (several GB more each part) at once, next to the swapfile.
# KEEP_TREE=true keeps it: the part that completed the build links again in it afterwards, to
# compare its link with one without the ThinLTO cache (.github/actions/build, in-part-check).
set -euxo pipefail

_base_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && cd ../.. && pwd)"
_cache_tar="${1:-${_base_dir}/.github/cache/build-cache-$ARCH.tar.zst}"
_marker="build/.mtime-marker"

cd "$_base_dir"

[ -d build ] && [ ! -L build ] || exit 1

mkdir -p "$(dirname "$_cache_tar")"
rm -rf "build/download_cache"

# The build container wrote build/: a marker it left as a link must not lead these writes out.
rm -f "$_marker" "$_marker.mtime"
: > "$_marker"
find "$_marker" -maxdepth 0 -printf '%T@\n' > "$_marker.mtime"

# The thinlto_check job links again in the whole tree (RELINK=true: the build linked with a
# restored ThinLTO cache, and the plan compares it). Otherwise the release's package job only
# needs the runtime files, even when the link reused cached objects.
paths=(build)
options=(--remove-files)
if [ "${RELEASE_BUILD:-}" = true ] && [ "${RELINK:-}" != true ]; then
    if [ "${BUILD_STATUS:-}" = completed ]; then
        out=build/src/out/Default
        for parent in build/src build/src/out "$out" "$out/locales"; do
            if [ ! -d "$parent" ] || [ -L "$parent" ]; then
                echo "::error::unexpected release directory: $parent"
                exit 1
            fi
        done
        # shellcheck source=scripts/package-inputs.sh
        . ./scripts/package-inputs.sh
        package_inputs "$out"
        paths=("$_marker" "$_marker.mtime" build/release.env "$out/args.gn"
               "${_runtime_files[@]/#/$out/}" "$out"/locales/*.pak)
        if [ -e build/icons ] || [ -L build/icons ]; then
            paths+=(build/icons)
        fi
        # The input tree came from a build container. Reject links and special
        # files, including those nested under icons or hyphen-data.
        bad="$(find "${paths[@]}" ! -type f ! -type d -print -quit)"
        if [ -n "$bad" ]; then
            echo "::error::unexpected link or special file in release inputs"
            exit 1
        fi
        echo "Packing only the release inputs"
        options=()
    elif [ "$(df -Pk . | awk 'END {print $4}')" -ge $((32 * 1024 * 1024)) ]; then
        # On roomy hosted runners, avoid unlinking hundreds of thousands of
        # source files while tar is walking the tree. The runner is disposable.
        options=()
    fi
fi

# The part links again in the tree once it is handed on (it checked the disk has the room).
if [ "${KEEP_TREE:-}" = true ]; then
    options=()
fi

df -h .
tar --format=posix --pax-option=delete=atime,delete=ctime "${options[@]}" -cf - "${paths[@]}" \
    | zstd -f -T0 -3 -o "${_cache_tar}"
ls -l "${_cache_tar}"
df -h .
