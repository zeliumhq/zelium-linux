"""The glue between this repository and zelium's CI package (ci/zelium_ci of the pinned zelium):
the composite actions that build-parts.yml (chain.py's output) calls, scripts/zelium-ci.sh, the
loader action, and the release gate in .github/scripts/release.sh."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
ACTIONS = ROOT / '.github/actions'
WORKFLOWS = ROOT / '.github/workflows'

# What chain.py's Linux chain passes to and reads from the composite actions (its docstring).
CONTRACT = {
    'build': ({'step', 'part', 'final', 'tree-sha256', 'thinlto-check', 'manifest-artifact',
               'cache', 'cache-slot', 'cache-endpoint', 'cache-ca-cert', 'cache-client-cert',
               'cache-client-key', 'pgo'},
              {'status', 'tree-sha256', 'manifest-sha256', 'thinlto-sha256', 'thinlto-base',
               'thinlto-verdict'}),
    'thinlto-check': ({'tree-sha256'}, {'verdict'}),
    'package': ({'tree-sha256', 'gpg-private-key', 'gpg-passphrase'}, {'version', 'checksums'}),
}


def ci_package():
    """zelium's ci/ directory (ZELIUM_CI, else the submodule's), or None"""
    for candidate in (os.environ.get('ZELIUM_CI'), ROOT / 'zelium/ci'):
        if candidate and (Path(candidate) / 'zelium_ci/__main__.py').is_file():
            return str(candidate)
    return None


def section_keys(text, section):
    """The keys of a top-level mapping of an action.yml (inputs or outputs), without YAML"""
    match = re.search(rf'^{section}:\n((?:(?:  .*)?\n)*)', text, re.M)
    return set(re.findall(r'^  ([a-z0-9-]+):', match[1], re.M)) if match else set()


class CompositeContractTest(unittest.TestCase):
    def test_actions_take_and_give_what_the_chain_uses(self):
        for name, (inputs, outputs) in CONTRACT.items():
            with self.subTest(action=name):
                text = (ACTIONS / name / 'action.yml').read_text()
                self.assertLessEqual(inputs, section_keys(text, 'inputs'))
                self.assertLessEqual(outputs, section_keys(text, 'outputs'))

    def test_trees_are_checked_before_they_are_unpacked(self):
        for name in ('build', 'thinlto-check', 'package'):
            with self.subTest(action=name):
                text = (ACTIONS / name / 'action.yml').read_text()
                verify = text.index('artifact verify-set')
                self.assertLess(verify, text.index('import-cache.sh'))
        for name in ('build', 'thinlto-check'):
            with self.subTest(action=name):
                text = (ACTIONS / name / 'action.yml').read_text()
                self.assertLess(text.index('--expected-sha256 "$want"'),
                                text.index('docker load'))

    def test_build_code_runs_under_cache_run(self):
        for path in (ACTIONS / 'build/action.yml', ACTIONS / 'thinlto-check/action.yml',
                     WORKFLOWS / 'warm-helium-shard.yml', WORKFLOWS / 'warm-helium-cache.yml'):
            with self.subTest(path=path.name):
                text = path.read_text()
                for line in text.splitlines():
                    if 'scripts/docker-build.sh' in line and not line.lstrip().startswith('#'):
                        self.assertIn('-- bash ./scripts/docker-build.sh', line)
                self.assertIn('cache run', text)

    def test_docker_build_hands_the_build_no_runner_files(self):
        text = (ROOT / 'scripts/docker-build.sh').read_text()
        code = [line for line in text.splitlines() if not line.lstrip().startswith('#')]
        for name in ('GITHUB_OUTPUT', 'GITHUB_ENV', 'GITHUB_PATH', 'GH_TOKEN', 'ZELIUM_CACHE_'):
            self.assertFalse([line for line in code if name in line], name)
        self.assertIn('ZELIUM_CHILD_OUTPUT', text)

    def test_actions_are_pinned_to_commits(self):
        paths = list(WORKFLOWS.glob('*.yml')) + list(ACTIONS.glob('*/action.yml'))
        for path in paths:
            for ref in re.findall(r'uses: *([^\s#]+)', path.read_text()):
                with self.subTest(path=path.name, ref=ref):
                    if ref.startswith('./'):
                        continue
                    self.assertRegex(ref, r'^[\w.-]+/[\w./-]+@[0-9a-f]{40}$')

    def test_no_duplicated_ci_code_is_left(self):
        for path in ('.github/scripts/reapi-cache.sh', '.github/scripts/thinlto_cache.py',
                     '.github/scripts/smoke.py', '.github/scripts/release-anchor.sh',
                     'scripts/retry.sh', 'scripts/merge_gn_args.py', 'scripts/warm_patches.py',
                     'scripts/warm_targets.py', '.github/workflows/thinlto-check.yml',
                     '.github/actions/reapi-cache-start'):
            with self.subTest(path=path):
                self.assertFalse((ROOT / path).exists())


class LoaderTest(unittest.TestCase):
    def test_loader_takes_the_pinned_commit(self):
        text = (ACTIONS / 'zelium-ci/action.yml').read_text()
        self.assertIn('rev-parse HEAD:zelium', text)
        self.assertIn('sparse-checkout set --no-cone /ci/ /tools/reapi-trust-proxy/', text)
        self.assertIn('${RUNNER_TEMP}/zelium-ci', text)
        self.assertNotIn('uses:', text)

    def test_wrapper_needs_the_package(self):
        with tempfile.TemporaryDirectory() as empty:
            outcome = subprocess.run(['bash', str(ROOT / 'scripts/zelium-ci.sh'), '--help'],
                                     env=dict(os.environ, ZELIUM_CI=empty),
                                     capture_output=True, text=True)
            self.assertEqual(outcome.returncode, 2, outcome.stderr)

    def test_wrapper_runs_the_package(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        outcome = subprocess.run(['bash', str(ROOT / 'scripts/zelium-ci.sh'), 'retry', '--',
                                  'true'], env=dict(os.environ, ZELIUM_CI=ci),
                                 capture_output=True, text=True)
        self.assertEqual(outcome.returncode, 0, outcome.stderr)


INFO = {
    'ZELIUM_VERSION': '0.23.0.1-z2', 'ZELIUM_PACKAGE_VERSION': '0.23.0.1.2',
    'ZELIUM_REVISION': '2', 'ZELIUM_PINNED': 'true', 'HELIUM_VERSION': '0.23.0.1',
    'CHROMIUM_VERSION': '159.0.8154.58', 'ZELIUM_COMMIT': 'a' * 40,
    'HELIUM_LINUX_COMMIT': 'b' * 40, 'HELIUM_CHROMIUM_COMMIT': 'c' * 40,
    'ZELIUM_LINUX_COMMIT': 'd' * 40,
}

STUB = '''\
import json, os, sys
with open(os.environ['STUB_LOG'], 'a') as log:
    log.write(json.dumps(sys.argv[1:]) + '\\n')
if sys.argv[1:3] == ['release', 'tag']:
    print(sys.argv[sys.argv.index('--version') + 1])
'''


class ReleaseGateTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.info = self.tmp / 'info'
        self.files = self.tmp / 'files'
        self.info.mkdir()
        self.files.mkdir()
        self.sums = []
        tag = INFO['ZELIUM_VERSION']
        for arch, deb in (('x86_64', 'amd64'), ('arm64', 'arm64')):
            info = dict(INFO, TARGET_CPU='x64' if arch == 'x86_64' else 'arm64')
            (self.info / f'zelium-{tag}-{arch}.env').write_text(
                ''.join(f'{key}={value}\n' for key, value in info.items()))
            stem = f'zelium-{tag}-{arch}'
            for name in (f'{stem}.AppImage', f'{stem}.AppImage.zsync', f'{stem}_linux.tar.xz',
                         f'zelium-bin_0.23.0.1.2_{deb}.deb'):
                (self.files / name).write_bytes(name.encode())
                self.sums.append(f'{hashlib.sha256(name.encode()).hexdigest()}  {name}')
        self.producer = self.tmp / 'producer.txt'
        self.producer.write_text('\n'.join(self.sums) + '\n')
        self.env = dict(os.environ, ARCHES='x86_64 arm64', PRODUCER_SUMS=str(self.producer),
                        SIGNER_WORKFLOW='build-parts.yml', GITHUB_RUN_ID='42',
                        GITHUB_REPOSITORY='zeliumhq/zelium-linux', GITHUB_REF='refs/heads/main',
                        GITHUB_SHA='e' * 40, RUNNER_TEMP=str(self.tmp), PUBLISH='false')
        for name in ('GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY'):
            self.env.pop(name, None)

    def release(self, **env):
        return subprocess.run(['bash', str(ROOT / '.github/scripts/release.sh'), str(self.info),
                               str(self.files)], env=dict(self.env, **env), cwd=ROOT,
                              capture_output=True, text=True)

    def stub(self):
        package = self.tmp / 'stub'
        (package / 'zelium_ci').mkdir(parents=True)
        (package / 'zelium_ci/__main__.py').write_text(STUB)
        log = self.tmp / 'calls.jsonl'
        self.env.update(ZELIUM_CI=str(package), STUB_LOG=str(log))
        return log

    def calls(self, log):
        return [json.loads(line) for line in log.read_text().splitlines()]

    def test_check_runs_the_gate_and_publishes_nothing(self):
        log = self.stub()
        outcome = self.release()
        self.assertEqual(outcome.returncode, 0, outcome.stderr)
        calls = self.calls(log)
        self.assertEqual([call[:2] for call in calls],
                         [['release', 'tag'], ['release', 'verify-packages']])
        gate = calls[1]
        for flag, value in (('--platform', 'linux'), ('--tag', INFO['ZELIUM_VERSION']),
                            ('--producer-sums', str(self.producer)),
                            ('--signer-workflow', 'build-parts.yml'), ('--run-id', '42'),
                            ('--dir', str(self.files))):
            self.assertEqual(gate[gate.index(flag) + 1], value)
        self.assertEqual([gate[i + 1] for i, arg in enumerate(gate) if arg == '--arch'],
                         ['x86_64', 'arm64'])
        self.assertNotIn('--signed', gate)

    def test_release_signs_and_publishes_after_the_gate(self):
        log = self.stub()
        outcome = self.release(PUBLISH='true', SIGNED='true', PRERELEASE='false')
        self.assertEqual(outcome.returncode, 0, outcome.stderr)
        calls = self.calls(log)
        self.assertEqual([call[:2] for call in calls],
                         [['release', 'tag'], ['release', 'verify-packages'],
                          ['release', 'notes'], ['release', 'publish']])
        self.assertIn('--signed', calls[1])
        publish = calls[3]
        self.assertIn(str(self.tmp / 'SHA256SUMS'), publish)
        self.assertEqual(publish[publish.index('--anchor-run-id') + 1], '42')
        self.assertEqual(publish[publish.index('--prerelease') + 1], 'false')
        self.assertEqual(sorted(Path(p).name for p in publish[2:publish.index('--tag')]),
                         sorted([*(f.name for f in self.files.iterdir()), 'SHA256SUMS']))

    def test_repackaged_packages_need_their_build_run(self):
        self.stub()
        outcome = self.release(SIGNER_WORKFLOW='repackage.yml')
        self.assertNotEqual(outcome.returncode, 0)
        self.assertIn('BUILD_RUN_ID', outcome.stdout)

    def test_every_architecture_needs_its_info(self):
        self.stub()
        outcome = self.release(ARCHES='x86_64')
        self.assertNotEqual(outcome.returncode, 0)

    def test_gate_refuses_a_swapped_package(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        self.env['ZELIUM_CI'] = ci
        name = f'zelium-{INFO["ZELIUM_VERSION"]}-x86_64.AppImage'
        (self.files / name).write_bytes(b'something else')
        outcome = self.release()
        self.assertEqual(outcome.returncode, 1, outcome.stderr)
        self.assertIn('is not the file its producer job reported', outcome.stdout + outcome.stderr)

    def test_gate_wants_the_signatures_of_a_signed_release(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        self.env['ZELIUM_CI'] = ci
        outcome = self.release(SIGNED='true')
        self.assertEqual(outcome.returncode, 1, outcome.stderr)
        self.assertIn('_linux.tar.xz.asc', outcome.stdout + outcome.stderr)


class WorkflowTest(unittest.TestCase):
    def test_release_gets_each_architectures_checksums(self):
        text = (WORKFLOWS / 'build.yml').read_text()
        for job in ('release_check', 'release'):
            body = text.split(f'\n  {job}:\n', 1)[1].split('\n  # ', 1)[0]
            with self.subTest(job=job):
                self.assertIn('needs.parts_x86_64.outputs.packages-sha256', body)
                self.assertIn('needs.parts_arm64.outputs.packages-sha256', body)
                self.assertIn('uses: ./.github/actions/release', body)
        self.assertNotIn('matrix.arch', text.split('\n  smoke:\n', 1)[0])

    def test_chain_is_up_to_date(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        outcome = subprocess.run(
            ['python3', f'{ci}/zelium_ci', 'chain', '--platform', 'linux',
             '--output', '.github/workflows/build-parts.yml',
             '--pins', '.github/workflows/*.yml', '--pins', '.github/actions/*/action.yml',
             '--check'], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(outcome.returncode, 0, outcome.stdout + outcome.stderr)


if __name__ == '__main__':
    unittest.main()
