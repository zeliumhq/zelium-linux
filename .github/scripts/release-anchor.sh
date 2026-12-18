#!/bin/bash
# Keeps the commit a release will tag taggable with the run's GITHUB_TOKEN.
#
#   release-anchor.sh create    at the start of a run that may release
#   release-anchor.sh delete    once the release is out (release.sh)
#
# GitHub refuses a GitHub App token, GITHUB_TOKEN among them, a new ref on a commit whose
# .github/workflows differ from the default branch's ("Resource not accessible by integration",
# HTTP 403, for a tag as for a release that would make one), unless a branch or another ref that
# is not a tag points at that commit already. A build runs for an hour or more, and main's
# workflows may change meanwhile; so at its start, while its commit is still main's newest, the
# run points refs/zelium-builds/<run id> at it, a ref no clone fetches and no page lists. The
# release then tags the commit as long as that ref is there. Checked on 2026-12-18: a tag on an
# old commit of main with other workflows got 403, the same with such a ref (or a branch) on that
# commit went through, and another tag on it didn't help.
#
# create never fails the run: without the ref, the release still works unless main's workflows
# changed (then release.sh says what to do). It also deletes the refs of runs over 14 days old,
# whose artifacts are gone. Needs GH_TOKEN with contents: write (and actions: read for the old
# runs), GITHUB_REPOSITORY, GITHUB_RUN_ID and GITHUB_SHA.
set -euo pipefail

# shellcheck source=scripts/retry.sh
. "$(dirname "${BASH_SOURCE[0]}")/../../scripts/retry.sh"

repo="${GITHUB_REPOSITORY:?}"
ref="zelium-builds/${GITHUB_RUN_ID:?}"
max_age_days=14

case "${1:-}" in
    create)
        # Made, or there already from an earlier attempt of this run.
        point() {
            gh api -X POST "repos/${repo}/git/refs" -f "ref=refs/${ref}" -f "sha=${GITHUB_SHA:?}" \
                --silent 2>/dev/null \
                || [ "$(gh api "repos/${repo}/git/ref/${ref}" --jq .object.sha 2>/dev/null)" \
                    = "$GITHUB_SHA" ]
        }
        if RETRY_TIMES=3 retry point; then
            echo "refs/${ref} -> ${GITHUB_SHA}"
        else
            echo "::warning::could not point refs/${ref} at ${GITHUB_SHA}; if main's" \
                ".github/workflows change before the release, its tag has to be made by hand" \
                "(release.sh says how)"
        fi

        cutoff=$(($(date +%s) - max_age_days * 24 * 3600))
        old_refs="$(gh api --paginate "repos/${repo}/git/matching-refs/zelium-builds/" \
            --jq '.[].ref' 2>/dev/null || true)"
        for old in $old_refs; do
            run="${old##*/}"
            [[ "$run" =~ ^[0-9]+$ ]] && [ "$run" != "$GITHUB_RUN_ID" ] || continue
            # Only a run that is old or gone (404): one that can't be looked up now keeps its ref.
            if created="$(gh api "repos/${repo}/actions/runs/${run}" --jq .created_at 2>&1)"; then
                [ "$(date -d "$created" +%s)" -lt "$cutoff" ] || continue
            elif [[ "$created" != *"HTTP 404"* ]]; then
                continue
            fi
            gh api -X DELETE "repos/${repo}/git/${old}" --silent \
                && echo "deleted ${old}, of a run over ${max_age_days} days old (or gone)" || true
        done
        ;;
    delete)
        if gh api "repos/${repo}/git/ref/${ref}" --silent 2>/dev/null; then
            retry gh api -X DELETE "repos/${repo}/git/refs/${ref}" --silent
            echo "deleted refs/${ref}"
        fi
        ;;
    *)
        echo "usage: $0 create|delete" >&2
        exit 2
        ;;
esac
