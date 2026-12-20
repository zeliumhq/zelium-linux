#!/bin/bash
# Checks a build's packages with the gate that every release passes, and with PUBLISH=true
# releases them on GitHub.
#
#   release.sh INFO_DIR FILES_DIR
#
# INFO_DIR holds the release info of each architecture (build/release.env, written by
# scripts/shared.sh and read here as data only, see scripts/release-env.sh), each the file its
# package job reported in its checksums (PRODUCER_SUMS) before anything reads it; FILES_DIR the
# AppImages (with their .zsync), tarballs and .debs. A signed release takes each tarball's
# detached signature from SIGNATURES_DIR/zelium-signatures-<arch>, the set that the signing job
# (gpg_sign) reported as SIGNATURES_SHA256. The tag is zelium's version, such as 0.23.0.1-z1, on
# the commit of this repository that was built.
#
# The gate is zelium's `release verify-packages` (ci/zelium_ci/release.py), the same for a release
# and for a release check: FILES_DIR holds exactly the files of ARCHES, each package's SHA-256 is
# the one its package job reported as a job output (PRODUCER_SUMS, a file of those sha256sum
# lines, which no artifact can rewrite), and each carries a build provenance attestation by
# SIGNER_WORKFLOW (build-parts.yml, or repackage.yml for the packages of repackage.yml, which
# packaged the tree of build run BUILD_RUN_ID again) on this ref and commit, from a GitHub-hosted
# runner, made in this run.
#
# Environment: ARCHES (x86_64 and/or arm64, space-separated), PRODUCER_SUMS, SIGNED (true: the
# tarballs carry detached signatures), SIGNATURES_DIR and SIGNATURES_SHA256 (with SIGNED:
# <arch>=<SHA-256 of the set> for each architecture, space-separated), SIGNER_WORKFLOW,
# BUILD_RUN_ID, PUBLISH (true releases; else only the gate runs), PRERELEASE, GH_TOKEN (contents:
# write to publish, attestations: read), and the repository's history and tags
# (actions/checkout with fetch-depth: 0) for the notes.
set -euo pipefail

_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/release-env.sh
. "${_root}/scripts/release-env.sh"

zelium_ci() {
    bash "${_root}/scripts/zelium-ci.sh" "$@"
}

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
if [ ! -s "${PRODUCER_SUMS:-}" ]; then
    echo "::error::no checksums from the package jobs (PRODUCER_SUMS)"
    exit 1
fi
arches=()
read -r -a arches <<< "${ARCHES:-}"
if [ ${#arches[@]} -eq 0 ]; then
    echo "::error::no architectures (ARCHES)"
    exit 1
fi

shopt -s nullglob
infos=("$info_dir"/*.env)
if [ ${#infos[@]} -ne ${#arches[@]} ]; then
    echo "::error::${#infos[@]} release info files in ${info_dir} for ${#arches[@]} architectures"
    exit 1
fi

# Before anything reads them: INFO_DIR holds exactly the release info files that the package jobs
# reported, each with the digest they reported. An artifact that anyone in the run uploaded under
# that name is no package job's word.
info_sums="$(mktemp)"
trap 'rm -f "$info_sums"' EXIT
grep -E '^[0-9a-f]{64}  zelium-[A-Za-z0-9._+-]+\.env$' "$PRODUCER_SUMS" > "$info_sums" || true
if [ ! -s "$info_sums" ]; then
    echo "::error::the package jobs' checksums name no release info file"
    exit 1
fi
if ! zelium_ci artifact verify-set --dir "$info_dir" --manifest "$info_sums"; then
    echo "::error::the release info files are not the ones the package jobs reported; not releasing"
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

tag="$(zelium_ci release tag --platform linux --version "$ZELIUM_VERSION")"
for arch in "${arches[@]}"; do
    if [ ! -f "${info_dir}/zelium-${tag}-${arch}.env" ]; then
        echo "::error::no release info zelium-${tag}-${arch}.env for ${arch}"
        exit 1
    fi
done

# Each tarball's detached signature, from the set its signing job reported (and nothing else of
# that artifact), next to the packages: the gate then wants exactly those.
if [ "${SIGNED:-false}" = true ]; then
    entries=()
    read -r -a entries <<< "${SIGNATURES_SHA256:-}"
    for arch in "${arches[@]}"; do
        digest=''
        for entry in "${entries[@]}"; do
            if [ "${entry%%=*}" = "$arch" ]; then
                digest="${entry#*=}"
            fi
        done
        if ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
            echo "::error::no signatures-sha256 for ${arch}: its tarball was not signed"
            exit 1
        fi
        signatures="${SIGNATURES_DIR:?the signatures of a signed release}/zelium-signatures-${arch}"
        if ! zelium_ci artifact verify-set --dir "$signatures" --expected-sha256 "$digest"; then
            echo "::error::zelium-signatures-${arch} is not the set its signing job reported"
            exit 1
        fi
        signature="zelium-${tag}-${arch}_linux.tar.xz.asc"
        if [ ! -f "${signatures}/${signature}" ] || [ -L "${signatures}/${signature}" ]; then
            echo "::error::zelium-signatures-${arch} holds no ${signature}"
            exit 1
        fi
        cp -- "${signatures}/${signature}" "${files_dir}/${signature}"
    done
fi

gate=(--platform linux --dir "$files_dir" --tag "$tag" --producer-sums "$PRODUCER_SUMS"
      --signer-workflow "$signer" --run-id "$GITHUB_RUN_ID")
for arch in "${arches[@]}"; do
    gate+=(--arch "$arch")
done
if [ "${SIGNED:-false}" = true ]; then
    gate+=(--signed)
fi
zelium_ci release verify-packages "${gate[@]}" > /dev/null

if [ "${PUBLISH:-false}" != true ]; then
    echo "The packages of ${tag} passed the release gate; nothing is published"
    exit 0
fi

files=("$files_dir"/*)

# The file a user would most likely check, for the example in the notes.
example="$(basename "${files[0]}")"
for file in "${files[@]}"; do
    case "$file" in
        *.AppImage) example="$(basename "$file")"; break ;;
    esac
done

(cd "$files_dir" && sha256sum -- * > "${RUNNER_TEMP}/SHA256SUMS")
ls -la "$files_dir"

run_url="https://github.com/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
zelium_url="https://github.com/zeliumhq/zelium"
prev_tag="$(git describe --tags --abbrev=0 --exclude "$tag" 2>/dev/null || true)"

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
    if [ "${SIGNED:-false}" != true ]; then
        echo
        echo "This build is not signed."
    fi
    echo
    zelium_ci release notes --signer-workflow "$signer" --example "$example" \
        --run-url "$run_url" --kinds 'AppImage, tarball and .deb'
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
} | tee "${RUNNER_TEMP}/release-notes.md"

# The tag (on this commit, through the run's anchor when main's workflows changed meanwhile), then
# the release on it; an existing release of the tag, or the tag on another commit, stops it. The
# anchor is deleted once the release is out.
zelium_ci release publish "${files[@]}" "${RUNNER_TEMP}/SHA256SUMS" --tag "$tag" \
    --title "Zelium ${ZELIUM_VERSION}" --notes-file "${RUNNER_TEMP}/release-notes.md" \
    --prerelease "${PRERELEASE:-true}" --anchor-run-id "$GITHUB_RUN_ID"
