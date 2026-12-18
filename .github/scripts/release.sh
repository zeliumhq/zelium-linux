#!/bin/bash
# Creates the GitHub release of a build from its packages.
#
#   release.sh INFO_DIR FILES_DIR
#
# INFO_DIR holds the release info of each architecture (build/release.env, written by
# scripts/shared.sh and read here as data only, see scripts/release-env.sh); FILES_DIR the
# AppImages, tarballs and .debs. The tag is zelium's version, such as 0.23.0.1-z1, on the commit
# of this repository that was built. Every file must carry the build provenance that
# build-parts.yml's attest job signed in this run, on a GitHub-hosted runner (gh attestation
# verify); SIGNER_WORKFLOW=repackage.yml for the packages of repackage.yml, which packaged the tree
# of build run BUILD_RUN_ID again. Needs GH_TOKEN with contents: write and attestations: read, and
# the repository's history and tags (actions/checkout with fetch-depth: 0).
set -euo pipefail

# shellcheck source=scripts/retry.sh
. "$(dirname "${BASH_SOURCE[0]}")/../../scripts/retry.sh"
# shellcheck source=scripts/release-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/../../scripts/release-env.sh"

info_dir="$1"
files_dir="$2"

signer="${SIGNER_WORKFLOW:-build-parts.yml}"
case "$signer" in
    build-parts.yml|repackage.yml) ;;
    *) echo "::error::SIGNER_WORKFLOW is ${signer}, not build-parts.yml or repackage.yml"; exit 1 ;;
esac
build_run_id="${BUILD_RUN_ID:-}"
if [ "$signer" = repackage.yml ] && ! [[ "$build_run_id" =~ ^[0-9]+$ ]]; then
    echo "::error::repackage.yml's packages need BUILD_RUN_ID, the run that built them"
    exit 1
fi

