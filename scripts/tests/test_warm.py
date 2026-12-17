"""Tests of the cache warm-up's scripts: python3 -m unittest discover -s scripts/tests"""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(SCRIPTS))

import warm_targets  # noqa: E402

CLANG = '../../third_party/llvm-build/Release+Asserts/bin/clang'


def step(output, rule, command='', inputs=(), implicit=(), extra=()):
    return {'output': output, 'rule': rule, 'command': command, 'inputs': list(inputs),
            'implicit_inputs': list(implicit), 'extra_outputs': list(extra)}


class WarmTargetsTest(unittest.TestCase):

    def graph(self):
        objs = [f'obj/chrome/f{i}.o' for i in range(40)]
        steps = [step('chrome', 'link', 'ld', objs + ['obj/x/asm.o', 'obj/rust/lib.rlib']),
                 step('chromedriver', 'link', 'ld', ['obj/driver/main.o', 'obj/chrome/f0.o']),
                 step('obj/driver/main.o', 'clang_x64_cxx', CLANG + '++ -c main.cc',
                      ['../../driver/main.cc'], ['gen/driver/gen.h']),
                 step('gen/driver/gen.h', 'action', 'python3 gen.py'),
                 step('obj/x/asm.o', 'asm', CLANG + ' -c asm.S'),
                 step('obj/rust/lib.rlib', 'rust_rlib', 'rustc'),
                 # a compile that neither root needs
                 step('obj/unused/u.o', 'cxx', CLANG + '++ -c u.cc'),
                 # a "compile" with another compiler: not one siso looks up remotely
                 step('obj/chrome/other.o', 'cxx', 'gcc -c other.cc')]
        steps[0]['inputs'].append('obj/chrome/other.o')
        steps += [step(o, 'cxx' if i % 2 else 'cc', CLANG + ('++' if i % 2 else '') + ' -c x',
                       [f'../../chrome/f{i}.cc']) for i, o in enumerate(objs)]
        return '\n'.join(json.dumps(s) for s in steps) + '\n'

    def run_shard(self, shard, shards, graph):
        with tempfile.TemporaryDirectory() as d:
            targets, stats = Path(d) / 't.txt', Path(d) / 's.json'
            subprocess.run([sys.executable, str(SCRIPTS / 'warm_targets.py'), str(shard),
                            str(shards), str(targets), str(stats)],
                           input=graph, text=True, check=True, capture_output=True)
            return targets.read_text().split(), json.loads(stats.read_text())

    def test_shards_are_disjoint_and_cover_the_compiles(self):
        graph = self.graph()
        want = {f'obj/chrome/f{i}.o' for i in range(40)} | {'obj/driver/main.o'}
        seen = []
        for shard in range(1, 5):
            targets, stats = self.run_shard(shard, 4, graph)
            self.assertEqual(stats['compiles'], len(want))
            self.assertEqual(sum(stats['shard_compiles']), len(want))
            self.assertEqual(len(targets), stats['shard_compiles'][shard - 1])
            seen += targets
        self.assertEqual(len(seen), len(set(seen)))
        self.assertEqual(set(seen), want)

    def test_shard_depends_on_the_output_only(self):
        # The same file lands in the same shard whatever else is in the graph.
        self.assertEqual(warm_targets.shard_of('obj/chrome/f1.o', 8),
                         warm_targets.shard_of('obj/chrome/f1.o', 8))
        targets, _ = self.run_shard(1, 1, self.graph())
        for output in targets:
            self.assertEqual(warm_targets.shard_of(output, 1), 1)
        self.assertEqual(warm_targets.shard_of('obj/chrome/f1.o', 8),
                         int.from_bytes(
                             __import__('hashlib').sha256(b'obj/chrome/f1.o').digest()[:8],
                             'big') % 8 + 1)

    def test_rejects_bad_arguments_and_graphs(self):
        for args in (['0', '4'], ['5', '4'], ['1', '65']):
            r = subprocess.run([sys.executable, str(SCRIPTS / 'warm_targets.py'), *args, '/dev/null',
                                '/dev/null'], input='', text=True, capture_output=True)
            self.assertNotEqual(r.returncode, 0, args)
        r = subprocess.run([sys.executable, str(SCRIPTS / 'warm_targets.py'), '1', '1', '/dev/null',
                            '/dev/null'], input=json.dumps(step('x', 'cxx')) + '\n', text=True,
                           capture_output=True)
        self.assertIn('no chrome', r.stderr)


def diff(path, old, new):
    """A git-style patch of one file, old and new being lists of lines"""
    head = f'diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n'
    body = f'@@ -1,{len(old)} +1,{len(new)} @@\n'
    body += ''.join(f'-{line}\n' for line in old) + ''.join(f'+{line}\n' for line in new)
    return head + body


class WarmPatchesTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.tree, self.zelium, self.state = root / 'src', root / 'zelium', root / 'state'
        self.report = root / 'report.json'
        files = {'a.cc': ['a1', 'a2'], 'b.cc': ['b1', 'b2'], 'x/BUILD.gn': ['g1'],
                 'c.cc': ['c1']}
        for name, lines in files.items():
            p = self.tree / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(''.join(f'{line}\n' for line in lines))
        self.pristine = self.snapshot()

        patches = self.zelium / 'patches'
        (patches / 'z').mkdir(parents=True)
        # one.patch: a.cc, b.cc and the build file apply; two.patch: a second change to b.cc
        # that doesn't (it expects a line Helium no longer has), and one to c.cc that does.
        (patches / 'z' / 'one.patch').write_text(
            'From: someone\n\nA commit message.\n---\n'
            + diff('a.cc', ['a1', 'a2'], ['a1', 'A2'])
            + diff('b.cc', ['b1', 'b2'], ['b1', 'B2'])
            + diff('x/BUILD.gn', ['g1'], ['G1']))
        (patches / 'z' / 'two.patch').write_text(
            diff('b.cc', ['b1', 'gone'], ['b1', 'BB']) + diff('c.cc', ['c1'], ['C1']))
        (patches / 'series').write_text('# zelium\nz/one.patch\nz/two.patch  # second\n')
        overlay = self.zelium / 'chromium'
        (overlay / 'new').mkdir(parents=True)
        (overlay / 'new' / 'n.cc').write_text('new\n')
        (overlay / 'c.cc').write_text('clash\n')

    def tearDown(self):
        self.tmp.cleanup()

    def snapshot(self):
        return {p.relative_to(self.tree).as_posix(): p.read_text()
                for p in sorted(self.tree.rglob('*')) if p.is_file()}

    def tool(self, *args):
        return subprocess.run([sys.executable, str(SCRIPTS / 'warm_patches.py'), *map(str, args)],
                              text=True, capture_output=True, check=True)

    def test_apply_is_all_or_nothing_per_file_and_revert_restores_helium(self):
        self.tool('apply', self.tree, self.zelium, self.state, self.report)
        tree = self.snapshot()
        self.assertEqual(tree['a.cc'], 'a1\nA2\n')
        self.assertEqual(tree['b.cc'], self.pristine['b.cc'])  # one of its sections failed
        self.assertEqual(tree['c.cc'], 'C1\n')
        self.assertEqual(tree['x/BUILD.gn'], 'G1\n')
        self.assertEqual(tree['new/n.cc'], 'new\n')
        report = json.loads(self.report.read_text())
        self.assertEqual(report['files_applied'], 3)
        self.assertEqual(report['new_files'], 1)
        self.assertEqual(report['new_files_clashing'], ['c.cc'])
        self.assertEqual([(s['file'], s['why']) for s in report['skipped']],
                         [('b.cc', 'z/two.patch does not apply')])

        self.tool('revert', self.tree, self.state)
        self.assertEqual(self.snapshot(), self.pristine)
        self.assertFalse(self.state.exists())

    def test_no_build_files_leaves_them_as_helium_has_them(self):
        self.tool('apply', self.tree, self.zelium, self.state, self.report, '--no-build-files')
        tree = self.snapshot()
        self.assertEqual(tree['x/BUILD.gn'], self.pristine['x/BUILD.gn'])
        self.assertEqual(tree['a.cc'], 'a1\nA2\n')
        report = json.loads(self.report.read_text())
        self.assertIn({'file': 'x/BUILD.gn', 'patches': ['z/one.patch'], 'why': 'build file'},
                      report['skipped'])
        self.tool('revert', self.tree, self.state)
        self.assertEqual(self.snapshot(), self.pristine)

    def test_bytes_kept_as_they_are_and_odd_sections_reported(self):
        # A CRLF file, a form feed and a byte that isn't UTF-8 go through patch untouched; a rename
        # is reported and left alone.
        (self.tree / 'w.cc').write_bytes(b'w1\r\n\x0cw2\xff\r\n')
        self.pristine = self.snapshot_bytes()
        patch = (b'diff --git a/w.cc b/w.cc\n--- a/w.cc\n+++ b/w.cc\n@@ -1,2 +1,2 @@\n'
                 b'-w1\r\n+W1\r\n \x0cw2\xff\r\n'
                 b'diff --git a/old.cc b/new.cc\nsimilarity index 100%\n'
                 b'rename from old.cc\nrename to new.cc\n')
        (self.zelium / 'patches' / 'z' / 'one.patch').write_bytes(patch)
        (self.zelium / 'patches' / 'z' / 'two.patch').write_text('')
        self.tool('apply', self.tree, self.zelium, self.state, self.report)
        self.assertEqual((self.tree / 'w.cc').read_bytes(), b'W1\r\n\x0cw2\xff\r\n')
        report = json.loads(self.report.read_text())
        self.assertEqual(report['files_applied'], 1)
        self.assertEqual([s['why'] for s in report['skipped']],
                         ['not a plain change of one file'])
        self.tool('revert', self.tree, self.state)
        self.assertEqual(self.snapshot_bytes(), self.pristine)

    def snapshot_bytes(self):
        return {p.relative_to(self.tree).as_posix(): p.read_bytes()
                for p in sorted(self.tree.rglob('*')) if p.is_file()}

    def test_refuses_paths_outside_the_tree_and_a_second_apply(self):
        (self.zelium / 'patches' / 'z' / 'one.patch').write_text(diff('../evil', ['a'], ['b']))
        r = subprocess.run([sys.executable, str(SCRIPTS / 'warm_patches.py'), 'apply',
                            str(self.tree), str(self.zelium), str(self.state), str(self.report)],
                           text=True, capture_output=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('refusing the path', r.stderr)
        self.assertEqual(self.snapshot(), self.pristine)

        (self.zelium / 'patches' / 'z' / 'one.patch').write_text(diff('a.cc', ['a1', 'a2'],
                                                                      ['a1', 'A2']))
        self.tool('apply', self.tree, self.zelium, self.state, self.report)
        r = subprocess.run([sys.executable, str(SCRIPTS / 'warm_patches.py'), 'apply',
                            str(self.tree), str(self.zelium), str(self.state), str(self.report)],
                           text=True, capture_output=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('revert it first', r.stderr)


if __name__ == '__main__':
    unittest.main()
