#!/bin/bash
# Deletes artifacts of this workflow run by name, as soon as they are no longer needed. The build
# tree is tens of GB, and a private repository pays for artifact storage by the hour.
#
#   delete-artifacts.sh NAME...
#
# Needs GH_TOKEN with actions: write. Never fails the job: the artifacts expire after a day anyway.
set -uo pipefail

for name in "$@"; do
    ids=$(gh api --paginate "repos/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}/artifacts" \
              --jq ".artifacts[] | select(.name == \"${name}\") | .id") || {
        echo "::warning::could not list the artifacts of this run"
        exit 0
    }
    for id in $ids; do
        if gh api -X DELETE "repos/${GITHUB_REPOSITORY}/actions/artifacts/${id}" >/dev/null; then
            echo "deleted artifact ${name} (${id})"
        else
            echo "::warning::could not delete artifact ${name} (${id})"
        fi
    done
done
exit 0
