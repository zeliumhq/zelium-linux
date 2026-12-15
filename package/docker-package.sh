#!/usr/bin/env bash
# Packages a finished build (build/src/out/Default and build/release.env) inside
# docker/package.Dockerfile. Signs the AppImage and the tarball when GPG_PRIVATE_KEY is set
# (GPG_PASSPHRASE if the key has one); MAKE_DEB=1 also builds the .deb.
# Adapted from helium-linux's package/docker-package.sh.
set -euo pipefail

_current_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
_root_dir="$(cd "${_current_dir}/.." && pwd)"

_image="zelium-packager:trixie-slim"
_user_uidgid="$(id -u):$(id -g)"
_docker_image_args=()
_make_deb=${MAKE_DEB:-0}

for file in "${_root_dir}/build/release.env" "${_root_dir}/build/src/out/Default/args.gn"; do
    if [ ! -f "$file" ]; then
        echo "missing $file: build zelium first (scripts/docker-build.sh)" >&2
        exit 1
    fi
done

if [ "$_user_uidgid" != "0:0" ]; then
    _docker_image_args+=(--build-arg "UID=$(id -u)")
    _docker_image_args+=(--build-arg "GID=$(id -g)")
fi

# The image fetches Debian's packages, debbuild, appimagetool and the AppImage runtime, at the end
# of a day-long build in CI: a network error gets more tries (the layers that worked are cached).
# shellcheck source=scripts/retry.sh
. "${_root_dir}/scripts/retry.sh"
retry docker buildx build --load -t "${_image}" -f "${_root_dir}/docker/package.Dockerfile" \
    "${_docker_image_args[@]}" "${_root_dir}/docker"

_gpg_docker_flags=()
if [ -n "${GPG_PRIVATE_KEY:-}" ]; then
    _gpg_docker_flags=(-e GPG_PRIVATE_KEY -e GPG_PASSPHRASE -e SIGN_TARBALL=1)
fi

# The checkout read-only and build/ writable, as for the build (scripts/docker-build.sh): the tree
# comes out of the build container, and the steps after this one run .github/ and scripts/ from
# the checkout. build/release, where everything is written, has to be a directory of the tree, not
# a link that the tree brought along.
if [ -L "${_root_dir}/build/release" ]; then
    rm -f "${_root_dir}/build/release"
fi
mkdir -p "${_root_dir}/build/release"

cd "${_root_dir}" && docker run --rm -i \
    -u "${_user_uidgid}" \
    "${_gpg_docker_flags[@]}" \
    -e APPIMAGE_EXTRACT_AND_RUN=1 \
    -e HOME=/home/builder \
    -e GNUPGHOME=/home/builder/.gnupg \
    -e MAKE_DEB="$_make_deb" \
    -v "${_root_dir}:/repo:ro" \
    -v "${_root_dir}/build:/repo/build" \
    "${_image}" bash "/repo/scripts/package.sh" "$@"
