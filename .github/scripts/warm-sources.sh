#!/bin/bash
# The sources of a cache warm-up (docs/warm-up.md): the zelium commit this repository pins, which
# is what the official builds of main compile and write to the cache, with helium-linux (and the
# helium-chromium in it) at a Helium release instead of the commit zelium pins.
#
#   warm-sources.sh TAG COMMIT
#
# TAG is the release's tag of imputnet/helium-linux and COMMIT the commit the warm-up's check job
# resolved it to: the clone has to end up there, so a tag that moved in between fails. As
# fetch-sources.sh, it needs ZELIUM_REPO_TOKEN (zeliumhq/zelium is private), which reaches git
# through the environment only.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# shellcheck source=scripts/retry.sh
. scripts/retry.sh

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
if [ -z "${ZELIUM_REPO_TOKEN:-}" ]; then
    echo "::error title=ZELIUM_REPO_TOKEN is not set::zeliumhq/zelium is private; see README.md"
    exit 1
fi

export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="url.https://x-access-token:${ZELIUM_REPO_TOKEN}@github.com/.insteadOf"
export GIT_CONFIG_VALUE_0="https://github.com/"

# zelium itself, at the pinned commit, without its submodules.
retry git submodule update --init --force --depth 1 zelium

# helium-linux at the release, in place of the submodule zelium pins.
platform=zelium/helium-linux
__clone_platform() {
    rm -rf "$platform"
    git clone --quiet --depth 1 --branch "$tag" https://github.com/imputnet/helium-linux.git \
        "$platform"
}
retry __clone_platform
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
