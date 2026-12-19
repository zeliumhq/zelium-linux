"""Exercise the actual build-tree handoff on a small Chromium output directory."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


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
        self.env = dict(os.environ, ARCH='x86_64', COLD_LINK='true',
                        RELEASE_BUILD='true', BUILD_STATUS='completed')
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

    def run_script(self, name, success=True):
        outcome = subprocess.run(['bash', f'.github/scripts/{name}-cache.sh'], cwd=self.root,
                                 env=self.env, capture_output=True, text=True)
        self.assertEqual(outcome.returncode == 0, success, outcome.stderr)

    def transfer(self):
        self.run_script('export')
        if self.build.exists():
            shutil.rmtree(self.build)
        self.run_script('import')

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

    def test_older_tree_without_icons(self):
        self.inputs('helium', icons=False)
        self.transfer()
        self.assertTrue((self.out / 'helium').exists())
        self.assertFalse(self.obj.exists())

    def test_resume_and_relink_keep_objects(self):
        for overrides in ({'BUILD_STATUS': ''}, {'BUILD_STATUS': 'running'},
                          {'COLD_LINK': 'false'}, {'RELEASE_BUILD': 'false'}):
            with self.subTest(overrides=overrides):
                original = self.env
                self.env = dict(original, **overrides)
                self.transfer()
                self.assertEqual(self.obj.stat().st_mtime_ns, 1234567890123456789)
                self.env = original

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
        for release, gib, clean in [('true', 72, False), ('true', 71, True), ('false', 100, True)]:
            with self.subTest(release=release, gib=gib):
                env = dict(self.env, FREE=str(gib * 1024 ** 2), RELEASE_BUILD=release,
                           PATH=f"{tools}:{os.environ['PATH']}")
                subprocess.run(['bash', ROOT / '.github/scripts/cleanup.sh'], cwd=self.root,
                               env=env, check=True, capture_output=True)
                marker = self.root / 'cleaned'
                self.assertEqual(marker.exists(), clean)
                marker.unlink(missing_ok=True)
