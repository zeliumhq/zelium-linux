#!/bin/bash
# Adds a swapfile on a GitHub-hosted runner right before the compile, so that the ThinLTO link of
# chrome slows down instead of being killed when memory runs out: a public repository's standard
# runner has 16 GB of memory and 3-4 GB of swap, a private repository's 7 GB.
#
# Runners with less than 32 GB of memory get their swap topped up to ZELIUM_SWAP_GB in all
# (default 16); one with three quarters of that already is left alone. The file goes on the
# runner's temporary disk (/mnt) when that is a disk of its own. On the build's disk it only takes
# what leaves ZELIUM_SWAP_RESERVE_GB (default 40) free there, for the objects still to come (the
# build-cache tarball that the job packs at its end takes the place of the tree it is packed
# from, see export-cache.sh); with less than 2 GB to spare it adds none. Running it twice adds
# nothing the second time. It warns instead of failing the job.
set -uo pipefail

gib_kib=$((1024 * 1024))
target_kib=$((${ZELIUM_SWAP_GB:-16} * gib_kib))
reserve_kib=$((${ZELIUM_SWAP_RESERVE_GB:-40} * gib_kib))
# On a disk the build doesn't use, only keep the runner itself working.
other_reserve_kib=$((4 * gib_kib))
min_kib=$((2 * gib_kib))

build_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." >/dev/null 2>&1 && pwd)"

mount_of() {
    df --output=target "$1" | tail -n 1
}

avail_kib() {
    df --output=avail -k "$1" | tail -n 1 | tr -d ' '
}

gib() {
    awk -v kib="$1" 'BEGIN { printf "%.1f", kib / 1048576 }'
}

finish() {
    swapon --show || true
    free -h
    exit 0
}

mem_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
swap_kib=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
echo "memory $(gib "$mem_kib") GiB, swap $(gib "$swap_kib") GiB"

if [ "$mem_kib" -ge $((32 * gib_kib)) ]; then
    echo "enough memory, no swap added"
    finish
fi

for file in /mnt/swapfile.zelium /swapfile.zelium; do
    if swapon --show=NAME --noheadings | grep -qxF "$file"; then
        echo "$file is already in use"
        finish
    fi
done

if [ "$swap_kib" -ge $((target_kib * 3 / 4)) ]; then
    echo "enough swap already"
    finish
fi

swapfile=/swapfile.zelium
dir=/
if [ -d /mnt ] && [ "$(mount_of /mnt)" != "$(mount_of /)" ]; then
    swapfile=/mnt/swapfile.zelium
    dir=/mnt
fi

reserve=$other_reserve_kib
if [ "$(mount_of "$dir")" = "$(mount_of "$build_dir")" ]; then
    reserve=$reserve_kib
fi

free_kib=$(avail_kib "$dir")
want_kib=$((target_kib - swap_kib))
size_kib=$((free_kib - reserve))
if [ "$size_kib" -gt "$want_kib" ]; then
    size_kib=$want_kib
fi
size_mib=$((size_kib / 1024))

echo "$(gib "$free_kib") GiB free on $(mount_of "$dir"), keeping $(gib "$reserve") GiB of it"
if [ "$size_kib" -lt "$min_kib" ]; then
    echo "::warning::no swap added: $(mount_of "$dir") has $(gib "$free_kib") GiB free and the build needs $(gib "$reserve") GiB of it"
    finish
fi

# Whatever is still there from an earlier attempt isn't in use (checked above).
sudo rm -f "$swapfile"

make_swap() {
    sudo chmod 600 "$swapfile" && sudo mkswap "$swapfile" >/dev/null && sudo swapon "$swapfile"
}

# fallocate is instant; a file system whose allocated blocks swapon refuses gets zeros written.
if { sudo fallocate -l "${size_mib}MiB" "$swapfile" && make_swap; } \
    || { sudo rm -f "$swapfile" \
         && sudo dd if=/dev/zero of="$swapfile" bs=1M count="$size_mib" status=none \
         && make_swap; }; then
    echo "added $(gib $((size_mib * 1024))) GiB of swap at $swapfile"
else
    echo "::warning::could not add swap at $swapfile"
    sudo swapoff "$swapfile" 2>/dev/null
    sudo rm -f "$swapfile"
fi

finish
