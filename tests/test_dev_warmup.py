"""The cache warm-up's dev profile (docs/warm-up.md): zelium's development build, in slots of its
own, while the official warm-up stays as it was."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / '.github/workflows'


def ci_package():
    """zelium's ci/ directory (ZELIUM_CI, else the submodule's), or None"""
    for candidate in (os.environ.get('ZELIUM_CI'), ROOT / 'zelium/ci'):
        if candidate and (Path(candidate) / 'zelium_ci/__main__.py').is_file():
            return str(candidate)
    return None


def shell_function(text, name):
    """The body of the shell function name() in text"""
    match = re.search(rf'^{name}\(\) {{\n(.*?)^}}\n', text, re.M | re.S)
    if not match:
        raise AssertionError(f'no function {name} in the script')
    return match[1]


def warm_slot(profile, epoch, key, shard):
    """WARM_SLOT of warm-helium-shard.yml, with GitHub's format() done in Python"""
    text = (WORKFLOWS / 'warm-helium-shard.yml').read_text()
    match = re.search(r"WARM_SLOT: >-\n    \$\{\{ format\('([^']+)', inputs\.profile,", text)
    if not match:
        raise AssertionError('WARM_SLOT is not format(..., inputs.profile, ...)')
    pattern = match[1]
    values = [profile, f'_e{epoch}' if epoch else '', key, str(shard)]
    return re.sub(r'\{(\d)\}', lambda m: values[int(m[1])], pattern)


