#!/bin/bash
# Moves the zelium submodule to the newest commit of a zelium branch and keeps revision.txt on a
# version that isn't out yet. A build's version is <helium>-z<revision.txt> (scripts/shared.sh);
# it is out once it is a tag of this repository or one of its GitHub releases, a draft included
# (release.sh's release is a draft until its files are up). revision.txt goes
#   - back to 1 when the update brings a new Helium version;
#   - to one past the highest revision out for the Helium version, when its own is out;
#   - nowhere otherwise: the zelium commits between two releases share the next release's
#     revision, so following zelium on every push leaves no versions behind that never came out.
# With zelium up to date only the second rule can change anything: once the pinned version is out
# (also from an older zelium, by a build that ran while the bumps went on), revision.txt moves
# past it on its own, so that the next build of the branch can be released.
#
# Commits on a new branch bump/... and opens a pull request, or with BUMP_PUSH=true pushes to the
# current branch, on top of it when it moved during the run. Expects the submodules checked out
# (fetch-sources.sh), the push credentials that actions/checkout leaves and GH_TOKEN.
#
#   ZELIUM_REPO_TOKEN=... ZELIUM_BRANCH=main BUMP_PUSH=false bump.sh
#
# Writes changed=true|false, moved=true|false (whether zelium moved), version=<version> and
# ref=<branch> to GITHUB_OUTPUT.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Network operations are tried again when they fail.
# shellcheck source=scripts/retry.sh
. scripts/retry.sh

branch="${ZELIUM_BRANCH:-main}"
output="${GITHUB_OUTPUT:-/dev/null}"
# Run by hand, without GITHUB_REPOSITORY: gh fills these in from the git remote.
repo="${GITHUB_REPOSITORY:-}"
[ -n "$repo" ] || repo='{owner}/{repo}'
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

bot_git() {
    git -c user.name='github-actions[bot]' \
        -c user.email='41898282+github-actions[bot]@users.noreply.github.com' "$@"
}

helium_version() {
    python3 zelium/helium-linux/helium-chromium/utils/helium_version.py \
        --tree zelium/helium-linux/helium-chromium \
        --platform-tree zelium/helium-linux --print
}

# What is out: remote_tags gets the tags of this repository on origin (git ls-remote: the
# checkout has none), release_tags the tags of its GitHub releases, drafts included. Both lists
# succeed when the tag isn't there, so a failure is one of the network and worth another try.
list_released() {
    remote_tags="$(git ls-remote --tags origin)" || return
    release_tags="$(gh api --paginate "repos/${repo}/releases" --jq '.[].tag_name')" || return
}

# The revisions of Helium version $1 that are out, local tags included (one made by hand), lowest
# first.
released_revisions() {
    local prefix="$1-z" name
    {
        awk '{ sub(/^refs\/tags\//, "", $2); sub(/\^\{\}$/, "", $2); print $2 }' <<< "$remote_tags"
        git tag --list
        printf '%s\n' "$release_tags"
    } | while IFS= read -r name; do
        if [[ "$name" == "$prefix"* && "${name#"$prefix"}" =~ ^[0-9]+$ ]]; then
            echo "$((10#${name#"$prefix"}))"
        fi
    done | sort -n -u
}

old_commit="$(git ls-tree HEAD zelium | awk '{print $3}')"
old_helium="$(helium_version)"
old_revision="$(tr -dc '0-9' < revision.txt)"
if [ -z "$old_revision" ]; then
    echo "::error::revision.txt holds no number"
    exit 1
