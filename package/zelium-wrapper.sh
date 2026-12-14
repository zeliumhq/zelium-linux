#!/bin/sh
# Copyright 2025 The Helium Authors
# Copyright 2026 The Zelium Authors
# You can use, redistribute, and/or modify this source code under
# the terms of the GPL-3.0 license that can be found in the LICENSE file.

# Starts zelium from the folder it is installed in (/opt/zelium for the .deb).

# Replace when packaging, so that we can easily determine which
# distro the user is using if they open a bug report.
export CHROME_VERSION_EXTRA="custom"

# Let the wrapped binary know that it has been run through the wrapper.
CHROME_WRAPPER="$(readlink -f "$0")"
HERE="$(dirname "$CHROME_WRAPPER")"

export CHROME_WRAPPER
export LD_LIBRARY_PATH="$HERE:$HERE/lib:$HERE/lib.target${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

# The binary is still Helium's: by default it would name its windows after helium.desktop and
# share ~/.config/net.imput.helium with an installed Helium, so that starting zelium while Helium
# runs would open a Helium window. HELIUM_DESKTOP gives the windows zelium's app id (WM_CLASS
# zelium) and makes the browser look for zelium.desktop; HELIUM_CONFIG_HOME moves the profile to
# ~/.config/zelium/net.imput.helium. ZELIUM_CONFIG_HOME puts it elsewhere.
export HELIUM_DESKTOP=zelium.desktop
export HELIUM_CONFIG_HOME="${ZELIUM_CONFIG_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/zelium}"

exec "$HERE/helium" "$@"
