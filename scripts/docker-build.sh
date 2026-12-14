#!/usr/bin/env bash
# Runs the build inside docker/build.Dockerfile (Debian trixie), with this repository mounted at
# /repo. Locally it runs scripts/build.sh; in CI (CI is set) it runs .github/scripts/build.sh.
# Adapted from helium-linux's scripts/docker-build.sh.
set -euo pipefail

_base_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && cd .. && pwd)"
_image="zelium-builder:trixie-slim"

# match host user to avoid permission issues on bind mount
_user_uidgid="$(id -u):$(id -g)"
_docker_image_args=()

if [ "$_user_uidgid" != "0:0" ]; then
    _docker_image_args+=(--build-arg "UID=$(id -u)")
    _docker_image_args+=(--build-arg "GID=$(id -g)")
fi

if [ -z "${_use_existing_image:-}" ]; then
    echo "building docker image '${_image}'"
    (cd "${_base_dir}/docker" && \
        docker buildx build --load \
            -t "${_image}" \
            -f ./build.Dockerfile \
            "${_docker_image_args[@]}" .)
else
    echo "using existing docker image '${_image}'"
fi

# choose entrypoint: CI or local
_entrypoint="/repo/scripts/build.sh"
if [ -n "${CI:-}" ]; then
    _entrypoint="/repo/.github/scripts/build.sh"
fi

# forward relevant envs when set
_extra_env=()
for name in _ci_step _gha_final _task_timeout _with_pgo _runner_environment GITHUB_OUTPUT ARCH; do
    if [ -n "${!name:-}" ]; then
        _extra_env+=(-e "$name")
    fi
done

for name in $(env | grep -E '^(SCCACHE|ACTIONS)_' | cut -d= -f1); do
    _extra_env+=(-e "$name")
done

_gha_mount=()
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    _gha_mount=(-v "$GITHUB_OUTPUT:$GITHUB_OUTPUT")
fi

_build_start=$(date)
echo "docker build start at ${_build_start}"

cd "${_base_dir}" && docker run --rm -i \
    -u "${_user_uidgid}" \
    -v "${_base_dir}:/repo" \
    "${_gha_mount[@]}" \
    "${_extra_env[@]}" "${_image}" bash "${_entrypoint}" "$@"

_build_end=$(date)
echo "docker build start at ${_build_start}, end at ${_build_end}"
