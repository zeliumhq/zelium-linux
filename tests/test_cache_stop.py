"""Exercise the cache integrity gate without a network or a running proxy."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / '.github/scripts/reapi-cache.sh'


class CacheStopTest(unittest.TestCase):
    def stop(self, report='', log=''):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp) / 'zelium-reapi'
            (state / 'bin').mkdir(parents=True)
            proxy = state / 'bin/reapi-trust-proxy'
            proxy.write_text('#!/bin/sh\nprintf "%s\\n" "$REPORT"\n')
            proxy.chmod(0o700)
            for name, value in (('control.json', '{}'), ('mode', 'write'), ('publish', 'true'),
                                ('ac.new.zst', 'test'), ('serve.log', log)):
                (state / name).write_text(value)
            output = Path(temp) / 'output'
            result = subprocess.run(
                ['bash', str(SCRIPT), 'stop'], capture_output=True, text=True,
                env=dict(os.environ, RUNNER_TEMP=temp, REPORT=report, GITHUB_OUTPUT=str(output),
                         GITHUB_STEP_SUMMARY=os.devnull, STATS_OUT='', BUILD_OK='true'))
            return result.returncode, output.read_text()

    def test_requires_zero_mismatches(self):
        for value in ('0', '1', 'null', '"0"', '-1', '0.5'):
            with self.subTest(value=value):
                code, output = self.stop('stats: {"ac_writes":1,"cas_mismatch_count":' + value + '}')
                self.assertEqual(code == 0, value == '0')
                self.assertEqual('publish=true' in output, value == '0')

    def test_logs_and_missing_report(self):
        clean = '{"ac_writes":1,"cas_mismatch_count":0}'
        self.assertNotEqual(self.stop()[0], 0)
        self.assertNotEqual(self.stop('stats: {}')[0], 0)
        self.assertNotEqual(self.stop('stats: ' + clean, 'SECURITY: rejected blob')[0], 0)
        code, output = self.stop(log='final stats: ' + clean)
        self.assertEqual(code, 0)
        self.assertIn('publish=false', output)


# A stand-in for reapi-trust-proxy across two starts: the first logs FIRST_LOG (by default a clean
# final report) and exits before it serves; the second serves until stop, which loses its reply,
# and then logs FINAL as its final report, if set.
RESTART_PROXY = r'''#!/bin/bash
state="$(dirname "$0")/.."
case "$1" in
    serve)
        shift
        while [ $# -gt 0 ]; do
            [ "$1" != -control-file ] || control="$2"
            shift
        done
        if [ ! -e "$state/first-start" ]; then
            touch "$state/first-start"
            printf '%s\n' "$FIRST_LOG"
            exit 1
        fi
        sleep 60 &
        sleeper=$!
        trap 'kill "$sleeper"; [ -z "$FINAL" ] || echo "final stats: $FINAL"; exit 0' TERM
        echo '{"reapi":"127.0.0.1:1"}' > "$control"
        wait "$sleeper"
        ;;
    stop)
        kill "$(cat "$state/serve.pid")"
        exit 1
        ;;
esac
'''

# Runs __serve as reapi-cache.sh defines it twice (the first start has to fail), then the script's
# stop, from one shell that stays the proxy's parent.
RESTART_DRIVER = r'''
set -euo pipefail
script="$1" state="$2" proxy="$2/bin/reapi-trust-proxy"
eval "$(sed -n '/^__serve() {$/,/^}$/p' "$script")"
if __serve -control-file "$state/control.json"; then
    exit 3
fi
__serve -control-file "$state/control.json"
printf write > "$state/mode"
printf true > "$state/publish"
printf test > "$state/ac.new.zst"
rc=0
bash "$script" stop || rc=$?
kill "$(cat "$state/serve.pid")" 2>/dev/null || true
exit "$rc"
'''


class CacheRestartTest(unittest.TestCase):
    CLEAN = '{"ac_writes":1,"cas_mismatch_count":0}'

    def restart(self, final='', first_log='final stats: ' + CLEAN):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp) / 'zelium-reapi'
            (state / 'bin').mkdir(parents=True)
            proxy = state / 'bin/reapi-trust-proxy'
            proxy.write_text(RESTART_PROXY)
            proxy.chmod(0o700)
            output = Path(temp) / 'output'
            output.touch()
            result = subprocess.run(
                ['bash', '-c', RESTART_DRIVER, 'driver', str(SCRIPT), str(state)],
                capture_output=True, text=True, timeout=120,
                env=dict(os.environ, RUNNER_TEMP=temp, GITHUB_OUTPUT=str(output),
                         GITHUB_STEP_SUMMARY=os.devnull, STATS_OUT='', BUILD_OK='true',
                         FINAL=final, FIRST_LOG=first_log))
            self.assertNotEqual(result.returncode, 3, 'the first start did not fail')
            logs = {p.name: p.read_text() for p in state.glob('serve*.log')}
            return result.returncode, output.read_text(), logs

    def test_each_start_has_its_own_log(self):
        code, output, logs = self.restart(final=self.CLEAN)
        self.assertEqual(sorted(logs), ['serve.1.log', 'serve.log'])
        self.assertIn('final stats: ' + self.CLEAN, logs['serve.1.log'])
        self.assertEqual(logs['serve.log'].strip(), 'final stats: ' + self.CLEAN)
        self.assertEqual(code, 0)
        self.assertIn('publish=false', output)

    def test_ignores_an_earlier_starts_report(self):
        code, output, logs = self.restart()
        self.assertNotEqual(code, 0)
        self.assertIn('publish=false', output)
        self.assertIn('final stats: ' + self.CLEAN, logs['serve.1.log'])
        self.assertNotIn('final stats', logs['serve.log'])

    def test_counts_an_earlier_starts_rejections(self):
        code, output, _ = self.restart(final=self.CLEAN, first_log='SECURITY: rejected blob')
        self.assertNotEqual(code, 0)
        self.assertIn('publish=false', output)
