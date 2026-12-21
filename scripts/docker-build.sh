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

# The remote compile cache's proxy, which zelium's CI package runs around this script (`cache run`
# of zelium's ci/zelium_ci: _reapi is its mode, _reapi_address where it listens), is on the gateway
# of Docker's default bridge, a private address, for this container on that bridge; its control
# endpoint and client key stay on the runner's loopback and RUNNER_TEMP, out of reach. A container
# that can't connect to it (a firewall on a self-hosted runner, say) compiles without the cache
# rather than failing.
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

# A compile that has to stop at a deadline (_task_deadline, seconds since the epoch: a part of the
# chained build, a warm-up shard) gets the time left until then, at most 5 hours and at least a
# minute.
if [ -n "${_task_deadline:-}" ]; then
    if ! [[ "${_task_deadline}" =~ ^[0-9]{1,12}$ ]]; then
        echo "_task_deadline must be seconds since the epoch, not '${_task_deadline}'" >&2
        exit 1
    fi
    _task_timeout=$((_task_deadline - $(date +%s)))
    if [ "$_task_timeout" -gt 18000 ]; then
        _task_timeout=18000
    elif [ "$_task_timeout" -lt 60 ]; then
        _task_timeout=60
    fi
    export _task_timeout
    echo "compiling for at most ${_task_timeout} s"
fi

# forward relevant envs when set
_extra_env=()
for name in _ci_step _gha_final _task_timeout _with_pgo _runner_environment _use_remoteexec _reapi \
            _reapi_address _warm_shard _warm_shards _warm_profile _relink_targets ARCH HELIUM_KEY \
            ZELIUM_THINLTO_SLOT ZELIUM_THINLTO_MARK; do
    if [ -n "${!name:-}" ]; then
        _extra_env+=(-e "$name")
    fi
done

# zelium's CI package (scripts/zelium-ci.sh), read-only: the one the job fetched for the pinned
# zelium when ZELIUM_CI names it, else the submodule's.
_ci_mount=()
if [ -n "${ZELIUM_CI:-}" ]; then
    _ci_mount=(-v "$(cd "${ZELIUM_CI}" && pwd -P):/zelium-ci:ro")
    _extra_env+=(-e ZELIUM_CI=/zelium-ci)
fi

# What the build reports to the step that runs it (status=...): the file that `cache run` reads
# once the build has exited (ZELIUM_CHILD_OUTPUT), never the runner's own GITHUB_OUTPUT.
_output_mount=()
if [ -n "${ZELIUM_CHILD_OUTPUT:-}" ] && [ -f "${ZELIUM_CHILD_OUTPUT}" ]; then
    _output_mount=(-v "${ZELIUM_CHILD_OUTPUT}:/zelium-output/output")
    _extra_env+=(-e ZELIUM_CHILD_OUTPUT=/zelium-output/output)
fi

# The ThinLTO cache archive that `cache run` verified, for the build to unpack into its tree once.
_thinlto_mount=()
if [ -n "${ZELIUM_THINLTO_ARCHIVE:-}" ] && [ -f "${ZELIUM_THINLTO_ARCHIVE}" ]; then
    _thinlto_mount=(-v "$(dirname "${ZELIUM_THINLTO_ARCHIVE}"):/zelium-thinlto")
    _extra_env+=(-e "ZELIUM_THINLTO_ARCHIVE=/zelium-thinlto/$(basename "${ZELIUM_THINLTO_ARCHIVE}")")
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

# On a GitHub-hosted runner with the swap that setup-swap.sh adds (8 GiB or more), the container
# gets the runner's memory but ZELIUM_HOST_MEM_RESERVE_MB (default 1536), and swap without a
# limit: when the links run memory out, the kernel then swaps the build's pages, not those of the
# runner's agent, the cache proxy and Docker. Without that the agent stopped answering GitHub in
# the links of a warm build twice, and the job ended as "The hosted runner lost communication
# with the server". The steps without that swap (preparing the tree) keep all of the memory.
_limits=()
if [ "${_runner_environment:-}" = github-hosted ]; then
    _mem_total_mb="$(awk '$1 == "MemTotal:" { print int($2 / 1024) }' /proc/meminfo)"
    _swap_total_mb="$(awk '$1 == "SwapTotal:" { print int($2 / 1024) }' /proc/meminfo)"
    _mem_reserve_mb="${ZELIUM_HOST_MEM_RESERVE_MB:-1536}"
    if [[ "$_mem_total_mb" =~ ^[0-9]+$ && "$_swap_total_mb" =~ ^[0-9]+$ \
        && "$_mem_reserve_mb" =~ ^[0-9]{1,6}$ ]]; then
        _mem_reserve_mb=$((10#$_mem_reserve_mb))
        if [ "$_swap_total_mb" -ge 8192 ] && [ "$_mem_total_mb" -ge $((4 * _mem_reserve_mb)) ]; then
            _limits=(--memory="$((_mem_total_mb - _mem_reserve_mb))m" --memory-swap=-1)
            echo "container memory: ${_limits[0]#--memory=} of ${_mem_total_mb}m, swap unlimited"
        fi
    fi
fi

_build_start=$(date)
echo "docker build start at ${_build_start}"

cd "${_base_dir}" && docker run --rm -i \
    -u "${_user_uidgid}" \
    "${_limits[@]}" \
    "${_network[@]}" \
    "${_mounts[@]}" \
    "${_ci_mount[@]}" \
    "${_output_mount[@]}" \
    "${_thinlto_mount[@]}" \
    "${_extra_env[@]}" "${_image}" bash "${_entrypoint}" "$@"

_build_end=$(date)
echo "docker build start at ${_build_start}, end at ${_build_end}"
