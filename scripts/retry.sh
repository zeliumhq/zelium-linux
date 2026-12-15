# shellcheck shell=bash
# retry COMMAND...: runs COMMAND until it succeeds, at most RETRY_TIMES times (default 4), waiting
# 30 s, 60 s, 90 s... in between, and returns its last exit status. For network operations, which
# fail now and then on a CI runner without anything being wrong: one dropped connection shouldn't
# end a build that runs for a day. COMMAND (a shell function, say) can read the number of the
# attempt in RETRY_ATTEMPT. Source it, don't run it.

__retry_note() {
    # A warning on the run's page in GitHub Actions (_runner_environment is set inside the
    # builder container), a line on stderr elsewhere.
    if [ -n "${GITHUB_ACTIONS:-}${_runner_environment:-}" ]; then
        echo "::warning::$*"
    else
        echo "warning: $*" >&2
    fi
}

retry() {
    local RETRY_ATTEMPT=1 rc

    while true; do
        if "$@"; then
            return 0
        else
            rc=$?
        fi
        if [ "$RETRY_ATTEMPT" -ge "${RETRY_TIMES:-4}" ]; then
            __retry_note "giving up after ${RETRY_ATTEMPT} attempts (exit ${rc}): $*"
            return "$rc"
        fi
        __retry_note "attempt ${RETRY_ATTEMPT} failed (exit ${rc}), trying again in" \
            "$((RETRY_ATTEMPT * 30)) s: $*"
        sleep $((RETRY_ATTEMPT * 30))
        RETRY_ATTEMPT=$((RETRY_ATTEMPT + 1))
    done
}