fi
old_revision=$((10#$old_revision))
old_version="${old_helium}-z${old_revision}"

retry zgit -C zelium fetch --depth 1 origin "refs/heads/${branch}"
new_commit="$(git -C zelium rev-parse FETCH_HEAD)"

new_helium="$old_helium"
if [ "$new_commit" != "$old_commit" ]; then
    git -C zelium checkout --force --detach FETCH_HEAD
    retry zgit -C zelium submodule update --init --recursive --force --depth 1
    new_helium="$(helium_version)"
fi

retry list_released
highest="$(released_revisions "$new_helium" | tail -n 1)"
highest="${highest:-0}"

if [ "$new_helium" != "$old_helium" ]; then
    revision=1
else
    revision="$old_revision"
fi
if [ "$revision" -le "$highest" ]; then
    revision=$((highest + 1))
fi
version="${new_helium}-z${revision}"
echo "version=${version}" >> "$output"

if [ "$new_commit" = "$old_commit" ] && [ "$revision" = "$old_revision" ]; then
    echo "zelium is already at ${branch} (${new_commit:0:12}), and ${version} isn't out yet"
    echo "changed=false" >> "$output"
    exit 0
fi

echo "$revision" > revision.txt
if [ "$new_commit" = "$old_commit" ]; then
    moved=false
    title="revision: ${version}"
    body="${old_version} is out, so the next build of zelium ${new_commit:0:12} is ${version}."
    head="bump/revision-${version}"
else
    moved=true
    title="zelium: update to ${new_commit:0:12} (${version})"
    body="zelium ${old_commit:0:12} -> ${new_commit:0:12}: https://github.com/zeliumhq/zelium/compare/${old_commit}...${new_commit}"
    if [ "$new_helium" != "$old_helium" ]; then
        body="${body}
Helium ${old_helium} -> ${new_helium}"
    elif [ "$revision" != "$old_revision" ]; then
        body="${body}
${old_version} is out, so this is ${version}"
    fi
    head="bump/zelium-${new_commit:0:12}"
fi

git add zelium revision.txt
bot_git commit -m "$title" -m "$body"

# Pushes the commit to the current branch. A branch that moved during the run (flake.yml's commit
# after a release, a person's push) gets it on top, unless the move changed zelium or revision.txt,
# which the bump was worked out from: then the branch is either up to date already (it pins this
# zelium commit) or the run stops, and the next one starts over from the branch.
push_to_branch() {
    local base tip attempt=1
    base="$(git rev-parse HEAD~1)"
    until git push origin "HEAD:refs/heads/${current}"; do
        if [ "$attempt" -ge 4 ]; then
            echo "::error::could not push to ${current} in ${attempt} attempts"
            return 1
        fi
        retry git fetch --quiet origin "refs/heads/${current}"
        tip="$(git rev-parse FETCH_HEAD)"
        if git merge-base --is-ancestor "$tip" HEAD; then
            # Not behind the branch, so the push failed by itself (the network): again in a while.
            __retry_note "push to ${current} failed, trying again in $((attempt * 30)) s"
            sleep $((attempt * 30))
        elif git diff --quiet "$base" "$tip" -- zelium revision.txt; then
            echo "${current} moved to ${tip:0:12}; putting the bump on top of it"
            if ! bot_git rebase --quiet --onto "$tip" "$base"; then
                git rebase --abort || true
                echo "::error::could not put the bump on top of ${current} (${tip:0:12})"
                return 1
            fi
            base="$tip"
        elif [ "$(git ls-tree "$tip" zelium | awk '{print $3}')" = "$new_commit" ]; then
            echo "${current} (${tip:0:12}) pins zelium ${new_commit:0:12} already"
            echo "changed=false" >> "$output"
            exit 0
        else
            echo "::error::${current} changed zelium or revision.txt during this run (now" \
                 "${tip:0:12}); run the update again"
            return 1
        fi
        attempt=$((attempt + 1))
    done
}

if [ "${BUMP_PUSH:-false}" = true ]; then
    push_to_branch
    echo "ref=${current}" >> "$output"
else
    retry git push --force origin "HEAD:refs/heads/${head}"
    echo "ref=${head}" >> "$output"
    if ! gh pr create --base "$current" --head "$head" --title "$title" --body "$body"; then
        echo "::warning::pushed ${head}, but could not open a pull request. Allow GitHub Actions" \
             "to create pull requests in the repository's (or organization's) Actions settings."
    fi
fi
echo "changed=true" >> "$output"
echo "moved=${moved}" >> "$output"
