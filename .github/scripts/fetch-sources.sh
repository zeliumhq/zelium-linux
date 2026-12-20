#!/bin/bash
# Checks out the zelium submodule and the Helium submodules inside it (helium-linux, and
# helium-chromium in that). All of them are public repositories: no token is needed, and none is
# handed to git.
#
# ZELIUM_REF, when set, checks out that branch, tag or commit of zelium instead of the pinned one.
# The fetches are tried again when they fail (zelium's `retry`, of the CI package that
# .github/actions/zelium-ci fetched): a dropped connection to GitHub shouldn't end a build before
# it starts.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# COMMAND, tried again when it fails: RETRY_TIMES times at most (default 4), 30 s, 60 s, 90 s...
# apart (zelium's `retry`).
retry() {
    bash scripts/zelium-ci.sh retry --linear --delay 30 -- "$@"
}

export GIT_TERMINAL_PROMPT=0

retry git submodule update --init --recursive --force --depth 1

if [ -n "${ZELIUM_REF:-}" ]; then
    echo "::notice title=Unpinned zelium::building zelium at '${ZELIUM_REF}' instead of the pinned commit"
    retry git -C zelium fetch --depth 1 origin "${ZELIUM_REF}"
    git -C zelium checkout --force --detach FETCH_HEAD
    retry git -C zelium submodule update --init --recursive --force --depth 1
fi

echo "pinned:      $(git ls-tree HEAD zelium | awk '{print $3}')"
git submodule status --recursive
