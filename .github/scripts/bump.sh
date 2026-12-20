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
# Three steps, each with only what it needs (bump.yml runs them in this order):
#
#   bump.sh released   lists what is out (tags and GitHub releases) into BUMP_STATE, with
#                      GH_TOKEN, before anything of the new zelium is on the disk
#   bump.sh update     moves zelium and commits, with no token and no git credentials: it runs
#                      nothing of the zelium branch, and reads Helium's version as data from the
#                      version files of helium-chromium and helium-linux. Writes changed=true|false,
#                      moved=true|false (whether zelium moved) and version=<version> to GITHUB_OUTPUT
#   bump.sh push       with GH_TOKEN, the only step that writes: on a new branch bump/... with a
#                      pull request, or with BUMP_PUSH=true (zelium's main only) to the current
#                      branch, on top of it when it moved during the run. Writes ref=<branch>, and
#                      changed=false when the branch pins that zelium already
#
#   ZELIUM_BRANCH=main BUMP_PUSH=false bump.sh released|update|push
#
# BUMP_STATE (default: RUNNER_TEMP/zelium-bump) holds what one step hands the next. Expects the
# submodules checked out (fetch-sources.sh) and actions/checkout without persisted credentials.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Network operations are tried again when they fail.
# COMMAND, tried again when it fails: RETRY_TIMES times at most (default 4), 30 s, 60 s, 90 s...
# apart (zelium's `retry`).
retry() {
    bash scripts/zelium-ci.sh retry --linear --delay 30 -- "$@"
}

step="${1:-}"
branch="${ZELIUM_BRANCH:-main}"
output="${GITHUB_OUTPUT:-/dev/null}"
state="${BUMP_STATE:-${RUNNER_TEMP:-/tmp}/zelium-bump}"
# Run by hand, without GITHUB_REPOSITORY: gh fills these in from the git remote.
repo="${GITHUB_REPOSITORY:-}"
[ -n "$repo" ] || repo='{owner}/{repo}'
current="$(git rev-parse --abbrev-ref HEAD)"
if [ "$current" = HEAD ]; then
    current="${GITHUB_REF_NAME:?not on a branch}"
fi

# zeliumhq/zelium is public: fetching it needs no token, and git never waits for one.
export GIT_TERMINAL_PROMPT=0

bot_git() {
    git -c user.name='github-actions[bot]' \
        -c user.email='41898282+github-actions[bot]@users.noreply.github.com' "$@"
}

# The first number of a version file's first line ("159.0.8154.58" -> 159), read as data. Only a
# regular file of the checkout counts.
version_part() {
    local file="$1" line=''
    if [ ! -f "$file" ] || [ -L "$file" ]; then
        echo "::error::${file} is not a regular file" >&2
        return 1
    fi
    IFS= read -r line < "$file" || [ -n "$line" ] || true
    line="${line%%.*}"
    line="${line//[[:space:]]/}"
    if ! [[ "$line" =~ ^[0-9]{1,6}$ ]]; then
        echo "::error::${file} does not start with a number" >&2
        return 1
    fi
    echo "$((10#$line))"
}

# Helium's version, as helium-chromium's utils/helium_version.py --print computes it from the same
# four files (it is not run: it is code of the zelium branch): version.txt, chromium_version.txt's
# major minus 136 (its CHROME_VERSION_BASE), revision.txt, and helium-linux's revision.txt.
helium_version() {
    local tree=zelium/helium-linux/helium-chromium major minor patch platform
    major="$(version_part "${tree}/version.txt")" || return
    minor="$(version_part "${tree}/chromium_version.txt")" || return
    patch="$(version_part "${tree}/revision.txt")" || return
    platform="$(version_part zelium/helium-linux/revision.txt)" || return
    if [ "$minor" -lt 136 ]; then
        echo "::error::Chromium ${minor} is older than Helium's base, 136" >&2
        return 1
    fi
    echo "${major}.$((minor - 136)).${patch}.${platform}"
}

# What is out: the tags of this repository on origin (git ls-remote: the checkout has none) and
# the tags of its GitHub releases, drafts included (which only a token that may push sees). Both
# lists succeed when the tag isn't there, so a failure is one of the network and worth another
# try (a failed attempt's lines only repeat names).
list_released() {
    local remote_tags release_tags
    remote_tags="$(retry git ls-remote --tags origin)" || return
    release_tags="$(retry gh api --paginate "repos/${repo}/releases" --jq '.[].tag_name')" || return
    mkdir -p "$state"
    {
        awk '{ sub(/^refs\/tags\//, "", $2); sub(/\^\{\}$/, "", $2); print $2 }' <<< "$remote_tags"
        printf '%s\n' "$release_tags"
    } > "${state}/released.txt"
}

