#!/usr/bin/env python3
"""Puts as much of zelium into a tree of a newer Helium as goes in without a conflict.

For the cache warm-up (.github/workflows/warm-helium-cache.yml, docs/warm-up.md): zelium's patches
were written against the Helium it pins, and some of them no longer apply to a newer Helium until
someone ports them. Every file that zelium changes and that a port will leave as it is should still
be compiled the way the port will compile it, so that the first zelium build on that Helium finds
those compiles in the cache. So this applies zelium's patches/series file by file:

  - the sections of all patches for one file go in with `patch --fuzz=0`, as zelium's
    sync_patches.py applies whole patches. A file of which one section doesn't apply is put back
    to Helium's content and left there: half of zelium's changes to a file would match neither
    Helium nor the port.
  - zelium's chromium/ files (new files only) are copied in where Helium has no file of that name.
  - with --no-build-files, the sections for BUILD.gn, *.gni and *.gn files are left out, for when
    gn gen fails on the tree with them (a target that one file defines and another names, of which
    only one applied).

Every file it changes is copied to STATE first, so `revert` puts the tree back to Helium's. Writes
a JSON report of what it applied and what it left out.

    warm_patches.py apply TREE ZELIUM_DIR STATE REPORT.json [--no-build-files]
    warm_patches.py revert TREE STATE
"""

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

BUILD_FILE_SUFFIXES = ('BUILD.gn', '.gni', '.gn')


def read_series(patches_dir):
    names = []
    for line in (patches_dir / 'series').read_text(encoding='utf-8').splitlines():
        line = line.split('#', 1)[0].strip()
        if line:
            names.append(line)
    return names


def lines_of(data):
    """The lines of data (bytes), each with its line feed: split at line feeds only"""
    start = 0
    while start < len(data):
        end = data.find(b'\n', start)
        end = len(data) if end < 0 else end + 1
        yield data[start:end]
        start = end


def sections(patch_data):
    """Yields (path, data) for each file of a git-style patch (bytes), in order. path is None for
    a section that isn't a plain text change of one file (a rename, a binary patch, a quoted
    path): those are left out, and the report names them."""
    current = []
    path = None
    header = None

    def flush():
        if current:
            yield (path if path is not None else f'(unsupported) {header}'), b''.join(current), \
                path is not None

    for line in lines_of(patch_data):
        if line.startswith(b'diff --git '):
            yield from flush()
            current = [line]
            path = None
            header = line[11:].rstrip(b'\r\n').decode('utf-8', 'replace')
            continue
        if not current:
            # A preamble before the first file (a commit message): not part of any file.
            continue
        current.append(line)
        if path is None and line.startswith(b'+++ '):
            target = line[4:].rstrip(b'\r\n').split(b'\t', 1)[0]
            if target.startswith(b'b/'):
                path = target[2:].decode('utf-8', 'surrogateescape')
            elif target == b'/dev/null':
                # A deletion: named by its --- line.
                for prev in current:
                    if prev.startswith(b'--- a/'):
                        path = prev[6:].rstrip(b'\r\n').split(b'\t', 1)[0].decode(
                            'utf-8', 'surrogateescape')
    yield from flush()


def safe_path(path):
    parts = Path(path).parts
    return path and not Path(path).is_absolute() and '..' not in parts and '\0' not in path


def run_patch(tree, text, dry_run):
    cmd = [
        'patch', '-p1', '--forward', '--fuzz=0', '--no-backup-if-mismatch', '--batch', '-s',
        '-r', '-', '-d', str(tree)
    ]
    if dry_run:
        cmd.append('--dry-run')
    result = subprocess.run(cmd, input=text, capture_output=True, check=False)
    return result.returncode == 0


