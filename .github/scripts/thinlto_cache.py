#!/usr/bin/env python3
"""The linker's ThinLTO cache from one build to the next (README.md, "ThinLTO cache").

lld keeps the native object it generated for each ThinLTO module in out/Default/thinlto-cache, as
llvmcache-<KEY>, where KEY hashes the module's bitcode, what it imports and exports, the symbol
resolutions and the code generation options (computeLTOCacheKey in llvm/lib/LTO/LTO.cpp). A link
whose modules mostly did not change reads most of them from there instead of generating them again.
This script moves those entries between builds as one archive, which the build job packs, a job
that runs no build code attests and publishes, and the next build verifies before unpacking.

It runs on the runner, never in the build container, and treats everything under build/ as data
that the build wrote: it reads regular files only, by names it checks, and never follows a link.

  salt OUT_DIR                     the digest of the link configuration, which LLVM's key does not
                                   cover in full ("FIXME: Hash more of Options"): clang's revision,
                                   the link rule, and the ldflags and libs of the browser's
                                   (zelium, or helium before zelium's rename) and chromedriver's
                                   links. An archive of another salt is not unpacked.
  restore ARCHIVE SLOT OUT_DIR     unpacks a verified archive of SLOT into OUT_DIR/thinlto-cache
                                   when its salt is the tree's
  mark OUT_DIR STATE               before a compile: sets every entry's access and modification
                                   time two days back, so that pack can tell which ones the link
                                   read (the kernel moves the access time on the first read) or
                                   wrote; STATE notes when, and whether the file system keeps
                                   access times
  pack OUT_DIR STATE ARCHIVE SLOT  archives the entries that this job's links read or wrote
  check ARCHIVE SLOT               checks an archive's format and slot (the job that attests it)
  aside OUT_DIR CHECK_DIR          the check (build-parts.yml's thinlto_check): moves the cache
                                   and the browser that the build linked with it to CHECK_DIR
  verdict CHECK_DIR OUT_DIR        once the container linked the browser again with an empty cache:
                                   compares the two binaries, and every entry the cold link wrote
                                   with the one of the same key that the build's link used; any
                                   difference means the cache changed the output

Archives are tar (zstd), a metadata member zelium-thinlto.json first, then the entries, all of
them regular files with fixed owners, modes and times. Results go to GITHUB_OUTPUT as name=value.
"""

import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import time
from pathlib import Path

FORMAT = 'zelium-thinlto-1'
META = 'zelium-thinlto.json'
CACHE_DIR = 'thinlto-cache'
ENTRY = re.compile(r'llvmcache-[0-9A-Fa-f]{40,64}')
# mark sets every entry's times this far back; an entry with a time after half of it was read or
# written since. Not further: lld prunes entries it has not read for a week (prune_after), and
# helium's and chromedriver's links run at the same time, so the one that ends first would delete
# entries that the other has yet to read.
MARK_BACK = 2 * 86400
MAX_META = 64 << 10
# The biggest archive pack writes; reapi-cache.sh fetches none bigger (thinlto_max_size).
MAX_ARCHIVE = 8 << 30
MAX_ENTRY = 4 << 30
MAX_TOTAL = 64 << 30
MAX_ENTRIES = 400000
LINK_EDGE = re.compile(rb'^build \./((?:zelium|helium|chromedriver)(?:\.unstripped)?): link ', re.M)
# The browser's binary: zelium since zelium's branding patch of 2026-12-18, Helium's name before.
BROWSERS = ('zelium', 'helium')
LINK_VARS = re.compile(rb'^  (ldflags|libs) = (.*)$')
SLOT = re.compile(r'[A-Za-z0-9_.-]{1,64}')


class Refused(Exception):
    """The input is not what this script writes, or not of this tree"""


def output(**values):
    path = os.environ.get('GITHUB_OUTPUT')
    lines = ''.join(f'{key}={value}\n' for key, value in values.items())
    if path:
        with open(path, 'a', encoding='utf-8') as stream:
            stream.write(lines)
    sys.stdout.write(lines)


