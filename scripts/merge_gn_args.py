#!/usr/bin/env python3
"""Merges GN args files into one args.gn on stdout.

    merge_gn_args.py FILE...

A later file overrides an earlier one's value for the same arg: GN refuses a second assignment, so
the files can't simply be concatenated. Only `name = value` lines on one line each are supported,
which is all that Helium's and zelium's flag files hold; a comment runs from # to the line's end.
"""

import sys


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)

    args = {}
    for path in sys.argv[1:]:
        with open(path, encoding='utf-8') as file:
            for number, line in enumerate(file, 1):
                line = line.split('#', 1)[0].strip()
                if not line:
                    continue
                key, sep, value = line.partition('=')
                if not sep or not key.strip() or not value.strip():
                    sys.exit(f'{path}:{number}: expected "name = value"')
                # Re-inserted, so the arg moves to where its final value came from.
                args.pop(key.strip(), None)
                args[key.strip()] = value.strip()

    sys.stdout.write(''.join(f'{key} = {value}\n' for key, value in args.items()))


if __name__ == '__main__':
    main()
