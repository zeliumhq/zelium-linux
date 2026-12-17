#!/bin/bash
# CI entrypoint inside the builder container (scripts/docker-build.sh runs it when CI is set).
#
#   _ci_step=prepare  prepares the tree up to gn gen (needs the submodules)
#   _ci_step=build    compiles for at most _task_timeout seconds (default 5 h, 0: no limit), then
#                     stops so the next job can continue; writes status=running|completed to
#                     GITHUB_OUTPUT
#   _ci_step=all      prepares and compiles in one go, without a time limit
#   _ci_step=relink   links helium again (the ThinLTO cache check, thinlto-check.yml)
#   _ci_step=prepare-warm, build-warm
#                     the cache warm-up (docs/warm-up.md): prepare_tree_warm, and compile_warm of
#                     shard _warm_shard of _warm_shards; writes status=completed|timeout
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

# One siso run over the targets after TIMEOUT_S: siso_run TIMEOUT_S TARGET... (TIMEOUT_S 0: without
# a time limit).
siso_run() {
    local timeout_s="$1"
    shift
    if [ "$timeout_s" -gt 0 ]; then
        timeout -k 5m -s INT "${timeout_s}s" \
            python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" "$@"
    else
        python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" "$@"
    fi
}

compile() {
    local timeout_s="$1" rc timed_out=false started="$SECONDS" mem_mb first target left

    cd "$_src_dir"
    export SISO_PATH="${_src_dir}/third_party/siso/cipd/siso"
    siso_cache_flags

    # A GitHub-hosted runner has 16 GB. When a warm build misses the cache for chrome/browser (a
    # change to a generated header), it compiles the heaviest files there (browser_prefs.cc,
    # profile_impl.cc) while lld links v8_context_snapshot_generator in 6 GB beside siso's 4.5 GB,
    # and the runner stopped answering three times at that point. With less than 24 GB, siso runs 3
    # local jobs instead of one per core and keeps its Go heap under 3 GiB. The warm-up, which
    # links nothing, keeps all of them.
    mem_mb="$(awk '$1 == "MemTotal:" { print int($2 / 1024) }' /proc/meminfo)"
    if [[ "$mem_mb" =~ ^[0-9]+$ ]] && [ "$mem_mb" -lt 24576 ]; then
        export SISO_LIMITS=local=3 GOMEMLIMIT=3GiB
        echo "${mem_mb} MiB of memory: SISO_LIMITS=${SISO_LIMITS} GOMEMLIMIT=${GOMEMLIMIT}"
    fi

    # Those limits did not stop it: the runner went silent five times out of five less than a
    # minute into lld's link of v8_context_snapshot_generator or code_cache_generator (ThinLTO,
    # 6 GB and growing) while compiles ran beside it, with 7 GiB still available 10 s before. So
    # siso first builds just these two (where the tree has them), and their links run with
    # nothing else left to do; then the rest. In a later part the first run finds them done.
    first=()
    for target in tools/v8_context_snapshot:v8_context_snapshot_generator \
            tools/code_cache_generator:code_cache_generator; do
        # GN's alias "build tools/…$:…: phony ./FILE" names the executable's path.
        target="$(awk -v rule="build ${target/:/\$:}:" '$1 " " $2 == rule && $3 == "phony" {
            sub(/^\.\//, "", $4); print $4; exit }' out/Default/build.ninja)"
        if [[ "$target" =~ ^[A-Za-z0-9_./+][A-Za-z0-9_./+-]*$ ]]; then
            first+=("$target")
        fi
    done

    set +e
    rc=0
    if [ ${#first[@]} -gt 0 ]; then
        echo "linking ${first[*]} before the rest"
        siso_run "$timeout_s" "${first[@]}"
        rc=$?
        siso_state_report
    fi
    if [ "$rc" -eq 0 ]; then
        left=0
        if [ "$timeout_s" -gt 0 ]; then
            left=$((timeout_s - (SECONDS - started)))
        fi
        if [ "$timeout_s" -gt 0 ] && [ "$left" -lt 1 ]; then
            rc=124
        else
            siso_run "$left" chrome chromedriver
            rc=$?
        fi
    fi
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

# The ThinLTO cache check (.github/workflows/thinlto-check.yml): links helium again in the tree the
# build handed over, after thinlto_cache.py aside moved its ThinLTO cache and helium away, so with
# an empty cache and without the cache server (siso --offline): only the link runs.
relink() {
    cd "$_src_dir"
    export SISO_PATH="${_src_dir}/third_party/siso/cipd/siso"
    unset _reapi _reapi_address
    siso_cache_flags
    python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" helium
    siso_state_report
    if [ ! -x "${_out_dir}/helium" ]; then
        echo "the link wrote no ${_out_dir}/helium" >&2
        return 1
    fi
}

# One siso run of the warm-up over the targets in the array _warm_chunk (see compile_warm);
# returns 1 when the deadline passed.
__warm_chunk() {
    local left=$((_warm_deadline - SECONDS)) rc started=$SECONDS

    if [ ${#_warm_chunk[@]} -eq 0 ]; then
        return 0
    fi
    if [ "$left" -lt 60 ]; then
        _warm_status=timeout
        return 1
    fi
    _warm_runs=$((_warm_runs + 1))
    echo "siso run ${_warm_runs}: ${#_warm_chunk[@]} compiles, at most ${left} s"
    set +x
    rc=0
    timeout -k 5m -s INT "${left}s" \
        python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" -k 0 \
        "${_warm_chunk[@]}" || rc=$?
    set -x
    _warm_chunk=()
    _warm_chunk_bytes=0
    # 124: timeout stopped siso; 137: it had to kill it 5 minutes later, or (before the deadline)
    # the OOM killer did, which is a failed run like any other.
    if [ "$rc" -eq 124 ] || { [ "$rc" -eq 137 ] && [ $((SECONDS - started)) -ge "$left" ]; }; then
        _warm_status=timeout
        return 1
    fi
    if [ "$rc" -ne 0 ]; then
        _warm_failed_runs=$((_warm_failed_runs + 1))
    fi
}

# A shard of the cache warm-up (.github/workflows/warm-helium-shard.yml): _warm_shard of
# _warm_shards of the compiles of chrome and chromedriver (scripts/warm_targets.py), for at most
# timeout_s seconds. A compile that fails doesn't stop the others (-k 0): a zelium patch that
# went in without one it needs breaks some compiles, and every other one is still worth its cache
# entry. The names go to siso in runs of at most 1 MB of arguments. Writes build/warm-shard.json.
compile_warm() {
    local timeout_s="$1" shard="${_warm_shard:-}" shards="${_warm_shards:-}" target total

    _warm_deadline=$((SECONDS + timeout_s))
    if ! [[ "$shard" =~ ^[1-9][0-9]?$ && "$shards" =~ ^[1-9][0-9]?$ ]] || [ "$shard" -gt "$shards" ]; then
        echo "_warm_shard and _warm_shards must be 1 <= shard <= shards < 100" >&2
        return 1
    fi
    # Compiling without the cache warms nothing (docker-build.sh drops _reapi when this container
    # can't reach the proxy).
    if [ "${_reapi:-}" != write ]; then
        echo "the warm-up needs the remote cache in write mode, not '${_reapi:-off}'" >&2
        return 1
    fi

    cd "$_src_dir"
    export SISO_PATH="${_src_dir}/third_party/siso/cipd/siso"
    siso_cache_flags

    # In out/Default, where the graph's paths start.
    "$SISO_PATH" query graph -C out/Default \
        | (cd out/Default && python3 "${_root_dir}/scripts/warm_targets.py" "$shard" "$shards" \
            "${_build_dir}/warm-targets.txt" "${_build_dir}/warm-targets.json")
    total="$(wc -l < "${_build_dir}/warm-targets.txt")"

    _warm_status=completed
    _warm_runs=0
    _warm_failed_runs=0
    _warm_chunk=()
    _warm_chunk_bytes=0
    set +x
    while IFS= read -r target; do
        _warm_chunk+=("$target")
        _warm_chunk_bytes=$((_warm_chunk_bytes + ${#target} + 1))
        if [ "$_warm_chunk_bytes" -ge 1000000 ]; then
            set -x
            __warm_chunk || break
            set +x
        fi
    done < "${_build_dir}/warm-targets.txt"
    set -x
    if [ "$_warm_status" = completed ]; then
        __warm_chunk || true
    fi

    printf '{"status":"%s","compiles":%d,"siso_runs":%d,"failed_runs":%d,"seconds":%d}\n' \
        "$_warm_status" "$total" "$_warm_runs" "$_warm_failed_runs" "$((SECONDS))" \
        > "${_build_dir}/warm-shard.json"
    cat "${_build_dir}/warm-shard.json"
    echo "status=${_warm_status}" >> "${GITHUB_OUTPUT:-/dev/null}"
}

case "${_ci_step:-}" in
    prepare)
        prepare_tree "${_with_pgo:-true}"
        ;;
    prepare-warm)
        prepare_tree_warm
        ;;
    build-warm)
        compile_warm "${_task_timeout:-18000}"
        ;;
    build)
        compile "${_task_timeout:-18000}"
        ;;
    relink)
        relink
        ;;
    all)
        prepare_tree "${_with_pgo:-true}"
        compile 0
        ;;
    *)
        echo "unknown _ci_step '${_ci_step:-}': prepare, build, all, relink, prepare-warm or build-warm" >&2
        exit 1
        ;;
esac
