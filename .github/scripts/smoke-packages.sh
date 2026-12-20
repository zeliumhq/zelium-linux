#!/bin/bash
# Smoke-tests the packages of a build on a GitHub-hosted Ubuntu runner (smoke.yml):
#
#   smoke-packages.sh DIR ARCH
#
# DIR holds the run's zelium-*-ARCH.env release info, tarball, AppImage and .deb. Each package is
# checked for what zelium ships in it and started with zelium's `smoke` (ci/zelium_ci/smoke.py):
#   1. the .deb, installed with apt (its dependencies resolve) and started as /usr/bin/zelium, with
#      the sandbox, under the AppArmor profile it installs: Ubuntu 24.04 lets no other program
#      make the user namespaces the sandbox needs (kernel.apparmor_restrict_unprivileged_userns);
#   2. the tarball, unpacked and started as ./zelium, with the sandbox (that sysctl off);
#   3. the AppImage, extracted by its own runtime (APPIMAGE_EXTRACT_AND_RUN, no FUSE needed).
# Runs all three and fails at the end if any failed; writes a table to GITHUB_STEP_SUMMARY. Needs
# sudo (apt, sysctl). Packages of a zelium from before the binary's rename (2026-12-18) have
# Helium's `helium` binary, whose --version names Helium: that is all they are let off.
set -euo pipefail

dir="$(realpath "$1")"
arch="$2"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
smoke=(bash "$root/scripts/zelium-ci.sh" smoke)
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
work="${RUNNER_TEMP:-/tmp}/zelium-smoke"
rm -rf "$work"
mkdir -p "$work"

# shellcheck source=scripts/release-env.sh
. "$root/scripts/release-env.sh"

case "$arch" in
    x86_64) deb_arch=amd64 ;;
    arm64) deb_arch=arm64 ;;
    *) echo "::error::unknown architecture $arch"; exit 1 ;;
esac

