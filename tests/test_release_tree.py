"""Exercise the actual build-tree handoff on a small Chromium output directory."""

import ipaddress
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
# The proxy's address in a build: the gateway of Docker's default bridge network, 172.17/16.
DOCKER_BRIDGE = ipaddress.IPv4Network((172 << 24 | 17 << 16, 16))
BRIDGE = f'{DOCKER_BRIDGE[1]}:4000'


def ci_package():
    """zelium's ci/ directory (ZELIUM_CI, else the submodule's), or None"""
    for candidate in (os.environ.get('ZELIUM_CI'), ROOT / 'zelium/ci'):
        if candidate and (Path(candidate) / 'zelium_ci/__main__.py').is_file():
            return str(candidate)
    return None


class ReleaseTreeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name in ('.github/scripts/export-cache.sh', '.github/scripts/import-cache.sh',
                     'scripts/package-inputs.sh', 'package/runtime-files.txt'):
            dest = self.root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, dest)
        self.build = self.root / 'build'
        self.out = self.build / 'src/out/Default'
        self.out.mkdir(parents=True)
        self.env = dict(os.environ, ARCH='x86_64', RELEASE_BUILD='true', BUILD_STATUS='completed')
        for name in ('RELINK', 'KEEP_TREE', 'ZELIUM_CLEANUP_SKIP_GIB'):
            self.env.pop(name, None)
        self.obj = self.out / 'obj/main.o'
        self.obj.parent.mkdir()
        self.obj.write_bytes(b'object')
        os.utime(self.obj, ns=(1234567890123456789,) * 2)

    def inputs(self, browser='zelium', icons=True):
        files = ['args.gn', browser, browser + '_crashpad_handler', 'locales/en-US.pak']
        for name in (ROOT / 'package/runtime-files.txt').read_text().splitlines():
            if name and not name.startswith('#'):
                files.append('hyphen-data/hyph-en.hyb' if name == 'hyphen-data' else name)
        paths = [self.out / name for name in files] + [self.build / 'release.env']
        if icons:
            paths.append(self.build / 'icons/product_logo_256.png')
        for path in paths:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(path.name.encode())
        (self.out / browser).chmod(0o755)
        return paths

    def run_script(self, name, success=True, args=()):
        outcome = subprocess.run(['bash', f'.github/scripts/{name}-cache.sh', *args],
                                 cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertEqual(outcome.returncode == 0, success, outcome.stderr)

    def transfer(self):
        self.run_script('export')
        if self.build.exists():
            shutil.rmtree(self.build)
        self.run_script('import')

    def test_archive_path_arguments(self):
        # The build composite packs into the directory it hashes and uploads, and unpacks the
        # archive it checked from where it downloaded it.
        self.env['RELEASE_BUILD'] = 'false'
        archive = self.root / 'tree-out/build-cache-x86_64.tar.zst'
        self.run_script('export', args=[str(archive)])
        self.assertTrue(archive.is_file())
        self.assertFalse((self.root / '.github/cache').exists())
        if self.build.exists():
            shutil.rmtree(self.build)
        moved = self.root / 'tree-in/build-cache-x86_64.tar.zst'
        moved.parent.mkdir()
        archive.rename(moved)
        self.run_script('import', args=[str(moved)])
        self.assertFalse(moved.exists())
        self.assertEqual(self.obj.stat().st_mtime_ns, 1234567890123456789)

    def test_release(self):
        expected = self.inputs()
        (self.out / 'locales/debug.log').touch()
        (self.out / '.siso_fs_state').touch()
        self.transfer()
        actual = {f for f in self.build.rglob('*') if f.is_file() and not f.name.startswith('.mtime-marker')}
        self.assertEqual(actual, set(expected))
        for file in expected:
            self.assertEqual(file.read_bytes(), file.name.encode())
        self.assertTrue(os.access(self.out / 'zelium', os.X_OK))

    def test_release_with_cached_link_and_no_comparison(self):
        self.env.update(RELINK='false')
        self.inputs()
        self.transfer()
        self.assertTrue((self.out / 'zelium').exists())
        self.assertFalse(self.obj.exists())

    def test_older_tree_without_icons(self):
        self.inputs('helium', icons=False)
        self.transfer()
        self.assertTrue((self.out / 'helium').exists())
        self.assertFalse(self.obj.exists())

    def test_resume_and_relink_keep_objects(self):
        for overrides in ({'BUILD_STATUS': ''}, {'BUILD_STATUS': 'running'},
                          {'RELINK': 'true'}, {'RELEASE_BUILD': 'false'}):
            with self.subTest(overrides=overrides):
                original = self.env
                self.env = dict(original, **overrides)
                self.transfer()
                self.assertEqual(self.obj.stat().st_mtime_ns, 1234567890123456789)
                self.env = original

    def test_keep_tree_leaves_the_tree_for_the_comparison(self):
        # The part that compares its own link links again in the tree it just packed.
        self.inputs()
        for overrides, kept in (({'RELEASE_BUILD': 'false'}, False),
                                ({'RELEASE_BUILD': 'false', 'KEEP_TREE': 'true'}, True),
                                ({'KEEP_TREE': 'true'}, True)):
            with self.subTest(overrides=overrides):
                original = self.env
                self.env = dict(original, **overrides)
                archive = self.root / 'tree-out/build-cache-x86_64.tar.zst'
                self.run_script('export', args=[str(archive)])
                self.assertTrue(archive.is_file())
                self.assertEqual(self.obj.exists(), kept)
                self.assertEqual((self.out / 'zelium').exists(), kept)
                self.env = original
                if not kept:
                    shutil.rmtree(self.build, ignore_errors=True)
                    self.run_script('import', args=[str(archive)])
                archive.unlink(missing_ok=True)

    def test_missing_runtime_file(self):
        self.inputs()
        (self.out / 'resources.pak').unlink()
        self.run_script('export', success=False)

    def test_link_in_package(self):
        self.inputs()
        (self.out / 'hyphen-data/other').symlink_to(self.obj)
        self.run_script('export', success=False)

    def test_symlinked_parent(self):
        self.inputs()
        src = self.build / 'src'
        src.rename(self.root / 'outside')
        src.symlink_to(self.root / 'outside')
        self.run_script('export', success=False)

    def test_cleanup_respects_free_space_and_build_mode(self):
        # The stubs make the cleanup test independent of the host disk and tools.
        tools = self.root / 'tools'
        tools.mkdir()
        for name, body in {'df': 'echo "disk 0 0 $FREE 0 /"', 'sudo': 'touch cleaned',
                           'free': 'exit 0'}.items():
            command = tools / name
            command.write_text('#!/usr/bin/env bash\n' + body + '\n')
            command.chmod(0o755)
        for release, skip, gib, clean in [
                ('true', None, 72, False), ('true', None, 71, True), ('false', None, 100, True),
                # The ThinLTO cache check's fresh runner, and a malformed value.
                ('false', '72', 72, False), ('false', '72', 71, True), ('true', '72x', 100, True),
                ('true', '0', 100, True)]:
            with self.subTest(release=release, skip=skip, gib=gib):
                env = dict(self.env, FREE=str(gib * 1024 ** 2), RELEASE_BUILD=release,
                           PATH=f"{tools}:{os.environ['PATH']}")
                if skip is not None:
                    env['ZELIUM_CLEANUP_SKIP_GIB'] = skip
                subprocess.run(['bash', ROOT / '.github/scripts/cleanup.sh'], cwd=self.root,
                               env=env, check=True, capture_output=True)
                marker = self.root / 'cleaned'
                self.assertEqual(marker.exists(), clean)
                marker.unlink(missing_ok=True)


class SisoFlagsTest(unittest.TestCase):
    """siso_cache_flags (scripts/shared.sh) through zelium's `siso-flags`"""

    def flags(self, args_gn, **env):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        with tempfile.TemporaryDirectory() as out:
            (Path(out) / 'args.gn').write_text(args_gn)
            return subprocess.check_output(
                ['bash', '-ec', 'source scripts/shared.sh; siso_cache_flags; '
                 'printf "%s\\n" "${_siso_flags[@]}"'],
                cwd=ROOT, text=True, env=dict(os.environ, _out_dir=out, ZELIUM_CI=ci, **env))

    def test_generator_cache_only_with_proxy(self):
        proxy = self.flags('use_remoteexec=true\n', _reapi='read',
                           _reapi_address=BRIDGE)
        self.assertIn('-config=zelium-generators', proxy)
        self.assertIn('-re_exec_enable=false', proxy)
        self.assertIn(f'-reapi_address={BRIDGE}', proxy)
        self.assertNotIn('-re_cache_enable_write', proxy)
        offline = self.flags('use_remoteexec=true\n', _reapi='')
        self.assertIn('--offline', offline)
        self.assertNotIn('-config=', offline)

    def test_no_flags_without_remoteexec(self):
        flags = self.flags('use_remoteexec=false\n', _reapi='write',
                           _reapi_address=BRIDGE)
        self.assertEqual(flags.split('siso cache flags:', 1)[1].strip(), '')

    def test_address_must_be_private(self):
        ci = ci_package()
        if ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        with tempfile.TemporaryDirectory() as out:
            (Path(out) / 'args.gn').write_text('use_remoteexec=true\n')
            outcome = subprocess.run(
                ['bash', '-ec', 'source scripts/shared.sh; siso_cache_flags'], cwd=ROOT,
                capture_output=True, text=True,
                env=dict(os.environ, _out_dir=out, ZELIUM_CI=ci, _reapi='read',
                         _reapi_address='8.8.8.8:4000'))
            self.assertNotEqual(outcome.returncode, 0)


if __name__ == '__main__':
    unittest.main()