shopt -s nullglob
infos=("$info_dir"/*.env)
if [ ${#infos[@]} -eq 0 ]; then
    echo "::error::no release info in $info_dir"
    exit 1
fi

# Every architecture's info has to be well formed (it is read, never run) and come from the same
# sources.
for info in "${infos[@]}"; do
    if ! (read_release_env "$info"); then
        echo "::error::$(basename "$info") is not a release info file; not releasing"
        exit 1
    fi
    if ! cmp -s <(grep -v '^TARGET_CPU=' "${infos[0]}") <(grep -v '^TARGET_CPU=' "$info"); then
        echo "::error::the architectures were built from different sources:"
        diff <(grep -v '^TARGET_CPU=' "${infos[0]}") <(grep -v '^TARGET_CPU=' "$info") || true
        exit 1
    fi
done

read_release_env "${infos[0]}"

if [ "${ZELIUM_PINNED}" != true ]; then
    echo "::error::this build is of a zelium commit the submodule doesn't pin; releases are only made from pinned commits"
    exit 1
fi

tag="${ZELIUM_VERSION}"
if gh release view "$tag" -R "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
    echo "::error::release $tag exists already; bump revision.txt (the bump workflow does) and build again"
    exit 1
fi
# A tag without a release is taken over only when it is on this very commit: an earlier attempt of
# this job made it, or someone did by hand after GitHub refused this job the tag (below).
tag_commit() {
    git ls-remote --tags origin "refs/tags/$1" "refs/tags/$1^{}" \
        | awk '{ sha = $1 } /\^\{\}$/ { peeled = $1 } END { print (peeled != "" ? peeled : sha) }'
}
existing="$(tag_commit "$tag")"
if [ -n "$existing" ] && [ "$existing" != "$GITHUB_SHA" ]; then
    echo "::error::tag $tag exists already, on ${existing}, not this build's ${GITHUB_SHA}; bump" \
        "revision.txt (the bump workflow does) and build again"
    exit 1
fi

files=("$files_dir"/*)
if [ ${#files[@]} -eq 0 ]; then
    echo "::error::no packages in $files_dir"
    exit 1
fi

# What gets published is what the package jobs of this run built and build-parts.yml's (or
# repackage.yml's) attest job signed: provenance from this repository's workflow, this ref and this
# commit, made on a GitHub-hosted runner, so a file swapped or added on its way through the
# artifacts stops the release, and so does one attested by any other workflow (build-single.yml
# attests nothing). Detached signatures (.asc) carry none and need none.
signer_workflow="${GITHUB_REPOSITORY}/.github/workflows/${signer}@${GITHUB_REF}"
verify_attestation() {
    gh attestation verify "$1" --repo "$GITHUB_REPOSITORY" \
        --signer-workflow "$signer_workflow" --deny-self-hosted-runners \
        --source-ref "$GITHUB_REF" --source-digest "$GITHUB_SHA" > /dev/null
}
for file in "${files[@]}"; do
    case "$file" in
        *.asc) continue ;;
    esac
    if ! RETRY_TIMES=3 retry verify_attestation "$file"; then
        echo "::error::$(basename "$file") has no build provenance attestation by" \
            "${signer_workflow} at ${GITHUB_SHA:0:12} on a GitHub-hosted runner; not releasing it"
        exit 1
    fi
    echo "attested: $(basename "$file")"
done

# The file a user would most likely check, for the example in the notes.
example="$(basename "${files[0]}")"
for file in "${files[@]}"; do
    case "$file" in
        *.AppImage) example="$(basename "$file")"; break ;;
    esac
done

(cd "$files_dir" && sha256sum -- * > SHA256SUMS)
ls -la "$files_dir"

run_url="https://github.com/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
zelium_url="https://github.com/zeliumhq/zelium"
prev_tag="$(git describe --tags --abbrev=0 --exclude "$tag" 2>/dev/null || true)"
signed=no
for file in "${files[@]}"; do
    case "$file" in *.asc) signed=yes;; esac
done

{
    echo "Zelium ${ZELIUM_VERSION} for Linux, on Helium ${HELIUM_VERSION} (Chromium ${CHROMIUM_VERSION})."
    echo
    echo "| | Commit |"
    echo "|---|---|"
    echo "| zelium | [\`${ZELIUM_COMMIT:0:12}\`](${zelium_url}/commit/${ZELIUM_COMMIT}) |"
    echo "| helium-linux | [\`${HELIUM_LINUX_COMMIT:0:12}\`](https://github.com/imputnet/helium-linux/commit/${HELIUM_LINUX_COMMIT}) |"
    echo "| helium | [\`${HELIUM_CHROMIUM_COMMIT:0:12}\`](https://github.com/imputnet/helium/commit/${HELIUM_CHROMIUM_COMMIT}) |"
    echo "| zelium-linux | [\`${ZELIUM_LINUX_COMMIT:0:12}\`](https://github.com/${GITHUB_REPOSITORY}/commit/${ZELIUM_LINUX_COMMIT}) |"
    echo

    if [ -n "$prev_tag" ]; then
        prev_zelium="$(git ls-tree "$prev_tag" zelium | awk '{print $3}')"
        echo "### Changes since ${prev_tag}"
        echo
        if [ -n "$prev_zelium" ] && [ "$prev_zelium" != "$ZELIUM_COMMIT" ]; then
            echo "zelium: [${prev_zelium:0:12}...${ZELIUM_COMMIT:0:12}](${zelium_url}/compare/${prev_zelium}...${ZELIUM_COMMIT})"
            echo
        fi
        echo "zelium-linux:"
        echo '```'
        git log --oneline "${prev_tag}..HEAD"
        echo '```'
        echo
    fi

    echo "### Files"
    echo
    echo "- \`zelium-*.AppImage\`: make it executable and run it."
    echo "- \`zelium-*_linux.tar.xz\`: unpack it and run \`./zelium\`."
    echo "- \`zelium-bin_*.deb\`: for Debian and Ubuntu; installs to /opt/zelium."
    echo "- \`SHA256SUMS\`: checksums of all of them."
    if [ "$signed" = no ]; then
        echo
        echo "This build is not signed."
    fi
    echo
    echo "### Build verification"
    echo
    echo "Every AppImage, tarball and .deb has a"
    echo "[build provenance attestation](https://github.com/${GITHUB_REPOSITORY}/attestations) (SLSA v1,"
    echo "signed through Sigstore by the GitHub Actions run that built it, on GitHub-hosted runners)."
    echo "Check a download with the [GitHub CLI](https://cli.github.com/):"
    echo
    echo '```sh'
    echo "gh attestation verify ${example} --repo ${GITHUB_REPOSITORY} \\"
    echo "    --signer-workflow ${signer_workflow} \\"
    echo "    --deny-self-hosted-runners --source-ref ${GITHUB_REF} --source-digest ${GITHUB_SHA}"
    echo '```'
    echo
    echo "Compiler outputs that came from the remote build cache were checked against their SHA-256"
    echo "digests, and only cache entries attested by this repository's \`main\` were used: see"
    echo "[the README](https://github.com/${GITHUB_REPOSITORY}#build-cache-and-verifying-releases)."
    echo
    if [ -n "$build_run_id" ]; then
        echo "Compiled by [run ${build_run_id}](https://github.com/${GITHUB_REPOSITORY}/actions/runs/${build_run_id}),"
        echo "packaged and attested by [this run](${run_url}) (\`${signer}\`)."
    else
        echo "Built by [this run](${run_url})."
    fi
} | tee release-notes.md

args=(--title "Zelium ${ZELIUM_VERSION}" --notes-file release-notes.md --verify-tag)
if [ "${PRERELEASE:-true}" = true ]; then
    args+=(--prerelease)
fi

# The tag first, then the release on it. GitHub refuses GITHUB_TOKEN a new ref on a commit whose
# .github/workflows differ from main's, unless a branch or another ref that is not a tag points at
# that commit (release-anchor.sh, which build.yml and repackage.yml run at their start, makes
# one). Without it, after main's workflows changed during the build, a person makes the tag.
make_tag() {
    local out
    [ "$(tag_commit "$tag")" != "$GITHUB_SHA" ] || return 0
    if out="$(gh api -X POST "repos/${GITHUB_REPOSITORY}/git/refs" -f "ref=refs/tags/${tag}" \
        -f "sha=${GITHUB_SHA}" 2>&1)"; then
        echo "tagged ${GITHUB_SHA} as ${tag}"
        return 0
    fi
    echo "$out"
    if [[ "$out" == *"HTTP 403"*"Resource not accessible by integration"* ]]; then
        changed="$(git fetch -q origin main && git diff --name-only "$GITHUB_SHA" FETCH_HEAD \
            -- .github/workflows | tr '\n' ' ' || true)"
        echo "::error::GitHub refused this job the tag ${tag} on ${GITHUB_SHA} (HTTP 403):" \
            "main's .github/workflows differ from this commit's (${changed:-?}), and no" \
            "refs/zelium-builds/${GITHUB_RUN_ID} points at it. Make the tag with a token that may" \
            "change workflows, then re-run this job: gh api -X POST" \
            "repos/${GITHUB_REPOSITORY}/git/refs -f ref=refs/tags/${tag} -f sha=${GITHUB_SHA}"
        exit 1
    fi
    return 1
}
RETRY_TIMES=3 retry make_tag

# gh keeps the release a draft until all its files are up and deletes that draft when an upload
# fails, so a failed attempt can simply be repeated. A release with the tag that is there before
# an attempt was left by an earlier one (its cleanup failed too): that needs a person.
create_release() {
    if gh release view "$tag" -R "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
        echo "::error::an earlier attempt left release $tag behind; delete it and re-run this job"
        exit 1
    fi
    gh release create "$tag" -R "$GITHUB_REPOSITORY" "${args[@]}" "${files[@]}" \
        "$files_dir/SHA256SUMS"
}

RETRY_TIMES=3 retry create_release

# The tag is there: the run's anchor has done its job.
bash "$(dirname "${BASH_SOURCE[0]}")/release-anchor.sh" delete \
    || echo "::warning::could not delete refs/zelium-builds/${GITHUB_RUN_ID}"

# For the flake job that follows (flake.yml), which points the Nix flake at this release.
echo "tag=${tag}" >> "${GITHUB_OUTPUT:-/dev/null}"
