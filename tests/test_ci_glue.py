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

# The composite actions that chain.py's Linux chain calls with an id (build-parts.yml).
CHAIN_ACTIONS = {'build', 'thinlto-check', 'package'}


def chain_contract(text):
    """{action: (with keys, outputs read)} of the local actions that build-parts.yml calls with an
    id, read per job: a job reads steps.<id>.outputs.<name> of its own steps only."""
    contract = {}
    jobs = re.split(r'^  [a-z0-9_]+:\n', text.split('\njobs:\n', 1)[1], flags=re.M)
    for job in jobs:
        lines = job.splitlines()
        for i, line in enumerate(lines):
            match = re.match(r'^( *)- uses: \./\.github/actions/([a-z0-9-]+)$', line)
            if not match:
                continue
            indent, name = len(match[1]) + 2, match[2]
            step = []
            for later in lines[i + 1:]:
                if later.strip() and len(later) - len(later.lstrip()) < indent:
                    break
                step.append(later)
            body = '\n'.join(step)
            step_id = re.search(rf'^ {{{indent}}}id: ([a-z0-9-]+)$', body, re.M)
            if not step_id:
                continue
            keys = set(re.findall(rf'^ {{{indent + 2}}}([a-z0-9-]+):', body.split(
                f'\n{" " * indent}with:\n', 1)[-1], re.M)) if 'with:' in body else set()
            reads = set(re.findall(rf'steps\.{step_id[1]}\.outputs\.([a-z0-9-]+)', job))
            inputs, outputs = contract.setdefault(name, (set(), set()))
            inputs |= keys
            outputs |= reads
    return contract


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


def action_steps(text):
    """[(name, body)] of a composite action's steps, in order, without YAML: body is the step's
    lines after its name"""
    steps = text.split('\nruns:\n', 1)[1]
    return [(match[1], match[2]) for match in re.finditer(
        r'^    - name: (.+)\n((?:(?!    - ).*\n)*)', steps, re.M)]


def step_if(body):
    """A step's if: condition, folded onto one line ('' without one)"""
    match = re.search(r'^      if: (?:>-\n((?:        .*\n)+)|(.*)\n)', body, re.M)
    if not match:
        return ''
    text = match[1] if match[1] is not None else match[2]
    text = ' '.join(text.split())
    return text[4:-3].strip() if text.startswith('${{') and text.endswith('}}') else text


