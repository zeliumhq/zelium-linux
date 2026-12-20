#!/bin/bash
# Points the Nix flake at a release of this repository, in a commit on main: nix/sources.json gets
# the URL and hash of each architecture's tarball (scripts/update-flake.sh).
#
#   flake-release.sh [TAG] [SIGNER_WORKFLOW]
#
# TAG is a release of this repository (empty: the newest), SIGNER_WORKFLOW the workflow whose
# attest job signed its packages: build-parts.yml (the default) or repackage.yml, as for
# release.sh. Every tarball is downloaded and has to carry that workflow's build provenance from
# main, at the commit the tag names, made on a GitHub-hosted runner: what release.sh required
# before it published them. The hashes written are those of the files verified here, and they have
# to be the release's SHA256SUMS too. Runs on a checkout of main with its history and tags; needs
# GH_TOKEN with contents: write (the push) and attestations: read.
#
# Only after the release: release.sh verifies the provenance at the commit it tags, and this
# commit comes after that one.
set -euo pipefail

_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# COMMAND, tried again when it fails: RETRY_TIMES times at most (default 4), 30 s, 60 s, 90 s...
# apart (zelium's `retry`).
retry() {
    bash "${_root}/scripts/zelium-ci.sh" retry --linear --delay 30 -- "$@"
}

tag="${1:-}"
signer="${2:-build-parts.yml}"
case "$signer" in
    build-parts.yml|repackage.yml) ;;
    *) echo "::error::SIGNER_WORKFLOW is ${signer}, not build-parts.yml or repackage.yml"; exit 1 ;;
esac

if [ "$(git rev-parse --abbrev-ref HEAD)" != main ]; then
    echo "::error::this needs a checkout of main, where the commit goes"
    exit 1
fi

if [ -z "$tag" ]; then
    tag="$(gh release list -R "$GITHUB_REPOSITORY" --exclude-drafts --limit 1 \
        --json tagName --jq '.[0].tagName')"
fi
if ! [[ "$tag" =~ ^[0-9]+(\.[0-9]+){3}-z[0-9]+$ ]]; then
    echo "::error::'${tag}' is not a release tag of zelium-linux (0.23.0.1-z1)"
    exit 1
fi
git fetch --quiet --force origin "refs/tags/${tag}:refs/tags/${tag}"
commit="$(git rev-parse --verify "refs/tags/${tag}^{commit}")"

# Not back to an older release: going back is a change to make on purpose, with
# scripts/update-flake.sh.
current="$(jq -r .version nix/sources.json)"
if [ "$current" != "$tag" ] \
    && [ "$(printf '%s\n' "$current" "$tag" | sort -V | tail -n 1)" != "$tag" ]; then
    echo "::error::the flake is at ${current}, which is newer than ${tag}; not going back"
    exit 1
fi

dir="${RUNNER_TEMP:-$(mktemp -d)}/flake-release"
rm -rf "$dir"
mkdir -p "$dir"
retry gh release download "$tag" -R "$GITHUB_REPOSITORY" -D "$dir" --clobber \
    -p 'zelium-*_linux.tar.xz' -p SHA256SUMS

signer_workflow="${GITHUB_REPOSITORY}/.github/workflows/${signer}@refs/heads/main"
shopt -s nullglob
tarballs=("$dir"/zelium-*_linux.tar.xz)
if [ ${#tarballs[@]} -eq 0 ]; then
    echo "::error::release ${tag} has no zelium-*_linux.tar.xz"
    exit 1
fi
for file in "${tarballs[@]}"; do
    if ! RETRY_TIMES=3 retry gh attestation verify "$file" --repo "$GITHUB_REPOSITORY" \
            --signer-workflow "$signer_workflow" --deny-self-hosted-runners \
            --source-ref refs/heads/main --source-digest "$commit" > /dev/null; then
        echo "::error::$(basename "$file") has no build provenance attestation by" \
            "${signer_workflow} at ${commit:0:12} on a GitHub-hosted runner; not pointing the flake at it"
        exit 1
    fi
    echo "attested: $(basename "$file")"
done

(cd "$dir" && sha256sum -- zelium-*_linux.tar.xz) > "$dir/verified.sums"
if ! diff <(sort "$dir/verified.sums") \
        <(grep -E '^[0-9a-f]{64}  zelium-[^ ]+_linux\.tar\.xz$' "$dir/SHA256SUMS" | sort); then
    echo "::error::SHA256SUMS of ${tag} doesn't list the tarballs with these hashes"
    exit 1
fi

published="$(gh release view "$tag" -R "$GITHUB_REPOSITORY" --json publishedAt --jq .publishedAt)"
bash scripts/update-flake.sh --tag "$tag" --date "${published:0:10}" --repo "$GITHUB_REPOSITORY" \
    "$dir/verified.sums"

if git diff --quiet -- nix/sources.json; then
    echo "nix/sources.json points at ${tag} already"
    exit 0
fi
git diff -- nix/sources.json

git add nix/sources.json
git -c user.name='github-actions[bot]' \
    -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit --quiet -m "nix: point the flake at ${tag}" -m "The tarballs of release ${tag}, attested by ${signer} at ${commit:0:12}."

# main may have moved on during a build of a day: the commit goes on top of it.
# shellcheck disable=SC2016  # the inner bash's script, run on each attempt
RETRY_TIMES=3 retry bash -c '
    if git push origin HEAD:refs/heads/main; then
        exit 0
    fi
    git fetch origin main
    if ! git rebase origin/main; then
        git rebase --abort
    fi
    exit 1
' 
echo "the flake points at ${tag}: $(git rev-parse HEAD)"
