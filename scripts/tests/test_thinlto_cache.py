"""Tests of .github/scripts/thinlto_cache.py: python3 -m unittest discover -s scripts/tests"""

import importlib.util
import io
import json
import os
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / '.github' / 'scripts' / 'thinlto_cache.py'
_spec = importlib.util.spec_from_file_location('thinlto_cache', SCRIPT)
thinlto_cache = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(thinlto_cache)

SLOT = 'linux-x86_64-official.thinlto'


def entry(n):
    return f'llvmcache-{n:040X}'


class ThinLTOCacheTest(unittest.TestCase):

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ['rm', '-rf', str(self.tmp)])
        env = patch.dict(os.environ, HELIUM_KEY='0.23.0.1-06097161ed8d', GITHUB_OUTPUT='')
        env.start()
        self.addCleanup(env.stop)
        self.out = self.tree(self.tmp / 'a')

    def tree(self, root, ldflags='-Wl,--icf=all -Wl,--thinlto-cache-dir=thinlto-cache'):
        out = root / 'src' / 'out' / 'Default'
        (out / 'obj' / 'chrome' / 'test').mkdir(parents=True)
        rev = root / 'src' / 'third_party' / 'llvm-build' / 'Release+Asserts'
        rev.mkdir(parents=True)
        (rev / 'cr_build_revision').write_text('llvmorg-24-init-17044-gc3223914-1\n')
        (out / 'toolchain.ninja').write_text(
            'rule cxx\n  command = clang++ -c $in\n'
            'rule link\n  command = python3 link.py -- clang++ ${ldflags} -o $out @$out.rsp\n'
            '  rspfile = $out.rsp\n'
            'rule stamp\n  command = touch $out\n')
        (out / 'obj' / 'chrome' / 'chrome_initial.ninja').write_text(
            'defines = -DX\n'
            'build obj/chrome/main.o: cxx ../../chrome/main.cc\n'
            'build ./helium: link obj/chrome/main.o obj/base/base.o\n'
            f'  ldflags = {ldflags}\n'
            '  libs = -ldl -lpthread\n'
            '  rlibs = obj/x.rlib\n'
            '\n'
            'build obj/chrome/other.o: cxx ../../chrome/other.cc\n')
        (out / 'obj' / 'chrome' / 'test' / 'chromedriver_server.ninja').write_text(
            'build ./chromedriver: link obj/chrome/test/server.o\n'
            '  ldflags = -Wl,--icf=all\n'
            '  libs = -ldl\n')
        return out

    def cache(self, out, names, data=b'native object '):
        cache = out / 'thinlto-cache'
        cache.mkdir(exist_ok=True)
        for name in names:
            (cache / name).write_bytes(data + name.encode())
        (cache / 'llvmcache.timestamp').write_text('')
        return cache

    def pack(self, out, archive, slot=SLOT):
        state = self.tmp / 'state.json'
        thinlto_cache.mark(out, state)
        mode = json.loads(state.read_text())['mode']
        # The link: reads one entry, writes another; the third stays unused.
        cache = out / 'thinlto-cache'
        (cache / entry(1)).read_bytes()
        (cache / entry(9)).write_bytes(b'new object')
        thinlto_cache.pack(out, state, archive, slot)
        return mode

    def members(self, archive):
        data = subprocess.run(['zstd', '-q', '-d', '-c', str(archive)], check=True,
                              capture_output=True).stdout
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            return [(m.name, m.type, m.mode, m.mtime, m.uid) for m in tar]

    def test_salt(self):
        first = thinlto_cache.salt(self.out)
        self.assertEqual(first, thinlto_cache.salt(self.out))
        other = self.tree(self.tmp / 'b', ldflags='-Wl,--icf=all -Wl,-mllvm,-import-instr-limit=10')
        self.assertNotEqual(first, thinlto_cache.salt(other))
        (other.parent.parent / 'third_party/llvm-build/Release+Asserts/cr_build_revision').unlink()
        with self.assertRaises(OSError):
            thinlto_cache.salt(other)
        (self.out / 'obj' / 'chrome' / 'chrome_initial.ninja').write_text('build x: stamp\n')
        with self.assertRaises(thinlto_cache.Refused):
            thinlto_cache.salt(self.out)

    def test_salt_ignores_inputs(self):
        first = thinlto_cache.salt(self.out)
        path = self.out / 'obj' / 'chrome' / 'chrome_initial.ninja'
        path.write_text(path.read_text().replace('obj/base/base.o', 'obj/base/base.o obj/new.o')
                        .replace('obj/x.rlib', 'obj/y.rlib'))
        self.assertEqual(first, thinlto_cache.salt(self.out))

    def test_pack_takes_what_the_link_used(self):
        self.cache(self.out, [entry(1), entry(2), entry(3)])
        archive = self.tmp / 'x.tar.zst'
        mode = self.pack(self.out, archive)
        names = [m[0] for m in self.members(archive)]
        self.assertEqual(names[0], thinlto_cache.META)
        if mode == 'atime':
            self.assertEqual(names[1:], [entry(1), entry(9)])
        else:
            self.assertEqual(names[1:], [entry(1), entry(2), entry(3), entry(9)])
        for name, kind, mode_bits, mtime, uid in self.members(archive):
            self.assertEqual((kind, mode_bits, mtime, uid), (tarfile.REGTYPE, 0o644, 0, 0))
        thinlto_cache.check(archive, SLOT)

    def test_pack_nothing_used(self):
        self.cache(self.out, [entry(1)])
        state = self.tmp / 'state.json'
        thinlto_cache.mark(self.out, state)
        if json.loads(state.read_text())['mode'] != 'atime':
            self.skipTest('this file system keeps no access times')
        archive = self.tmp / 'x.tar.zst'
        thinlto_cache.pack(self.out, state, archive, SLOT)
        self.assertFalse(archive.exists())

    def test_restore(self):
        self.cache(self.out, [entry(1), entry(2)])
        archive = self.tmp / 'x.tar.zst'
        self.pack(self.out, archive)
        fresh = self.tree(self.tmp / 'c')
        thinlto_cache.restore(archive, SLOT, fresh)
        restored = sorted(os.listdir(fresh / 'thinlto-cache'))
        self.assertIn(entry(1), restored)
        self.assertIn(entry(9), restored)
        self.assertEqual((fresh / 'thinlto-cache' / entry(9)).read_bytes(), b'new object')
        self.assertFalse((fresh / 'thinlto-cache.restore').exists())

    def test_restore_refuses_another_configuration(self):
        self.cache(self.out, [entry(1)])
        archive = self.tmp / 'x.tar.zst'
        self.pack(self.out, archive)
        other = self.tree(self.tmp / 'd', ldflags='-Wl,--icf=none')
        thinlto_cache.restore(archive, SLOT, other)
        self.assertFalse((other / 'thinlto-cache').exists())

    def test_restore_refuses_a_linked_cache_dir(self):
        self.cache(self.out, [entry(1)])
        archive = self.tmp / 'x.tar.zst'
        self.pack(self.out, archive)
        fresh = self.tree(self.tmp / 'e')
        elsewhere = self.tmp / 'elsewhere'
        elsewhere.mkdir()
        (fresh / 'thinlto-cache').symlink_to(elsewhere)
        with self.assertRaises(thinlto_cache.Refused):
            thinlto_cache.restore(archive, SLOT, fresh)
        self.assertEqual(os.listdir(elsewhere), [])

    def test_check_refuses(self):
        self.cache(self.out, [entry(1)])
        archive = self.tmp / 'x.tar.zst'
        self.pack(self.out, archive)
        with self.assertRaises(thinlto_cache.Refused):
            thinlto_cache.check(archive, 'win-x64-official.thinlto')

        def forge(name, members, meta=None):
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode='w', format=tarfile.PAX_FORMAT) as tar:
                body = json.dumps(meta or {'format': thinlto_cache.FORMAT, 'slot': SLOT,
                                           'salt': 'a' * 64, 'entries': 1,
                                           'bytes': 3}).encode()
                info = tarfile.TarInfo(thinlto_cache.META)
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
                for member in members:
                    tar.addfile(*member)
            path = self.tmp / name
            subprocess.run(['zstd', '-q', '-f', '-o', str(path)], input=buf.getvalue(), check=True)
            return path

        def reg(name, data=b'abc'):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            return info, io.BytesIO(data)

        def link(name, target):
            info = tarfile.TarInfo(name)
            info.type = tarfile.SYMTYPE
            info.linkname = target
            return (info,)

        def sparse(name):
            # A PAX sparse file: 3 bytes in the archive, 1000 once unpacked.
            info, data = reg(name)
            info.pax_headers = {'GNU.sparse.major': '0', 'GNU.sparse.minor': '1',
                                'GNU.sparse.name': name, 'GNU.sparse.realsize': '1000',
                                'GNU.sparse.map': '0,3'}
            return info, data

        thinlto_cache.check(forge('ok.tar.zst', [reg(entry(1))]), SLOT)
        for bad in (forge('link.tar.zst', [link(entry(1), '/etc/passwd')]),
                    forge('dir.tar.zst', [reg('../' + entry(1))]),
                    forge('name.tar.zst', [reg('llvmcache-xyz')]),
                    forge('twice.tar.zst', [reg(entry(1)), reg(entry(1))]),
                    forge('more.tar.zst', [reg(entry(1)), reg(entry(2))]),
                    forge('less.tar.zst', []),
                    forge('sparse.tar.zst', [sparse(entry(1))],
                          {'format': thinlto_cache.FORMAT, 'slot': SLOT, 'salt': 'a' * 64,
                           'entries': 1, 'bytes': 1000})):
            with self.subTest(bad.name), self.assertRaises(thinlto_cache.Refused):
                thinlto_cache.check(bad, SLOT)
        missing_salt = forge('salt.tar.zst', [reg(entry(1))],
                             {'format': thinlto_cache.FORMAT, 'slot': SLOT, 'entries': 1,
                              'bytes': 3})
        with self.assertRaises(thinlto_cache.Refused):
            thinlto_cache.check(missing_salt, SLOT)
        garbage = self.tmp / 'garbage.tar.zst'
        subprocess.run(['zstd', '-q', '-f', '-o', str(garbage)], input=b'x' * 2000, check=True)
        with self.assertRaises(thinlto_cache.Refused):
            thinlto_cache.check(garbage, SLOT)

    def test_compare(self):
        warm = self.cache(self.tree(self.tmp / 'w'), [entry(1), entry(2)])
        cold = self.cache(self.tree(self.tmp / 'k'), [entry(1), entry(2)])
        self.assertEqual(thinlto_cache.compare(warm, cold), 0)
        (cold / entry(2)).write_bytes(b'something else')
        self.assertEqual(thinlto_cache.compare(warm, cold), 1)

    def test_aside_and_verdict(self):
        # The browser is zelium since zelium's rename, helium in a tree of an older zelium.
        for name in ('zelium', 'helium'):
            with self.subTest(name=name):
                out = self.tree(self.tmp / f'v-{name}')
                self.cache(out, [entry(1), entry(2)])
                (out / name).write_bytes(b'ELF linked with the cache')
                check = self.tmp / f'check-{name}'
                thinlto_cache.aside(out, check)
                self.assertFalse((out / 'thinlto-cache').exists())
                self.assertFalse((out / name).exists())
                # The container links again into an empty cache.
                self.cache(out, [entry(1), entry(2)])
                (out / name).write_bytes(b'ELF linked with the cache')
                result = self.tmp / f'out-{name}.txt'
                os.environ['GITHUB_OUTPUT'] = str(result)
                self.addCleanup(os.environ.pop, 'GITHUB_OUTPUT', None)
                thinlto_cache.verdict(check, out)
                self.assertIn('result=identical', result.read_text())
                (out / name).write_bytes(b'ELF linked without the cache')
                thinlto_cache.verdict(check, out)
                self.assertIn('result=differ', result.read_text().splitlines()[-2:][0])
                with self.assertRaises(FileExistsError):
                    thinlto_cache.aside(out, check)

    def test_aside_refuses_a_tree_without_the_browser(self):
        out = self.tree(self.tmp / 'none')
        self.cache(out, [entry(1)])
        with self.assertRaises(thinlto_cache.Refused):
            thinlto_cache.aside(out, self.tmp / 'check-none')

    def test_salt_of_zelium(self):
        ninja = self.out / 'obj' / 'chrome' / 'chrome_initial.ninja'
        helium = thinlto_cache.salt(self.out)
        ninja.write_text(ninja.read_text().replace('build ./helium: link', 'build ./zelium: link'))
        # The target's name is part of the salt: a zelium tree doesn't take helium's archive.
        self.assertNotEqual(thinlto_cache.salt(self.out), helium)

    def test_pack_refuses_an_archive_over_the_cap(self):
        self.cache(self.out, [entry(1), entry(2)])
        archive = self.tmp / 'x.tar.zst'
        cap = thinlto_cache.MAX_ARCHIVE
        thinlto_cache.MAX_ARCHIVE = 10
        try:
            with self.assertRaises(thinlto_cache.Refused):
                self.pack(self.out, archive)
        finally:
            thinlto_cache.MAX_ARCHIVE = cap
        self.assertFalse(archive.exists())

    def test_warning_cannot_start_a_command(self):
        # A .ninja file over the size limit, named by the build to smuggle a workflow command.
        bad = self.out / 'obj' / 'x\n::error::injected\n.ninja'
        with open(bad, 'wb') as stream:
            stream.truncate((256 << 20) + 1)
        result = subprocess.run(['python3', str(SCRIPT), 'salt', str(self.out)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(result.stdout.splitlines()), 1, result.stdout)
        self.assertTrue(result.stdout.startswith('::warning title=ThinLTO cache::'))
        self.assertIn('%0A::error::injected%0A', result.stdout)

    def test_cli(self):
        result = subprocess.run(['python3', str(SCRIPT), 'pack', 'a', 'b', 'c', 'bad/slot'],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        result = subprocess.run(['python3', str(SCRIPT), 'salt', str(self.tmp / 'nothing')],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)


if __name__ == '__main__':
    unittest.main()
