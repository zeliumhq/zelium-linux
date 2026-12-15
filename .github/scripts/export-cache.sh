#!/bin/bash
# Packs the build directory into .github/cache/build-cache-$ARCH.tar.zst for the next job.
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
# tar deletes each file once it is packed: nothing reads the tree after this (the runner is
# discarded, a self-hosted one's checkout cleans build/ out), and the disk then never has to hold
# the whole tree and its tarball (several GB more each part) at once, next to the swapfile.
set -euxo pipefail

_base_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && cd ../.. && pwd)"
_cache_tar="${_base_dir}/.github/cache/build-cache-$ARCH.tar.zst"
_marker="build/.mtime-marker"

cd "$_base_dir"

[ -d "build" ] || exit 1

mkdir -p "$(dirname "$_cache_tar")"
rm -rf "build/download_cache"

# The build container wrote build/: a marker it left as a link must not lead these writes out.
rm -f "$_marker" "$_marker.mtime"
: > "$_marker"
find "$_marker" -maxdepth 0 -printf '%T@\n' > "$_marker.mtime"

df -h .
tar --format=posix --pax-option=delete=atime,delete=ctime --remove-files -cf - "build" \
    | zstd -f -T0 -3 -o "${_cache_tar}"
ls -l "${_cache_tar}"
df -h .
