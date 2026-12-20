"""bump.sh's update step: it moves the zelium submodule with no token, and reads Helium's version
from the version files of the new zelium as data, without running any of its code."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def ci_package():
    """zelium's ci/ directory (ZELIUM_CI, else the submodule's), or None"""
    for candidate in (os.environ.get('ZELIUM_CI'), ROOT / 'zelium/ci'):
        if candidate and (Path(candidate) / 'zelium_ci/__main__.py').is_file():
            return str(candidate)
    return None


def git(cwd, *args):
    return subprocess.run(['git', '-c', 'user.name=test', '-c', 'user.email=test@example.com',
                           *args], cwd=cwd, check=True, capture_output=True,
                          text=True).stdout.strip()


VERSION_FILES = {
    'helium-linux/revision.txt': '1\n',
    'helium-linux/helium-chromium/version.txt': '0\n',
    'helium-linux/helium-chromium/chromium_version.txt': '159.0.8154.58\n',
    'helium-linux/helium-chromium/revision.txt': '0\n',
}


class BumpUpdateTest(unittest.TestCase):
    def setUp(self):
        self.ci = ci_package()
        if self.ci is None:
            self.skipTest("zelium's CI package is not checked out (ZELIUM_CI)")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.env = {key: value for key, value in os.environ.items()
                    if key not in ('GH_TOKEN', 'GITHUB_TOKEN', 'GITHUB_OUTPUT', 'BUMP_PUSH',
                                   'ZELIUM_BRANCH', 'GITHUB_REPOSITORY')}
        self.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1',
                        ZELIUM_CI=self.ci, RETRY_TIMES='1', BUMP_STATE=str(self.tmp / 'state'),
                        GITHUB_OUTPUT=str(self.tmp / 'output'))

        # zelium's branch, with a helium_version.py that would leave a mark if anything ran it.
        self.remote = self.tmp / 'zelium.git'
        self.remote.mkdir()
        git(self.remote, 'init', '-q', '-b', 'main')
        self.write(self.remote, VERSION_FILES)
        marker = self.tmp / 'ran'
        self.write(self.remote, {'helium-linux/helium-chromium/utils/helium_version.py':
                                 f'open({str(marker)!r}, "w").close()\nprint("9.9.9.9")\n'})
        self.marker = marker
        git(self.remote, 'add', '-A')
        git(self.remote, 'commit', '-q', '-m', 'zelium')

        # This repository, pinning that commit.
        self.repo = self.tmp / 'repo'
        for path in ('.github/scripts/bump.sh', 'scripts/zelium-ci.sh'):
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / path, self.repo / path)
        git(self.repo, 'init', '-q', '-b', 'main')
        git(self.repo, 'clone', '-q', f'file://{self.remote}', 'zelium')
        (self.repo / 'revision.txt').write_text('2\n')
        git(self.repo, 'add', '-A')
        git(self.repo, 'commit', '-q', '-m', 'base')
        self.old = git(self.repo, 'ls-tree', 'HEAD', 'zelium').split()[2]

        (self.tmp / 'state').mkdir()
        self.released('0.23.0.1-z1', '0.23.0.1-z2')

    @staticmethod
    def write(root, files):
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text)

    def released(self, *tags):
        (self.tmp / 'state/released.txt').write_text(''.join(f'{tag}\n' for tag in tags))

    def advance(self, files):
        self.write(self.remote, files)
        git(self.remote, 'add', '-A')
        git(self.remote, 'commit', '-q', '-m', 'next')
        return git(self.remote, 'rev-parse', 'HEAD')

    def update(self, **env):
        return subprocess.run(['bash', str(self.repo / '.github/scripts/bump.sh'), 'update'],
                              cwd=self.repo, env=dict(self.env, **env), capture_output=True,
                              text=True)

    def outputs(self):
        lines = (self.tmp / 'output').read_text().splitlines()
        return dict(line.split('=', 1) for line in lines)

    def test_new_helium_starts_at_revision_1(self):
        new = self.advance({'helium-linux/helium-chromium/chromium_version.txt': '160.0.1.2\n'})
        outcome = self.update()
        self.assertEqual(outcome.returncode, 0, outcome.stdout + outcome.stderr)
        self.assertEqual(self.outputs(), {'version': '0.24.0.1-z1', 'changed': 'true',
                                          'moved': 'true'})
        self.assertEqual(git(self.repo, 'ls-tree', 'HEAD', 'zelium').split()[2], new)
        self.assertEqual((self.repo / 'revision.txt').read_text(), '1\n')
        self.assertEqual(git(self.repo, 'log', '-1', '--format=%s'),
                         f'zelium: update to {new[:12]} (0.24.0.1-z1)')
        self.assertEqual((self.tmp / 'state/new_commit').read_text(), f'{new}\n')
        self.assertEqual((self.tmp / 'state/head').read_text(), f'bump/zelium-{new[:12]}\n')
        self.assertFalse(self.marker.exists(), 'bump.sh ran code of the zelium branch')

    def test_released_revision_moves_on(self):
        outcome = self.update()
        self.assertEqual(outcome.returncode, 0, outcome.stdout + outcome.stderr)
        self.assertEqual(self.outputs(), {'version': '0.23.0.1-z3', 'changed': 'true',
                                          'moved': 'false'})
        self.assertEqual(git(self.repo, 'log', '-1', '--format=%s'), 'revision: 0.23.0.1-z3')
        self.assertEqual(git(self.repo, 'ls-tree', 'HEAD', 'zelium').split()[2], self.old)

    def test_nothing_to_do(self):
        self.released('0.23.0.1-z1')
        outcome = self.update()
        self.assertEqual(outcome.returncode, 0, outcome.stdout + outcome.stderr)
        self.assertEqual(self.outputs(), {'version': '0.23.0.1-z2', 'changed': 'false'})
        self.assertEqual(git(self.repo, 'log', '-1', '--format=%s'), 'base')

    def test_version_files_are_data(self):
        # A symbolic link is no version file, even to one that reads well.
        version = self.remote / 'helium-linux/helium-chromium/version.txt'
        version.unlink()
        version.symlink_to('revision.txt')
        self.advance({})
        outcome = self.update()
        self.assertNotEqual(outcome.returncode, 0)
        self.assertIn('is not a regular file', outcome.stderr)
        # Each run starts from the pinned commit's checkout (the sources step).
        git(self.repo / 'zelium', 'checkout', '-q', '--force', '--detach', self.old)
        version.unlink()
        self.advance({'helium-linux/helium-chromium/version.txt': '$(touch ran)\n'})
        outcome = self.update()
        self.assertNotEqual(outcome.returncode, 0)
        self.assertIn('does not start with a number', outcome.stderr)
        self.assertFalse((self.repo / 'ran').exists())
        self.assertEqual(git(self.repo, 'log', '-1', '--format=%s'), 'base')

    def test_update_runs_without_a_token(self):
        for name in ('GH_TOKEN', 'GITHUB_TOKEN'):
            with self.subTest(token=name):
                outcome = self.update(**{name: 'secret'})
                self.assertEqual(outcome.returncode, 1)
                self.assertIn('runs without a token', outcome.stdout)

    def test_only_main_is_pushed_to_directly(self):
        outcome = self.update(BUMP_PUSH='true', ZELIUM_BRANCH='dev')
        self.assertEqual(outcome.returncode, 1)
        self.assertIn("follows zelium's main only", outcome.stdout)

    def test_update_needs_the_list_of_releases(self):
        (self.tmp / 'state/released.txt').unlink()
        outcome = self.update()
        self.assertEqual(outcome.returncode, 1)
        self.assertIn('run bump.sh released first', outcome.stdout)


if __name__ == '__main__':
    unittest.main()
