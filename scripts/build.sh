#!/usr/bin/env bash
# Builds zelium for Linux from scratch on this machine (or inside docker/build.Dockerfile through
# scripts/docker-build.sh): prepares the tree in build/src, then compiles chrome and chromedriver.
#
#   scripts/build.sh [--no-pgo]
#
# ARCH=arm64 cross-compiles for arm64. Package the result with package/docker-package.sh.
set -euo pipefail

with_pgo=true

while [ $# -gt 0 ]; do
    case "$1" in
        --no-pgo) with_pgo=false; shift;;
        *) echo "usage: $0 [--no-pgo]" >&2; exit 1;;
    esac
done

# shellcheck source=scripts/shared.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)/shared.sh"

setup_environment

# A new out/ directory each time; the prepared tree itself is kept (see the stamps in shared.sh).
rm -rf "${_src_dir}/out" || true

prepare_tree "$with_pgo"
build
