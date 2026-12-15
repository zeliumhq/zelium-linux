#!/bin/bash
# Creates the GitHub release of a build from its packages.
#
#   release.sh INFO_DIR FILES_DIR
#
# INFO_DIR holds the release info of each architecture (build/release.env, written by
# scripts/shared.sh); FILES_DIR the AppImages, tarballs and .debs. The tag is zelium's version,
# such as 0.23.0.1-z1, on the commit of this repository that was built. Needs GH_TOKEN with
# contents: write, and the repository's history and tags (actions/checkout with fetch-depth: 0).
set -euo pipefail

# shellcheck source=scripts/retry.sh
. "$(dirname "${BASH_SOURCE[0]}")/../../scripts/retry.sh"

info_dir="$1"
files_dir="$2"

shopt -s nullglob
infos=("$info_dir"/*.env)
if [ ${#infos[@]} -eq 0 ]; then
    echo "::error::no release info in $info_dir"
    exit 1
fi

# Every architecture has to come from the same sources.
for info in "${infos[@]}"; do
    if ! cmp -s <(grep -v '^TARGET_CPU=' "${infos[0]}") <(grep -v '^TARGET_CPU=' "$info"); then
        echo "::error::the architectures were built from different sources:"
        diff <(grep -v '^TARGET_CPU=' "${infos[0]}") <(grep -v '^TARGET_CPU=' "$info") || true
        exit 1
    fi
done

# shellcheck disable=SC1090
. "${infos[0]}"

if [ "${ZELIUM_PINNED}" != true ]; then
    echo "::error::this build is of a zelium commit the submodule doesn't pin; releases are only made from pinned commits"
    exit 1
fi

tag="${ZELIUM_VERSION}"
if gh release view "$tag" -R "$GITHUB_REPOSITORY" >/dev/null 2>&1 \
    || git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1; then
    echo "::error::release $tag exists already; bump revision.txt (the bump workflow does) and build again"
    exit 1
fi

files=("$files_dir"/*)
if [ ${#files[@]} -eq 0 ]; then
    echo "::error::no packages in $files_dir"
    exit 1
fi

(cd "$files_dir" && sha256sum -- * > SHA256SUMS)
ls -la "$files_dir"

run_url="https://github.com/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
zelium_url="https://github.com/zeliumhq/zelium"
prev_tag="$(git describe --tags --abbrev=0 2>/dev/null || true)"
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
    echo "Built by [this run](${run_url})."
} | tee release-notes.md

args=(--title "Zelium ${ZELIUM_VERSION}" --notes-file release-notes.md --target "${GITHUB_SHA}")
if [ "${PRERELEASE:-true}" = true ]; then
    args+=(--prerelease)
fi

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
