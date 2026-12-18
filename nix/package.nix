# Zelium for Nix and NixOS, from the tarball of a release of this repository
# (zelium-<version>-<arch>_linux.tar.xz): the same build as the AppImage and the .deb, patched to
# run on Nix's libraries and started through a wrapper that sets what package/zelium-wrapper.sh
# sets (package/README.md). nix/sources.json names the release; scripts/update-flake.sh writes it.
#
# Options, with zelium.override { ... }:
#   commandLineArgs          flags for every start: a string ("--foo --bar", as nixpkgs' Chromium
#                            and Brave take it) or a list of arguments
#   enableVideoAcceleration  VA-API video decoding and encoding (--enable-features)
#   enableVulkan             Vulkan (--enable-features=Vulkan)
#   plasmaSupport            Chromium's QT mode (Settings, Appearance) with KDE Plasma's theme
#   pulseSupport, libvaSupport  the PulseAudio and VA-API libraries
{
  lib,
  stdenv,
  buildPackages,
  fetchurl,
  runCommandLocal,
  autoPatchelfHook,

  # Linked by the browser, chromedriver and the libraries next to them.
  alsa-lib,
  at-spi2-atk,
  at-spi2-core,
  atk,
  cairo,
  cups,
  dbus,
  expat,
  glib,
  libgbm,
  libx11,
  libxcb,
  libxcomposite,
  libxdamage,
  libxext,
  libxfixes,
  libxkbcommon,
  libxrandr,
  nspr,
  nss,
  pango,
  udev,

  # Loaded while it runs (dlopen).
  gtk3,
  gtk4,
  libdrm,
  libGL,
  libkrb5,
  libsecret,
  libxcursor,
  libxi,
  libxrender,
  libxscrnsaver,
  libxshmfence,
  libxtst,
  pciutils,
  pipewire,
  speechd-minimal,
  vulkan-loader,
  wayland,
  libpulseaudio,
  libva,
  qt6,
  kdePackages,

  # The GTK file chooser's settings schemas and icons.
  adwaita-icon-theme,
  gsettings-desktop-schemas,

  coreutils,
  xdg-utils,

  commandLineArgs ? "",
  # Necessary for USB audio devices.
  pulseSupport ? true,
  libvaSupport ? true,
  # Off by default, as the release's own packages start it without flags; the libraries are there
  # either way, so chrome://flags can turn either on.
  enableVideoAcceleration ? false,
  enableVulkan ? false,
  plasmaSupport ? false,
}:

let
  zeliumSources = lib.importJSON ./sources.json;
  inherit (stdenv.hostPlatform) system;
  source = zeliumSources.sources.${system} or null;

  # What the browser loads by name while it runs. Their lib directories go into the RUNPATH of
  # every binary and library of the release (appendRunpaths), since dlopen looks in the caller's:
  # ANGLE's libGLESv2.so loads libEGL.so.1 and libGL.so.1. So the wrapper needs no
  # LD_LIBRARY_PATH, which the programs the browser starts (xdg-open and what it opens) would
  # inherit.
  runtimeLibs = [
    gtk3
    gtk4
    libdrm
    libGL
    libkrb5
    libsecret # the GNOME keyring for saved passwords; without it they get a fixed key
    libxcursor
    libxi
    libxrender
    libxscrnsaver
    libxshmfence
    libxtst
    pciutils
    pipewire
    speechd-minimal
    vulkan-loader
    wayland
  ]
  ++ lib.optional pulseSupport libpulseaudio
  ++ lib.optional libvaSupport libva;

  qtPlugins = [
    qt6.qtbase
    qt6.qtwayland
    kdePackages.plasma-integration
    kdePackages.breeze
  ];

  enableFeatures =
    lib.optionals enableVideoAcceleration [
      "AcceleratedVideoDecodeLinuxGL"
      "AcceleratedVideoEncoder"
    ]
    ++ lib.optional enableVulkan "Vulkan";

  # Chromium reads only the last --enable-features, so the features of NIXOS_OZONE_WL join this
  # package's in one. A --enable-features in commandLineArgs, which comes later, replaces them.
  waylandFeature = "WaylandWindowDecorations";
  featuresFlag =
    if enableFeatures == [ ] then
      "\${NIXOS_OZONE_WL:+\${WAYLAND_DISPLAY:+--enable-features=${waylandFeature}}}"
    else
      "--enable-features=${lib.concatStringsSep "," enableFeatures}\${NIXOS_OZONE_WL:+\${WAYLAND_DISPLAY:+,${waylandFeature}}}";

  userFlags =
    if lib.isList commandLineArgs then lib.escapeShellArgs commandLineArgs else commandLineArgs;
