#!/bin/bash
# The sources of a cache warm-up (docs/warm-up.md): the zelium commit this repository pins, which
# is what the official builds of main compile and write to the cache, with helium-linux (and the
# helium-chromium in it) at a Helium release instead of the commit zelium pins.
#
#   warm-sources.sh TAG COMMIT
#
# TAG is the release's tag of imputnet/helium-linux and COMMIT the commit the warm-up's check job
# resolved it to: the clone has to end up there, so a tag that moved in between fails. Like
# fetch-sources.sh, it reads public repositories only and needs no token.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# COMMAND, tried again when it fails: RETRY_TIMES times at most (default 4), 30 s, 60 s, 90 s...
# apart (zelium's `retry`).
retry() {
    bash scripts/zelium-ci.sh retry --linear --delay 30 -- "$@"
}

tag="${1:?usage: warm-sources.sh TAG COMMIT}"
commit="${2:?usage: warm-sources.sh TAG COMMIT}"

if ! [[ "$tag" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
    echo "::error::'${tag}' is not a Helium release tag" >&2
    exit 1
fi
if ! [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then
    echo "::error::'${commit}' is not a commit" >&2
    exit 1
fi
export GIT_TERMINAL_PROMPT=0

# zelium itself, at the pinned commit, without its submodules.
retry git submodule update --init --force --depth 1 zelium

# helium-linux at the release, in place of the submodule zelium pins.
platform=zelium/helium-linux
# shellcheck disable=SC2016  # expanded by the inner bash, on each attempt
retry bash -c 'rm -rf "$2" && exec git clone --quiet --depth 1 --branch "$1" \
    https://github.com/imputnet/helium-linux.git "$2"' _ "$tag" "$platform"
have="$(git -C "$platform" rev-parse HEAD)"
if [ "$have" != "$commit" ]; then
    echo "::error::helium-linux's tag ${tag} is at ${have} now, not at ${commit} as when the" \
        "warm-up started"
    exit 1
fi
retry git -C "$platform" submodule update --init --recursive --force --depth 1

echo "pinned zelium: $(git ls-tree HEAD zelium | awk '{print $3}')"
echo "helium-linux:  ${tag} (${have})"
git -C "$platform" submodule status --recursive
