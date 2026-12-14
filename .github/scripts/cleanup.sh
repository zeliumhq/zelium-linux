#!/bin/bash
# Makes room on a GitHub-hosted runner: a Chromium tree with an official build in it takes tens of
# GB, and the runner image starts with about 20 GB free. Also adds swap on small runners, so the
# ThinLTO link of chrome slows down instead of being killed when memory runs out.
set -euxo pipefail

df -h / /mnt 2>/dev/null || df -h /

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

# 2-core runners of private repositories have 7 GB of memory.
mem_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
swap_kib=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
want_kib=$((16 * 1024 * 1024))
if [ "$mem_kib" -lt $((32 * 1024 * 1024)) ] && [ "$swap_kib" -lt "$want_kib" ]; then
    swapfile=/swapfile.zelium
    # The temporary disk, when the runner has one, keeps the swap off the build's disk.
    if [ -d /mnt ] \
        && [ "$(df --output=target /mnt | tail -1)" != "$(df --output=target / | tail -1)" ] \
        && [ "$(df --output=avail -k /mnt | tail -1)" -gt $((want_kib * 2)) ]; then
        swapfile=/mnt/swapfile.zelium
    fi
    size_kib=$((want_kib - swap_kib))
    if sudo fallocate -l "${size_kib}K" "$swapfile" \
        && sudo chmod 600 "$swapfile" \
        && sudo mkswap "$swapfile" \
        && sudo swapon "$swapfile"; then
        echo "added $((size_kib / 1024)) MiB of swap at $swapfile"
    else
        echo "::warning::could not add swap at $swapfile"
        sudo rm -f "$swapfile" || true
    fi
fi

free -h
df -h / /mnt 2>/dev/null || df -h /
