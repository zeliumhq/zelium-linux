#!/bin/bash
# CI entrypoint inside the builder container (scripts/docker-build.sh runs it when CI is set).
#
#   _ci_step=prepare  prepares the tree up to gn gen (needs the submodules)
#   _ci_step=build    compiles for at most _task_timeout seconds (default 5 h, 0: no limit), then
#                     stops so the next job can continue; writes status=running|completed to
#                     GITHUB_OUTPUT
#   _ci_step=all      prepares and compiles in one go, without a time limit
#
# _with_pgo=false builds without PGO (with it, a missing profile fails the prepare step);
# _gha_final=true makes running out of time an error. _use_remoteexec=true prepares the tree for
# the remote compile cache, which _reapi and _reapi_address then point siso at (see
# siso_cache_flags in scripts/shared.sh).
set -euxo pipefail

# shellcheck source=scripts/shared.sh
. "/repo/scripts/shared.sh"

setup_environment

# How siso took over the tree that the job before handed down, and whether it saved its state for
# the next job; siso logs to the container's /tmp, which is gone once the job ends. In
# "load state done: eq:… new:… not-exist:… fail:… invalidate:…", the entries counted as new or
# invalidate are forgotten and their steps run again: thousands of them mean the tree came over
# with other mtimes (see export-cache.sh) and this part started over.
siso_state_report() {
    local log="${_out_dir}/siso.INFO" lines counts new invalidate

    [ -r "$log" ] || return 0
    lines="$(grep -hE 'load state done|Saved fs state|not save state|Failed to (load|save) fs state' \
        "$log")" || return 0
    echo "$lines"

    counts="$(grep -m1 -oE 'load state done: .*' <<< "$lines")" || return 0
    new="$(grep -oE ' new:[0-9]+' <<< "$counts" | cut -d: -f2)" || new=0
    invalidate="$(grep -oE ' invalidate:[0-9]+' <<< "$counts" | cut -d: -f2)" || invalidate=0
    if [ $((new + invalidate)) -ge 1000 ]; then
        __annotate warning "siso forgot $((new + invalidate)) entries of the build tree it was" \
            "handed and built them again (${counts})"
    fi
}

compile() {
    local timeout_s="$1" rc timed_out=false started="$SECONDS"

    cd "$_src_dir"
    export SISO_PATH="${_src_dir}/third_party/siso/cipd/siso"
    siso_cache_flags

    set +e
    if [ "$timeout_s" -gt 0 ]; then
        timeout -k 5m -s INT "${timeout_s}s" \
            python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" \
            chrome chromedriver
    else
        python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" \
            chrome chromedriver
    fi
    rc=$?
    set -e

    siso_state_report

    # timeout exits 124 once it stopped the build, or 137 (KILL) when siso hadn't stopped 5 minutes
    # after that. Then siso hasn't saved its state, and the next job redoes this one's work, which
    # still beats ending the whole chain; 137 before the deadline is the OOM killer, though.
    if [ "$rc" -eq 124 ] || { [ "$rc" -eq 137 ] && [ "$timeout_s" -gt 0 ] \
            && [ $((SECONDS - started)) -ge "$timeout_s" ]; }; then
        timed_out=true
    fi

    if [ "$timed_out" = true ] && [ "${_gha_final:-false}" != true ]; then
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
