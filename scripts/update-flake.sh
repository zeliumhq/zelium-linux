#!/usr/bin/env bash
# Points the Nix flake at a release: writes nix/sources.json, from which nix/package.nix fetches
# zelium-<version>-<arch>_linux.tar.xz, with the version and each architecture's URL and hash
# (SRI: sha256-<base64>), read from the release's SHA256SUMS.
#
#   scripts/update-flake.sh [--tag TAG] [--date YYYY-MM-DD] [--repo OWNER/NAME] [--output FILE] [SHA256SUMS]
#
# SHA256SUMS is a file of sha256sum lines: the release's (.github/scripts/release.sh writes it),
# or build/release's after `sha256sum zelium-*_linux.tar.xz > SHA256SUMS` there. Without it, the
# one of release TAG is downloaded. The tarballs in it must all be of one version, the release's
# tag (release.sh tags a release with its version), and TAG when it is given. Lines of other files
# are left out. --date is the release's day for the AppStream metadata (default: today, UTC);
# --repo the repository that publishes the release (default: GITHUB_REPOSITORY, else
# zeliumhq/zelium-linux); --output defaults to nix/sources.json.
#
# Run it only once the release is published: release.sh checks the provenance of the packages at
# the commit it tags, so the commit with their hashes comes after it. .github/workflows/flake.yml
# does that after every release of main, once each tarball's attestation is verified.
set -euo pipefail

usage() {
    sed -n '/^#   scripts/{s/^#   //;p}' "$0" >&2
    exit 2
}

die() {
    echo "update-flake.sh: $*" >&2
    exit 1
}

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tag=''
date="$(date -u +%Y-%m-%d)"
repo="${GITHUB_REPOSITORY:-zeliumhq/zelium-linux}"
output="$root/nix/sources.json"
sums=''

while [ $# -gt 0 ]; do
    case "$1" in
        --tag) [ $# -ge 2 ] || usage; tag="$2"; shift 2 ;;
        --date) [ $# -ge 2 ] || usage; date="$2"; shift 2 ;;
        --repo) [ $# -ge 2 ] || usage; repo="$2"; shift 2 ;;
        --output) [ $# -ge 2 ] || usage; output="$2"; shift 2 ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) [ -z "$sums" ] || usage; sums="$1"; shift ;;
    esac
done

# Everything that goes into the JSON is checked against these, so none of it needs quoting.
version_re='[0-9]+(\.[0-9]+){3}-z[0-9]+'
[[ "$repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "not a repository: $repo"
[[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "not a date (YYYY-MM-DD): $date"
if [ -n "$tag" ] && ! [[ "$tag" =~ ^${version_re}$ ]]; then
    die "not a release tag of zelium-linux (0.23.0.1-z1): $tag"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [ -z "$sums" ]; then
    [ -n "$tag" ] || usage
    sums="$tmp/SHA256SUMS"
    curl -fsSL --retry 3 --retry-all-errors -o "$sums" \
        "https://github.com/$repo/releases/download/$tag/SHA256SUMS" \
        || die "can't download SHA256SUMS of release $tag of $repo"
fi
[ -f "$sums" ] || die "no such file: $sums"

# A hex SHA-256 as Nix writes it: sha256-, then the 32 bytes in base64.
sri() {
    printf 'sha256-%s' "$(printf '%s' "${1^^}" | basenc --base16 -d | base64 -w0)"
}

declare -A hashes=() files=()
version=''
while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    # sha256sum writes "<hex>  <name>", or "<hex> *<name>" in binary mode.
    if [[ "$line" =~ ^([0-9a-f]{64})\ [\ *](zelium-(${version_re})-(x86_64|arm64)_linux\.tar\.xz)$ ]]; then
        hex="${BASH_REMATCH[1]}"
        file="${BASH_REMATCH[2]}"
        file_version="${BASH_REMATCH[3]}"
        case "${BASH_REMATCH[5]}" in
            x86_64) system=x86_64-linux ;;
            arm64) system=aarch64-linux ;;
        esac
        if [ -n "$version" ] && [ "$file_version" != "$version" ]; then
            die "$sums has tarballs of two versions: $version and $file_version"
        fi
        version="$file_version"
        if [ -n "${files[$system]:-}" ]; then
            die "$sums has two tarballs for $system: ${files[$system]} and $file"
        fi
        files[$system]="$file"
        hashes[$system]="$(sri "$hex")"
    elif [[ "$line" =~ ^[0-9a-fA-F]{64}\ [\ *]zelium-.*_linux\.tar\.xz$ ]]; then
        die "not the tarball of a release in $sums: $line"
    fi
done < "$sums"

[ -n "$version" ] || die "no zelium-<version>-<arch>_linux.tar.xz in $sums"
if [ -n "$tag" ] && [ "$version" != "$tag" ]; then
    die "$sums is of version $version, not of release $tag"
fi

for system in "${!hashes[@]}"; do
    [[ "${hashes[$system]}" =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]] \
        || die "could not convert the hash of ${files[$system]}"
done

mapfile -t systems < <(printf '%s\n' "${!files[@]}" | LC_ALL=C sort)
{
    printf '{\n'
    printf '  "version": "%s",\n' "$version"
    printf '  "date": "%s",\n' "$date"
    printf '  "sources": {\n'
    for i in "${!systems[@]}"; do
        system="${systems[$i]}"
        printf '    "%s": {\n' "$system"
        printf '      "url": "https://github.com/%s/releases/download/%s/%s",\n' \
            "$repo" "$version" "${files[$system]}"
        printf '      "hash": "%s"\n' "${hashes[$system]}"
        if [ "$i" -lt $((${#systems[@]} - 1)) ]; then
            printf '    },\n'
        else
            printf '    }\n'
        fi
    done
    printf '  }\n'
    printf '}\n'
} > "$tmp/sources.json"

mkdir -p "$(dirname "$output")"
cp "$tmp/sources.json" "$output.new"
mv "$output.new" "$output"
echo "update-flake.sh: $output: zelium $version for ${systems[*]}"
