"""Regression tests for the Linux ThinLTO handoff. Run with python3 -m unittest discover -s tests."""

import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / '.github/scripts'))
import thinlto_cache as cache


class ThinLTOTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        env = patch.dict(os.environ, HELIUM_KEY='0.23.4.1-0123456789ab', GITHUB_OUTPUT='')
        env.start()
        self.addCleanup(env.stop)
        self.out = self.root / 'src/out/Default'
        llvm = self.root / 'src/third_party/llvm-build/Release+Asserts'
        llvm.mkdir(parents=True)
        (llvm / 'cr_build_revision').write_text('revision')
        (self.out / 'obj').mkdir(parents=True)
        (self.out / 'toolchain.ninja').write_text('rule link\n  command = lld\n')
        (self.out / 'obj/zelium.ninja').write_text('build ./zelium: link input.o\n  ldflags = -O2\n')
        self.name = 'llvmcache-' + 'A' * 40
        self.slot = 'linux-x86_64-official.thinlto'

    def test_comparison_requires_nonempty_coverage(self):
        warm, cold = self.root / 'warm', self.root / 'cold'
        warm.mkdir()
        cold.mkdir()
        self.assertTrue(cache.compare(warm, cold))
        (cold / self.name).write_bytes(b'current')
        self.assertTrue(cache.compare(warm, cold))
        (warm / self.name).write_bytes(b'old')
        self.assertTrue(cache.compare(warm, cold))
        (warm / self.name).write_bytes(b'current')
        self.assertFalse(cache.compare(warm, cold))

    def test_only_same_helium_and_slot_restore(self):
        source = self.root / 'source'
        source.mkdir()
        (source / self.name).write_bytes(b'object')
        archive = self.root / 'test.tar.zst'
        cache.write_archive(archive, self.slot, cache.salt(self.out), source, [self.name])
        dest = self.out / cache.CACHE_DIR
        with self.assertRaises(cache.Refused):
            cache.restore(archive, 'another-slot', self.out)
        with patch.dict(os.environ, HELIUM_KEY='0.23.4.1-0123456789ac'):
            cache.restore(archive, self.slot, self.out)
        self.assertFalse(dest.exists())
        cache.restore(archive, self.slot, self.out)
        self.assertEqual((dest / self.name).read_bytes(), b'object')

    def test_no_scope_no_reuse(self):
        with patch.dict(os.environ, HELIUM_KEY=''):
            with self.assertRaises(cache.Refused):
                cache.salt(self.out)
