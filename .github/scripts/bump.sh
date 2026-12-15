#!/bin/bash
# Moves the zelium submodule to the newest commit of a zelium branch and bumps revision.txt:
# back to 1 when the update brings a new Helium version, else up by one. Commits on a new branch
# bump/zelium-<commit> and opens a pull request, or with BUMP_PUSH=true pushes to the current
# branch. Expects the submodules checked out (fetch-sources.sh) and the push credentials that
# actions/checkout leaves.
#
#   ZELIUM_REPO_TOKEN=... ZELIUM_BRANCH=main BUMP_PUSH=false bump.sh
#
# Writes changed=true|false and ref=<branch> to GITHUB_OUTPUT.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Network operations are tried again when they fail.
# shellcheck source=scripts/retry.sh
. scripts/retry.sh

branch="${ZELIUM_BRANCH:-main}"
output="${GITHUB_OUTPUT:-/dev/null}"
current="$(git rev-parse --abbrev-ref HEAD)"
if [ "$current" = HEAD ]; then
    current="${GITHUB_REF_NAME:?not on a branch}"
fi

# git for zeliumhq/zelium only; the token stays out of this repository's own pushes.
zgit() {
    GIT_TERMINAL_PROMPT=0 \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.https://x-access-token:${ZELIUM_REPO_TOKEN:?}@github.com/.insteadOf" \
    GIT_CONFIG_VALUE_0="https://github.com/" \
        git "$@"
}

helium_version() {
    python3 zelium/helium-linux/helium-chromium/utils/helium_version.py \
        --tree zelium/helium-linux/helium-chromium \
        --platform-tree zelium/helium-linux --print
}

old_commit="$(git ls-tree HEAD zelium | awk '{print $3}')"
old_helium="$(helium_version)"

retry zgit -C zelium fetch --depth 1 origin "refs/heads/${branch}"
new_commit="$(git -C zelium rev-parse FETCH_HEAD)"

if [ "$new_commit" = "$old_commit" ]; then
    echo "zelium is already at ${branch} (${new_commit:0:12})"
    echo "changed=false" >> "$output"
    exit 0
fi

git -C zelium checkout --force --detach FETCH_HEAD
retry zgit -C zelium submodule update --init --recursive --force --depth 1
new_helium="$(helium_version)"

revision="$(tr -dc '0-9' < revision.txt)"
if [ "$new_helium" != "$old_helium" ]; then
    revision=1
else
    revision=$((revision + 1))
fi
echo "$revision" > revision.txt
version="${new_helium}-z${revision}"

title="zelium: update to ${new_commit:0:12} (${version})"
body="zelium ${old_commit:0:12} -> ${new_commit:0:12}: https://github.com/zeliumhq/zelium/compare/${old_commit}...${new_commit}"
if [ "$new_helium" != "$old_helium" ]; then
    body="${body}
Helium ${old_helium} -> ${new_helium}"
fi

git add zelium revision.txt
git -c user.name='github-actions[bot]' \
    -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit -m "$title" -m "$body"

if [ "${BUMP_PUSH:-false}" = true ]; then
    retry git push origin "HEAD:refs/heads/${current}"
    echo "ref=${current}" >> "$output"
else
    head="bump/zelium-${new_commit:0:12}"
    retry git push --force origin "HEAD:refs/heads/${head}"
    echo "ref=${head}" >> "$output"
    if ! gh pr create --base "$current" --head "$head" --title "$title" --body "$body"; then
        echo "::warning::pushed ${head}, but could not open a pull request. Allow GitHub Actions" \
             "to create pull requests in the repository's (or organization's) Actions settings."
    fi
fi
echo "changed=true" >> "$output"
echo "version=${version}" >> "$output"