def read_regular(path, limit):
    """The bytes of a regular file, opened without following a link, at most limit of them"""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Refused(f'{path} is not a regular file')
        with os.fdopen(fd, 'rb', closefd=False) as stream:
            data = stream.read(limit + 1)
    finally:
        os.close(fd)
    if len(data) > limit:
        raise Refused(f'{path} is over {limit} bytes')
    return data


def real_dir(path):
    """Whether path is a directory and not a link to one"""
    try:
        return stat.S_ISDIR(os.lstat(path).st_mode)
    except FileNotFoundError:
        return False


def salt(out_dir):
    out_dir = Path(out_dir)
    src_dir = out_dir.parent.parent
    key = os.environ.get('HELIUM_KEY', '')
    if not re.fullmatch(r'[0-9]{1,4}(?:\.[0-9]{1,4}){3}-[0-9a-f]{12}', key):
        raise Refused('missing or invalid Helium version and revision')
    digest = hashlib.sha256(b'zelium-thinlto-salt-2\0')
    digest.update(key.encode() + b'\0')
    digest.update(
        read_regular(src_dir / 'third_party/llvm-build/Release+Asserts/cr_build_revision', 4096))
    digest.update(b'\0')

    toolchain = read_regular(out_dir / 'toolchain.ninja', 1 << 30)
    rule = re.search(rb'^rule link\n((?:  .*\n)+)', toolchain, re.M)
    if not rule:
        raise Refused('toolchain.ninja has no link rule')
    digest.update(rule.group(1))

    edges = {}
    for root, dirs, files in os.walk(out_dir / 'obj', followlinks=False):
        dirs.sort()
        for name in sorted(files):
            if not name.endswith('.ninja'):
                continue
            path = Path(root) / name
            if not stat.S_ISREG(os.lstat(path).st_mode):
                continue
            data = read_regular(path, 256 << 20)
            for edge in LINK_EDGE.finditer(data):
                target = edge.group(1).decode()
                if target in edges:
                    raise Refused(f'two link edges for {target}')
                values = {}
                for line in data[edge.end():].split(b'\n')[1:]:
                    if not line.startswith(b'  '):
                        break
                    match = LINK_VARS.match(line)
                    if match:
                        values[match.group(1)] = match.group(2)
                edges[target] = values
    if not any(target.startswith(BROWSERS) for target in edges):
        raise Refused('no link edge for the browser (zelium or helium) in out/Default/obj')
    for target in sorted(edges):
        digest.update(target.encode() + b'\0')
        for key in (b'ldflags', b'libs'):
            digest.update(key + b'=' + edges[target].get(key, b'') + b'\0')
    return digest.hexdigest()


def cache_entries(cache_dir):
    """Regular files of the cache directory named as lld names them, by name"""
    if not real_dir(cache_dir):
        return {}
    entries = {}
    with os.scandir(cache_dir) as listing:
        for entry in listing:
            if ENTRY.fullmatch(entry.name) and entry.is_file(follow_symlinks=False):
                entries[entry.name] = entry.stat(follow_symlinks=False)
    return entries


def mark(out_dir, state):
    """Sets the times of every entry MARK_BACK back, once the file system shows that it keeps
    access times; with noatime, pack could not tell the entries the link read from unused ones,
    so then it takes them all.

    Every part of a build marks again: unpacking the tree sets every access time to that moment.
    So when chromedriver links in one part and helium in a later one, the archive holds helium's
    entries alone, and the next build links chromedriver without the cache once."""
    cache_dir = Path(out_dir) / CACHE_DIR
    entries = cache_entries(cache_dir)
    now = time.time()
    back = now - MARK_BACK
    mode = 'atime'
    if entries:
        probe = cache_dir / next(iter(sorted(entries)))
        os.utime(probe, (back, back), follow_symlinks=False)
        with open(probe, 'rb') as stream:
            stream.read(1)
        if os.lstat(probe).st_atime <= now - MARK_BACK / 2:
            mode = 'all'
        for name in entries:
            if mode == 'atime':
                os.utime(cache_dir / name, (back, back), follow_symlinks=False)
            else:
                os.utime(cache_dir / name, (now, now), follow_symlinks=False)
    Path(state).write_text(json.dumps({'mode': mode, 'entries': len(entries),
                                       'touched_after': now - MARK_BACK / 2}) + '\n')
    print(f'{len(entries)} ThinLTO cache entries marked ({mode})')
    output(mode=mode, entries=len(entries))