class DevGnArgsTest(unittest.TestCase):
    """write_gn_args_dev: zelium's scripts/build args, byte for byte, then use_remoteexec=true"""

    def test_args_are_the_development_builds_with_remoteexec_last(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            helium, platform, zelium = tmp / 'helium', tmp / 'platform', tmp / 'zelium'
            for directory in (helium, platform, zelium):
                directory.mkdir()
            (helium / 'flags.gn').write_text(
                'is_official_build=true\nsymbol_level=1\nuse_siso=true\n')
            (platform / 'flags.linux.gn').write_text('is_official_build=true\nis_debug=false\n')
            (zelium / 'flags.dev.gn').write_text(
                '# development build\nis_official_build=false\nsymbol_level=0\n'
                'target_cpu="x64"\n')
            out = tmp / 'out'
            subprocess.run(
                ['bash', '-ec', 'source scripts/shared.sh; write_gn_args_dev > /dev/null'],
                cwd=ROOT, check=True,
                env=dict(os.environ, ZELIUM_CI=ci, _out_dir=str(out), _main_repo=str(helium),
                         _platform_dir=str(platform), _zelium_dir=str(zelium)))
            written = (out / 'args.gn').read_text()
            development = subprocess.check_output(
                ['python3', str(Path(ci) / 'zelium_ci'), 'gn-args', '--order', 'first',
                 '--style', 'compact', str(helium / 'flags.gn'), str(platform / 'flags.linux.gn'),
                 str(zelium / 'flags.dev.gn')], text=True)
        self.assertEqual(written, development + 'use_remoteexec=true\n')
        self.assertEqual(written, 'is_official_build=false\nsymbol_level=0\nuse_siso=true\n'
                                  'is_debug=false\ntarget_cpu="x64"\nuse_remoteexec=true\n')


class DevTreeTest(unittest.TestCase):
    def test_dev_tree_is_scripts_builds(self):
        body = shell_function((ROOT / 'scripts/shared.sh').read_text(), 'prepare_tree_dev')
        # zelium's patches strictly, no domain substitution, no PGO, out/Dev.
        for step in ('use_dev_out_dir', 'zelium_patches', 'zelium_branding',
                     'apply_translations', 'write_gn_args_dev', 'write_release_info'):
            self.assertIn(step, body)
        for step in ('apply_domsub', 'fetch_pgo_profile', 'warm_zelium', 'write_gn_args ',
                     'gn_gen'):
            self.assertNotIn(step, body)
        self.assertIn('gn gen "${_dev_out}"', body)
        self.assertRegex((ROOT / 'scripts/shared.sh').read_text(), r'(?m)^_dev_out=out/Dev$')

    def test_official_warm_up_prepares_and_compiles_as_before(self):
        text = (ROOT / '.github/scripts/build.sh').read_text()
        self.assertRegex(text, r"'\'\) prepare_tree_warm ;;")
        compile_warm = shell_function(text, 'compile_warm')
        self.assertIn('_warm_out=out/Default', compile_warm)
        self.assertRegex(compile_warm, r"(?s)dev\)\n *use_dev_out_dir\n *_warm_out=\"\$_dev_out\"\n"
                                       r" *roots=\(--root chrome\)")
        self.assertIn('-C "$_warm_out"', shell_function(text, '__warm_chunk'))

    def test_build_container_gets_the_profile(self):
        text = (ROOT / 'scripts/docker-build.sh').read_text()
        names = re.search(r'for name in (.*?); do', text, re.S)[1].split()
        self.assertIn('_warm_profile', names)


class DevSlotTest(unittest.TestCase):
    def test_official_slots_keep_their_names(self):
        key = '0.23.4.1-d55d89c9b21a'
        self.assertEqual(warm_slot('official', None, key, 3),
                         f'linux-x86_64-official.helium-{key}.shard-3')
        self.assertEqual(warm_slot('official', 2, key, 12),
                         f'linux-x86_64-official_e2.helium-{key}.shard-12')

    def test_dev_slots_are_outside_the_official_family(self):
        key = '0.23.4.1-d55d89c9b21a'
        slot = warm_slot('dev', None, key, 16)
        self.assertEqual(slot, f'linux-x86_64-dev.helium-{key}.shard-16')
        self.assertFalse(slot.startswith('linux-x86_64-official'))
        self.assertLessEqual(len(warm_slot('dev', 9, key, 16)), 64)

    def test_profile_defaults_to_official_and_is_checked(self):
        for name in ('warm-helium-cache.yml', 'warm-helium-shard.yml'):
            with self.subTest(workflow=name):
                text = (WORKFLOWS / name).read_text()
                profile = re.search(r'\n      profile:\n((?:        .*\n)+)', text)
                self.assertIsNotNone(profile)
                self.assertIn('default: official', profile[1])
                self.assertIn('if [ "$PROFILE" != official ] && [ "$PROFILE" != dev ]; then', text)
                # Only the dev profile hands _warm_profile to the build.
                for value in re.findall(r'_warm_profile: (.*)', text):
                    self.assertRegex(value, r"== 'dev' && 'dev' \|\| '' \}\}$")

    def test_official_warm_up_keeps_its_concurrency_group(self):
        text = (WORKFLOWS / 'warm-helium-cache.yml').read_text()
        group = re.search(r'\nconcurrency:\n  group: >-\n((?:    .*\n)+)', text)[1]
        self.assertIn("format('warm-helium-cache-{0}', inputs.helium-tag)", group)
        self.assertIn("format('warm-helium-cache-{0}-dev', inputs.helium-tag)", group)

    def test_dev_warm_up_needs_zelium_on_the_release(self):
        text = (WORKFLOWS / 'warm-helium-cache.yml').read_text()
        step = text.split('- name: Check that zelium is on Helium', 1)[1].split('\n      - ', 1)[0]
        self.assertIn("if: ${{ needs.check.outputs.profile == 'dev' }}", step)
        self.assertIn('git -C zelium rev-parse HEAD:helium-linux', step)
        self.assertLess(text.index('Check that zelium is on Helium'),
                        text.index('- name: Prepare the tree'))
        self.assertIn('profile: ${{ needs.check.outputs.profile }}',
                      text.split('\n  shard:\n', 1)[1])


if __name__ == '__main__':
    unittest.main()
