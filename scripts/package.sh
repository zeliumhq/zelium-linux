#!/usr/bin/env bash
# Packages build/src/out/Default into build/release (run it through package/docker-package.sh):
#   zelium-<version>-<arch>_linux.tar.xz   the browser in a folder, with its wrapper and desktop file
#   zelium-<version>-<arch>.AppImage       the same as an AppImage, with .zsync for updates
#   zelium-<version>-<arch>_symbols.zip    unstripped ELF files, for symbolizing crashes
#   zelium-bin_<version>-1_<arch>.deb      with MAKE_DEB=1
# Extra arguments go to appimagetool. Adapted from helium-linux's scripts/package.sh.
#
# Packaging the same build twice gives the same bytes, signatures aside (a GPG signature holds the
# time it was made): every file and folder gets the time SOURCE_DATE_EPOCH (docker-package.sh sets
# it to the commit's; in the AppImage mksquashfs sets it), the tarball lists them in name order
# with root as their owner, xz runs a fixed number of threads, the symbols zip is written in name
# order, and dpkg-deb, which the .deb's debbuild runs, takes SOURCE_DATE_EPOCH itself. The
# AppImage's runtime is type2-runtime's continuous release of when the packaging image was built
# (docker/package.Dockerfile), so a new image can change the AppImage's first megabyte.
#
# The browser's binary is `zelium`, with zelium's desktop file, app id and profile directory built
# in (zelium's docs/product-name.md). A zelium from before that rename (2026-12-18) builds Helium's
# `helium`, for which the wrappers set those (package/README.md).
set -euo pipefail

_current_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
_root_dir="$(cd "$_current_dir/.." && pwd)"
_build_dir="$_root_dir/build"
_out_dir="$_build_dir/src/out/Default"
_release_dir="$_build_dir/release"
_app_dir="$_release_dir/Zelium.AppDir"

_app_name="zelium"
if [ -e "$_out_dir/zelium" ]; then
    _binary="zelium"
else
    _binary="helium"
fi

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

_epoch="${SOURCE_DATE_EPOCH:?the time of every packaged file; docker-package.sh sets it}"
# Sets the time of every file and folder under the paths to _epoch, links themselves included.
_stamp() {
    find "$@" -exec touch -h -d "@${_epoch}" {} +
}

_signing=false
if [ -n "${GPG_PRIVATE_KEY:-}" ]; then
    _signing=true
fi

# The binary and its crash handler, then the list.
_runtime_files=("$_binary" "${_binary}_crashpad_handler")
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

