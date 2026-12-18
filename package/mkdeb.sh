#!/usr/bin/env bash
# Builds zelium-bin_<version>-1_<arch>.deb from a release tarball, with debbuild.
#
#   mkdeb.sh build/release/zelium-<version>-<arch>_linux.tar.xz
#
# Adapted from helium-linux's package/mkdeb.sh.
set -euxo pipefail

_current_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
_root_dir="$(cd "$_current_dir/.." && pwd)"
_release_dir="$_root_dir/build/release"
_spec_name="zelium-bin.spec"
_metainfo_name="io.github.zeliumhq.zelium.metainfo.xml"

# Data out of the build container, not code (see scripts/release-env.sh).
# shellcheck source=scripts/release-env.sh
. "$_root_dir/scripts/release-env.sh"
read_release_env "$_root_dir/build/release.env"

_tarball="$(realpath "${1:-}")"

if ! [ -f "$_tarball" ]; then
    echo "usage: $0 <path to .tar.xz from package.sh>" >&2
    exit 1
fi

_tarball_basename="$(basename "$_tarball")"
case "$_tarball_basename" in
    *x86_64*) _deb_arch="amd64" ;;
    *arm64*) _deb_arch="arm64" ;;
    *) echo "unknown architecture in $_tarball_basename" >&2; exit 1;;
esac

_debbuild_dir=$(mktemp -d)
_tmpbin=$(mktemp)
trap 'rm -rf "$_debbuild_dir"; rm -f "$_tmpbin"' EXIT

mkdir -p "$_debbuild_dir"/{BUILD,SOURCES,SPECS,DEBS}
ln -s "$_tarball" "$_debbuild_dir/SOURCES/"

sed -e "s/@VERSION@/${ZELIUM_VERSION}/" \
    -e "s/@DATE@/$(date -u -d "@${SOURCE_DATE_EPOCH:?}" +%Y-%m-%d)/" \
    "$_current_dir/$_metainfo_name.in" > "$_debbuild_dir/SOURCES/$_metainfo_name"

sed -e "s/@PACKAGE_VERSION@/${ZELIUM_PACKAGE_VERSION}/" \
    -e "s/@ZELIUM_VERSION@/${ZELIUM_VERSION}/" \
    "$_current_dir/$_spec_name" > "$_debbuild_dir/SPECS/$_spec_name"

# sanity check for shared libs, on the browser's binary: zelium, or Helium's helium from a zelium
# before its rename (whose tarball has zelium as a link to the wrapper)
_binary=zelium
if tar -tf "$_tarball" --wildcards '*/helium' > /dev/null 2>&1; then
    _binary=helium
fi
tar -xOf "$_tarball" --strip-components=1 --wildcards "*/$_binary" > "$_tmpbin"
_missing="$(ldd "$_tmpbin" 2>&1 | grep 'not found' || true)"

if [ -n "$_missing" ]; then
    echo "error: unresolved shared libraries found:" >&2
    echo "$_missing" >&2
    exit 1
fi

# dpkg-deb takes SOURCE_DATE_EPOCH (scripts/package.sh) for the times in the .deb; its xz gets a
# fixed number of threads, as in package.sh.
DPKG_DEB_THREADS_MAX=4 debbuild \
    --define "_topdir $_debbuild_dir" \
    --define "debbuild 1" \
    --define "_arch $_deb_arch" \
    --define "dist %{nil}" \
    -bb "$_debbuild_dir/SPECS/$_spec_name"

mkdir -p "$_release_dir"
mv "$_debbuild_dir"/DEBS/*/*.deb "$_release_dir/"
ls "$_release_dir"/*.deb
