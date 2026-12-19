#!/bin/bash
# Makes room on a GitHub-hosted runner: a Chromium tree with an official build in it takes tens of
# GB, and the runner image starts with about 20 GB free. Swap is added by setup-swap.sh, right
# before the compile, once the build tree is in place and its size known.
set -euxo pipefail

df -h / /mnt 2>/dev/null || df -h /

# A completed x86_64 tree is about 30 GiB. Keep room for the incoming
# archive, swap and temporary files even on runners with a single disk.
if [ "${RELEASE_BUILD:-}" = true ]; then
    available="$(df -Pk . | awk 'END {print $4}')"
    if [ "$available" -ge $((72 * 1024 * 1024)) ]; then
        echo "Skipping cleanup: at least 72 GiB available for the release build"
        exit 0
    fi
fi

sudo rm -rf /usr/local/lib/android \
            /usr/local/.ghcup \
            /usr/lib/jvm \
            /usr/lib/google-cloud-sdk \
            /usr/lib/dotnet \
            /usr/share/dotnet \
            /usr/share/swift \
            /usr/local/share/boost \
            /usr/local/share/powershell \
            /usr/local/share/chromium \
            /opt/ghc \
            /opt/hostedtoolcache

free -h
df -h / /mnt 2>/dev/null || df -h /
