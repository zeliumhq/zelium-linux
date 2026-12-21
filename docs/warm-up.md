# Cache warm-up for a new Helium

A new Helium release changes Chromium, Helium's patches or both, and the remote compile cache
then holds next to nothing the official build can use: a cold official build takes about 12 hours
in two or three chained parts, a warm one about 1 h 24 min in one part (run 49997723178: 46 731
hits, 99.3 %). The warm-up fills the cache for the new Helium while zelium is still being ported
to it, so that the official build of the ported zelium starts warm.

```
new imputnet/helium-linux release
  └─ dispatch warm-helium-cache.yml on main, helium-tag=A.B.C.D
       check ── prep (≈40 min) ── shard 1..12 (compile ≤ 5 h 15 min, publish) ── summary, cleanup
meanwhile: zelium is ported to the release, then the official build.yml runs on the warm cache
```

Run it by hand with:

```sh
gh workflow run warm-helium-cache.yml -R zeliumhq/zelium-linux --ref main -f helium-tag=0.23.3.1
```

## What it compiles

The compile commands have to come out byte for byte as in the official build, or their action
digests differ and nothing hits: the same builder image, absolute paths (`/repo/build/src`),
GN args (Helium's `flags.linux.gn`, `flags.zelium.gn`, `use_remoteexec=true`) and PGO profile
(Helium's profile for the Chromium version, which `utils/pgo_profile.py` picks the same way for
both). prep builds the tree like the official prepare step (`prepare_tree_warm` in
`scripts/shared.sh`) from:

- zelium at the commit this repository pins (what official builds of `main` write to the cache
  anyway, so the warm-up compiles no code that a write build wouldn't), with
- `zelium/helium-linux` replaced by the release's tag, at the commit the check job resolved it to
  (`.github/scripts/warm-sources.sh`).

zelium's patches don't all apply to a new Helium. zelium's `warm apply` (`ci/zelium_ci/warm` in
zelium's CI package) applies them file by
file: every section of `patches/series` that touches a file, in order, with `--fuzz=0`; when any of
them fails, the file stays Helium's. zelium's new files (its `chromium/` overlay) are copied where
Helium has none. If `gn gen` fails with that, it tries again without zelium's changes to build
files, then with Helium alone (`build/warm-variant`: `full`, `no-build-files` or `helium`). Then
the branding, the domain substitution, the translations and the official `gn gen`.

Why zelium and not pristine Helium, measured on the compile graph of `chrome` and `chromedriver`
(47 147 compiles) for 0.23.0.1 → 0.23.3.1, counting a compile as changed when any of its inputs
or generated inputs depends on a file zelium changes:

| Variant | Compiles that differ from the ported build | Expected hits |
|---|---:|---:|
| Pristine Helium | 3 259 | 93.1 % |
| zelium file by file at `--fuzz=0` (316 of 331 files, 15 kept as Helium's) | 259–293 | 99.4–99.5 % |

Pristine Helium misses wherever zelium touches a widely included header (`url_constants.h`,
`chrome_color_id.h`, `pref_names.h`, `browser_view.h`) or grit's resource IDs. File by file, only
the compiles that include a file whose patch didn't apply, or that the port changes anyway, miss.

## Shards

`siso query graph` lists every step; zelium's `warm pick` keeps the closure of `chrome` and
`chromedriver`, takes the remote-cacheable compiles (siso's `clang_unix.star` rules: C, C++,
Objective-C, with clang from `third_party/llvm-build`) and gives each to shard
`sha256(output path) mod shards + 1`. The split doesn't depend on the order of the graph or on
other targets, so it's stable across runs and disjoint, and with ~47 000 compiles the shards come
out within a few per cent of each other (12 shards: 3 765 to 4 030 compiles, −4 % to +3 % of the
mean; 8: ±2 %). Each shard asks siso for its compiles' outputs only (`-k 0`, so a
compile broken by a half-applied zelium doesn't stop the rest), in runs of at most 1 MB of
arguments; codegen steps they need run in every shard, locally.

Limits it keeps to: the free plan runs at most 20 jobs at a time across the whole `zeliumhq`
organization (every repository together); jobs over that wait in a queue, they don't fail. The
default of 12 shards (`shards`, 1 to 16) leaves room for a Windows build and pull requests; when a
Windows warm-up runs at the same time (both are dispatched for the same release), the two should
stay under about 18 together. Each shard costs ~30 minutes of fixed work (downloading and unpacking
the tree, the codegen steps its compiles need), so past ~12 shards more runners save little.
`ubuntu-latest` has 4 cores and 16 GB (swap is added as in the official build); each shard is one
runner, one proxy, one upstream connection pool, far below the cache server's per-client
connection limit. A shard stops compiling 5 h 15 min into its job and still publishes what it
compiled.

## Manifests, signers and slots

Each shard takes the tree prep reported (its SHA-256, with the builder image's) and writes through
`reapi-trust-proxy` in write mode (zelium's `cache run`, which builds the proxy in the job) to its
own slot,
`linux-x86_64-official.helium-<key>.shard-<n>`, where the key is the Helium version and the first
12 hex digits of the helium-linux commit it compiled (`0.23.3.1-83f1451d2e01`; the check job's
summary shows it). With the cache's epoch `ZELIUM_CACHE_MIN_EPOCH` above 0 the platform slot
carries it, as the official build's does: `linux-x86_64-official_e<N>.helium-<key>.shard-<n>`.
It starts from that slot's manifest, so a second run of the same release picks up where the
first stopped. Its `publish` job (GitHub-hosted,
no build code, `id-token` and `attestations: write`, main only) checks, attests and publishes the
manifest exactly like `build-parts.yml`'s `cache_part` jobs, so the signer of warm-up manifests is
`warm-helium-shard.yml`:

```sh
gh attestation verify ac.zst --repo zeliumhq/zelium-linux \
    --signer-workflow zeliumhq/zelium-linux/.github/workflows/warm-helium-shard.yml@refs/heads/main \
    --source-ref refs/heads/main --deny-self-hosted-runners
```

The official build's parts read `HELIUM_VERSION` and `HELIUM_LINUX_COMMIT` from
`build/release.env` (as data), and `cache run` (`--warm-key`) pulls the slots
`<slot>.helium-<key>.shard-1` to `-16`, verifies each against that signer, and hands the ones that
pass to the proxy with `-load-ac-slot SLOT=PATH`. The commit in the key means that only a warm-up
of exactly the Helium the build compiles counts: if the release's tag moves after a warm-up, the
build ignores what that warm-up compiled. The proxy loads such a manifest only if its slot is the build's slot
or under it (`<slot>.…`) and the manifest carries exactly that slot, so neither signer can stand
in for the other: a build's own slot accepts only `build-parts.yml`, a warm-up slot only
`warm-helium-shard.yml`. Missing or unverified warm-up manifests just mean fewer hits; if the
proxy refuses them, the build starts without them as before.

Generations and eviction: a loaded manifest's entries keep their `last_gen`; the build's new
generation is one past the highest loaded, and only entries it hits move up to it. Warm-up
manifests start at generation 1, so at the proxy's cap (`-max-ac-entries`, 250 000) the warm-up
entries nobody used go first, before any of the build's own. The build's manifest then carries the
warm-up entries it used (and the others while there is room), attested by `build-parts.yml`, and
the next build of that Helium no longer needs the warm-up's slots.

## Reading a run

The summary job shows, per shard: status (`completed` or `timeout`), compiles, cache hits and
misses, cache writes, rejected writes, upstream errors, bytes uploaded and whether its manifest was
attested and published. prep's summary shows the variant, the PGO profile's digest and which of
zelium's files were kept as Helium's (also in the `warm-prep-report` artifact). The tree and the
builder image are deleted once every shard succeeded. Until then (for a day), "Re-run failed jobs"
runs a failed shard again; after that, run the workflow again, which starts from what the shards
published.

`cache-check.yml` starts and stops the cache as a build part would, without compiling: with
`warm-key` it shows whether the warm-up's manifests verify and load, before the official build
needs them.

## The development build's warm-up (profile dev)

`profile=dev` warms the cache for zelium's development build instead: `flags.dev.gn`, built in
`out/Dev` the way zelium's `scripts/build` builds it (zelium's `docs/development.md`). A
development build of the same zelium and Helium that reads the cache then takes its compiles from
there instead of compiling Chromium from scratch. Run it once the zelium this repository pins is
on the release, after that release's official warm-up and build, so that the two don't compete for
the organization's job slots:

```sh
gh workflow run warm-helium-cache.yml -R zeliumhq/zelium-linux --ref main \
    -f helium-tag=0.23.4.1 -f profile=dev -f shards=12
```

prep fails at once when the pinned zelium's `helium-linux` is not at the release's commit. An
action's digest covers the compile command, the build directory's name and every input, so prep
(`prepare_tree_dev` in `scripts/shared.sh`) makes the tree that `scripts/build` makes, not the
official one:

- every patch of zelium, strictly (`scripts/sync_patches.py`, `--fuzz=0`), with its `chromium/`
  files, branding and translations, and no domain substitution, which rewrites thousands of
  Chromium's sources;
- no PGO profile;
- `scripts/build`'s GN args, Helium's `flags.gn`, `flags.linux.gn` and zelium's `flags.dev.gn`
  merged in first-set order as `name=value` (`gn-args --order first --style compact`), with
  `use_remoteexec=true` after them. It changes no compile command, and siso looks nothing up
  without it. Checked on 2026-12-21 with `gn gen` of the development build's args with and
  without it: every `obj/` ninja file came out the same, and only TypeScript steps got more
  declared inputs;
- `out/Dev`, the build directory `scripts/build` uses.

The development build's compile commands name files relative to `out/Dev` only, so the tree's
own path does not matter: on 2026-12-21 no C or C++ flag in its ninja files and no generated C or
C++ source of a finished development build held the tree's absolute path. The shards compile
`chrome`, the one target `scripts/build` builds, and publish to
`linux-x86_64-dev[_e<N>].helium-<key>.shard-<n>`, signed by `warm-helium-shard.yml` like the
official warm-up's. No official build loads them: a build loads warm-up slots under its own slot
only (`linux-x86_64-official…`).

A development build reads them as a build part reads its own: `cache pull-manifests --platform
linux --mode read --slot linux-x86_64-dev --warm-key <key>` (zelium's CI package) pulls the
shards' manifests and verifies each with `gh attestation verify`, `reapi-trust-proxy serve
-expected-slot linux-x86_64-dev -load-ac-slot SLOT=PATH …` serves the verified ones without
`-allow-write`, and siso gets the read-mode flags of zelium's `siso.flags` against it: the shards'
own without `-re_cache_enable_write` (`-reapi_instance=default_instance`,
`-config=zelium-generators`, `-re_exec_enable=false`), and `-local_jobs` for its own compiles,
since autoninja passes `-j` on as `-remote_jobs` once `use_remoteexec` is set. The key is the
Helium version and the first 12 hex digits of the helium-linux commit, as for the official
warm-up.

## Porting it to another platform

Everything platform-specific is in four places; the rest carries over as it is:

1. Sources: `warm-sources.sh` swaps the platform repository (here `helium-linux`) for the release's
   tag and checks the commit; the version check after prep compares `release.env`'s
   `HELIUM_VERSION` and the platform commit with the request.
2. Tree: `prepare_tree_warm` is the platform's prepare step with `zelium_patches` replaced by
   `warm_zelium` (zelium's `warm apply`, which is platform-neutral) and branding and
   translations allowed to fail. Keep the platform's PGO, GN args and absolute paths.
3. Targets: `warm pick --platform` takes the platform's root targets and its remote compile rules and
   compiler path (on Windows `clang-cl` and siso's `clang_win.star` rules, `.obj` outputs).
4. Slots and signer: `<platform slot>.helium-<version>-<commit>.shard-<n>` (the platform
   repository's commit), attested by the platform's
   shard workflow; the official build verifies the warm-up's slots against that workflow, and the
   proxy (zelium main) already supports `-load-ac-slot`.
