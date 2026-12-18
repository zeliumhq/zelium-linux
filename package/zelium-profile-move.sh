# Copyright 2026 The Zelium Authors
# You can use, redistribute, and/or modify this source code under
# the terms of the GPL-3.0 license that can be found in the LICENSE file.

# Sourced by the wrappers (zelium-wrapper, the AppImage's AppRun, the Nix package's) right before
# they start the browser. Defines zelium_move_profile, which moves a profile from where the
# packages kept it until zelium's rename of 2026-12-18 to where the browser keeps it now.
#
# Until then the binary was Helium's, and the wrappers set HELIUM_CONFIG_HOME so that it kept its
# profile in ~/.config/zelium/net.imput.helium ($ZELIUM_CONFIG_HOME/net.imput.helium when that is
# set). The browser now keeps it in ~/.config/zelium itself ($ZELIUM_CONFIG_HOME/zelium), as
# Chromium keeps ~/.config/chromium. Without the move it would start with an empty profile.
#
# Returns 1 when an older zelium still runs on the old profile, as Startup boost's windowless
# browser does after an update: nothing moves then, and _zelium_old names the old profile. The
# wrapper starts the browser on it (--user-data-dir), which hands the command line to the running
# one, and the move happens at a start after that one has quit. Starting on the default profile
# instead would make a new, empty one there, and the old one would never move.
#
# Like the browser, this takes an empty ZELIUM_CONFIG_HOME for an unset one.

zelium_move_profile() {
    # CHROME_USER_DATA_DIR names the profile this start uses, so the default one stays as it is.
    [ -z "${CHROME_USER_DATA_DIR:-}" ] || return 0
    if [ -n "${ZELIUM_CONFIG_HOME:-}" ]; then
        _zelium_new="$ZELIUM_CONFIG_HOME/zelium"
        _zelium_old="$ZELIUM_CONFIG_HOME/net.imput.helium"
    else
        _zelium_new="${XDG_CONFIG_HOME:-$HOME/.config}/zelium"
        _zelium_old="$_zelium_new/net.imput.helium"
    fi
    _zelium_movable || return 0

    # Two wrappers started together (an autostart entry and a click) must not both move: the one
    # that waits finds the move done. The lock is the kernel's, so a move cut short by a crash
    # leaves no stale lock behind. Without flock, or where the lock file can't be made, the move
    # goes unguarded. (A plain exec that fails to open a file ends dash and busybox sh.)
    _zelium_lockfile="${_zelium_old%/*}/.zelium-profile-move.lock"
    _zelium_locked=
    if command -v flock >/dev/null 2>&1 \
            && { command exec 9>"$_zelium_lockfile"; } 2>/dev/null; then
        _zelium_locked=1
        flock -w 60 9 || :
    fi
    _zelium_result=0
    if _zelium_movable; then
        if _zelium_old_runs; then
            _zelium_result=1
        else
            _zelium_move
        fi
    fi
    if [ -n "$_zelium_locked" ]; then
        # A wrapper that waits on this file still finds nothing left to move.
        rm -f "$_zelium_lockfile"
        exec 9>&-
    fi
    return "$_zelium_result"
}

# A profile is there to move, into a place that holds no profile yet.
_zelium_movable() {
    [ -d "$_zelium_old" ] && [ ! -L "$_zelium_old" ] \
        && [ ! -e "$_zelium_new/Local State" ] && [ ! -L "$_zelium_new/Local State" ]
}

# The old profile's SingletonLock link names this host and a browser that still runs. A lock left
# by a crash names a process that is gone, or one that has since taken its number and isn't a
# browser.
_zelium_old_runs() {
    _zelium_lock="$(readlink "$_zelium_old/SingletonLock" 2>/dev/null)" || return 1
    [ "${_zelium_lock%-*}" = "$(uname -n)" ] || return 1
    _zelium_pid="${_zelium_lock##*-}"
    kill -0 "$_zelium_pid" 2>/dev/null || return 1
    # The browser process keeps its binary's name. Without /proc, take it for the browser.
    _zelium_comm="$(cat "/proc/$_zelium_pid/comm" 2>/dev/null)" || return 0
    case "$_zelium_comm" in
        *helium* | *zelium* | *chrom*) return 0 ;;
        *) return 1 ;;
    esac
}

# Entry by entry, so that the old directory can sit inside the new one; nothing already there is
# replaced. Local State goes last: a move cut short leaves it behind, and the next start finishes
# the move.
_zelium_move() {
    mkdir -p "$_zelium_new" || return 0
    for _zelium_entry in "$_zelium_old"/* "$_zelium_old"/.[!.]* "$_zelium_old"/..?*; do
        [ -e "$_zelium_entry" ] || [ -L "$_zelium_entry" ] || continue
        _zelium_name="${_zelium_entry##*/}"
        [ "$_zelium_name" != "Local State" ] || continue
        _zelium_move_entry || return 0
    done
    _zelium_entry="$_zelium_old/Local State"
    _zelium_name="Local State"
    if [ -e "$_zelium_entry" ] || [ -L "$_zelium_entry" ]; then
        _zelium_move_entry || return 0
    fi
    # Left behind only if something of the same name was in the way.
    rmdir "$_zelium_old" 2>/dev/null || :
    echo "zelium: moved the profile from $_zelium_old to $_zelium_new" >&2
}

_zelium_move_entry() {
    if [ -e "$_zelium_new/$_zelium_name" ] || [ -L "$_zelium_new/$_zelium_name" ]; then
        return 0
    fi
    mv "$_zelium_entry" "$_zelium_new/"
}
