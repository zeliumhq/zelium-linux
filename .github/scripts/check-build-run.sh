#!/bin/bash
# Checks the build.yml run whose build tree repackage.yml packages, and decides whether its
# packages may be signed, attested and released.
#
#   check-build-run.sh RUN_ID
#
# Fails when the run is not a finished run of build.yml or has no unexpired build-cache-$ARCH.
# Writes to $GITHUB_OUTPUT:
#   head-sha   the commit of this repository the run built
#   artifact-id, artifact-sha256
#              build-cache-$ARCH of the run, and the SHA-256 of its zip that GitHub recorded when
#              the run uploaded it: the package job checks the zip against it before it unpacks
#              anything
#   trusted    true only for what build.yml itself would release (the release job of build-parts.yml
#              checks the same through the provenance of its attest job): this workflow runs on
#              main; the run was build.yml started on main, at a commit of main; every job of every
#              attempt ran on a GitHub-hosted runner of the labels build-parts.yml signs on; and it
#              built the pinned zelium (an empty zelium-ref, as the runner logged its inputs before
#              the first step of the build's first part, so before any build code ran)
# With DO_RELEASE=true, an untrusted run fails the check. Needs GH_TOKEN with actions: read and
# the history of main (actions/checkout with fetch-depth: 0), and zelium's CI package
# (.github/actions/zelium-ci).
set -euo pipefail

_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# COMMAND, tried 3 times, 30 and 60 s apart (zelium's `retry`).
retry3() {
    bash "${_root}/scripts/zelium-ci.sh" retry --attempts 3 --linear --delay 30 -- "$@"
}

run_id="${1:-}"
if ! [[ "$run_id" =~ ^[0-9]+$ ]]; then
    echo "::error::run-id must be the number of a workflow run (the one in its URL), not '${run_id}'"
    exit 1
fi

api="${GITHUB_API_URL:-https://api.github.com}"
repo="${GITHUB_REPOSITORY}"
hosted_labels='["ubuntu-latest","ubuntu-24.04","ubuntu-22.04"]'

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# gh api ARGS..., its output in $tmp/out.
gh_api() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    retry3 bash -c 'exec gh api "${@:2}" > "$1"' _ "$tmp/out" "$@"
}

gh_api "repos/${repo}/actions/runs/${run_id}"
mv "$tmp/out" "$tmp/run.json"
run_path="$(jq -r '.path' "$tmp/run.json")"
run_branch="$(jq -r '.head_branch' "$tmp/run.json")"
run_event="$(jq -r '.event' "$tmp/run.json")"
run_status="$(jq -r '.status' "$tmp/run.json")"
run_conclusion="$(jq -r '.conclusion' "$tmp/run.json")"
head_sha="$(jq -r '.head_sha' "$tmp/run.json")"
run_url="$(jq -r '.html_url' "$tmp/run.json")"

echo "run ${run_id}: ${run_path} on ${run_branch} at ${head_sha} (${run_event}), ${run_status}," \
    "${run_conclusion}: ${run_url}"

if [ "$run_path" != ".github/workflows/build.yml" ]; then
    echo "::error::run ${run_id} is a run of ${run_path}, not of .github/workflows/build.yml"
    exit 1
fi
if [ "$run_status" != completed ]; then
    echo "::error::run ${run_id} is ${run_status}: wait until it finished (its cleanup job deletes" \
        "the build tree once its own packaging worked)"
    exit 1
