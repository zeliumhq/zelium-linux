# Packaging zelium

What `scripts/package.sh` produces, and what another package of zelium should keep the same.

## Names

| | |
|---|---|
| Command | `zelium`, a link to `$prefix/zelium-wrapper` |
| Browser binary | `zelium`, its crash handler `zelium_crashpad_handler` (`helium` and `helium_crashpad_handler` in a package of a zelium from before 2026-12-18) |
| Desktop file | `zelium.desktop` |
| Window class / Wayland app id | `zelium` |
| Icon | `zelium` in hicolor at 16, 22, 24, 32, 48, 64, 128 and 256 px: zelium's lotus, from its `branding/png/` (`product_logo_<size>.png` next to the binary in the tarball) |
| Desktop actions | New Window, New Incognito Window, Quit Zelium (`--zelium-quit`, which also ends Startup boost's background process) |
| AppStream id | `io.github.zeliumhq.zelium` |
| Install prefix | `/opt/zelium` |
| Package | `zelium-bin` (built from this repository's binaries) |
| AppArmor profiles | `zelium-bin` (`/opt/zelium/zelium`), `zelium-appimage` |
| Profile directory | `~/.config/zelium` (`$ZELIUM_CONFIG_HOME/zelium`) |

Everything is named so that zelium installs and runs next to Helium.

## The wrapper

The binary has zelium's defaults built in (zelium's `docs/product-name.md`): it names its windows
after `zelium.desktop` (window class `zelium`, matching `StartupWMClass`, and "set as default
browser" looks for `zelium.desktop`) and keeps its profile in `~/.config/zelium`, apart from an
installed Helium. `ZELIUM_DESKTOP` and `ZELIUM_CONFIG_HOME` change them, as `CHROME_DESKTOP` and
`CHROME_CONFIG_HOME` do for Chromium.

The wrappers (`zelium-wrapper`, the AppImage's `AppRun`, and the Nix package's) set
`CHROME_WRAPPER` and `CHROME_VERSION_EXTRA`, and move a profile from where the packages kept it
until 2026-12-18 (`zelium-profile-move`, below). The Nix package's `CHROME_WRAPPER` is `zelium`,
the command's name, as nixpkgs' Chromium does: web apps' desktop entries and Startup boost's
autostart entry run it, and a store path would be gone after an update.

Until zelium's rename of 2026-12-18 the binary was Helium's, `helium`, with Helium's defaults: it
named its windows after `helium.desktop` and kept its profile in `~/.config/net.imput.helium`, the
same as an installed Helium. The wrappers set `HELIUM_DESKTOP=zelium.desktop` and
`HELIUM_CONFIG_HOME=${ZELIUM_CONFIG_HOME:-$XDG_CONFIG_HOME/zelium}`, so the profile was in
`~/.config/zelium/net.imput.helium`. They still do for a package of such a zelium, which
`scripts/package.sh` makes when the build has `helium`; the tarball then has `zelium` as a link to
the wrapper, as before.

`zelium-profile-move` moves that profile's contents to `~/.config/zelium` (from
`$ZELIUM_CONFIG_HOME/net.imput.helium` to `$ZELIUM_CONFIG_HOME/zelium`) when no profile is there
yet, nothing already in place replaced, `Local State` last so that a move cut short finishes at
the next start. A `flock` on a file next to the old profile keeps two wrappers started at once
from moving together. An empty `ZELIUM_CONFIG_HOME` counts as unset, as in the browser. A start with
`CHROME_USER_DATA_DIR` set uses another profile and moves nothing. Started directly, without a
wrapper, the binary doesn't move it.

While an older Zelium still runs on the old profile (Startup boost keeps one running without
windows after an update), nothing moves, and the wrapper passes `--user-data-dir` with the old
profile: the new binary then hands its command line to the running browser, which opens the
window. Started on the default profile it would make a new, empty one there, and the old one would
never move. The move happens at a start after the old browser has quit. Otherwise the wrappers
don't pass `--user-data-dir`: Chromium appends that path to the window class, and the taskbar
would no longer match the window to `zelium.desktop`.

## Inherited from Helium's guidelines

- Replace `CHROME_VERSION_EXTRA` in the wrapper with the distribution or packaging method
  (`deb`, `rpm`, `appimage`, `nix`), so bug reports say where a build came from.
- Don't add flags that weaken security (`--no-sandbox`) or switch features by default.
- Don't build with security features disabled (`is_cfi=false`).
- Strip the binaries and keep the symbols apart.
