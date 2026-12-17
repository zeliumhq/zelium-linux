# Packaging zelium

What `scripts/package.sh` produces, and what another package of zelium should keep the same.

## Names

| | |
|---|---|
| Command | `zelium`, a link to `$prefix/zelium-wrapper` |
| Browser binary | `helium` (zelium's branding.patch keeps Helium's binary name) |
| Desktop file | `zelium.desktop` |
| Window class / Wayland app id | `zelium` |
| Icon | `zelium` in hicolor at 16, 22, 24, 32, 48, 64, 128 and 256 px: zelium's lotus, from its `branding/png/` (`product_logo_<size>.png` next to the binary in the tarball) |
| Desktop actions | New Window, New Incognito Window, Quit Zelium (`--zelium-quit`, which also ends Startup boost's background process) |
| AppStream id | `io.github.zeliumhq.zelium` |
| Install prefix | `/opt/zelium` |
| Package | `zelium-bin` (built from this repository's binaries) |
| AppArmor profiles | `zelium-bin` (`/opt/zelium/helium`), `zelium-appimage` |
| Profile directory | `~/.config/zelium/net.imput.helium` |

Everything is named so that zelium installs and runs next to Helium.

## Start it through the wrapper

The binary still carries Helium's defaults: it names its windows after `helium.desktop` and keeps
its profile in `~/.config/net.imput.helium`, the same as an installed Helium. Started directly
while Helium runs, it would only open a window of that Helium. The wrappers
(`zelium-wrapper`, the AppImage's `AppRun`) set:

- `HELIUM_DESKTOP=zelium.desktop`: the window class becomes `zelium`, matching
  `StartupWMClass` in `zelium.desktop`, and "set as default browser" looks for `zelium.desktop`.
- `HELIUM_CONFIG_HOME=${ZELIUM_CONFIG_HOME:-$XDG_CONFIG_HOME/zelium}`: the profile goes to
  `~/.config/zelium/net.imput.helium`.

The Nix package's wrapper (`nix/package.nix`) sets the same, with `CHROME_WRAPPER=zelium`, the
command's name, as nixpkgs' Chromium does: web apps' desktop entries and Startup boost's autostart
entry run it, and a store path would be gone after an update.

The wrappers don't pass `--user-data-dir` for this: Chromium appends that path to the window
class, and the taskbar would no longer match the window to `zelium.desktop`.

Once zelium changes these defaults in its own sources, the two exports can go.

## Inherited from Helium's guidelines

- Replace `CHROME_VERSION_EXTRA` in the wrapper with the distribution or packaging method
  (`deb`, `rpm`, `appimage`, `nix`), so bug reports say where a build came from.
- Don't add flags that weaken security (`--no-sandbox`) or switch features by default.
- Don't build with security features disabled (`is_cfi=false`).
- Strip the binaries and keep the symbols apart.
