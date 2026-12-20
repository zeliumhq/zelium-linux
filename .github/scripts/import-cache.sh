#!/bin/bash
# Unpacks the build directory that the job before packed with export-cache.sh, and checks that
# the files kept their mtimes to the nanosecond: siso builds every output again whose mtime
# differs from its state (see export-cache.sh), which would cost this job its 5 hours.
#
#   import-cache.sh ARCHIVE
#
# ARCHIVE: the tree's archive, which the caller checked against the digest the job before
# reported (.github/cache/build-cache-$ARCH.tar.zst without an argument). It is deleted once
# unpacked.
set -euxo pipefail

_base_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && cd ../.. && pwd)"
_cache_tar="${1:-$_base_dir/.github/cache/build-cache-$ARCH.tar.zst}"
_marker="$_base_dir/build/.mtime-marker"

# Only build/: the tarball is the build container's output, and nothing in it may land on the
# scripts that the steps after this one run.
zstd -d -c "${_cache_tar}" | tar -xf - -C "${_base_dir}" build

# we no longer need the tarball once it's
# extracted, so let's get rid of it
rm "${_cache_tar}"

if [ ! -f "$_marker.mtime" ]; then
    echo "::error::the build cache has no mtime marker; it was packed by an older export-cache.sh" \
        "that drops nanoseconds, and siso would rebuild the whole tree from it"
    exit 1
fi

want="$(cat "$_marker.mtime")"
have="$(find "$_marker" -maxdepth 0 -printf '%T@')"
if [ "$want" != "$have" ]; then
    echo "::error::the build tree lost its mtimes on the way (the marker had mtime ${want} when packed," \
        "${have} when unpacked); siso would rebuild everything"
    exit 1
fi
echo "mtimes kept to the nanosecond (marker: ${have})"
