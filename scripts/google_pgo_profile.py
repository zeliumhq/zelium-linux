#!/usr/bin/env python3
"""Downloads a PGO profile of Google's official Chrome builds.

    google_pgo_profile.py NAME OUTPUT

NAME is the profile that chrome/build/linux.pgo.txt of the Chromium tree names, the one an
official Chrome build of that Chromium version uses. The public chromium-optimization-profiles
bucket stores it gzipped: it is downloaded as stored, checked against the MD5 that the bucket
sends in x-goog-hash, unpacked (gzip checks its own CRC) and checked to be an indexed LLVM profile
before it is moved to OUTPUT. An OUTPUT that already holds a profile is kept.

Exits 1 with a message when the profile can't be fetched or isn't one.
ZELIUM_GOOGLE_PGO_URL replaces the bucket's URL (for tests).
"""

import base64
import gzip
import hashlib
import http.client
import os
import re
import shutil
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

URL = os.environ.get('ZELIUM_GOOGLE_PGO_URL',
                     'https://storage.googleapis.com/chromium-optimization-profiles/pgo_profiles')

# The first bytes of an indexed LLVM profile: IndexedInstrProf::Magic in
# llvm/include/llvm/ProfileData/InstrProf.h, little-endian.
MAGIC = b'\xfflprofi\x81'

NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]*\.profdata')

CHUNK = 1 << 20


class Failure(Exception):
    """The profile can't be used; the message says why"""


def is_profile(path):
    """Whether path is a non-empty indexed LLVM profile"""
    try:
        with open(path, 'rb') as file:
            return file.read(len(MAGIC)) == MAGIC
    except OSError:
        return False


def expected_md5(headers):
    """The base64 MD5 of the stored object from its x-goog-hash headers, or None"""
    for header in headers.get_all('x-goog-hash') or []:
        for part in header.split(','):
            key, _, value = part.strip().partition('=')
            if key == 'md5' and value:
                return value
    return None


def download(url, target, timeout=60, retries=5):
    """Saves the object at url to target as it is stored and checks its MD5; returns its response
    headers. Tries again, 5 s, 10 s, 20 s... apart, when the network, the server or the MD5 fails"""
    # Asking for gzip keeps the bucket from unpacking the object on the way, so that the bytes
    # received are the ones x-goog-hash describes.
    request = urllib.request.Request(url, headers={'Accept-Encoding': 'gzip'})

    for attempt in range(retries):
        last = attempt == retries - 1
        try:
            md5 = hashlib.md5()
            with urllib.request.urlopen(request, timeout=timeout) as response, \
                    open(target, 'wb') as out:
                while chunk := response.read(CHUNK):
                    md5.update(chunk)
                    out.write(chunk)
                headers = response.headers
        except urllib.error.HTTPError as error:
            # A missing object stays missing; the server's own errors, a timeout and a rate limit
            # are worth another try.
            if (error.code < 500 and error.code not in (408, 429)) or last:
                raise Failure(f'{url}: HTTP {error.code} {error.reason}') from error
            problem = f'HTTP {error.code} {error.reason}'
        except (OSError, http.client.HTTPException) as error:
            if last:
                raise Failure(f'{url}: {error}') from error
            problem = str(error)
        else:
            want = expected_md5(headers)
            if want is None:
                raise Failure(f'{url}: the response has no MD5 to check it against')
            got = base64.b64encode(md5.digest()).decode()
            if got == want:
                return headers
            # A download that broke off without an error comes out short.
            if last:
                raise Failure(f'{url}: MD5 {got} instead of {want}')
            problem = f'MD5 {got} instead of {want}'

        delay = 5 * 2**attempt
        print(f'{url}: {problem}; trying again in {delay} s', file=sys.stderr)
        time.sleep(delay)

    raise AssertionError('unreachable')


def unpack(source, target, encoding):
    """Writes the profile in source, gzipped if encoding says so, to target"""
    try:
        with (gzip.open(source, 'rb') if encoding == 'gzip' else open(source, 'rb')) as data, \
                open(target, 'wb') as out:
            shutil.copyfileobj(data, out, CHUNK)
    except (OSError, EOFError, gzip.BadGzipFile) as error:
        raise Failure(f'could not unpack the profile: {error}') from error


def fetch(name, output):
    """Downloads the profile name to output"""
    if not NAME.fullmatch(name):
        raise Failure(f'{name!r} is not the name of a profile')
    if is_profile(output):
        print(f"google's pgo profile {name} is already at {output}")
        return

    output.parent.mkdir(parents=True, exist_ok=True)
    url = f'{URL.rstrip("/")}/{name}'
    with tempfile.TemporaryDirectory(dir=output.parent, prefix='.google-pgo-') as tmp:
        stored = Path(tmp) / 'stored'
        unpacked = Path(tmp) / name

        headers = download(url, stored)
        unpack(stored, unpacked, headers.get('Content-Encoding', '').strip().lower())
        if not is_profile(unpacked):
            raise Failure(f'{url} is not an indexed LLVM profile')

        unpacked.replace(output)

    print(f"google's pgo profile {name}, {output.stat().st_size} bytes, MD5 checked")


def main():
    """CLI entrypoint"""
    if len(sys.argv) != 3 or sys.argv[1].startswith('-'):
        print(__doc__.strip(), file=sys.stderr)
        return 2

    try:
        fetch(sys.argv[1], Path(sys.argv[2]))
    except Failure as error:
        print(f'no google pgo profile: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
