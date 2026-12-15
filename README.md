# zelium-linux

Linux builds of [zelium](https://github.com/zeliumhq/zelium): the AppImage, the portable tarball
and the `.deb`, built by GitHub Actions. This repository holds no browser code of its own; it pins
a zelium commit as the `zelium` submodule, and zelium in turn pins Helium's `helium-linux`.

Based on [helium-linux](https://github.com/imputnet/helium-linux), whose build and packaging this
follows closely.

## How a build is put together

`scripts/shared.sh` prepares the Chromium tree in this order:

1. Chromium's release tarball (`zelium/helium-linux/helium-chromium/downloads.ini`), pruned of
   prebuilt binaries
2. Helium's patches, then its `chromium/` overlay and resources, and Helium's version in
   `chrome/VERSION`
3. zelium's `patches/series` (`--fuzz=0`, checked first by `check_patches.py`), then zelium's
   `chromium/` overlay
4. Domain substitution and Helium's translations
5. The PGO profile: Helium's for the architecture (`linux-x86_64`, `linux-arm64`), else Google's
   that `chrome/build/linux.pgo.txt` names (right after a Chromium update Helium hasn't trained
   yet). With neither the build fails; `--no-pgo` / the `pgo` input builds without PGO
6. GN args: Helium's `flags.gn` and `flags.linux.gn`, then `flags.zelium.gn`, then the target CPU
   and PGO (and sccache or ccache when a build outside Docker finds one). A later file wins for
   the same key.
7. `gn gen out/Default`, and `build/release.env` with the version and the commits built

Unlike Helium, a zelium build does not run `name_substitution.py`: zelium's `branding.patch`
renames the product when grit builds the strings, and its `zelium://` scheme would break the
`helium://` links that name substitution writes into them.

The browser is then compiled with `autoninja` and packaged by `scripts/package.sh` (in
`docker/package.Dockerfile`). See [package/README.md](package/README.md) for the names used on disk.

### Versions

`<Helium version>-z<revision.txt>`, e.g. `0.23.0.1-z1`; the `.deb` uses `+z` instead of `-z`.
`revision.txt` goes back to 1 when the zelium update brings a new Helium version, and up by one
otherwise (`bump.yml` does this). A build of a zelium commit other than the pinned one gets
`.g<commit>` appended and can't be released.

## Workflows

| Workflow | What it does |
|---|---|
| `build.yml` | The build. Run by hand: architecture, runner, mode, PGO, release or not |
| `build-parts.yml` | Called by `build.yml`: a prepare job, ten chained build jobs of up to 5 h, a package job |
| `build-single.yml` | Called by `build.yml`: one job that prepares, builds and packages, for self-hosted runners |
| `verify.yml` | Prepares the tree without compiling (about 30 min), on pull requests and after `bump.yml` |
| `bump.yml` | Moves `zelium` to the newest commit of a branch, bumps `revision.txt`, opens a PR |

The parts mode is Helium's: a GitHub-hosted job stops after 6 h, so each job compiles for 5 h,
uploads the build directory as an artifact and the next job carries on. The runner, the mode and
the architectures are inputs of `build.yml`:

- `runner`: a runner label (`ubuntu-latest`, a larger runner's name) or a JSON array of labels
  (`["self-hosted","linux","x64"]`). Empty uses the `ZELIUM_RUNNER` variable, else `ubuntu-latest`.
- `mode`: `parts` (any runner) or `single` (self-hosted only: one job of up to 72 h). `default`
  uses the `ZELIUM_BUILD_MODE` variable, else `parts`.
- `arch`: `x86_64`, `arm64` or `both`. arm64 is cross-compiled on an x86_64 runner.
- `do-release`: publish a GitHub release when every architecture built. The tag is the version,
  so bump `revision.txt` before building the same zelium commit again.

## Setting up the repository

Secrets (Settings → Secrets and variables → Actions):

| Secret | |
|---|---|
| `ZELIUM_REPO_TOKEN` | Required. Reads the private `zeliumhq/zelium`: a fine-grained token with *Contents: read* on that repository (the organization has to allow fine-grained tokens), or a GitHub App token. It is only handed to git for the clone, never written to disk. |
| `GPG_PRIVATE_KEY` | Optional. Armored private key; the tarball then gets a detached `.asc` signature. Without it the builds are unsigned and still succeed. |
| `GPG_PASSPHRASE` | Optional, with `GPG_PRIVATE_KEY`. |

Variables (optional): `ZELIUM_RUNNER` and `ZELIUM_BUILD_MODE`, the defaults described above.

Settings:

- *Actions → General → Allow GitHub Actions to create and approve pull requests*, for `bump.yml`
  to open its pull request. Without it the bump stays on a `bump/zelium-…` branch.
- The workflows ask for the permissions they need (`contents: write` only for releases and
  bumps), so the default workflow permissions can stay read-only.

## Runners and what a build costs

A Chromium official build (ThinLTO, CFI) is heavy for GitHub's standard runners:

| Runner | Cores / RAM | x86_64 build, cold cache |
|---|---|---|
| Standard, private repository | 2 / 7 GB | about 30–40 h, all ten parts |
| Standard, public repository | 4 / 16 GB | about 15–20 h |
| Larger runner (paid plans) | 8–64 / 32–256 GB | a few hours, fewer parts |
| Self-hosted | yours | `single` mode, no 6 h limit |

- GitHub Free gives a private repository's owner 2,000 minutes a month: about one x86_64 build,
  and not always that. Public repositories don't use up minutes.
- The parts hand the build directory over as an artifact of several GB, deleted once packaged.
  Free plans include 500 MB of Actions storage; check that the account can store it.
- The build directory goes from part to part as a POSIX (pax) tarball, which keeps mtimes to the
  nanosecond: siso's state (`out/Default/.siso_fs_state`) records them that precisely and builds
  every output again whose mtime changed, which tar's default format (whole seconds) did to all
  of them. `import-cache.sh` checks this before a part starts, and each part prints how siso took
  over the tree (`load state done: eq:… new:… invalidate:…`).
- No compiler cache: the repository's Actions cache (10 GB) holds a fraction of a Chromium
  build's objects, and sccache in it never got a hit.
- What goes over the network is tried again when it fails, so that one dropped connection doesn't
  end a build of a day or more: artifacts up to three times (`.github/actions/upload-artifact`
  and `download-artifact`), the builder image twice (`.github/actions/builder-image`), and git,
  Chromium's tarballs, the PGO profiles and the packaging image's downloads a few times, minutes
  apart (`scripts/retry.sh`). A part stops compiling 5 h 15 min into its job at the latest, which
  leaves slow downloads no way to crowd out handing the tree on before the 6 h limit. The builder
  image artifact is kept 3 days, long enough for all ten parts.
- `cleanup.sh` frees the runner's disk, in the package job too. `export-cache.sh` deletes the
  tree as it packs it, so the disk never holds both. `setup-swap.sh`, right before each compile,
  tops swap up to 16 GB on runners with less than 32 GB of memory, so that the LTO link of
  `chrome` survives on a 7 GB runner, slowly. The swapfile goes on the runner's temporary disk if
  it has one, and on the build's disk only as far as that leaves 40 GB free for the build.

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
