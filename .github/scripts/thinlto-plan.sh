#!/bin/bash
# Whether this build checks the ThinLTO cache (build-parts.yml's thinlto_check job, README.md
# "ThinLTO cache"): links helium once more without the cache and compares the bytes. Writes
# check=true|false to GITHUB_OUTPUT.
#
# Only a build that linked with a restored cache has anything to check: THINLTO_BASE, the build
# part's thinlto-base output, is then the SHA-256 of the archive it restored; else it is 'cold' or
# empty, and nothing is checked. Then:
#
#   THINLTO_CHECK=always|never  decides alone
#   THINLTO_CHECK=auto          checks until three checks in a row (in this workflow's runs on
#                               main, newest first) passed, and once their newest is a week old;
#                               a failed check starts the count over
#
# Reads the jobs of earlier runs through the API (GH_TOKEN with actions: read); when it can't, it
# checks.
set -euo pipefail

output="${GITHUB_OUTPUT:-/dev/null}"
want=3
max_age=$((7 * 24 * 3600))
job_suffix='Check the ThinLTO cache'

decide() {
    echo "check=$1" >> "$output"
    echo "ThinLTO cache check: $1 ($2)"
    echo "ThinLTO cache check: **$1** ($2)" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

# --schedule asks whether to check a hit before we know if the cache will be restored.
if [[ "${1:-}" != --schedule && ! "${THINLTO_BASE:-}" =~ ^[0-9a-f]{64}$ ]]; then
    decide false "this build linked without a restored ThinLTO cache"
    exit 0
fi

case "${THINLTO_CHECK:-auto}" in
    always) decide true "asked for"; exit 0 ;;
    never) decide false "asked not to"; exit 0 ;;
    auto) ;;
    *) echo "::error::THINLTO_CHECK must be auto, always or never"; exit 1 ;;
esac

repo="${GITHUB_REPOSITORY:?}"
if ! workflow="$(gh api "repos/${repo}/actions/runs/${GITHUB_RUN_ID:?}" --jq .workflow_id)" \
        || ! runs="$(gh api "repos/${repo}/actions/workflows/${workflow}/runs?branch=main&status=completed&per_page=40" \
            --jq '.workflow_runs[].id')"; then
    decide true "the earlier runs could not be read"
    exit 0
fi

streak=0
newest=''
for run in $runs; do
    if [ "$run" = "$GITHUB_RUN_ID" ]; then
        continue
    fi
    if ! checks="$(gh api "repos/${repo}/actions/runs/${run}/jobs?filter=latest&per_page=100" \
            --jq ".jobs[] | select(.name | endswith(\"${job_suffix}\")) | [.conclusion, .completed_at] | @tsv")"; then
        decide true "the jobs of run ${run} could not be read"
        exit 0
    fi
    while IFS=$'\t' read -r conclusion completed; do
        case "$conclusion" in
            success)
                streak=$((streak + 1))
                if [ -z "$newest" ]; then
                    newest="$completed"
                fi
                ;;
            failure)
                break 2
                ;;
        esac
    done <<< "$checks"
    if [ "$streak" -ge "$want" ]; then
        break
    fi
done

if [ "$streak" -lt "$want" ]; then
    decide true "${streak} of ${want} checks in a row have passed"
elif [ $(($(date +%s) - $(date -d "$newest" +%s))) -gt "$max_age" ]; then
    decide true "the newest check passed on ${newest}, over a week ago"
else
    decide false "${streak} checks in a row passed, the newest on ${newest}"
fi
