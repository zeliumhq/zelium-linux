#!/bin/bash
# Prints the runner's memory at once and then every INTERVAL seconds (default 60) until it is
# killed, one line each: memory available, swap in use, swapped in and out since the line before,
# the share of that time in which every task waited for memory (the kernel's pressure stall
# information, "full"), processes the kernel killed for memory since then (in the whole system or
# a container that hit its limit), and the three biggest processes. The build step runs it beside the compile, so that a job the runner
# gave up on ("The hosted runner lost communication with the server") still shows in its log how
# memory went until then.
set -u

interval="${1:-60}"
if ! [[ "$interval" =~ ^[1-9][0-9]*$ ]]; then
    echo "usage: memwatch.sh [INTERVAL_SECONDS]" >&2
    exit 2
fi

# Pages swapped in and out, and processes killed for memory, since boot.
counters() {
    awk '$1 == "pswpin" { i = $2 } $1 == "pswpout" { o = $2 } $1 == "oom_kill" { k = $2 }
        END { print i + 0, o + 0, k + 0 }' /proc/vmstat 2>/dev/null || echo 0 0 0
}

# Microseconds in which every task waited for memory, since boot; 0 without PSI.
stalled() {
    sed -n 's/^full .*total=\([0-9]*\).*/\1/p' /proc/pressure/memory 2>/dev/null | grep . || echo 0
}

page_kib=$(($(getconf PAGESIZE) / 1024))

# One line about the time since the counters' last values.
report() {
    local now_in now_out now_kills now_stall elapsed biggest
    read -r now_in now_out now_kills < <(counters)
    now_stall=$(stalled)
    elapsed=$((SECONDS - last_time))
    [ "$elapsed" -gt 0 ] || elapsed=1
    biggest="$({ ps -eo rss=,comm= --sort=-rss | head -n 3 \
        | awk '{ printf "%s%s %.1f GiB", (NR > 1 ? ", " : ""), $2, $1 / 1048576 }'; } 2>/dev/null)"
    awk -v in_kib=$(((now_in - last_in) * page_kib)) -v out_kib=$(((now_out - last_out) * page_kib)) \
        -v stall_us=$((now_stall - last_stall)) -v kills=$((now_kills - last_kills)) \
        -v elapsed="$elapsed" -v biggest="$biggest" '
        $1 == "MemAvailable:" { avail = $2 }
        $1 == "SwapTotal:" { swap_total = $2 }
        $1 == "SwapFree:" { swap_free = $2 }
        END {
            printf "memwatch: %.1f GiB available, %.1f GiB swap in use, swapped in %d MiB and out %d MiB, all tasks waiting for memory %d%% of the time, %d killed for memory; biggest: %s\n",
                avail / 1048576, (swap_total - swap_free) / 1048576, in_kib / 1024, out_kib / 1024,
                stall_us / (elapsed * 10000), kills, biggest
        }' /proc/meminfo
    last_in=$now_in
    last_out=$now_out
    last_kills=$now_kills
    last_stall=$now_stall
    last_time=$SECONDS
}

read -r last_in last_out last_kills < <(counters)
last_stall=$(stalled)
last_time=$SECONDS
report
# sleep without this step's output: killed with this script, it mustn't hold the log open.
while sleep "$interval" >/dev/null 2>&1; do
    report
done
