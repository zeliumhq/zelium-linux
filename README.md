# zelium-linux

Linux builds of [zelium](https://github.com/zeliumhq/zelium): the AppImage, the portable tarball
and the `.deb`, built by GitHub Actions. This repository holds no browser code of its own; it pins
a zelium commit as the `zelium` submodule, and zelium in turn pins Helium's `helium-linux`.

Based on [helium-linux](https://github.com/imputnet/helium-linux), whose build and packaging this
follows closely.

## Nix and NixOS

The flake installs a release's tarball, the same build as the AppImage and the `.deb`, with its
binaries patched onto Nix's libraries:

```sh
nix run github:zeliumhq/zelium-linux
```

In a NixOS flake (for Home Manager, the same overlay and `home.packages = [ pkgs.zelium ];`):

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.zelium.url = "github:zeliumhq/zelium-linux";
  inputs.zelium.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, zelium, ... }: {
    nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
      modules = [
        ./configuration.nix
        { nixpkgs.overlays = [ zelium.overlays.default ]; }
        ({ pkgs, ... }: { environment.systemPackages = [ pkgs.zelium ]; })
      ];
    };
  };
}
```

Without the overlay, the package is `zelium.packages.${pkgs.stdenv.hostPlatform.system}.default`.

Options, with `.override { ... }` on the package:

| Option | |
|---|---|
| `commandLineArgs` | flags for every start: a string, as nixpkgs' Chromium takes it, or a list (`[ "--force-dark-mode" ]`) |
| `enableVideoAcceleration` | VA-API decoding and encoding (`--enable-features`); off, as in the other packages |
| `enableVulkan` | `--enable-features=Vulkan` |
| `plasmaSupport` | Chromium's QT mode (Settings → Appearance) with KDE Plasma's theme |
| `pulseSupport`, `libvaSupport` | the PulseAudio and VA-API libraries (on) |

`NIXOS_OZONE_WL=1` starts it on Wayland, as it does nixpkgs' Chromium. It runs as the other
packages do ([package/README.md](package/README.md)): `zelium.desktop`, window class `zelium`, the
icon in every size, the profile in `~/.config/zelium` (`ZELIUM_CONFIG_HOME` moves it), next to an
installed Helium; a profile in `~/.config/zelium/net.imput.helium`, where releases before 2026-12-18
kept it, moves there on the first start. The libraries it loads while it runs (GL, Vulkan, VA-API, PipeWire, GTK,
libsecret, Kerberos) are in its binaries' RUNPATH, so the programs it starts inherit no
`LD_LIBRARY_PATH`. GPU drivers come from `/run/opengl-driver`, as for every nixpkgs program; outside
NixOS that takes something like nixGL.

`nix/sources.json` names the release: its version, its date and each architecture's tarball with
its hash. After every release of `main`, `build.yml` and `repackage.yml` call `flake.yml`, which
checks each tarball's provenance as the release did and commits the new hashes to `main`; it never
runs before the release, which checks provenance at the commit it tags. By hand, after checking the
download yourself ([below](#build-cache-and-verifying-releases)):

```sh
scripts/update-flake.sh --tag 0.23.0.1-z1          # the release's SHA256SUMS
scripts/update-flake.sh build/release/SHA256SUMS   # or a local one
```

Until a version's first release `nix/sources.json` has its URL but `"hash": null`: the flake
evaluates, and building it stops with a message. `nix flake check` tests `update-flake.sh`.
`flake.lock` pins `nixos-unstable`; with `inputs.nixpkgs.follows` the package is built from your
own nixpkgs instead.

## How a build is put together

`scripts/shared.sh` prepares the Chromium tree in this order:

1. Chromium's release tarball (`zelium/helium-linux/helium-chromium/downloads.ini`), pruned of
   prebuilt binaries
2. Helium's patches, then its `chromium/` overlay and resources, and Helium's version in
   `chrome/VERSION`
3. zelium's `patches/series` (`--fuzz=0`, checked first by `check_patches.py`), then zelium's
   `chromium/` overlay, then zelium's logo over Helium's (`scripts/apply_branding.py`, on every
   run, since Helium's resources go in again each time). The app icon in every size zelium draws
   goes to `build/icons` for the packages, 22 px included, so a panel shows the drawing made for
   its size
4. Domain substitution, then Helium's and zelium's translations through zelium's
   `scripts/apply_i18n.py` (Helium's `i18n_apply.py` for an older zelium without it)
5. The PGO profile: Helium's for the architecture (`linux-x86_64`, `linux-arm64`), else Google's
   that `chrome/build/linux.pgo.txt` names (right after a Chromium update Helium hasn't trained
   yet). With neither the build fails; `--no-pgo` / the `pgo` input builds without PGO
6. GN args: Helium's `flags.gn` and `flags.linux.gn`, then `flags.zelium.gn`, then the target CPU
   and PGO, and `use_remoteexec=true` for the [remote compile cache](#build-cache-and-verifying-releases)
   (or sccache or ccache when a build outside Docker finds one). A later file wins for the same
   key.
7. `gn gen out/Default`, and `build/release.env` with the version and the commits built

Unlike Helium, a zelium build does not run `name_substitution.py`: zelium's `branding.patch`
renames the product when grit builds the strings, and its `zelium://` scheme would break the
`helium://` links that name substitution writes into them.

