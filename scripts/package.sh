#!/usr/bin/env bash
# Packages build/src/out/Default into build/release (run it through package/docker-package.sh):
#   zelium-<version>-<arch>_linux.tar.xz   the browser in a folder, with its wrapper and desktop file
#   zelium-<version>-<arch>.AppImage       the same as an AppImage, with .zsync for updates
#   zelium-<version>-<arch>_symbols.zip    unstripped ELF files, for symbolizing crashes
#   zelium-bin_<version>-1_<arch>.deb      with MAKE_DEB=1
# Extra arguments go to appimagetool. Adapted from helium-linux's scripts/package.sh.
#
# The browser's binary is still `helium` (zelium's branding.patch leaves the binary, the icon and
# the profile directory as Helium has them); the wrappers set the window's app id, the desktop
# file it looks for and the profile's location so that zelium stays apart from an installed Helium.
set -euo pipefail

_current_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
_root_dir="$(cd "$_current_dir/.." && pwd)"
_build_dir="$_root_dir/build"
_out_dir="$_build_dir/src/out/Default"
_release_dir="$_build_dir/release"
_app_dir="$_release_dir/Zelium.AppDir"

_app_name="zelium"
_binary="helium"

# Data out of the build container, not code (see scripts/release-env.sh).
# shellcheck source=scripts/release-env.sh
. "$_root_dir/scripts/release-env.sh"
read_release_env "$_build_dir/release.env"
_version="$ZELIUM_VERSION"

_arch=$(grep '^target_cpu' "$_out_dir/args.gn" \
            | tail -1 \
            | sed 's/.*=//' \
            | cut -d'"' -f2)

if [ "$_arch" = "x64" ]; then
    _arch="x86_64"
fi

_release_name="$_app_name-$_version-$_arch"
_update_info="gh-releases-zsync|zeliumhq|zelium-linux|latest|$_app_name-*-$_arch.AppImage.zsync"
_tarball_name="${_release_name}_linux"
_tarball_dir="$_release_dir/$_tarball_name"

_signing=false
if [ -n "${GPG_PRIVATE_KEY:-}" ]; then
    _signing=true
fi

_runtime_files=()
while read -r file; do
    case "$file" in
        ''|'#'*) continue ;;
    esac
    _runtime_files+=("$file")
done < "$_root_dir/package/runtime-files.txt"

# Everything the packages take from the build, checked before anything is copied: a build that
# lacks some of it fails here once, naming all of it.
_missing=()
for file in "${_runtime_files[@]}"; do
    if [ ! -e "$_out_dir/$file" ] || [ -L "$_out_dir/$file" ]; then
        _missing+=("$file")
    fi
done
if ! compgen -G "$_out_dir/locales/*.pak" >/dev/null; then
    _missing+=("locales/*.pak")
fi
if [ ${#_missing[@]} -gt 0 ]; then
    echo "error: not in $_out_dir (or a link):" >&2
    printf '  %s\n' "${_missing[@]}" >&2
    exit 1
fi

echo "copying release files and creating $_tarball_name.tar.xz"

rm -rf "$_tarball_dir"
mkdir -p "$_tarball_dir"

for file in "${_runtime_files[@]}"; do
    cp -r "$_out_dir/$file" "$_tarball_dir/"
done

mkdir -p "$_tarball_dir/locales"
cp "$_out_dir/locales/"*.pak "$_tarball_dir/locales/"

cp "$_root_dir/package/zelium.desktop" "$_tarball_dir/"
cp "$_root_dir/package/apparmor.cfg" "$_tarball_dir/"
cp "$_root_dir/package/zelium-wrapper.sh" "$_tarball_dir/zelium-wrapper"
chmod 755 "$_tarball_dir/zelium-wrapper"

(cd "$_tarball_dir" && ln -sf "$_binary" chrome && ln -sf zelium-wrapper zelium)

_syms_zip="$_release_dir/${_release_name}_symbols.zip"
rm -f "$_syms_zip"
find "$_tarball_dir" -type f -exec file {} + \
    | awk -F: '/ELF/ {print $1}' \
    | sed "s|^$_tarball_dir/||" \
    | (cd "$_out_dir" && zip -q "$_syms_zip" -@)

if command -v eu-strip >/dev/null 2>&1; then
    _strip_cmd=(eu-strip)
else
    _strip_cmd=(strip --strip-unneeded)
fi

find "$_tarball_dir" -type f -exec file {} + \
    | awk -F: '/ELF/ {print $1}' \
    | xargs "${_strip_cmd[@]}"

_size="$(du -sk "$_tarball_dir" | cut -f1)"

pushd "$_release_dir"

TAR_PATH="$_release_dir/$_tarball_name.tar.xz"
tar cf - "$_tarball_name" \
    | pv -s"${_size}k" \
    | xz -T0 -e9 > "$TAR_PATH" &
_tar_pid=$!

# create AppImage
rm -rf "$_app_dir"
mkdir -p "$_app_dir/opt/zelium/" "$_app_dir/usr/share/icons/hicolor/256x256/apps/"
cp -a "$_tarball_dir"/. "$_app_dir/opt/zelium/"
cp "$_root_dir/package/zelium.desktop" "$_app_dir/"

cp "$_root_dir/package/zelium-wrapper-appimage.sh" "$_app_dir/AppRun"
chmod 755 "$_app_dir/AppRun"

# The icon is the product logo the build ships, Helium's until zelium has its own.
for out in "$_app_dir/zelium.png" "$_app_dir/usr/share/icons/hicolor/256x256/apps/zelium.png"; do
    cp "$_app_dir/opt/zelium/product_logo_256.png" "$out"
done

export APPIMAGETOOL_APP_NAME="Zelium"
export VERSION="$_version"

_appimage_args=()
if [ "$_signing" = true ]; then
    echo "$GPG_PRIVATE_KEY" | gpg --batch --import --passphrase "${GPG_PASSPHRASE:-}"
    if [ -n "${GPG_PASSPHRASE:-}" ]; then
        export APPIMAGETOOL_SIGN_PASSPHRASE="$GPG_PASSPHRASE"
    fi
    _appimage_args+=(--sign)
fi

# Without --runtime-file, appimagetool downloads the runtime from GitHub, once and without
# retrying; docker/package.Dockerfile fetched it already.
case "$_arch" in
    arm64) _runtime="/opt/appimage-runtime/runtime-aarch64" ;;
    *) _runtime="/opt/appimage-runtime/runtime-${_arch}" ;;
esac
if [ -f "$_runtime" ]; then
    _appimage_args+=(--runtime-file "$_runtime")
fi

appimagetool \
    -u "$_update_info" \
    "${_appimage_args[@]}" \
    "$@" \
    "$_app_dir" \
    "$_release_name.AppImage"

wait "$_tar_pid"
popd

if [ "${MAKE_DEB:-0}" = 1 ]; then
    "$_root_dir/package/mkdeb.sh" "$TAR_PATH"
fi

if [ "$_signing" = true ] && [ -n "${SIGN_TARBALL:-}" ]; then
    gpg --batch --pinentry-mode loopback \
        --detach-sign --armor --passphrase "${GPG_PASSPHRASE:-}" \
        --output "$TAR_PATH.asc" "$TAR_PATH"
fi

rm -rf "$_tarball_dir" "$_app_dir"
ls -la "$_release_dir"