def tarinfo(name, size):
    info = tarfile.TarInfo(name)
    info.size = size
    info.mode = 0o644
    info.mtime = 0
    info.uid = info.gid = 0
    info.uname = info.gname = ''
    return info


def write_archive(archive, slot, salt_digest, cache_dir, names):
    total = sum(os.lstat(cache_dir / name).st_size for name in names) if names else 0
    meta = json.dumps({
        'format': FORMAT,
        'slot': slot,
        'salt': salt_digest,
        'entries': len(names),
        'bytes': total,
    }, sort_keys=True).encode() + b'\n'
    archive = Path(archive)
    archive.parent.mkdir(parents=True, exist_ok=True)
    partial = archive.with_name(archive.name + '.partial')
    with open(partial, 'wb') as out:
        zstd = subprocess.Popen(['zstd', '-q', '-T0', '-3', '-c'], stdin=subprocess.PIPE,
                                stdout=out)
        try:
            with tarfile.open(fileobj=zstd.stdin, mode='w|', format=tarfile.PAX_FORMAT) as tar:
                tar.addfile(tarinfo(META, len(meta)), fileobj=_Bytes(meta))
                for name in names:
                    fd = os.open(cache_dir / name, os.O_RDONLY | os.O_NOFOLLOW)
                    with os.fdopen(fd, 'rb') as stream:
                        info = os.fstat(stream.fileno())
                        if not stat.S_ISREG(info.st_mode):
                            raise Refused(f'{name} is not a regular file')
                        tar.addfile(tarinfo(name, info.st_size), fileobj=stream)
        finally:
            zstd.stdin.close()
            if zstd.wait() != 0:
                raise Refused('zstd failed')
    partial.replace(archive)
    return total


class _Bytes:
    def __init__(self, data):
        self.data, self.offset = data, 0

    def read(self, size=-1):
        end = len(self.data) if size < 0 else self.offset + size
        chunk = self.data[self.offset:end]
        self.offset += len(chunk)
        return chunk


