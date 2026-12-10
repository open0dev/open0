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

case ":$PATH:" in
  *":$bin:"*) ;;
  *) echo; echo "Add $bin to your PATH to type open0 directly." ;;
esac
cat <<MSG

Next:
  $bin/open0 pair        add your iPhone, iPad or Mac (scan the QR code with Open0)
  $bin/open0 status      what's running
  journalctl --user -u open0 -f      the log

Screen sharing: X11 desktops share right away. On a Wayland desktop (GNOME, KDE), run
  $bin/open0 allow-screen
once while you're at the computer: the desktop asks to share the screen, and Open0 remembers it.
MSG