The browser is then compiled with `autoninja` and packaged by `scripts/package.sh` (in
`docker/package.Dockerfile`). See [package/README.md](package/README.md) for the names used on disk.

### Versions

`<Helium version>-z<revision.txt>`, e.g. `0.23.0.1-z1`; the `.deb` uses `+z` instead of `-z`.
`revision.txt` names a version that isn't out yet (no tag or release has it), and `bump.yml` keeps
it so: back to 1 when the zelium update brings a new Helium version, one past the highest released
revision when its own is out, and unchanged otherwise, so the zelium commits between two releases
share the next one's revision. Run `bump.yml` after a release too: with zelium up to date it moves
only `revision.txt` past the released version. A build of a zelium commit other than the pinned
one gets `.g<commit>` appended and can't be released.

`bump.yml` runs nothing of the zelium branch it moves to: it reads Helium's version as data from
the version files of helium-chromium and helium-linux, as `helium_version.py` computes it, and
moves the submodule and commits without a token or git credentials. Only its last step, which
pushes (and opens the pull request), gets the run's token. `push: true`, straight to the branch
without a pull request, follows zelium's `main` only.

## Workflows

| Workflow | What it does |
|---|---|
| `build.yml` | The build. Run by hand: architecture, runner, mode, PGO, remote cache, release or not |
| `build-parts.yml` | Called by `build.yml` once per architecture: a plan, four chained build jobs of up to 5 h (the first prepares the tree before it compiles), a link without the [ThinLTO cache](#thinlto-cache) when one is due and the last part had no time for it, a package job, the [smoke test](#smoke-test), and the jobs that sign (below). Written by zelium's `chain` (`ci/zelium_ci/chain.py` in zelium), which `lint.yml` checks: change it there, not here |
| `repackage.yml` | Packages the build tree a `build.yml` run left behind (its `build-cache-<arch>`) without compiling: [below](#packaging-a-finished-build-again) |
| `verify.yml` | Prepares the tree without compiling (about 30 min), on pull requests and after `bump.yml` |
| `smoke.yml` | Starts a build's packages on a fresh GitHub-hosted runner before they are released: [below](#smoke-test) |
| `warm-helium-cache.yml` | Fills the remote cache for a new Helium release before zelium is ported to it: [below](#cache-warm-up-for-a-new-helium) |
| `warm-helium-shard.yml` | Called by `warm-helium-cache.yml`: one shard's compiles, and the job that attests and publishes its manifest |
| `cache-check.yml` | Starts and stops the remote cache as a build part would, without compiling: whether a slot's manifest (and a warm-up's) verifies and loads |
| `bump.yml` | Moves `zelium` to the newest commit of a branch, keeps `revision.txt` on an unreleased version, opens a PR (or pushes) |
| `builder-image.yml` | Builds `docker/build.Dockerfile` for amd64 and arm64 from scratch, publishes it to `ghcr.io/zeliumhq/zelium-linux-builder` and attests it, on `main`: [below](#runners-and-what-a-build-costs) |
| `flake.yml` | Points the [Nix flake](#nix-and-nixos) at a release of `main` (`nix/sources.json`), once its tarballs' provenance checks out; called by `build.yml` and `repackage.yml` after a release |

The parts mode is Helium's: a GitHub-hosted job stops after 6 h, so each job compiles for 5 h,
uploads the build directory as an artifact and the next job carries on. Every job runs on a
GitHub-hosted runner. The runner, the mode and the architectures are inputs of `build.yml`:

- `runner`: `ubuntu-latest` (the default), `ubuntu-24.04` or `ubuntu-22.04`.
- `mode`: `parts` (the default) builds in chained jobs.
  `release-check` runs the chained release path, including verified cache reuse, provenance, smoke
  tests and the release's gate on a standard GitHub runner. It skips GPG signing, tagging and
  publication even if `do-release` is set. Its artifacts cannot be repackaged for publication.
- `arch`: `x86_64`, `arm64` or `both`. arm64 is cross-compiled on an x86_64 runner.
- `use-cache`: the [remote compile cache](#build-cache-and-verifying-releases) (on by default).
  Off builds without any cache, and so does any build of a `zelium-ref`.
- `do-release`: publish a GitHub release when every architecture built, in `parts` mode.
  The tag is the version, so run `bump.yml` (it moves `revision.txt` past a released version)
  before building again. Nothing is released unless the [smoke test](#smoke-test) of the same
  run passed and `gpg_sign` signed every tarball (a release needs the GPG key, see
  [Setting up the repository](#setting-up-the-repository)). The release job makes the tag itself,
  then the release on it: see [Tags and main's workflows](#tags-and-mains-workflows).

### Smoke test

`smoke.yml` (`.github/scripts/smoke-packages.sh`, and zelium's `smoke`) runs in every
chained `build.yml` run (`build-parts.yml`'s `smoke` job, called with `smoke: true`) and every
`repackage.yml` run once the packages are there, without waiting for the ThinLTO cache to be
published, on `ubuntu-24.04` (`ubuntu-24.04-arm` for arm64), with no secret and no write
permission, in about 3 minutes:

1. the `.deb` installed with apt, with its AppArmor profile, so the sandbox works under Ubuntu's
   restriction of unprivileged user namespaces; then, with that restriction lifted, the tarball
   unpacked and the AppImage;
2. each package's files: the binary, `zelium`, the wrapper, `zelium.desktop` (Name, Icon), the
   paks, `icudtl.dat`, the V8 snapshot, a locale and the icons at every size;
3. each one started headless with a new profile: `--version` names the version, the DevTools
   endpoint answers, `chrome://version` shows Zelium, Helium's version and Chromium's,
   `chrome://sandbox` says it is sandboxed, a page from a local server runs its script, a
   screenshot is taken, the browser lives 30 seconds without a crash or a crash dump, and
   `Browser.close` ends it with status 0.

A failure to start, connect or load the page is tried once more with a new profile; a crash, a
hang or a wrong version is not. Its failure fails the architecture's build, and the release job
needs it to pass. To test the packages of an earlier run:
`gh workflow run smoke.yml --ref main -f run-id=<run> -f arch=x86_64`.

### Tags and main's workflows

GitHub refuses `GITHUB_TOKEN` a new ref (HTTP 403, "Resource not accessible by integration") on a
commit whose `.github/workflows` differ from main's, unless a branch or another ref that isn't a
tag points at that commit already. A build runs for an hour or more and main can change
meanwhile, so the `anchor` job of a releasing run points `refs/zelium-builds/<run id>` at the
commit in its first minute, while it is main's newest; the release job tags the commit
(`POST git/refs`), creates the release on that tag and deletes the ref (zelium's `release
anchor` and `release publish`). If the ref could not be made and the workflows changed,
the release job fails and prints the command that makes the tag with a token that may change
workflows; run it and re-run the job.

### Packaging a finished build again

When the parts of a chained build finished but its package job failed, `repackage.yml` packages
the tree with the packaging of the ref it runs on, in about 15 minutes instead of a new build.
Its inputs: `run-id` (the number in the build run's URL), `arch`, `do-release`, `prerelease`.
The tree is the run's `build-cache-<arch>` artifact, which expires a day after the last part, so
run it before then; `repackage.yml` checks its zip against the SHA-256 that GitHub recorded when
the run uploaded it, and leaves the artifact where it is.

The packages are signed, attested and releasable only for a run that `build.yml` would release
itself (`check-build-run.sh`): `build.yml` started on `main` at a commit of `main`, every job on a
GitHub-hosted `ubuntu-latest`, `ubuntu-24.04` or `ubuntu-22.04` runner, the pinned zelium (an empty
`zelium-ref`, as the runner logged the run's inputs before the first build part's first step), and
`repackage.yml` running on `main`. Anything else is packaged without a signature or provenance,
and `do-release` stops it before packaging. The attestations name `repackage.yml` instead of
`build-parts.yml`, and so does the release's check. As in `build-parts.yml`, the package job signs
nothing: its `gpg_sign` job, in the environment `release`, signs the tarball after checking it
against the package job's checksums.

## Setting up the repository

Secrets (Settings → Secrets and variables → Actions):

| Secret | |
|---|---|
| `GPG_PRIVATE_KEY` | Needed to release: the armored private key of the tarball's detached `.asc` signature. Best kept as a secret of the environment `release` (below). Only the `gpg_sign` jobs read it, which run no build code and see only the tarball, checked against its package job's checksum; the package jobs never get it. A release without it fails at `gpg_sign`; other builds don't need it. |
| `GPG_PASSPHRASE` | With `GPG_PRIVATE_KEY`. |
| `ZELIUM_CACHE_ENDPOINT` | Optional, the remote compile cache: `grpcs://HOST:PORT` of the cache server. Without all four the builds run without the cache. A build with `use-cache: false` or a `zelium-ref` gets none of the four. |
| `ZELIUM_CACHE_CA_CERT` | The CA (PEM) that the server's certificate must come from; no other root is trusted. |
| `ZELIUM_CACHE_CLIENT_CERT` | The client certificate (PEM) the server requires. |
| `ZELIUM_CACHE_CLIENT_KEY` | Its key. Written to the runner's temporary directory (0600) only until the proxy has read it, before the compile starts, and in a `cache_part` job only for the upload; never mounted into a container. |

`zeliumhq/zelium` and the Helium repositories it pins are public: the sources are fetched without
a token.

Environments (Settings → Environments), each with *Deployment branches and tags* limited to
`main`:

- `release`: the jobs that sign tarballs (`gpg_sign`) and publish releases. Its secrets can hold
  the GPG key.
- `cache-write`: the jobs that attest and publish to the remote cache (`cache_part_N`, `thinlto`,
  and the warm-up's `publish`).

Variables (Settings → Secrets and variables → Actions → Variables):

- `ZELIUM_CACHE_MIN_EPOCH`: optional, the cache's epoch ([below](#revoking-cache-files)); unset is 0.

Settings:

- *Actions → General → Allow GitHub Actions to create and approve pull requests*, for `bump.yml`
  to open its pull request. Without it the bump stays on a `bump/zelium-…` branch.
- The workflows ask for the permissions they need (`contents: write` only for releases, bumps and
  the flake's commit), so the default workflow permissions can stay read-only.
- `flake.yml` pushes its commit to `main` with the run's token. A branch protection rule or a
  ruleset that stops that makes its job fail once the release is out; then run
  `scripts/update-flake.sh` by hand and push.

## Runners and what a build costs

A Chromium official build (ThinLTO, CFI) is heavy for GitHub's standard runners:

| Runner | Cores / RAM | x86_64 build, cold cache |
|---|---|---|
| Standard, private repository | 2 / 7 GB | about 30–40 h: more than the four parts' 20 h |
| Standard, public repository | 4 / 16 GB | about 15–20 h |

- GitHub Free gives a private repository's owner 2,000 minutes a month: about one x86_64 build,
  and not always that. Public repositories don't use up minutes. `build-parts.yml` has four parts
  of up to 5 h of compiling: a build that needs more than that compiles with the remote cache
  (zelium's `chain --jobs` writes a longer chain).
- The parts hand the build directory over as an artifact of several GB, deleted once packaged.
  Free plans include 500 MB of Actions storage; check that the account can store it.
- The build directory goes from part to part as a POSIX (pax) tarball, which keeps mtimes to the
  nanosecond: siso's state (`out/Default/.siso_fs_state`) records them that precisely and builds
  every output again whose mtime changed, which tar's default format (whole seconds) did to all
  of them. `import-cache.sh` checks this before a part starts, and each part prints how siso took
  over the tree (`load state done: eq:… new:… invalidate:…`).
- Compiles come from the [remote compile cache](#build-cache-and-verifying-releases) when an
  earlier build of `main` compiled them already. The repository's Actions cache (10 GB) holds a
  fraction of a Chromium build's objects, and sccache in it never got a hit.
- What goes over the network is tried again when it fails, so that one dropped connection doesn't
  end a build of a day or more: artifacts up to three times (`.github/actions/upload-artifact`
  and `download-artifact`), the builder image twice (`.github/actions/builder-image`), and git,
  Chromium's tarballs, the PGO profiles and the packaging image's downloads a few times, minutes
  apart (zelium's `retry`). A part stops compiling 5 h 15 min into its job at the latest, which
  leaves slow downloads no way to crowd out handing the tree on before the 6 h limit. The first
  part prepares the tree where it compiles, in the builder image it loaded into Docker, and hands
  that image on as an artifact (kept 3 days, long enough for all four parts) only when a later
  job loads it: the next part, or the ThinLTO cache check on a fresh runner.
- The builder image is pulled when `docker/builder-image.digest` names one that
  `builder-image.yml` published for the current `docker/build.Dockerfile`, and only once
  `gh attestation verify` finds `builder-image.yml` on `main` attested it on a GitHub-hosted
  runner. `builder-image.yml` runs on every change of the Dockerfile on `main` and puts the line
  for `docker/builder-image.digest` in its summary; the package
  `ghcr.io/zeliumhq/zelium-linux-builder` has to be public for the build jobs to pull it.
  Otherwise each build builds the image, with a buildkit pinned to its digest: releases and
  `release-check` from scratch (`no-cache`), without the layers that other builds keep in the
  Actions cache, and save none. On runners with at least 72 GiB free, release builds, the ThinLTO
  cache check and the package job skip the disk cleanup. Each unfinished part still transfers the
  full tree. On a tight disk, tar removes files as it packs them. When no comparison is due, only
  packaging inputs travel to the package job. These include the unstripped binaries for the
  symbols zip, runtime files, locales, icons, GN arguments and release metadata. Builds that can
  require another link keep their full tree.
- `setup-swap.sh`, right before each compile,
  tops swap up to 16 GB on runners with less than 32 GB of memory, so that the LTO link of
  `chrome` survives on a 7 GB runner, slowly. The swapfile goes on the runner's temporary disk if
  it has one, and on the build's disk only as far as that leaves 40 GB free for the build.

## Build cache and verifying releases

Builds share their C/C++ compiles through a REAPI cache server behind strict mTLS,
which they treat as untrusted storage. Between it and siso runs `reapi-trust-proxy`
(`tools/reapi-trust-proxy` in zelium). The cache's side of every job comes from zelium's CI
package (`ci/zelium_ci` in zelium) of the commit this repository pins, never from a
`zelium-ref`: a job that runs build code fetches it (`.github/actions/zelium-ci`, the submodule's
entry in the commit's tree) into the runner's temporary directory, out of the build container's
reach, and the jobs that sign take the checked-out submodule. Each job builds the proxy from that
source itself. In a build job one supervised step, zelium's `cache run`, starts it, runs the build
and stops it: the proxy listens on the gateway of Docker's default bridge (a private address,
with `-allow-private-listen`), which the build container reaches over
`--network=bridge`; its control endpoint stays on the runner's loopback, out of the container's
reach. The client key is deleted from the disk as soon as the proxy has read it, before the
compile starts, and the build gets none of the runner's files or tokens (`GITHUB_OUTPUT`,
`GITHUB_ENV`, `GITHUB_PATH`, the cache's credentials); it reports its status through a file of
its own, and its workflow commands are not acted on.

- Every blob the server sends is checked against its SHA-256 before siso gets a byte of it. A
  mismatch is rejected, the step compiles locally, and the job fails with
  `SECURITY: CAS SHA-256 mismatch detected`.
- Cache hits never come from the server's own action cache. They come from a manifest of action
  results that a build of `main` (and of the pinned zelium) wrote, attested with
  [`actions/attest-build-provenance`](https://github.com/actions/attest-build-provenance), and
  stored as an opaque blob. The next build loads it only if this accepts it, and builds without
  it otherwise:

  ```sh
  gh attestation verify ac.zst --repo zeliumhq/zelium-linux \
      --signer-workflow zeliumhq/zelium-linux/.github/workflows/build-parts.yml@refs/heads/main \
      --source-ref refs/heads/main --deny-self-hosted-runners
  ```

  The signer is the reusable workflow that ran the attest step, not `build.yml` that called it.
  A manifest that GitHub says isn't attested so (no attestation, or one that fails this policy)
  is replaced by the next write build that compiles anything; one that couldn't be checked (an
  API or network error) or loaded is kept, and a build that added no results replaces nothing.
- Who may sign: the build jobs (`build_part_N`, `thinlto_check`, `package`) run the
  code they build and get `contents: read` and `attestations: read` only, with the checkout
  mounted read-only in the container except for `build/`. Each part that compiled something
  hands its manifest on as an artifact of its own; `cache_part_N`, a GitHub-hosted job with no
  build code, checks it against the digest the part reported, runs `reapi-trust-proxy inspect` on
  it, attests it and only then publishes it. Only these jobs, `thinlto` and `attest` (below) have
  `id-token: write` and `attestations: write`.
- Every hand-over between jobs is bound to a SHA-256 that the producing job reported as a job
  output, which no other job can set, and checked before anything is unpacked, loaded, signed or
  published: the build tree with the builder image's digest (`tree-sha256`), each manifest
  (`manifest-sha256`), the ThinLTO archive (`thinlto-sha256`) and the packages
  (`packages-sha256`).
- Only a build of `main` and the pinned zelium writes. Other builds of the pinned zelium read what
  `main` attested and store nothing; a build of a `zelium-ref`, whose code is anyone's, runs
  without the cache and without its credentials. The `setup` job checks first that the pinned
  zelium commit, whose CI package the signing jobs load, is on zelium's `main` (identical to it or
  behind it): otherwise the build runs without the cache, signs nothing, and a release stops.
- siso never executes anything remotely (`-re_exec_enable=false`): a miss, or a hit whose output
  is gone, compiles locally. Each architecture and profile has its own manifest slot,
  `linux-x86_64-official`, `linux-arm64-official`, and `-nopgo` for builds without PGO.
- The chained jobs still hand the build directory on as before: the cache saves compiles across
  builds, while the tarball carries what it can't (siso's state, the generators', links' and Rust
  steps' outputs) within one. Each part starts after the part before's `cache_part` job, from the
  manifest it published.

Each part's summary shows the slot, whether the manifest was verified, the hit rate and what was
checked. `use-cache: false` in `build.yml` builds without any of it.

### Revoking cache files

Two ways turn down cache files that verify but must not be used any more, both read by
`cache run` before anything reaches the proxy or the tree:

- `ci/revoked.txt` in zelium lists the SHA-256 of revoked files (manifests, warm-up manifests,
  ThinLTO archives), one per line. A build loads none of them: one that finds its slot's ThinLTO
  archive revoked links cold, and the archive of that link replaces the revoked one. It takes
  effect with the zelium commit this repository pins.
- The repository variable `ZELIUM_CACHE_MIN_EPOCH` above 0 gives every slot the suffix
  `_e<N>` (`linux-x86_64-official_e2`, and the warm-up's
  `linux-x86_64-official_e2.helium-<key>.shard-<n>`), and turns down every file of a lower epoch.
  Raising it starts every slot over: the next build compiles and links without the cache, and
  writes the new slots. `cache-check.yml` checks the slot of the current epoch.

### Cache warm-up for a new Helium

`warm-helium-cache.yml` (input `helium-tag`, a published release of imputnet/helium-linux; runs
on `main` only) prepares the tree as the official build would with the pinned zelium on that
release, zelium's patches applied file by file at `--fuzz=0`, and compiles its ~47 000 C/C++
compiles in parallel GitHub-hosted shards (12 by default, up to 16). Each shard's manifest goes to its own slot,
`linux-x86_64-official.helium-<version>-<commit>.shard-<n>` (`<commit>`: 12 hex digits of the
helium-linux commit), attested by `warm-helium-shard.yml` on `main`
(the same kind of GitHub-hosted job without build code as `cache_part_N`). An official build of
that Helium loads them along with its own slot's manifest, each only if this accepts it:

```sh
gh attestation verify ac.zst --repo zeliumhq/zelium-linux \
    --signer-workflow zeliumhq/zelium-linux/.github/workflows/warm-helium-shard.yml@refs/heads/main \
    --source-ref refs/heads/main --deny-self-hosted-runners
```

and the proxy only accepts a manifest that carries the slot it was fetched from, under the build's
own. Only a build whose tree is of exactly that helium-linux commit looks at those slots. Expected hit rate for 0.23.0.1 → 0.23.3.1: 99.4–99.5 % (pristine Helium: 93.1 %). The
details, the numbers behind them and how to port it to another platform: [docs/warm-up.md](docs/warm-up.md).

### ThinLTO cache

The official build links the browser, `zelium` (`helium` before zelium renamed it on 2026-12-18),
with ThinLTO, and lld keeps the native code it generates for each module in
`out/Default/thinlto-cache`, keyed by the module's bitcode, what it imports and exports,
the symbol resolutions and the code generation options. Builds hand that cache on, so that a build
whose modules mostly did not change (a zelium commit on the same Helium) reads them instead of
generating them all again, which is most of the 27 min the browser takes to link on a 4-core runner.
A new Helium brings a new PGO profile, every module's bitcode changes, and that first build links
cold. Only x86_64 builds use it: they are the ones the check below covers.

- The part that linked packs the entries its links read or wrote (zelium's `thinlto`,
  `ci/zelium_ci/thinlto` in zelium), with a salt of the link configuration that LLVM's key
  leaves out (clang's revision, the link rule, the `ldflags` and `libs` of the browser's and
  `chromedriver` links, and their names): an archive of another salt is not unpacked, so the first
  build after the rename linked cold.
- `thinlto` in `build-parts.yml`, GitHub-hosted and without build code like `cache_part_N`,
  checks the archive against the digest the part reported and its format, attests it and
  publishes it to `<slot>.thinlto` on the cache server (zelium's `cache publish-file`). A build
  that restored an archive replaces only that one, and only after the comparison below found it
  changed nothing: if the slot holds anything else by then, because a check reset it or a newer
  build published, it publishes nothing. A build that linked cold always publishes. Archives stop
  at 8 GiB.
- The first part of the next build fetches it (`cache run`) and unpacks it into the tree only if
  this accepts it, its salt is the tree's and it is not revoked, and links without it otherwise.
  What the link started from is `cache run`'s own finding, which goes from part to part as a job
  output (`thinlto-base-out`, `thinlto-base-in`), never the build's word:

  ```sh
  gh attestation verify thinlto.tar.zst --repo zeliumhq/zelium-linux \
      --signer-workflow zeliumhq/zelium-linux/.github/workflows/build-parts.yml@refs/heads/main \
      --source-ref refs/heads/main --deny-self-hosted-runners
  ```

  Builds of a `zelium-ref` restore nothing (they run without the cache); other read builds restore
  and publish nothing.

Chromium warns that the cache can make a build non-deterministic (`thin_lto_enable_cache` in
`build/config/compiler/BUILD.gn`, crbug.com/1486045, a restricted bug). So the `thinlto_check`
job of `build-parts.yml` (`.github/actions/thinlto-check`) measures it: after a build that linked
with a restored cache and that the `setup` job's plan picks, before signing or publishing that
cache, it takes the build's tree (checked against the digest the last part reported), links the
browser and the other binaries linked with the cache again with an empty cache, and compares the
binaries and every entry the cold link wrote with the one of the same key that the build's link
used. The part that completed the build makes this comparison itself when zelium's
`thinlto stage-plan` finds 3.5 hours left in its job and the disk has 32 GiB free: it hands its
tree on first, then sets its link aside, links again in the same container with an empty cache
until 20 minutes before the job's 6 hours, and compares. The `thinlto_check` job, on a fresh
runner, runs only when the part left the comparison to it (too little time or disk). The
comparison runs on every such build until three checks in a row passed, then once a week
(`thinlto-check` in `build.yml`: `auto`, `always`, `never`). When anything differs, the `thinlto`
job replaces `<slot>.thinlto` with a reset marker: the next builds link cold, a build that
restored the cache before the reset does not publish, and the next three builds that restore one
are checked again. A check that cannot finish publishes nothing, and its build is not released.

On x86_64, releases and `release-check` can reuse the same verified ThinLTO archive.
An unavailable, unverified or incompatible archive means a fresh link. The automatic schedule
is resolved before the build so a comparison keeps the full tree. The `gate` job blocks a
release whose link restored a cache that no comparison in the same run found unchanged. Only a
fresh link or a successful comparison can seed the next link cache.
Repackaging for release still requires a fresh link in the original run.

`repro: true` in `build.yml` builds the pinned zelium from nothing, with the same GN args as any
build, but in a read-only slot of its own (`<slot>-repro`) that holds no manifest, warm-up or
ThinLTO cache, and never releases: its packages, compared with those of a cached build of the same
commit, show whether the build is reproducible.

Every package of a release carries build provenance (SLSA v1): the `attest` job of
`build-parts.yml`, GitHub-hosted, signs the digests the package job reported without ever seeing
the build tree. The release job runs the release's gate (zelium's `release verify-packages`, the
same as a `release-check` run): exactly the files of every architecture built, each the file its
package job reported, each with an attestation that names this workflow, ref and commit, a
GitHub-hosted runner and this run (`repackage.yml` for a
[repackaged build](#packaging-a-finished-build-again), whose notes link the run that compiled it).
`release.env`, which comes out of the build container, is read as data (`scripts/release-env.sh`),
never run, and only once it is checked against the digest its package job reported. Each
tarball's `.asc` comes from the set its `gpg_sign` job reported (`signatures-sha256`), and
nothing else of that artifact is released. To check a download yourself, with the
[GitHub CLI](https://cli.github.com/):

```sh
gh attestation verify zelium-0.23.0.1-z1-x86_64.AppImage --repo zeliumhq/zelium-linux \
    --signer-workflow zeliumhq/zelium-linux/.github/workflows/build-parts.yml@refs/heads/main \
    --deny-self-hosted-runners
```

Each release's notes give the command with its ref and commit pinned too
(`--source-ref`, `--source-digest`). The attestations are listed at
<https://github.com/zeliumhq/zelium-linux/attestations>.

## Building locally

With Docker:

```sh
git clone --recurse-submodules https://github.com/zeliumhq/zelium-linux.git
cd zelium-linux
./scripts/docker-build.sh          # ARCH=arm64 for arm64, --no-pgo; builds build/src/out/Default
./package/docker-package.sh        # build/release/
```

Without Docker, on a machine that has Chromium's build dependencies: `./scripts/build.sh` (add
`--no-pgo` to build without PGO), then `./scripts/package.sh`.

## License

GPL-3.0, see [LICENSE](LICENSE). Parts come from ungoogled-chromium, see
[LICENSE.ungoogled_chromium](LICENSE.ungoogled_chromium).
