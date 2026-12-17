#!/usr/bin/env python3
"""Picks one shard's share of the compiles that the remote cache holds, for the cache warm-up.

    siso query graph -C out/Default | warm_targets.py SHARD SHARDS TARGETS STATS.json

Reads the build graph (`siso query graph`, JSON Lines) on stdin, takes every step that chrome and
chromedriver (what a release build builds) need, and keeps the C/C++ compiles among them: the
steps that siso looks up in the remote cache (build/config/siso/clang_unix.star: a rule named
cc, cxx, cxx_module, objc or objcxx, with or without a toolchain prefix, that runs Chromium's
clang). Links, Rust and the generators are never cached, so a warm-up doesn't ask for them;
siso still runs the generators that this shard's compiles need.

A compile belongs to shard (sha256(output path) mod SHARDS) + 1: the same file is in the same
shard on every Helium, the shards never overlap, and with tens of thousands of compiles each
shard's share of the work comes out within a few per cent of the others'. Writes this shard's
outputs to TARGETS, one per line, and the sizes of all shards (compiles and bytes of source) to
STATS.
"""

import hashlib
import json
import os
import re
import sys

ROOTS = ('chrome', 'chromedriver')
COMPILE_RULE = re.compile(r'(.*_)?(cc|cxx|cxx_module|objc|objcxx)')
CLANG = '../../third_party/llvm-build/Release+Asserts/bin/clang'


def shard_of(output, shards):
    return int.from_bytes(hashlib.sha256(output.encode()).digest()[:8], 'big') % shards + 1


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    shard, shards = int(sys.argv[1]), int(sys.argv[2])
    targets_path, stats_path = sys.argv[3], sys.argv[4]
    if not 1 <= shard <= shards <= 64:
        sys.exit(f'shard {shard} of {shards}: want 1 <= SHARD <= SHARDS <= 64')

    edges = {}
    for line in sys.stdin:
        step = json.loads(line)
        edge = (step['rule'], step.get('command', ''), step.get('inputs', []),
                step.get('implicit_inputs', []), step.get('order_only_inputs', []))
        edges[step['output']] = edge
        for extra in step.get('extra_outputs', []):
            edges[extra] = edge

    missing = [root for root in ROOTS if root not in edges]
    if missing:
        sys.exit(f'the build graph has no {", ".join(missing)}')

    seen = set()
    stack = list(ROOTS)
    while stack:
        node = stack.pop()
        if node in seen:
            continue
        seen.add(node)
        edge = edges.get(node)
        if edge:
            for inputs in edge[2:]:
                stack.extend(x for x in inputs if x not in seen)

    compiles = sorted(
        node for node in seen if node in edges and COMPILE_RULE.fullmatch(edges[node][0])
        and edges[node][1].startswith(CLANG))
    if not compiles:
        sys.exit('no compiles in the build graph of chrome and chromedriver')

    counts = [0] * shards
    source_bytes = [0] * shards
    mine = []
    for output in compiles:
        n = shard_of(output, shards)
        counts[n - 1] += 1
        inputs = edges[output][2]
        if inputs:
            try:
                source_bytes[n - 1] += os.path.getsize(inputs[0])
            except OSError:
                pass  # a generated source, not there yet
        if n == shard:
            mine.append(output)

    with open(targets_path, 'w', encoding='utf-8') as f:
        f.writelines(f'{output}\n' for output in mine)
    stats = {
        'shard': shard,
        'shards': shards,
        'steps': len(seen),
        'compiles': len(compiles),
        'shard_compiles': counts,
        'shard_source_bytes': source_bytes,
    }
    with open(stats_path, 'w', encoding='utf-8') as f:
        json.dump(stats, f, sort_keys=True)
        f.write('\n')
    print(f'{len(compiles)} compiles in the {len(seen)} steps of {" and ".join(ROOTS)}; '
          f'shard {shard} of {shards} takes {len(mine)}')
    print('compiles per shard: ' + ' '.join(str(c) for c in counts))


if __name__ == '__main__':
    main()