# The revisions of Helium version $1 that are out, local tags included (one made by hand), lowest
# first.
released_revisions() {
    local prefix="$1-z" name
    {
        cat "${state}/released.txt"
        git tag --list
    } | while IFS= read -r name; do
        if [[ "$name" == "$prefix"* && "${name#"$prefix"}" =~ ^[0-9]+$ ]]; then
            echo "$((10#${name#"$prefix"}))"
        fi
    done | sort -n -u
}

case "$step" in
    released)
        list_released
        echo "$(wc -l < "${state}/released.txt") tags and releases are out"
        exit 0
        ;;
    update|push) ;;
    *)
        echo "usage: bump.sh released|update|push" >&2
        exit 2
        ;;
esac

if ! git check-ref-format "refs/heads/${branch}" || [[ "$branch" == -* ]]; then
    echo "::error::'${branch}' is not a branch name"
    exit 1
fi
# Only zelium's main goes straight to the branch; any other branch of zelium gets a pull request.
if [ "${BUMP_PUSH:-false}" = true ] && [ "$branch" != main ]; then
    echo "::error::push=true follows zelium's main only, not '${branch}'; open a pull request instead"
    exit 1
fi

if [ "$step" = push ]; then
    push_step=true
else
    push_step=false
fi
if [ "$push_step" = false ] && [ -n "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]; then
    echo "::error::bump.sh update runs without a token; bump.yml's push step gets GH_TOKEN"
    exit 1
fi
if [ "$push_step" = false ] && [ ! -f "${state}/released.txt" ]; then
    echo "::error::no list of what is out: run bump.sh released first"
    exit 1
fi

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
            echo "::warning::push to ${current} failed, trying again in $((attempt * 30)) s"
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

if [ "$push_step" = true ]; then
    # What update committed: HEAD, with the title, body and branch name it wrote down.
    for name in title body head new_commit; do
        if [ ! -f "${state}/${name}" ]; then
            echo "::error::no ${name} from bump.sh update"
            exit 1
        fi
    done
    title="$(cat "${state}/title")"
    body="$(cat "${state}/body")"
    head="$(cat "${state}/head")"
    new_commit="$(cat "${state}/new_commit")"
    if [ "$(git ls-tree HEAD zelium | awk '{print $3}')" != "$new_commit" ]; then
        echo "::error::HEAD is not the commit bump.sh update made"
        exit 1
    fi
    if [ -z "${GH_TOKEN:-}" ]; then
        echo "::error::bump.sh push needs GH_TOKEN"
        exit 1
    fi
    # The token reaches git through this step's environment only (never .git/config or a command
    # line), as the header that actions/checkout would have persisted.
    auth="$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)"
    echo "::add-mask::${auth}"
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="http.https://github.com/.extraheader"
    export GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${auth}"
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
    exit 0
fi

old_commit="$(git ls-tree HEAD zelium | awk '{print $3}')"
old_helium="$(helium_version)"
old_revision="$(tr -dc '0-9' < revision.txt)"
if [ -z "$old_revision" ]; then
    echo "::error::revision.txt holds no number"
    exit 1
fi
old_revision=$((10#$old_revision))
old_version="${old_helium}-z${old_revision}"

retry git -C zelium fetch --depth 1 origin "refs/heads/${branch}"
new_commit="$(git -C zelium rev-parse FETCH_HEAD)"

new_helium="$old_helium"
if [ "$new_commit" != "$old_commit" ]; then
    git -C zelium checkout --force --detach FETCH_HEAD
    retry git -C zelium submodule update --init --recursive --force --depth 1
    new_helium="$(helium_version)"
fi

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

# For bump.sh push, the step that gets the token.
mkdir -p "$state"
printf '%s\n' "$title" > "${state}/title"
printf '%s\n' "$body" > "${state}/body"
printf '%s\n' "$head" > "${state}/head"
printf '%s\n' "$new_commit" > "${state}/new_commit"
echo "changed=true" >> "$output"
echo "moved=${moved}" >> "$output"
