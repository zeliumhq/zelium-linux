#!/bin/bash
# Checks out the zelium submodule and the Helium submodules inside it (helium-linux, and
# helium-chromium in that). zeliumhq/zelium is private, so the GITHUB_TOKEN of this repository
# can't read it: ZELIUM_REPO_TOKEN has to be a token with read access to its contents. The token
# goes to git through the environment only, so nothing on the runner's disk keeps it.
#
# ZELIUM_REF, when set, checks out that branch, tag or commit of zelium instead of the pinned one.
# The fetches are tried again when they fail (scripts/retry.sh): a dropped connection to GitHub
# shouldn't end a build before it starts.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# shellcheck source=scripts/retry.sh
. scripts/retry.sh

if [ -z "${ZELIUM_REPO_TOKEN:-}" ]; then
    echo "::error title=ZELIUM_REPO_TOKEN is not set::zeliumhq/zelium is private. Add a secret" \
         "ZELIUM_REPO_TOKEN (repository or organization) holding a token that can read its" \
         "contents; see README.md."
    exit 1
fi

export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="url.https://x-access-token:${ZELIUM_REPO_TOKEN}@github.com/.insteadOf"
export GIT_CONFIG_VALUE_0="https://github.com/"

retry git submodule update --init --recursive --force --depth 1

if [ -n "${ZELIUM_REF:-}" ]; then
    echo "::notice title=Unpinned zelium::building zelium at '${ZELIUM_REF}' instead of the pinned commit"
    retry git -C zelium fetch --depth 1 origin "${ZELIUM_REF}"
    git -C zelium checkout --force --detach FETCH_HEAD
    retry git -C zelium submodule update --init --recursive --force --depth 1
fi

echo "pinned:      $(git ls-tree HEAD zelium | awk '{print $3}')"
git submodule status --recursive