in
stdenv.mkDerivation (finalAttrs: {
  pname = "zelium";
  inherit (zeliumSources) version;

  __structuredAttrs = true;
  strictDeps = true;

  # Before the first release of a version nix/sources.json has its URL but no hash yet (null):
  # the flake still evaluates, and building it says why it can't.
  src =
    if source != null && source.hash != null then
      fetchurl { inherit (source) url hash; }
    else
      runCommandLocal "zelium-${finalAttrs.version}-${system}-not-released" { } ''
        echo "zelium ${finalAttrs.version} has no release tarball for ${system} in nix/sources.json yet." >&2
        echo "Once the release is published, scripts/update-flake.sh (or the flake.yml workflow) adds it." >&2
        exit 1
      '';

  nativeBuildInputs = [
    autoPatchelfHook
    # A shell wrapper, so that NIXOS_OZONE_WL and WAYLAND_DISPLAY are read when it starts.
    # buildPackages: an override doesn't keep the splicing (NixOS/nixpkgs#132651).
    (buildPackages.wrapGAppsHook3.override { makeWrapper = buildPackages.makeShellWrapper; })
  ];

  buildInputs = [
    alsa-lib
    at-spi2-atk
    at-spi2-core
    atk
    cairo
    cups
    dbus
    expat
    glib
    libgbm
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxrandr
    nspr
    nss
    pango
    stdenv.cc.cc.lib
    udev

    adwaita-icon-theme
    gsettings-desktop-schemas
    gtk3
    gtk4
  ]
  ++ lib.optional plasmaSupport qt6.qtbase;

  appendRunpaths = map (pkg: "${lib.getLib pkg}/lib") runtimeLibs;

  dontConfigure = true;
  dontBuild = true;
  # The release's binaries are stripped already; autoPatchelfHook sets their RUNPATH.
  dontStrip = true;
  dontPatchELF = true;
  # The wrapper is made by hand below, with the GTK environment wrapGAppsHook3 collects and, with
  # plasmaSupport, Qt's plugin path.
  dontWrapGApps = true;
  dontWrapQtApps = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/opt/zelium $out/bin
    cp -a . $out/opt/zelium/

    # The tarball's launchers: $out/bin/zelium does what they do. A release from before zelium's
    # rename (2026-12-18) has Helium's binary, helium, and zelium as a link to the wrapper.
    rm $out/opt/zelium/zelium-wrapper
    if [ -f $out/opt/zelium/helium ]; then
      rm $out/opt/zelium/zelium
    fi
    # The Qt 5 shim would need Qt 5, which Plasma 6 left behind; the Qt 6 one needs plasmaSupport.
    rm -f $out/opt/zelium/libqt5_shim.so
    ${lib.optionalString (!plasmaSupport) "rm -f $out/opt/zelium/libqt6_shim.so"}
    # ANGLE loads the Vulkan loader next to the binary by its path. The bundled one doesn't look for
    # drivers in /run/opengl-driver, nixpkgs' does.
    ln -sf ${lib.getLib vulkan-loader}/lib/libvulkan.so.1 $out/opt/zelium/libvulkan.so.1

    install -Dm644 zelium.desktop $out/share/applications/zelium.desktop
    substituteInPlace $out/share/applications/zelium.desktop \
      --replace-fail 'Exec=zelium' "Exec=$out/bin/zelium"

    # The icon in every size the release has (16 to 256 px, 22 px included).
    for icon in product_logo_*.png; do
      size=$(basename "$icon" .png)
      size=''${size#product_logo_}
      case "$size" in
        ''' | *[!0-9]*) continue ;;
      esac
      install -Dm644 "$icon" $out/share/icons/hicolor/''${size}x''${size}/apps/zelium.png
    done

    install -Dm644 ${../package/io.github.zeliumhq.zelium.metainfo.xml.in} \
      $out/share/metainfo/io.github.zeliumhq.zelium.metainfo.xml
    substituteInPlace $out/share/metainfo/io.github.zeliumhq.zelium.metainfo.xml \
      --replace-fail '@VERSION@' '${finalAttrs.version}' \
      ${
        if zeliumSources.date or null != null then
          "--replace-fail '@DATE@' '${zeliumSources.date}'"
        else
          "--replace-fail ' date=\"@DATE@\"' ''"
      }

    runHook postInstall
  '';

  # As package/zelium-wrapper.sh: zelium's desktop entry, window class and profile directory, so
  # that it runs next to an installed Helium (package/README.md); the zelium binary has them built
  # in, Helium's binary in an older release gets them from HELIUM_DESKTOP and HELIUM_CONFIG_HOME.
  # A profile where the packages kept it before zelium's rename moves to the zelium binary's
  # (package/zelium-profile-move.sh). CHROME_WRAPPER is the command's name, as for nixpkgs'
  # Chromium: the web apps' desktop entries and Startup boost's autostart entry run it, and a store
  # path would be gone after an update.
  wrapperArgs = [
    "--run"
    ''
      if [ -f ${placeholder "out"}/opt/zelium/helium ]; then
        export HELIUM_DESKTOP=zelium.desktop
        export HELIUM_CONFIG_HOME="''${ZELIUM_CONFIG_HOME:-''${XDG_CONFIG_HOME:-$HOME/.config}/zelium}"
      elif [ -f ${placeholder "out"}/opt/zelium/zelium-profile-move ]; then
        . ${placeholder "out"}/opt/zelium/zelium-profile-move
        zelium_move_profile || set -- --user-data-dir="$_zelium_old" "$@"
      fi
    ''
    "--set"
    "CHROME_WRAPPER"
    "zelium"
    "--set"
    "CHROME_VERSION_EXTRA"
    "nix"
    # xdg-open, xdg-settings, xdg-mime: the system's first.
    "--suffix"
    "PATH"
    ":"
    (lib.makeBinPath [
      xdg-utils
      coreutils
    ])
    "--add-flags"
    "\${NIXOS_OZONE_WL:+\${WAYLAND_DISPLAY:+--ozone-platform-hint=auto --enable-wayland-ime=true}}"
    "--add-flags"
    featuresFlag
  ]
  ++ lib.optionals plasmaSupport (
    lib.concatMap (plugins: [
      "--prefix"
      "QT_PLUGIN_PATH"
      ":"
      "${plugins}/${qt6.qtbase.qtPluginPrefix}"
    ]) qtPlugins
  )
  ++ lib.optionals (userFlags != "") [
    "--add-flags"
    userFlags
  ];

  postFixup = ''
    binary=zelium
    if [ -f $out/opt/zelium/helium ]; then
      binary=helium
    fi
    makeShellWrapper $out/opt/zelium/$binary $out/bin/zelium \
      "''${gappsWrapperArgs[@]}" "''${wrapperArgs[@]}"
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    HOME=$TMPDIR $out/bin/zelium --version
    runHook postInstallCheck
  '';

  passthru = {
    inherit zeliumSources;
    released = source != null && source.hash != null;
  };

  meta = {
    description = "Native, sidebar-first web browser on Helium (Chromium)";
    longDescription = ''
      Zelium brings Zen's and Arc's way of browsing to Helium, built in Chromium's own native
      interface: a compact sidebar with the address field, workspaces, Essentials, tree tabs and
      Helium's privacy defaults with uBlock Origin. This is the release build of
      github.com/zeliumhq/zelium-linux.
    '';
    homepage = "https://github.com/zeliumhq/zelium";
    downloadPage = "https://github.com/zeliumhq/zelium-linux/releases";
    changelog = "https://github.com/zeliumhq/zelium-linux/releases/tag/${finalAttrs.version}";
    license = lib.licenses.gpl3Only;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = builtins.attrNames zeliumSources.sources;
    mainProgram = "zelium";
  };
})
