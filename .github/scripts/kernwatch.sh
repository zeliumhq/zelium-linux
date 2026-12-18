#!/bin/bash
# Follows the kernel's log in this step's log, from now on and only its warnings and worse, until
# it is killed. Beside memwatch.sh: when a runner dies in the middle of a build ("The hosted runner
# lost communication with the server") with memory to spare, what the kernel said in its last
# seconds (a lockup, a stuck disk, the OOM killer, a crash) still reaches the log up to that moment.
# Also says once whether systemd-oomd, which kills whole services under memory pressure, runs.
set -u

echo "kernwatch: kernel $(uname -r), systemd-oomd $(systemctl is-active systemd-oomd 2>/dev/null || true)"
# Ubuntu lets only root read the kernel's log; the runner may change that on its own machine, and
# then this script runs as the runner's user, which the build step can kill.
if ! sudo -n sysctl -q -w kernel.dmesg_restrict=0 >/dev/null 2>&1; then
    echo "kernwatch: cannot open the kernel's log to the runner's user"
    exit 0
fi
exec dmesg --follow-new --time-format=iso --level=emerg,alert,crit,err,warn
