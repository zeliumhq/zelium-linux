#!/bin/bash
# CI entrypoint inside the builder container (scripts/docker-build.sh runs it when CI is set).
#
#   _ci_step=prepare  prepares the tree up to gn gen (needs the submodules)
#   _ci_step=build    compiles for at most _task_timeout seconds (default 5 h, 0: no limit), then
#                     stops so the next job can continue; reports status=running|completed
#   _ci_step=all      prepares and compiles in one go, without a time limit
#   _ci_step=relink   links the browser (and _relink_targets) again: .github/actions/thinlto-check,
#                     or the build part that compares its own link (stopped after _task_timeout
#                     seconds when that is set)
#   _ci_step=prepare-warm, build-warm
#                     the cache warm-up (docs/warm-up.md): prepare_tree_warm, and compile_warm of
#                     shard _warm_shard of _warm_shards; reports status=completed|timeout. With
#                     _warm_profile=dev, the development build's: prepare_tree_dev, and the
#                     compiles of chrome in out/Dev
#
# _with_pgo=false builds without PGO (with it, a missing profile fails the prepare step);
# _gha_final=true makes running out of time an error. _use_remoteexec=true prepares the tree for
# the remote compile cache, which _reapi and _reapi_address then point siso at (see
# siso_cache_flags in scripts/shared.sh).
#
# The status goes to the file ZELIUM_CHILD_OUTPUT names: zelium's `cache run`, which runs this
# build as code the job does not trust, reads it once the build has exited and reports it as the
# step's output. The build never sees the runner's GITHUB_OUTPUT.
#
# ZELIUM_THINLTO_SLOT (with ZELIUM_THINLTO_ARCHIVE, ZELIUM_THINLTO_MARK and HELIUM_KEY): before the
# compile, the linker's ThinLTO cache archive that `cache run` verified is unpacked into the tree,
# once per build, and the cache's entries are marked (zelium_ci's thinlto.before_build).
set -euxo pipefail

# shellcheck source=scripts/shared.sh
. "/repo/scripts/shared.sh"

setup_environment

_status_file="${ZELIUM_CHILD_OUTPUT:-/dev/null}"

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

# The linker's ThinLTO cache before a compile (see the top): unpacks the verified archive once per
# build and marks the entries, or does nothing without ZELIUM_THINLTO_SLOT. Never fails the build.
thinlto_before_build() {
    if [ -z "${ZELIUM_THINLTO_SLOT:-}" ]; then
        return 0
    fi
    PYTHONPATH="$(zelium_ci_dir)" python3 -c \
        'import sys; from zelium_ci import thinlto; thinlto.before_build(sys.argv[1], "linux")' \
        "$_out_dir" || __annotate warning "ThinLTO cache: not restored or marked"
}

compile() {
    local timeout_s="$1" rc timed_out=false started="$SECONDS"

    thinlto_before_build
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
        echo "status=running" >> "$_status_file"
        return 0
    elif [ "$rc" -eq 0 ] && [ -x "${_out_dir}/$(browser_binary)" ] \
            && [ -x "${_out_dir}/chromedriver" ]; then
        echo "status=completed" >> "$_status_file"
    elif [ "$rc" -eq 0 ]; then
        echo "the build finished, but ${_out_dir}/$(browser_binary) or chromedriver is missing" >&2
        rc=1
    fi

    return "$rc"
}

# The ThinLTO cache check (.github/actions/thinlto-check, or the part that completed the build):
# links the binaries that `thinlto aside` set aside (_relink_targets, names in out/Default; the
# browser, zelium or helium before zelium's rename, without it) again in the tree the build handed
# over, with an empty ThinLTO cache and without the cache server (siso --offline): only the links
# run. With _task_timeout (the part's deadline) siso is stopped then, and the comparison finds the
# link incomplete.
relink() {
    local targets=() target timeout_s="${_task_timeout:-0}"
    if ! [[ "$timeout_s" =~ ^[0-9]{1,6}$ ]]; then
        echo "_task_timeout must be seconds, not '${timeout_s}'" >&2
        return 1
    fi
    read -r -a targets <<< "${_relink_targets:-}"
    if [ "${#targets[@]}" -eq 0 ]; then
        targets=("$(browser_binary)")
    fi
    for target in "${targets[@]}"; do
        if ! [[ "$target" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
            echo "not a binary of out/Default: '${target}'" >&2
            return 1
        fi
    done
    cd "$_src_dir"
    export SISO_PATH="${_src_dir}/third_party/siso/cipd/siso"
    unset _reapi _reapi_address
    siso_cache_flags
    if [ "$timeout_s" -gt 0 ]; then
        timeout -k 5m -s INT "${timeout_s}s" \
            python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" \
            "${targets[@]}"
    else
        python3 third_party/depot_tools/autoninja.py -C out/Default "${_siso_flags[@]}" \
            "${targets[@]}"
    fi
    siso_state_report
    for target in "${targets[@]}"; do
        if [ ! -f "${_out_dir}/${target}" ]; then
            echo "the link wrote no ${_out_dir}/${target}" >&2
            return 1
        fi
    done
}

# One siso run of the warm-up over the targets in the array _warm_chunk, in _warm_out (see
# compile_warm); returns 1 when the deadline passed.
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
        python3 third_party/depot_tools/autoninja.py -C "$_warm_out" "${_siso_flags[@]}" -k 0 \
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
# _warm_shards of the compiles of chrome and chromedriver (zelium_ci's `warm pick`), for at most
# timeout_s seconds. A compile that fails doesn't stop the others (-k 0): a zelium patch that
# went in without one it needs breaks some compiles, and every other one is still worth its cache
# entry. The names go to siso in runs of at most 1 MB of arguments. Writes build/warm-shard.json.
# With _warm_profile=dev it compiles the development build's tree (prepare_tree_dev): chrome's
# compiles in out/Dev, the only target zelium's scripts/build builds.
compile_warm() {
    local timeout_s="$1" shard="${_warm_shard:-}" shards="${_warm_shards:-}" target total
    local roots=()

    _warm_out=out/Default
    case "${_warm_profile:-}" in
        '') ;;
        dev)
            use_dev_out_dir
            _warm_out="$_dev_out"
            roots=(--root chrome)
            ;;
        *) echo "unknown _warm_profile '${_warm_profile}': dev, or none" >&2; return 1 ;;
    esac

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

    # In the build directory, where the graph's paths start.
    "$SISO_PATH" query graph -C "$_warm_out" \
        | (cd "$_warm_out" && zelium_ci warm pick --platform linux "${roots[@]}" \
            --source-dir . "$shard" "$shards" "${_build_dir}/warm-targets.txt" \
            "${_build_dir}/warm-targets.json")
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
    echo "status=${_warm_status}" >> "$_status_file"
}

case "${_ci_step:-}" in
    prepare)
        prepare_tree "${_with_pgo:-true}"
        ;;
    prepare-warm)
        case "${_warm_profile:-}" in
            '') prepare_tree_warm ;;
            dev) prepare_tree_dev ;;
            *) echo "unknown _warm_profile '${_warm_profile}': dev, or none" >&2; exit 1 ;;
        esac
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
