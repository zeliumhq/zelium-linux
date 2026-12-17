#!/bin/bash
# Prints the runner's memory at once and then every INTERVAL seconds (default 60) until it is
# killed, one line each: memory available (and free), dirty pages (and those being written), swap
# in use (and how much of it zswap holds compressed in memory), swapped in and out since the line
# before, major page faults a second, the share of that time in which every task
# waited for memory and for the disk (the kernel's pressure stall information, "full"), processes
# the kernel killed for memory since then (in the whole system or a container that hit its limit),
# and the four programs that use the most memory (with the number of their processes). The build
# step runs it beside the compile, so that a job the runner gave up on ("The hosted runner lost
# communication with the server") still shows in its log how memory went until then.
set -u

interval="${1:-60}"
if ! [[ "$interval" =~ ^[1-9][0-9]*$ ]]; then
    echo "usage: memwatch.sh [INTERVAL_SECONDS]" >&2
    exit 2
fi

# Pages swapped in and out, processes killed for memory, and major page faults (pages read back
# from the disk), since boot.
counters() {
    awk '$1 == "pswpin" { i = $2 } $1 == "pswpout" { o = $2 } $1 == "oom_kill" { k = $2 }
        $1 == "pgmajfault" { f = $2 }
        END { print i + 0, o + 0, k + 0, f + 0 }' /proc/vmstat 2>/dev/null || echo 0 0 0 0
}

# Microseconds in which every task waited for RESOURCE (memory or io), since boot; 0 without PSI.
stalled() {
    sed -n 's/^full .*total=\([0-9]*\).*/\1/p' "/proc/pressure/$1" 2>/dev/null | grep . || echo 0
}

page_kib=$(($(getconf PAGESIZE) / 1024))

# One line about the time since the counters' last values.
report() {
    local now_in now_out now_kills now_faults now_stall now_io elapsed biggest
    read -r now_in now_out now_kills now_faults < <(counters)
    now_stall=$(stalled memory)
    now_io=$(stalled io)
    elapsed=$((SECONDS - last_time))
    [ "$elapsed" -gt 0 ] || elapsed=1
    biggest="$({ ps -eo rss=,comm= \
        | awk '{ rss[$2] += $1; n[$2]++ } END { for (c in rss) print rss[c], c, n[c] }' \
        | sort -rn | head -n 4 \
        | awk '{ printf "%s%s%s %.1f GiB", (NR > 1 ? ", " : ""), $2, ($3 > 1 ? " x" $3 : ""),
                 $1 / 1048576 }'; } 2>/dev/null)"
    awk -v in_kib=$(((now_in - last_in) * page_kib)) -v out_kib=$(((now_out - last_out) * page_kib)) \
        -v stall_us=$((now_stall - last_stall)) -v io_us=$((now_io - last_io)) \
        -v kills=$((now_kills - last_kills)) -v faults=$((now_faults - last_faults)) \
        -v elapsed="$elapsed" -v biggest="$biggest" '
        $1 == "MemFree:" { free = $2 }
        $1 == "MemAvailable:" { avail = $2 }
        $1 == "Dirty:" { dirty = $2 }
        $1 == "Writeback:" { writeback = $2 }
        $1 == "SwapTotal:" { swap_total = $2 }
        $1 == "SwapFree:" { swap_free = $2 }
        $1 == "Zswap:" { zswap = $2 }
        $1 == "Zswapped:" { zswapped = $2 }
        END {
            printf "memwatch: %.1f GiB available (%.1f GiB free), %.1f GiB dirty (%.1f GiB being written), %.1f GiB swap in use (%.1f GiB of it in zswap as %.1f GiB), swapped in %d MiB and out %d MiB, %d major faults/s, all tasks waiting for memory %d%% and for the disk %d%% of the time, %d killed for memory; biggest: %s\n",
                avail / 1048576, free / 1048576, dirty / 1048576, writeback / 1048576,
                (swap_total - swap_free) / 1048576, zswapped / 1048576,
                zswap / 1048576, in_kib / 1024, out_kib / 1024, faults / elapsed,
                stall_us / (elapsed * 10000), io_us / (elapsed * 10000), kills, biggest
        }' /proc/meminfo
    last_in=$now_in
    last_out=$now_out
    last_kills=$now_kills
    last_faults=$now_faults
    last_stall=$now_stall
    last_io=$now_io
    last_time=$SECONDS
}

read -r last_in last_out last_kills last_faults < <(counters)
last_stall=$(stalled memory)
last_io=$(stalled io)
last_time=$SECONDS
report
# sleep without this step's output: killed with this script, it mustn't hold the log open.
while sleep "$interval" >/dev/null 2>&1; do
    report
done
