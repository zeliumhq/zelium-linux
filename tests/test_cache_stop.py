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