fi
if ! [[ "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "::error::run ${run_id} has no commit"
    exit 1
fi

gh_api --paginate \
    "repos/${repo}/actions/runs/${run_id}/artifacts?name=build-cache-${ARCH}&per_page=100" \
    --jq ".artifacts[] | select(.expired == false and .workflow_run.head_sha == \"${head_sha}\")
          | \"\(.id) \(.size_in_bytes) \(.expires_at) \(.digest // \"none\")\""
if [ ! -s "$tmp/out" ]; then
    echo "::error::run ${run_id} has no build-cache-${ARCH} artifact (any more): it expires a day" \
        "after the last build part, and the run's cleanup job deletes it once packaging worked"
    exit 1
fi
if [ "$(wc -l < "$tmp/out")" -ne 1 ]; then
    echo "::error::run ${run_id} has more than one build-cache-${ARCH} artifact"
    exit 1
fi
read -r artifact_id artifact_size artifact_expires artifact_digest < "$tmp/out"
artifact_sha256="${artifact_digest#sha256:}"
if ! [[ "$artifact_id" =~ ^[0-9]+$ ]] || ! [[ "$artifact_sha256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "::error::build-cache-${ARCH} of run ${run_id} has no SHA-256 digest (${artifact_digest})"
    exit 1
fi
echo "build-cache-${ARCH}: artifact ${artifact_id}, $((artifact_size / 1024 / 1024)) MB," \
    "expires ${artifact_expires}, ${artifact_digest}"

# What would make the packages releasable; each reason against is listed.
reasons=()

if [ "${GITHUB_REF}" != refs/heads/main ]; then
    reasons+=("this workflow runs on ${GITHUB_REF}, not on main")
fi
if [ "$run_branch" != main ] || [ "$run_event" != workflow_dispatch ]; then
    reasons+=("the run was started by ${run_event} on ${run_branch}, not by hand on main")
fi
if ! git merge-base --is-ancestor "$head_sha" refs/remotes/origin/main 2>/dev/null; then
    reasons+=("${head_sha:0:12} is not a commit of main")
fi

gh_api --paginate \
    "repos/${repo}/actions/runs/${run_id}/jobs?filter=all&per_page=100" \
    --jq '.jobs[] | select(.runner_name != null and .runner_name != "")
          | [.id, .name, (.runner_group_name // "none"), (.labels | tojson)] | @tsv'
mv "$tmp/out" "$tmp/jobs.tsv"
# The first build part, which prepares the tree; a run from before that, whose tree a job of its
# own prepared, has it too. The inputs are the same in every attempt.
first_job=''
while IFS=$'\t' read -r job_id job_name group labels; do
    if [ "$group" != "GitHub Actions" ] \
        || ! jq -e --argjson hosted "$hosted_labels" \
            'length > 0 and all(.[]; IN($hosted[]))' <<< "$labels" >/dev/null; then
        reasons+=("job '${job_name}' ran on ${labels} (runner group ${group}), not on a GitHub-hosted ubuntu runner")
    fi
    if [ -z "$first_job" ] && [ "$job_name" = "Build ${ARCH} (chained jobs) / Build, part 1" ]; then
        first_job="$job_id"
    fi
done < "$tmp/jobs.tsv"

# zelium-ref is an input of the run, the same in every attempt. The runner writes the inputs of a
# called workflow at the top of each job's log, before it runs any step; the build code runs in
# later steps, and only what comes before "Complete job name:" counts.
zelium_ref='(unknown)'
if [ -z "$first_job" ]; then
    reasons+=("the run has no first build part of build-parts.yml that ran")
else
    if retry3 curl -fsSL --retry 3 -H "Authorization: Bearer ${GH_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            -o "$tmp/first.log" "${api}/repos/${repo}/actions/jobs/${first_job}/logs"; then
        sed -E -e 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z //' -e 's/\x1b\[[0-9;]*m//g' \
                -e 's/\r$//' "$tmp/first.log" \
            | sed -n '1,/^Complete job name:/p' > "$tmp/header.txt"
        uses_line="Uses: ${repo}/.github/workflows/build-parts.yml@refs/heads/main (${head_sha})"
        if ! grep -qxF "$uses_line" "$tmp/header.txt"; then
            reasons+=("the first build part's log doesn't say it ran build-parts.yml of main at ${head_sha:0:12}")
        fi
        inputs_block="$(sed -n '/^##\[group\] *Inputs$/,/^##\[endgroup\]$/p' "$tmp/header.txt")"
        if grep -qx '  release-check: true' <<< "$inputs_block"; then
            reasons+=("a release-check run cannot be repackaged for publication")
        fi
        if ! grep -qx '  cold-link: true' <<< "$inputs_block" ||
                ! grep -qx '  repro: false' <<< "$inputs_block"; then
            reasons+=("only a non-repro build with a fresh link can be repackaged for release")
        fi
        if grep -qE '^  zelium-ref: ?$' <<< "$inputs_block"; then
            zelium_ref=''
        elif grep -qE '^  zelium-ref: ' <<< "$inputs_block"; then
            zelium_ref="$(grep -E '^  zelium-ref: ' <<< "$inputs_block" | head -1 | cut -d' ' -f4-)"
            reasons+=("the run built zelium-ref ${zelium_ref}, not the pinned zelium")
        else
            reasons+=("the first build part's log doesn't show the run's zelium-ref")
        fi
    else
        reasons+=("the first build part's log could not be read")
    fi
fi

trusted=true
if [ ${#reasons[@]} -gt 0 ]; then
    trusted=false
fi

{
    echo "head-sha=${head_sha}"
    echo "trusted=${trusted}"
    echo "artifact-id=${artifact_id}"
    echo "artifact-sha256=${artifact_sha256}"
} >> "$GITHUB_OUTPUT"

{
    echo "### Repackaging [run ${run_id}](${run_url})"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| Commit | \`${head_sha:0:12}\` on \`${run_branch}\` |"
    echo "| zelium-ref | \`${zelium_ref:-(pinned)}\` |"
    echo "| Build tree | build-cache-${ARCH}, $((artifact_size / 1024 / 1024)) MB, expires ${artifact_expires} |"
    echo "| Signed, attested, releasable | ${trusted} |"
    if [ "$trusted" = false ]; then
        echo
        echo "Not releasable:"
        printf -- '- %s\n' "${reasons[@]}"
    fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

if [ "$trusted" = true ]; then
    echo "trusted: the packages get attested, and with do-release signed (gpg_sign) and released"
    exit 0
fi
for reason in "${reasons[@]}"; do
    if [ "${DO_RELEASE:-false}" = true ]; then
        echo "::error::not releasing: ${reason}"
    else
        echo "::notice::packaged unsigned, not attested: ${reason}"
    fi
done
if [ "${DO_RELEASE:-false}" = true ]; then
    exit 1
fi