class State:
    """Pristine copies of what apply changed, so that revert can restore Helium's tree"""

    def __init__(self, tree, state_dir):
        self.tree = tree
        self.dir = state_dir
        self.orig = state_dir / 'orig'
        self.index_path = state_dir / 'index.json'
        self.index = {}
        if self.index_path.exists():
            self.index = json.loads(self.index_path.read_text(encoding='utf-8'))

    def save(self, path):
        """Keeps Helium's copy of path (once); records that path was absent if it was"""
        if path in self.index:
            return
        src = self.tree / path
        if src.is_file() and not src.is_symlink():
            dst = self.orig / path
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
            self.index[path] = 'file'
        elif src.exists() or src.is_symlink():
            raise RuntimeError(f'{path} is not a regular file')
        else:
            self.index[path] = 'absent'
        self.write()

    def restore(self, path):
        kind = self.index.get(path)
        dst = self.tree / path
        if kind == 'file':
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(self.orig / path, dst)
        elif kind == 'absent':
            if dst.is_file() or dst.is_symlink():
                dst.unlink()

    def write(self):
        self.dir.mkdir(parents=True, exist_ok=True)
        tmp = self.index_path.with_suffix('.tmp')
        tmp.write_text(json.dumps(self.index, sort_keys=True), encoding='utf-8')
        os.replace(tmp, self.index_path)

    def revert_all(self):
        for path in sorted(self.index):
            self.restore(path)
        shutil.rmtree(self.dir, ignore_errors=True)


def cmd_apply(tree, zelium_dir, state_dir, report_path, no_build_files):
    patches_dir = zelium_dir / 'patches'
    state = State(tree, state_dir)
    if state.index:
        sys.exit(f'{state_dir} holds an earlier apply; revert it first')

    # path -> list of (patch name, section bytes), in series order
    files = {}
    order = []
    unsupported = []
    for name in read_series(patches_dir):
        for path, data, plain in sections((patches_dir / name).read_bytes()):
            if not plain:
                unsupported.append({'file': path, 'patches': [name],
                                    'why': 'not a plain change of one file'})
                continue
            if not safe_path(path):
                sys.exit(f'{name}: refusing the path {path!r}')
            if path not in files:
                files[path] = []
                order.append(path)
            files[path].append((name, data))

    applied, skipped = [], unsupported
    for path in order:
        patches = [name for name, _ in files[path]]
        if no_build_files and path.endswith(BUILD_FILE_SUFFIXES):
            skipped.append({'file': path, 'patches': patches, 'why': 'build file'})
            continue
        state.save(path)
        failed = None
        for name, text in files[path]:
            if not run_patch(tree, text, dry_run=True) or not run_patch(tree, text, dry_run=False):
                failed = name
                break
        if failed:
            state.restore(path)
            skipped.append({'file': path, 'patches': patches, 'why': f'{failed} does not apply'})
        else:
            applied.append({'file': path, 'patches': patches})

    # zelium's new files, where Helium has none of that name.
    overlay = zelium_dir / 'chromium'
    added, clashes = [], []
    if overlay.is_dir():
        for src in sorted(overlay.rglob('*')):
            if not src.is_file() or src.is_symlink():
                continue
            rel = src.relative_to(overlay).as_posix()
            dst = tree / rel
            if dst.exists() or dst.is_symlink():
                clashes.append(rel)
                continue
            state.save(rel)
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
            added.append(rel)

    report = {
        'no_build_files': no_build_files,
        'files_applied': len(applied),
        'files_skipped': len(skipped),
        'new_files': len(added),
        'new_files_clashing': clashes,
        'applied': applied,
        'skipped': skipped,
    }
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(json.dumps(report, indent=1, sort_keys=True) + '\n', encoding='utf-8')
    print(f'zelium for the warm-up: {len(applied)} of {len(order)} patched files applied, '
          f'{len(skipped)} left as Helium has them, {len(added)} new files'
          f'{", build files left out" if no_build_files else ""}')
    for item in skipped:
        print(f'  skipped {item["file"]}: {item["why"]}')
    for rel in clashes:
        print(f'  not copied (Helium has it): {rel}')


def main():
    args = sys.argv[1:]
    if len(args) >= 5 and args[0] == 'apply' and args[5:] in ([], ['--no-build-files']):
        cmd_apply(Path(args[1]), Path(args[2]), Path(args[3]), Path(args[4]),
                  args[5:] == ['--no-build-files'])
    elif len(args) == 3 and args[0] == 'revert':
        State(Path(args[1]), Path(args[2])).revert_all()
        print('zelium taken out of the tree again')
    else:
        sys.exit(__doc__)


if __name__ == '__main__':
    main()