class CompositeContractTest(unittest.TestCase):
    def test_actions_take_and_give_what_the_chain_uses(self):
        contract = chain_contract((WORKFLOWS / 'build-parts.yml').read_text())
        self.assertEqual(set(contract), CHAIN_ACTIONS)
        self.assertLessEqual({'in-part-check', 'cache-min-epoch', 'cache-warm-key',
                              'thinlto-base-in'}, contract['build'][0])
        self.assertIn('thinlto-base-out', contract['build'][1])
        for name, (inputs, outputs) in contract.items():
            with self.subTest(action=name):
                text = (ACTIONS / name / 'action.yml').read_text()
                self.assertLessEqual(inputs, section_keys(text, 'inputs'))
                self.assertLessEqual(outputs, section_keys(text, 'outputs'))

    def test_packaging_gets_no_signing_key(self):
        text = (ACTIONS / 'package/action.yml').read_text()
        self.assertFalse({name for name in section_keys(text, 'inputs') if 'gpg' in name})
        self.assertIn('env -u GPG_PRIVATE_KEY -u GPG_PASSPHRASE bash ./package/docker-package.sh',
                      text)
        self.assertNotIn('.asc', text)
        self.assertNotIn('GPG_PRIVATE_KEY', (WORKFLOWS / 'repackage.yml').read_text().split(
            '\n  gpg_sign:\n', 1)[0])

    def test_cache_run_verifies_with_a_token_epoch_and_revocations(self):
        # cache run verifies the cache's attestations with gh, which needs GH_TOKEN (it keeps the
        # token from the build), and turns down files of an older epoch and revoked ones.
        for path in (ACTIONS / 'build/action.yml', WORKFLOWS / 'warm-helium-shard.yml',
                     WORKFLOWS / 'cache-check.yml'):
            with self.subTest(path=path.name):
                steps = re.split(r'\n *- (?=name:|uses:|id:)', path.read_text())
                step = [s for s in steps if re.search(r'zelium_ci"? cache run ', s)
                        and '--mode off' not in s]
                self.assertEqual(len(step), 1)
                self.assertRegex(step[0], r'\n *GH_TOKEN: \$\{\{ github\.token \}\}\n')
                self.assertIn('--min-epoch "$', step[0])
                self.assertRegex(step[0], r'--revoked-file "?[$A-Za-z_{}/]*revoked\.txt')

    def test_first_part_prepares_the_tree_in_place(self):
        # Part 1 takes over no tree and no image: it prepares the tree, in the builder image that
        # build-parts.yml loaded into Docker before the action, as untrusted code without the
        # cache, before anything reads build/release.env or compiles.
        steps = action_steps((ACTIONS / 'build/action.yml').read_text())
        names = [name for name, _ in steps]
        conditions = dict((name, step_if(body)) for name, body in steps)
        bodies = dict(steps)
        for name in ('Download the build tree', 'Check the build tree',
                     'Download the builder image', 'Load the builder image',
                     'Import the build tree'):
            with self.subTest(step=name):
                self.assertEqual(conditions[name], "inputs.part != '1'")
        prepare = bodies['Prepare the build tree']
        self.assertEqual(conditions['Prepare the build tree'], "inputs.part == '1'")
        self.assertIn('cache run --platform linux --mode off', prepare)
        self.assertIn('--cwd "$GITHUB_WORKSPACE" -- bash ./scripts/docker-build.sh', prepare)
        for line in ('_ci_step: prepare', '_with_pgo: ${{ inputs.pgo }}',
                     '_use_existing_image: true',
                     '_runner_environment: ${{ runner.environment }}',
                     "_use_remoteexec: ${{ inputs.cache != 'off' }}"):
            self.assertIn(f'\n        {line}\n', prepare)
        self.assertNotIn('GH_TOKEN', prepare)
        self.assertNotIn('ZELIUM_CACHE_', prepare)
        self.assertIn('rm -rf build/download_cache', prepare)
        for later in ('Add swap', "Find the Helium version for the cache warm-up's manifests",
                      'Plan the ThinLTO cache', 'Build'):
            with self.subTest(after=later):
                self.assertLess(names.index('Prepare the build tree'), names.index(later))
                self.assertNotIn('inputs.part', conditions[later])
        # The compile, every part's.
        self.assertIn('\n        _ci_step: build\n', bodies['Build'])
        text = (ACTIONS / 'build/action.yml').read_text()
        self.assertNotIn('inputs.step', text)
        self.assertNotIn('step', section_keys(text, 'inputs'))
        self.assertIn('pgo', section_keys(text, 'inputs'))
        self.assertNotIn('/tmp/zelium-builder.tar', text)

    def test_later_parts_check_the_tree_and_the_image_they_were_handed(self):
        # Parts 2 and on never go by an empty tree-sha256: the check fails without one, and no
        # step is skipped for want of it.
        text = (ACTIONS / 'build/action.yml').read_text()
        self.assertNotRegex(text, r"inputs\.tree-sha256 *[!=]=")
        bodies = dict(action_steps(text))
        check = bodies['Check the build tree']
        self.assertRegex(check, r'if \[ -z "\$TREE_SHA256" \]; then\n.*::error::.*\n *exit 1\n')
        self.assertIn('artifact verify-set --dir "${RUNNER_TEMP}/zelium-tree-in"', check)
        self.assertIn('--expected-sha256 "$TREE_SHA256"', check)
        load = bodies['Load the builder image']
        self.assertIn('"${RUNNER_TEMP}/zelium-tree-in/docker-image.sha256"', load)
        self.assertIn('artifact verify --expected-sha256 "$want" "$image"', load)
        self.assertLess(load.index('artifact verify'), load.index('docker load'))
        # The digest goes on with the tree, so that the part after loads the same image.
        self.assertRegex(load, r'cp "\$\{RUNNER_TEMP\}/zelium-tree-in/docker-image\.sha256" \\\n'
                               r' *"\$\{RUNNER_TEMP\}/zelium-tree-out/docker-image\.sha256"')
        # build-parts.yml: part 1 gets '' (setup has no tree-sha256), every later part the one of
        # the part before.
        parts = (WORKFLOWS / 'build-parts.yml').read_text()
        self.assertNotIn('\n  prep:\n', parts)
        first = parts.split('\n  build_part_1:\n', 1)[1].split('\n  cache_part_1:\n', 1)[0]
        self.assertIn('needs: [setup]', first)
        self.assertIn("tree-sha256: ${{ join(needs.*.outputs.tree-sha256, '') }}", first)
        self.assertIn('pgo: ${{ inputs.pgo }}', first)
        self.assertNotIn('step:', first.replace('steps:', ''))

    def test_first_part_hands_the_image_on_only_when_a_later_job_loads_it(self):
        text = (ACTIONS / 'build/action.yml').read_text()
        steps = action_steps(text)
        names = [name for name, _ in steps]
        bodies = dict(steps)
        relink = ("inputs.thinlto-check == 'true' && steps.build.outputs.thinlto-base != '' && "
                  "steps.build.outputs.thinlto-base != 'cold' && "
                  "steps.in-part.outputs.keep-tree != 'true'")
        # The export's RELINK (thinlto_check will load the image) is the same condition.
        export = bodies['Export the build tree']
        found = re.search(r'RELINK: >-\n((?:          .*\n)+)', export)
        self.assertEqual(' '.join(found[1].split())[4:-3].strip(), relink)
        save = bodies['Save the builder image']
        self.assertEqual(step_if(save), f"inputs.part == '1' && "
                                        f"(steps.build.outputs.status == 'running' || ({relink}))")
        self.assertIn('id: image', save)
        self.assertIn('docker save -o "${RUNNER_TEMP}/zelium-image-out/zelium-builder.tar" '
                      'zelium-builder:trixie-slim', save)
        self.assertIn('mkdir -p "${RUNNER_TEMP}/zelium-tree-out" "${RUNNER_TEMP}/zelium-image-out"',
                      save)
        self.assertRegex(save, r'sha256sum zelium-builder\.tar\) \\\n *> "\$\{RUNNER_TEMP\}/'
                               r'zelium-tree-out/docker-image\.sha256"')
        upload = bodies['Upload the builder image']
        self.assertEqual(step_if(upload), "steps.image.outcome == 'success'")
        self.assertIn('uses: ./.github/actions/upload-artifact', upload)
        self.assertIn('name: docker-image-${{ env.ARCH }}', upload)
        self.assertIn('path: ${{ runner.temp }}/zelium-image-out/zelium-builder.tar', upload)
        self.assertIn('retention-days: 3', upload)
        # After the comparison's plan (keep-tree), before the tree is packed and hashed: the
        # tree's set names the image, and the image is off the disk while tar packs.
        for earlier, later in (('Build', 'Save the builder image'),
                               ('Plan the comparison of the link', 'Save the builder image'),
                               ('Save the builder image', 'Upload the builder image'),
                               ('Upload the builder image', 'Export the build tree'),
                               ('Export the build tree', 'Hash the build tree')):
            with self.subTest(earlier=earlier, later=later):
                self.assertLess(names.index(earlier), names.index(later))
        self.assertLess(export.index('"${RUNNER_TEMP}/zelium-image-out"'),
                        export.index('export-cache.sh'))
        self.assertLess(export.index('mkdir -p "${RUNNER_TEMP}/zelium-tree-out"'),
                        export.index('export-cache.sh'))
        # Nothing else in the action writes the image's digest or uploads an image.
        self.assertEqual(text.count('docker save'), 1)
        self.assertEqual(text.count('name: docker-image-'), 2)

    def test_packaging_skips_the_cleanup_only_with_room_to_spare(self):
        # A whole x86_64 tree (about 30 GiB) next to its archive (about 7 GiB) is the most the
        # package job holds; 72 GiB is the threshold of the other jobs that hold a whole tree.
        text = (ACTIONS / 'package/action.yml').read_text()
        cleanup = dict(action_steps(text))['Free up runner space']
        self.assertIn('ZELIUM_CLEANUP_SKIP_GIB: "72"', cleanup)
        self.assertIn('run: bash ./.github/scripts/cleanup.sh', cleanup)
        check = dict(action_steps((ACTIONS / 'thinlto-check/action.yml').read_text()))
        self.assertIn('ZELIUM_CLEANUP_SKIP_GIB: "72"', check['Free up runner space'])
        script = (ROOT / '.github/scripts/cleanup.sh').read_text()
        self.assertIn('skip_gib="${ZELIUM_CLEANUP_SKIP_GIB:-}"', script)

    def test_repackaging_reads_the_inputs_of_a_job_the_chain_has(self):
        # check-build-run.sh trusts the run's inputs as the runner logged them at the top of the
        # first build part's log, the job that prepares the tree.
        script = (ROOT / '.github/scripts/check-build-run.sh').read_text()
        match = re.search(r'"Build \$\{ARCH\} \(chained jobs\) / ([^"]+)"', script)
        self.assertIsNotNone(match)
        parts = (WORKFLOWS / 'build-parts.yml').read_text()
        first = parts.split('\n  build_part_1:\n', 1)[1].split('\n  cache_part_1:\n', 1)[0]
        self.assertRegex(first, rf'^    name: {re.escape(match[1])}\n')
        self.assertNotIn('Prepare the tree', script)
        caller = (WORKFLOWS / 'build.yml').read_text()
        for arch in ('x86_64', 'arm64'):
            self.assertIn(f'\n    name: Build {arch} (chained jobs)\n', caller)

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
            text = ''.join(f'{key}={value}\n' for key, value in info.items())
            (self.info / f'zelium-{tag}-{arch}.env').write_text(text)
            # The package job's checksums name its release info too.
            self.sums.append(f'{hashlib.sha256(text.encode()).hexdigest()}  zelium-{tag}-{arch}.env')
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

    def sign(self, arches=('x86_64', 'arm64')):
        """The gpg_sign jobs' artifacts and outputs: SIGNATURES_DIR and SIGNATURES_SHA256"""
        signatures = self.tmp / 'signatures'
        entries = []
        for arch in arches:
            name = f'zelium-{INFO["ZELIUM_VERSION"]}-{arch}_linux.tar.xz.asc'
            directory = signatures / f'zelium-signatures-{arch}'
            directory.mkdir(parents=True)
            (directory / name).write_bytes(f'signature of {arch}'.encode())
            manifest = f'{hashlib.sha256(f"signature of {arch}".encode()).hexdigest()}  {name}\n'
            entries.append(f'{arch}={hashlib.sha256(manifest.encode()).hexdigest()}')
        return {'SIGNATURES_DIR': str(signatures), 'SIGNATURES_SHA256': ' '.join(entries)}

    def test_check_runs_the_gate_and_publishes_nothing(self):
        log = self.stub()
        outcome = self.release()
        self.assertEqual(outcome.returncode, 0, outcome.stderr)
        calls = self.calls(log)
        self.assertEqual([call[:2] for call in calls],
                         [['artifact', 'verify-set'], ['release', 'tag'],
                          ['release', 'verify-packages']])
        info = calls[0]
        self.assertEqual(info[info.index('--dir') + 1], str(self.info))
        self.assertIn('--manifest', info)
        self.assertNotIn('--expected-sha256', info)
        gate = calls[2]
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
        signatures = self.sign()
        outcome = self.release(PUBLISH='true', SIGNED='true', PRERELEASE='false', **signatures)
        self.assertEqual(outcome.returncode, 0, outcome.stderr)
        calls = self.calls(log)
        self.assertEqual([call[:2] for call in calls],
                         [['artifact', 'verify-set'], ['release', 'tag'],
                          ['artifact', 'verify-set'], ['artifact', 'verify-set'],
                          ['release', 'verify-packages'], ['release', 'notes'],
                          ['release', 'publish']])
        for call, entry in zip(calls[2:4], signatures['SIGNATURES_SHA256'].split()):
            arch, digest = entry.split('=')
            self.assertEqual(call[call.index('--dir') + 1],
                             f'{signatures["SIGNATURES_DIR"]}/zelium-signatures-{arch}')
            self.assertEqual(call[call.index('--expected-sha256') + 1], digest)
        self.assertIn('--signed', calls[4])
        for arch in ('x86_64', 'arm64'):
            self.assertTrue((self.files / f'zelium-{INFO["ZELIUM_VERSION"]}-{arch}'
                                          '_linux.tar.xz.asc').is_file())
        publish = calls[6]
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

    def test_release_info_must_be_what_the_package_jobs_reported(self):
        self.stub()
        self.producer.write_text(''.join(f'{line}\n' for line in self.sums
                                         if not line.endswith('.env')))
        outcome = self.release()
        self.assertEqual(outcome.returncode, 1, outcome.stderr)
        self.assertIn('name no release info file', outcome.stdout)

    def test_gate_refuses_a_swapped_release_info(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        self.env['ZELIUM_CI'] = ci
        info = self.info / f'zelium-{INFO["ZELIUM_VERSION"]}-arm64.env'
        info.write_text(info.read_text().replace('ZELIUM_PINNED=true', 'ZELIUM_PINNED=false'))
        outcome = self.release()
        self.assertEqual(outcome.returncode, 1, outcome.stderr)
        self.assertIn('are not the ones the package jobs reported', outcome.stdout)

    def test_gate_wants_the_signatures_of_a_signed_release(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        self.env['ZELIUM_CI'] = ci
        outcome = self.release(SIGNED='true')
        self.assertEqual(outcome.returncode, 1, outcome.stderr)
        self.assertIn('no signatures-sha256 for x86_64', outcome.stdout)
        signatures = self.sign(arches=('x86_64',))
        outcome = self.release(SIGNED='true', **signatures)
        self.assertEqual(outcome.returncode, 1, outcome.stderr)
        self.assertIn('no signatures-sha256 for arm64', outcome.stdout)

    def test_gate_takes_only_the_reported_signatures(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        self.env['ZELIUM_CI'] = ci
        signatures = self.sign()
        extra = Path(signatures['SIGNATURES_DIR']) / 'zelium-signatures-arm64/extra.asc'
        extra.write_bytes(b'not signed by gpg_sign')
        outcome = self.release(SIGNED='true', **signatures)
        self.assertEqual(outcome.returncode, 1, outcome.stderr)
        self.assertIn('zelium-signatures-arm64 is not the set its signing job reported',
                      outcome.stdout)
        self.assertFalse(list(self.files.glob('*arm64*.asc')))


class WorkflowTest(unittest.TestCase):
    def test_release_gets_each_architectures_checksums(self):
        text = (WORKFLOWS / 'build.yml').read_text()
        for job in ('release_check', 'release'):
            body = text.split(f'\n  {job}:\n', 1)[1].split('\n  # ', 1)[0]
            with self.subTest(job=job):
                self.assertIn('needs.parts_x86_64.outputs.packages-sha256', body)
                self.assertIn('needs.parts_arm64.outputs.packages-sha256', body)
                self.assertIn('uses: ./.github/actions/release', body)
        self.assertNotIn('matrix.arch', text)

    def test_releases_are_signed_smoke_tested_and_in_the_release_environment(self):
        text = (WORKFLOWS / 'build.yml').read_text()
        self.assertNotIn('\n  smoke:\n', text)
        for arch in ('x86_64', 'arm64'):
            body = text.split(f'\n  parts_{arch}:\n', 1)[1].split('\n  # ', 1)[0]
            with self.subTest(job=f'parts_{arch}'):
                self.assertIn('\n      smoke: true\n', body)
        release = text.split('\n  release:\n', 1)[1].split('\n  # ', 1)[0]
        self.assertIn('\n    environment: release\n', release)
        self.assertIn('signed: "true"', release)
        for arch in ('x86_64', 'arm64'):
            self.assertIn(f'{arch}=${{{{ needs.parts_{arch}.outputs.signatures-sha256 }}}}',
                          release)
        check = text.split('\n  release_check:\n', 1)[1].split('\n  # ', 1)[0]
        self.assertNotIn('environment:', check)
        self.assertIn('signed: "false"', check)

    def test_repackaged_releases_are_signed_on_main_only(self):
        text = (WORKFLOWS / 'repackage.yml').read_text()
        jobs = {name: text.split(f'\n  {name}:\n', 1)[1].split('\n  # ', 1)[0]
                for name in ('gpg_sign', 'anchor', 'release')}
        for name, body in jobs.items():
            with self.subTest(job=name):
                self.assertIn("github.ref == 'refs/heads/main'", body)
        for name in ('gpg_sign', 'release'):
            self.assertIn('\n    environment: release\n', jobs[name])
        self.assertIn('signed: "true"', jobs['release'])
        self.assertIn('needs.gpg_sign.outputs.signatures-sha256', jobs['release'])

    def test_builder_image_is_pinned_and_verified(self):
        # Every buildx builder runs a buildkit pinned to its digest.
        paths = list(WORKFLOWS.glob('*.yml')) + list(ACTIONS.glob('*/action.yml'))
        for path in paths:
            text = path.read_text()
            for match in re.finditer(r'uses: docker/setup-buildx-action@.*\n((?: {6,}.*\n)*)',
                                     text):
                with self.subTest(path=path.name):
                    self.assertRegex(match[1], r'driver-opts: image=moby/buildkit:v[0-9.]+'
                                               r'@sha256:[0-9a-f]{64}\n')
        # A published image is used only for the Dockerfile it was built from, once builder-image.yml
        # on main is found to have attested it.
        lines = [line.split('#', 1)[0].strip()
                 for line in (ROOT / 'docker/builder-image.digest').read_text().splitlines()]
        lines = [line for line in lines if line]
        self.assertLessEqual(len(lines), 1)
        for line in lines:
            self.assertRegex(line, r'^sha256:[0-9a-f]{64} +[0-9a-f]{64}$')
        text = (ACTIONS / 'builder-image/action.yml').read_text()
        verify = text.index('gh attestation verify')
        self.assertLess(verify, text.index('docker pull'))
        for flag in ('--cert-identity https://github.com/zeliumhq/zelium-linux/.github/workflows/'
                     'builder-image.yml@refs/heads/main', '--source-ref refs/heads/main',
                     '--deny-self-hosted-runners'):
            self.assertIn(flag, text)
        self.assertIn('sha256sum docker/build.Dockerfile', text)
        self.assertNotIn('COPY', (ROOT / 'docker/build.Dockerfile').read_text())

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