# The app icon in each size zelium draws, which scripts/shared.sh (zelium_branding) put in
# build/icons: product_logo_<size>.png, each a PNG of that size. They go next to the binary, as
# Chrome's packages have theirs, and into hicolor (AppImage, .deb). A build of a zelium without
# them ships the build's product_logo_256.png only, as before.
_icons=()
_bad_icons=()
if [ -d "$_build_dir/icons" ] && [ ! -L "$_build_dir/icons" ]; then
    for icon in "$_build_dir/icons"/*; do
        [ -e "$icon" ] || [ -L "$icon" ] || continue
        name="$(basename "$icon")"
        size="${name#product_logo_}"
        size="${size%.png}"
        if [[ "$name" =~ ^product_logo_[0-9]+\.png$ ]] && [ -f "$icon" ] && [ ! -L "$icon" ] \
            && [[ "$(file -b "$icon")" == "PNG image data, $size x $size,"* ]]; then
            _icons+=("$icon")
        else
            _bad_icons+=("$name")
        fi
    done
fi
if [ ${#_bad_icons[@]} -gt 0 ]; then
    echo "error: not a product_logo_<size>.png of that size in $_build_dir/icons (or a link):" >&2
    printf '  %s\n' "${_bad_icons[@]}" >&2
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

# The 256 px one is the same file as the build's (apply_branding.py put it in the tree).
for icon in "${_icons[@]}"; do
    cp "$icon" "$_tarball_dir/"
done

cp "$_root_dir/package/zelium.desktop" "$_tarball_dir/"
sed "s|/opt/zelium/zelium\"|/opt/zelium/${_binary}\"|" "$_root_dir/package/apparmor.cfg" \
    > "$_tarball_dir/apparmor.cfg"
cp "$_root_dir/package/zelium-wrapper.sh" "$_tarball_dir/zelium-wrapper"
chmod 755 "$_tarball_dir/zelium-wrapper"
cp "$_root_dir/package/zelium-profile-move.sh" "$_tarball_dir/zelium-profile-move"

# `zelium` is the binary; a package of Helium's binary has `zelium` as a link to the wrapper.
(cd "$_tarball_dir" && ln -sf "$_binary" chrome)
if [ "$_binary" != zelium ]; then
    (cd "$_tarball_dir" && ln -sf zelium-wrapper zelium)
fi

# The unstripped ELF files from the build, in name order, each with the time _epoch, the way zip
# -D -X would store them if it could be told a time.
_syms_zip="$_release_dir/${_release_name}_symbols.zip"
rm -f "$_syms_zip"
find "$_tarball_dir" -type f -exec file {} + \
    | awk -F: '/ELF/ {print $1}' \
    | sed "s|^$_tarball_dir/||" \
    | LC_ALL=C sort \
    | python3 -c '
import os, sys, time, zipfile
out_dir, zip_path, epoch = sys.argv[1], sys.argv[2], int(sys.argv[3])
date_time = time.gmtime(max(epoch, 315532800))[:6]  # a zip holds no time before 1980
with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
    for name in sys.stdin.read().splitlines():
        info = zipfile.ZipInfo(name, date_time)
        info.compress_type = zipfile.ZIP_DEFLATED
        stat = os.stat(os.path.join(out_dir, name))
        info.external_attr = (stat.st_mode & 0xFFFF) << 16
        info.file_size = stat.st_size  # so that a file over 2 GiB gets zip64 headers
        info.create_system = 3
        with open(os.path.join(out_dir, name), "rb") as src, archive.open(info, "w") as dst:
            while chunk := src.read(1 << 20):
                dst.write(chunk)
' "$_out_dir" "$_syms_zip" "$_epoch"

if command -v eu-strip >/dev/null 2>&1; then
    _strip_cmd=(eu-strip)
else
    _strip_cmd=(strip --strip-unneeded)
fi

find "$_tarball_dir" -type f -exec file {} + \
    | awk -F: '/ELF/ {print $1}' \
    | xargs "${_strip_cmd[@]}"

_stamp "$_tarball_dir"
_size="$(du -sk "$_tarball_dir" | cut -f1)"

pushd "$_release_dir"

# pax format without the access and change times, and with headers that don't name tar's process;
# 4 threads whatever the machine has, as the way xz splits its input depends on the threads.
TAR_PATH="$_release_dir/$_tarball_name.tar.xz"
tar --sort=name --mtime="@${_epoch}" --owner=0 --group=0 --numeric-owner --format=posix \
    --pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime \
    -cf - "$_tarball_name" \
    | pv -s"${_size}k" \
    | xz -T4 -e9 > "$TAR_PATH" &
_tar_pid=$!

# create AppImage
rm -rf "$_app_dir"
mkdir -p "$_app_dir/opt/zelium/"
cp -a "$_tarball_dir"/. "$_app_dir/opt/zelium/"
cp "$_root_dir/package/zelium.desktop" "$_app_dir/"

cp "$_root_dir/package/zelium-wrapper-appimage.sh" "$_app_dir/AppRun"
chmod 755 "$_app_dir/AppRun"

# The icon in hicolor in every size the tarball has, for whatever integrates the AppImage into
# the desktop, and the 256 px one as the AppImage's own (Icon=zelium; appimagetool makes it the
# .DirIcon).
for icon in "$_app_dir/opt/zelium"/product_logo_*.png; do
    size="$(basename "$icon" .png)"
    size="${size#product_logo_}"
    case "$size" in
        ''|*[!0-9]*) continue ;;
    esac
    mkdir -p "$_app_dir/usr/share/icons/hicolor/${size}x${size}/apps"
    cp "$icon" "$_app_dir/usr/share/icons/hicolor/${size}x${size}/apps/zelium.png"
done
cp "$_app_dir/opt/zelium/product_logo_256.png" "$_app_dir/zelium.png"
ln -sfn zelium.png "$_app_dir/.DirIcon"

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

# appimagetool writes zelium.desktop again (and so the AppDir) just before mksquashfs, so the files
# get their time from mksquashfs (-all-time). Without SOURCE_DATE_EPOCH, which mksquashfs refuses
# next to that and to the creation time appimagetool gives it (-mkfs-time 0).
env -u SOURCE_DATE_EPOCH appimagetool \
    -u "$_update_info" \
    --mksquashfs-opt -all-time --mksquashfs-opt "$_epoch" \
    "${_appimage_args[@]}" \
    "$@" \
    "$_app_dir" \
    "$_release_name.AppImage"

# The .zsync names the AppImage's time: appimagetool's, made from the file it just wrote, again
# from the file with the time _epoch.
touch -d "@${_epoch}" "$_release_name.AppImage"
rm -f "$_release_name.AppImage.zsync"
zsyncmake -u "$_release_name.AppImage" -o "$_release_name.AppImage.zsync" "$_release_name.AppImage"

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
