#!/bin/bash
# CI entrypoint inside the builder container (scripts/docker-build.sh runs it when CI is set).
#
#   _ci_step=prepare  prepares the tree up to gn gen (needs the submodules)
#   _ci_step=build    compiles for at most _task_timeout seconds (default 5 h), then stops so the
#                     next job can continue; writes status=running|completed to GITHUB_OUTPUT
#   _ci_step=all      prepares and compiles in one go, without a time limit (single-job builds)
#
# _with_pgo=false builds without PGO (with it, a missing profile fails the prepare step);
# _gha_final=true makes running out of time an error.
set -euxo pipefail

# shellcheck source=scripts/shared.sh
. "/repo/scripts/shared.sh"

setup_environment

# sccache keeps its objects in the GitHub Actions cache, whose URL and token
# mozilla-actions/sccache-action exports; without them it is left out.
if [ -n "${ACTIONS_RESULTS_URL:-}${ACTIONS_CACHE_URL:-}" ]; then
    export SCCACHE_GHA_ENABLED=on
    export SCCACHE_GHA_VERSION="zelium-${_build_arch}"
fi

compile() {
    local timeout_s="$1" rc

    cd "$_src_dir"
    export SISO_PATH="${_src_dir}/third_party/siso/cipd/siso"

    set +e
    if [ "$timeout_s" -gt 0 ]; then
        timeout -k 5m -s INT "${timeout_s}s" \
            python3 third_party/depot_tools/autoninja.py -C out/Default chrome chromedriver
    else
        python3 third_party/depot_tools/autoninja.py -C out/Default chrome chromedriver
    fi
    rc=$?
    set -e

    if [ "$rc" -eq 124 ] && [ "${_gha_final:-false}" != true ]; then
        echo "Task timed out after ${timeout_s}s; continuing in the next job."
        echo "status=running" >> "${GITHUB_OUTPUT:-/dev/null}"
        return 0
    elif [ "$rc" -eq 0 ] && [ -x "${_out_dir}/helium" ] && [ -x "${_out_dir}/chromedriver" ]; then
        echo "status=completed" >> "${GITHUB_OUTPUT:-/dev/null}"
    elif [ "$rc" -eq 0 ]; then
        echo "the build finished, but ${_out_dir}/helium or chromedriver is missing" >&2
        rc=1
    fi

    return "$rc"
}

case "${_ci_step:-}" in
    prepare)
        prepare_tree "${_with_pgo:-true}"
        ;;
    build)
        compile "${_task_timeout:-18000}"
        ;;
    all)
        prepare_tree "${_with_pgo:-true}"
        compile 0
        ;;
    *)
        echo "unknown _ci_step '${_ci_step:-}': prepare, build or all" >&2
        exit 1
        ;;
esac