shopt -s nullglob
infos=("$dir"/zelium-*-"$arch".env)
if [ ${#infos[@]} -ne 1 ]; then
    echo "::error::want one zelium-*-${arch}.env release info in $dir, found ${#infos[@]}"
    exit 1
fi
if ! read_release_env "${infos[0]}"; then
    echo "::error::$(basename "${infos[0]}") is not a release info file"
    exit 1
fi
echo "zelium ${ZELIUM_VERSION} (${ZELIUM_COMMIT:0:12}), Helium ${HELIUM_VERSION}," \
    "Chromium ${CHROMIUM_VERSION}, zelium-linux ${ZELIUM_LINUX_COMMIT:0:12}"

tarball="$dir/zelium-${ZELIUM_VERSION}-${arch}_linux.tar.xz"
appimage="$dir/zelium-${ZELIUM_VERSION}-${arch}.AppImage"
debs=("$dir"/zelium-bin_*_"${deb_arch}".deb)
deb="${debs[0]:-$dir/zelium-bin_${ZELIUM_PACKAGE_VERSION}-1_${deb_arch}.deb}"
if [ ${#debs[@]} -gt 1 ]; then
    echo "::error::more than one zelium-bin_*_${deb_arch}.deb in $dir"
    exit 1
fi

declare -A result=()
failed=0
fail() {
    echo "::error::$1"
    failed=1
}

# The name `--version` of the binary in $1 starts with: Helium's binary, in a package of a zelium
# from before the rename, still says Helium.
version_product() {
    if [ -f "$1/helium" ] && [ ! -L "$1/helium" ]; then
        echo Helium
    else
        echo Zelium
    fi
}

# What the tarball, the AppImage's opt/zelium and the .deb's /opt/zelium all hold: zelium's
# binary, desktop file and icons, and what the browser loads at its start.
check_layout() {
    local base="$1" what="$2" size file binary=zelium
    if [ "$(version_product "$base")" = Helium ]; then
        binary=helium
    fi
    for file in "$binary" "${binary}_crashpad_handler" zelium zelium-wrapper zelium.desktop \
        resources.pak chrome_100_percent.pak chrome_200_percent.pak icudtl.dat \
        v8_context_snapshot.bin locales/en-US.pak; do
        if [ ! -e "$base/$file" ]; then
            fail "$what: no $file"
        fi
    done
    if [ "$(head -c 4 "$base/$binary" 2>/dev/null | od -An -tx1 | tr -d ' \n')" != 7f454c46 ]; then
        fail "$what: $binary is not an ELF file"
    fi
    if ! grep -qx 'Name=Zelium' "$base/zelium.desktop" 2>/dev/null \
        || ! grep -qx 'Icon=zelium' "$base/zelium.desktop" 2>/dev/null; then
        fail "$what: zelium.desktop does not say Name=Zelium and Icon=zelium"
    fi
    # zelium's icon in every size it draws (scripts/package.sh checks the same before packaging).
    for size in 16 22 24 32 48 64 128 256; do
        file="$base/product_logo_${size}.png"
        if [[ "$(file -b "$file" 2>/dev/null)" != "PNG image data, $size x $size,"* ]]; then
            fail "$what: product_logo_${size}.png is not a ${size}x${size} PNG"
        fi
    done
}

# run_smoke NAME BROWSER VERSION_PRODUCT [`smoke` arguments]
run_smoke() {
    local name="$1" browser="$2" version_product="$3" start status
    shift 3
    echo "::group::$name: smoke"
    start=$SECONDS
    if "${smoke[@]}" --browser "$browser" --helium-version "$HELIUM_VERSION" \
        --chromium-version "$CHROMIUM_VERSION" --version-flag \
        --version-product "$version_product" --work-dir "$work" "$@"; then
        status=passed
    else
        status=failed
        failed=1
    fi
    echo "::endgroup::"
    result[$name]="$status in $((SECONDS - start)) s"
    echo "$name: ${result[$name]}"
}

for file in "$tarball" "$appimage" "$deb"; do
    if [ ! -f "$file" ]; then
        fail "no $(basename "$file") in $dir"
    fi
done

# 1. The .deb, as Ubuntu 24.04 runs it: user namespaces only for programs with an AppArmor
# profile that allows them, which the package's postinst loads.
userns_sysctl=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
echo "apparmor_restrict_unprivileged_userns: $(cat "$userns_sysctl" 2>/dev/null || echo absent)"
if [ -f "$deb" ]; then
    echo "::group::.deb: install"
    dpkg-deb --info "$deb" | sed -n '/Package:/,$p'
    for field in "Package zelium-bin" "Version ${ZELIUM_PACKAGE_VERSION}-1" \
        "Architecture ${deb_arch}"; do
        value="$(dpkg-deb --field "$deb" "${field%% *}")"
        if [ "$value" != "${field#* }" ]; then
            fail ".deb: ${field%% *} is ${value}, not ${field#* }"
        fi
    done
    # The runner's package lists can be out of date; a failed update is apt-get install's to judge.
    sudo apt-get update -q -o Acquire::Retries=5 || true
    if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o Acquire::Retries=5 \
        --no-install-recommends "$deb"; then
        echo "::endgroup::"
        check_layout /opt/zelium .deb
        for file in /usr/bin/zelium /usr/share/applications/zelium.desktop \
            /usr/share/icons/hicolor/256x256/apps/zelium.png /etc/apparmor.d/zelium-bin; do
            [ -e "$file" ] || fail ".deb: no $file"
        done
        run_smoke .deb /usr/bin/zelium "$(version_product /opt/zelium)"
    else
        echo "::endgroup::"
        fail ".deb: apt-get install failed"
        result[.deb]="failed (apt-get install)"
    fi
fi

# The tarball and the AppImage come with no AppArmor profile: allow user namespaces, as a user of
# them on Ubuntu 24.04 has to (the AppImage would otherwise ask for sudo to make one).
if [ -f "$userns_sysctl" ]; then
    sudo sysctl -q -w kernel.apparmor_restrict_unprivileged_userns=0
fi

# 2. The tarball.
if [ -f "$tarball" ]; then
    mkdir -p "$work/tarball"
    top="$work/tarball/zelium-${ZELIUM_VERSION}-${arch}_linux"
    if ! tar -xf "$tarball" -C "$work/tarball"; then
        fail "tarball: does not unpack"
        result[tarball]="failed (tar)"
    elif [ ! -d "$top" ]; then
        fail "tarball: no folder $(basename "$top") in it"
        result[tarball]="failed (layout)"
    else
        check_layout "$top" tarball
        run_smoke tarball "$top/zelium" "$(version_product "$top")"
    fi
    rm -rf "$work/tarball"
fi

# 3. The AppImage, run as a user would without FUSE: its runtime extracts it on every start.
if [ -f "$appimage" ]; then
    chmod +x "$appimage"
    mkdir -p "$work/appimage"
    root_dir="$work/appimage/squashfs-root"
    if ! (cd "$work/appimage" && "$appimage" --appimage-extract > /dev/null); then
        fail "AppImage: --appimage-extract failed"
        result[AppImage]="failed (extract)"
    elif [ ! -d "$root_dir/opt/zelium" ]; then
        fail "AppImage: no opt/zelium in it"
        result[AppImage]="failed (layout)"
    else
        check_layout "$root_dir/opt/zelium" AppImage
        for file in AppRun zelium.desktop zelium.png .DirIcon \
            usr/share/icons/hicolor/256x256/apps/zelium.png; do
            [ -e "$root_dir/$file" ] || fail "AppImage: no $file"
        done
        product="$(version_product "$root_dir/opt/zelium")"
        rm -rf "$work/appimage"
        export APPIMAGE_EXTRACT_AND_RUN=1
        run_smoke AppImage "$appimage" "$product"
    fi
fi

{
    echo "### Smoke test of zelium ${ZELIUM_VERSION} (${arch})"
    echo
    echo "| Package | Result |"
    echo "|---|---|"
    for name in .deb tarball AppImage; do
        echo "| $name | ${result[$name]:-not run} |"
    done
} >> "$summary"

if [ "$failed" != 0 ]; then
    echo "::error::the smoke test of zelium ${ZELIUM_VERSION} (${arch}) failed"
    exit 1
fi
echo "all packages passed"
