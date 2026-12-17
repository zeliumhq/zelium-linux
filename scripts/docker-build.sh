#!/usr/bin/env bash
# Runs the build inside docker/build.Dockerfile (Debian trixie), with this repository mounted
# read-only at /repo and build/ writable. Locally it runs scripts/build.sh; in CI (CI is set) it
# runs .github/scripts/build.sh.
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

# The remote compile cache's proxy (.github/actions/reapi-cache-start) listens on the gateway of
# Docker's default bridge, a private address, for this container on that bridge; its control
# endpoint, client key and token stay on the runner's loopback and RUNNER_TEMP, out of reach. A
# container that can't connect to it (a firewall on a self-hosted runner, say) compiles without
# the cache rather than failing.
_network=()
if [ -n "${_reapi_address:-}" ]; then
    if ! [[ "${_reapi_address}" =~ ^(10\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]{1,3}\.[0-9]{1,3}:[0-9]+$ ]]; then
        echo "_reapi_address must be a private IPv4 address and port, not '${_reapi_address}'" >&2
        exit 1
    fi
    _network=(--network=bridge)
    if ! docker run --rm --network=bridge -u "${_user_uidgid}" "${_image}" \
            timeout 10 bash -c 'exec 3<>"/dev/tcp/${1%:*}/${1##*:}"' _ "${_reapi_address}"; then
        echo "::warning title=Remote cache::the build container can't connect to" \
            "reapi-trust-proxy on ${_reapi_address}; compiling without the remote cache"
        unset _reapi _reapi_address
    fi
fi

# forward relevant envs when set
_extra_env=()
for name in _ci_step _gha_final _task_timeout _with_pgo _runner_environment _use_remoteexec _reapi \
            _reapi_address _warm_shard _warm_shards GITHUB_OUTPUT ARCH; do
    if [ -n "${!name:-}" ]; then
        _extra_env+=(-e "$name")
    fi
done

_gha_mount=()
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    _gha_mount=(-v "$GITHUB_OUTPUT:$GITHUB_OUTPUT")
fi

# The checkout is mounted read-only: the container runs the code of the tree it builds (in CI a
# zelium-ref may be any branch), and the steps after it on the runner run .github/ and scripts/
# from this same checkout. It writes to build/ only, and to the one directory that Helium's
# generate_resources.py writes in its submodule (resources/generated, which git ignores).
mkdir -p "${_base_dir}/build"
_mounts=(-v "${_base_dir}:/repo:ro" -v "${_base_dir}/build:/repo/build")
_generated="zelium/helium-linux/helium-chromium/resources/generated"
if [ -d "${_base_dir}/${_generated%/generated}" ]; then
    mkdir -p "${_base_dir}/${_generated}"
    _mounts+=(-v "${_base_dir}/${_generated}:/repo/${_generated}")
fi

_build_start=$(date)
echo "docker build start at ${_build_start}"

cd "${_base_dir}" && docker run --rm -i \
    -u "${_user_uidgid}" \
    "${_network[@]}" \
    "${_mounts[@]}" \
    "${_gha_mount[@]}" \
    "${_extra_env[@]}" "${_image}" bash "${_entrypoint}" "$@"

_build_end=$(date)
echo "docker build start at ${_build_start}, end at ${_build_end}"
