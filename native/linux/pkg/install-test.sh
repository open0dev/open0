#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Installs this Open0 for Linux build (a beta) for the current user: the files go to ~/.local/bin, the
# systemd user service starts, and Cisco's OpenH264 (the H.264 encoder screen sharing needs) is
# downloaded if the system has none. No root. Run it from the unpacked folder: ./install.sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
bin=${OPEN0_BIN:-"$HOME/.local/bin"}

if [ "$(id -u)" = 0 ]; then
  echo "Run this as the user who will use Open0, not as root." >&2
  exit 1
fi
mkdir -p "$bin"
# Stopped first so an update can replace the running files.
systemctl --user stop open0.service 2>/dev/null || true
install -m 0755 "$here/open0" "$here/open0d" "$here/open0-wayland" "$bin/"
install -m 0644 "$here/libtailcat.so" "$bin/"
echo "Installed open0, open0d, open0-wayland and libtailcat.so in $bin."

"$bin/open0" install-service
systemctl --user restart open0.service

echo
"$bin/open0" get-openh264 || echo "Screen sharing needs OpenH264: install your distribution's openh264 package, or run: open0 get-openh264"

# ~/.local/bin is on the PATH of new sign-ins on most systems, but not of this terminal or of
# terminals opened before then: add it for shells started from now on.
newpath=''
case ":$PATH:" in
  *":$bin:"*) ;;
  *)
    for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
      if [ -f "$rc" ] && ! grep -qs '# Added by Open0' "$rc"; then
        printf '\n# Added by Open0: its commands are in %s\ncase ":$PATH:" in *":%s:"*) ;; *) export PATH="%s:$PATH" ;; esac\n' \
          "$bin" "$bin" "$bin" >> "$rc"
      fi
    done
    newpath=1
    ;;
esac

# On a Wayland desktop, ask now for screen sharing, while someone is at the computer.
allowed=''
if [ "${XDG_SESSION_TYPE:-}" = wayland ] && [ -n "${WAYLAND_DISPLAY:-}" ]; then
  echo
  "$bin/open0" allow-screen && allowed=1
fi

cat <<MSG

Next:
  open0 pair        add your iPhone, iPad or Mac (scan the QR code with Open0)
  open0 status      what's running, and what screen sharing still needs
  journalctl --user -u open0 -f      the log

To get in while the screen is locked: in Open0 on your iPhone, iPad or Mac, open this computer's
info and choose "Log In Automatically…" to save this computer's password there. Locked, the app
then unlocks it with that password (checked here) before showing the screen.
MSG
if [ -n "$newpath" ]; then
  echo
  echo "Open a new terminal to type open0, or in this one run:  export PATH=\"$bin:\$PATH\""
fi
if [ "${XDG_SESSION_TYPE:-}" = wayland ] && [ -z "$allowed" ]; then
  echo
  echo "Screen sharing on this Wayland desktop needs a yes at the computer once: run  open0 allow-screen"
fi