def pack(out_dir, state, archive, slot):
    cache_dir = Path(out_dir) / CACHE_DIR
    try:
        marked = json.loads(Path(state).read_text())
        mode, after = marked['mode'], float(marked['touched_after'])
    except (OSError, ValueError, KeyError, TypeError):
        mode, after = 'all', 0.0
    entries = cache_entries(cache_dir)
    if mode == 'atime':
        used = sorted(name for name, info in entries.items()
                      if max(info.st_atime, info.st_mtime) > after)
        hits = sum(1 for name in used if entries[name].st_mtime <= after)
    else:
        used = sorted(entries)
        hits = -1
    if len(used) > MAX_ENTRIES:
        raise Refused(f'{len(used)} entries, over {MAX_ENTRIES}')
    print(f'{len(entries)} entries in {cache_dir}; {len(used)} read or written by this job'
          + (f' ({hits} read from the restored cache)' if hits >= 0 else ''))
    if not used:
        output(entries=0, hits=max(hits, 0), bytes=0, sha256='')
        return
    total = write_archive(archive, slot, salt(out_dir), cache_dir, used)
    size = os.path.getsize(archive)
    if size > MAX_ARCHIVE:
        os.remove(archive)
        raise Refused(f'the archive is {size} bytes, over {MAX_ARCHIVE}: not published')
    digest = hashlib.sha256()
    with open(archive, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    print(f'{archive}: {size} bytes, {total} unpacked')
    output(entries=len(used), hits=max(hits, 0), bytes=total, sha256=digest.hexdigest())


def read_archive(archive, slot, on_meta=None, on_entry=None):
    """Streams an archive and checks it on the way: the metadata member first, then only regular
    files named as lld names its entries, each once, as many as the metadata says. on_meta(meta)
    may return False to stop after the metadata; on_entry(name, stream, size) gets each entry."""
    zstd = subprocess.Popen(['zstd', '-q', '-d', '-c', '--', str(archive)], stdout=subprocess.PIPE)
    try:
        with tarfile.open(fileobj=zstd.stdout, mode='r|') as tar:
            meta = None
            seen = set()
            total = 0
            for member in tar:
                if meta is None:
                    if (member.name != META or not member.isreg() or member.issparse()
                            or member.size > MAX_META):
                        raise Refused(f'the archive does not start with {META}')
                    meta = json.loads(tar.extractfile(member).read())
                    if not isinstance(meta, dict) or meta.get('format') != FORMAT:
                        raise Refused(f'the archive is not {FORMAT}')
                    if meta.get('slot') != slot:
                        raise Refused(f'the archive is of slot {meta.get("slot")!r}, not {slot!r}')
                    for key in ('entries', 'bytes'):
                        if not isinstance(meta.get(key), int) or meta[key] < 0:
                            raise Refused(f'the archive\'s {key} is not a count')
                    if not re.fullmatch(r'[0-9a-f]{64}', str(meta.get('salt'))):
                        raise Refused('the archive has no salt')
                    if meta['entries'] > MAX_ENTRIES or meta['bytes'] > MAX_TOTAL:
                        raise Refused('the archive is too big')
                    if on_meta is not None and on_meta(meta) is False:
                        return meta
                    continue
                if not member.isreg() or member.issparse() or not ENTRY.fullmatch(member.name):
                    raise Refused(f'unexpected member {member.name!r} in the archive')
                if member.name in seen:
                    raise Refused(f'{member.name} is twice in the archive')
                if member.size > MAX_ENTRY:
                    raise Refused(f'{member.name} is over {MAX_ENTRY} bytes')
                seen.add(member.name)
                total += member.size
                if len(seen) > meta['entries'] or total > meta['bytes']:
                    raise Refused('the archive holds more than its metadata says')
                if on_entry is not None:
                    on_entry(member.name, tar.extractfile(member), member.size)
            if meta is None:
                raise Refused('the archive is empty')
            if len(seen) != meta['entries'] or total != meta['bytes']:
                raise Refused('the archive holds less than its metadata says')
            return meta
    except (tarfile.TarError, ValueError, UnicodeDecodeError) as error:
        raise Refused(f'not a readable archive: {error}') from error
    finally:
        zstd.stdout.close()
        zstd.kill()
        zstd.wait()


def check(archive, slot):
    meta = read_archive(archive, slot)
    print(f'{archive}: {meta["entries"]} entries, {meta["bytes"]} bytes, slot {slot}')
    output(entries=meta['entries'], bytes=meta['bytes'])


def restore(archive, slot, out_dir):
    out_dir = Path(out_dir)
    cache_dir = out_dir / CACHE_DIR
    staging = out_dir / (CACHE_DIR + '.restore')
    if not real_dir(out_dir):
        raise Refused(f'{out_dir} is not a directory')
    if os.path.lexists(cache_dir) and not real_dir(cache_dir):
        raise Refused(f'{cache_dir} is not a directory')
    current = salt(out_dir)
    if os.path.lexists(staging):
        shutil.rmtree(staging)  # refuses a link
    staging.mkdir()
    state = {}

    def on_meta(meta):
        state['meta'] = meta
        return meta['salt'] == current

    def on_entry(name, stream, size):
        fd = os.open(staging / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
        with os.fdopen(fd, 'wb') as out:
            shutil.copyfileobj(stream, out, 1 << 20)
            if out.tell() != size:
                raise Refused(f'{name} is cut short')

    try:
        meta = read_archive(archive, slot, on_meta, on_entry)
        if meta['salt'] != current:
            print(f'Not restored: the archive was linked with another configuration (salt '
                  f'{meta["salt"][:12]}, this tree {current[:12]})')
            output(status='stale', restored=0)
            return
        # No partial restore can leave foreign objects behind for a fresh link.
        names = os.listdir(staging)
        os.replace(staging, cache_dir)
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    print(f'Restored {len(names)} ThinLTO cache entries ({meta["bytes"]} bytes) into {cache_dir}')
    output(status='restored', restored=len(names))


def browser_name(directory):
    """The browser binary's name in directory: the first of BROWSERS there, else the first"""
    for name in BROWSERS:
        if os.path.lexists(directory / name):
            return name
    return BROWSERS[0]


def aside(out_dir, check_dir):
    out_dir, check_dir = Path(out_dir), Path(check_dir)
    cache_dir = out_dir / CACHE_DIR
    name = browser_name(out_dir)
    binary = out_dir / name
    if not real_dir(cache_dir):
        raise Refused(f'{cache_dir} is not a directory')
    if not os.path.lexists(binary) or not stat.S_ISREG(os.lstat(binary).st_mode):
        raise Refused(f'{binary} is not a regular file')
    check_dir.mkdir()
    cache_dir.rename(check_dir / 'warm')
    binary.rename(check_dir / name)
    print(f'Set aside {len(cache_entries(check_dir / "warm"))} entries and {name} in {check_dir}')


def verdict(check_dir, out_dir):
    check_dir, out_dir = Path(check_dir), Path(out_dir)
    differ = compare(check_dir / 'warm', out_dir / CACHE_DIR)
    name = browser_name(check_dir)
    binary = out_dir / name
    if not os.path.lexists(binary) or not stat.S_ISREG(os.lstat(binary).st_mode):
        raise Refused(f'{binary} is not a regular file')
    same_binary = filecmp_regular(check_dir / name, binary)
    print(f'{name}: ' + ('identical' if same_binary else 'DIFFERS') + ' with and without the cache')
    result = 'identical' if same_binary and not differ else 'differ'
    output(result=result, binary='identical' if same_binary else 'differ')
    return 0


def compare(warm_dir, cold_dir):
    """Every entry of the link without the cache (cold) against the one of the same key that the
    link with the cache used or wrote (warm)."""
    warm, cold = cache_entries(warm_dir), cache_entries(cold_dir)
    same, differ, missing = 0, [], []
    for name in sorted(cold):
        if name not in warm:
            missing.append(name)
            continue
        if filecmp_regular(Path(warm_dir) / name, Path(cold_dir) / name):
            same += 1
        else:
            differ.append(name)
    print(f'{len(cold)} entries without the cache, {len(warm)} with it: {same} identical, '
          f'{len(differ)} differ, {len(missing)} only without the cache')
    for name in differ[:50]:
        print(f'DIFFERS: {name}')
    output(identical=same, differ=len(differ), missing=len(missing))
    return 1 if differ or missing or not cold else 0


def filecmp_regular(left, right):
    with open(left, 'rb') as a, open(right, 'rb') as b:
        if os.fstat(a.fileno()).st_size != os.fstat(b.fileno()).st_size:
            return False
        while True:
            x, y = a.read(1 << 20), b.read(1 << 20)
            if x != y:
                return False
            if not x:
                return True


def escape(message):
    """A workflow command's message: names under build/ come from the build, and a line break in
    one must not start a command of its own."""
    return message.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A')


def main(argv):
    commands = {
        'salt': (1, lambda out_dir: print(salt(out_dir))),
        'mark': (2, mark),
        'pack': (4, pack),
        'check': (2, check),
        'restore': (3, restore),
        'aside': (2, aside),
        'verdict': (2, verdict),
    }
    if len(argv) < 2 or argv[1] not in commands or len(argv) - 2 != commands[argv[1]][0]:
        print(__doc__, file=sys.stderr)
        return 2
    args = argv[2:]
    if argv[1] in ('pack', 'check', 'restore'):
        slot = args[3] if argv[1] == 'pack' else args[1]
        if not SLOT.fullmatch(slot):
            print(f'invalid slot {slot!r}', file=sys.stderr)
            return 2
    try:
        return commands[argv[1]][1](*args) or 0
    except Refused as error:
        print(f'::warning title=ThinLTO cache::{escape(str(error))}')
        return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
