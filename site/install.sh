#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Installs Open0 for Mac (formerly Porthole): downloads the disk image, checks it, copies the app. Never uses sudo.
# Read it first, or set OPEN0_APPS to install somewhere other than /Applications.
set -eu

VERSION=0.6.13
SHA256=2e1cd60a67d3ee9d0880e644142951de1f6e0f7d8f3bdc2b9c404734990c6569
NAME=Open0
URL="https://github.com/open0dev/open0/releases/download/v$VERSION/$NAME-$VERSION.dmg"
REQUIREMENT='identifier "app.porthole.mac" and anchor apple generic and notarized'

tmp='' mounted='' staged='' old='' legacy=''
say() { printf '%s\n' "$*"; }
fail() { printf 'Open0 was not installed: %s\n' "$*" >&2; exit 1; }

cleanup() {
  # A half-finished swap puts the previous version back.
  if [ -n "$old" ] && [ -e "$old" ] && [ ! -e "$dest" ]; then mv "$old" "$dest"; fi
  [ -z "$staged" ] || rm -rf "$staged"
  [ -z "$mounted" ] || hdiutil detach -quiet "$tmp/mnt" 2>/dev/null || hdiutil detach -quiet -force "$tmp/mnt" 2>/dev/null || return 0
  [ -z "$tmp" ] || rm -rf "$tmp"
}

# Everything is in a function so that a download cut short runs nothing.
main() {
  [ "$(uname -s)" = Darwin ] || fail "it only runs on a Mac."
  [ "$(id -u)" != 0 ] || fail "run this as yourself, without sudo."
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail "it needs macOS 14 or later."
  [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] || fail "it needs a Mac with Apple silicon."

  custom=${OPEN0_APPS:-${PORTHOLE_APPS:-}}
  apps=${custom:-/Applications}
  if [ ! -w "$apps" ]; then
    [ -z "$custom" ] || fail "can't write to $apps."
    apps="$HOME/Applications"
    mkdir -p "$apps"
  fi
  dest="$apps/Open0.app"

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    id=$(plutil -extract CFBundleIdentifier raw -o - "$dest/Contents/Info.plist" 2>/dev/null || true)
    [ "$id" = app.porthole.mac ] || fail "$dest is a different app, such as the App Store version. Quit it, move it to the Trash, then run this again."
  fi
  # A copy from before the rename: replaced too, so there's only one.
  if [ -d "$apps/Porthole.app" ] && [ "$(plutil -extract CFBundleIdentifier raw -o - "$apps/Porthole.app/Contents/Info.plist" 2>/dev/null || true)" = app.porthole.mac ]; then
    legacy="$apps/Porthole.app"
  fi
  if pgrep -xq Open0 || pgrep -xq Porthole; then fail "Open0 is running. Quit it from its menu, then run this again."; fi

  tmp=$(mktemp -d)
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM

  say "Downloading Open0 $VERSION..."
  curl -fL --proto '=https' --proto-redir '=https' --progress-bar -o "$tmp/Open0.dmg" "$URL" || fail "the download failed."
  [ "$(shasum -a 256 "$tmp/Open0.dmg" | cut -d' ' -f1)" = "$SHA256" ] || fail "the download doesn't match its checksum."

  mkdir "$tmp/mnt"
  hdiutil attach -quiet -nobrowse -readonly -mountpoint "$tmp/mnt" "$tmp/Open0.dmg" </dev/null || fail "the disk image didn't open."
  mounted=1
  app="$tmp/mnt/$NAME.app"
  [ -d "$app" ] || fail "the app is missing from the disk image."

  staged="$apps/.Open0-install-$$.app"
  ditto "$app" "$staged" || fail "couldn't copy it to $apps."
  # Check the copy that will run, not just the image.
  codesign --verify --deep --strict -R="$REQUIREMENT" "$staged" 2>/dev/null || fail "its signature or notarization isn't valid."
  spctl --assess --type execute "$staged" 2>/dev/null || fail "macOS doesn't accept it on this Mac."

  if [ -e "$dest" ]; then
    old="$tmp/previous.app"
    mv "$dest" "$old" || fail "couldn't replace $dest."
  fi
  mv "$staged" "$dest" || fail "couldn't move it into $apps."
  staged=''
  [ -z "$legacy" ] || rm -rf "$legacy" || say "Couldn't remove the old $legacy. Move it to the Trash yourself."

  say "Installed Open0 $VERSION in $apps."
  say "Open it with:  open \"$dest\""
  say "It lives in the menu bar and will ask for two permissions."
}

# Open0 for Linux: the host, so a Mac, iPhone or iPad can open a terminal or share this
# computer's screen. Installs for this user only (~/.local/bin and a systemd user service), and
# keeps itself up to date with a daily systemd user timer that runs this script again
# (OPEN0_AUTO_UPDATE=0 when installing leaves it off; OPEN0_AUTO_UPDATE=1 is the timer's own run).
LINUX_VERSION=0.2.1
LINUX_SHA256=aaa8570d4e9f2a78ebbde1c6646eca5c6848a7e3cc40fa098356e76ccd92509e

linux_data() { printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/open0"; }
linux_units() { printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"; }

# The daily check: this script, from open0.dev, run again. Updates only when the version here changed.
linux_auto_update() {
  units=$(linux_units)
  mkdir -p "$units"
  cat > "$units/open0-update.service" <<'UNIT'
[Unit]
Description=Open0: install the newest Open0 for Linux
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=OPEN0_AUTO_UPDATE=1
ExecStart=/bin/sh -c 'curl -fsSL --proto =https https://open0.dev/install.sh | sh'
UNIT
  cat > "$units/open0-update.timer" <<'UNIT'
[Unit]
Description=Open0: check for a newer Open0 for Linux every day

[Timer]
OnBootSec=15min
OnUnitActiveSec=1d
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  systemctl --user daemon-reload && systemctl --user enable --now open0-update.timer >/dev/null 2>&1
}

linux_main() {
  if [ "${OPEN0_AUTO_UPDATE:-}" = 1 ] && [ "$(cat "$(linux_data)/version" 2>/dev/null)" = "$LINUX_VERSION" ]; then
    say "Open0 for Linux $LINUX_VERSION is up to date."
    return 0
  fi
  [ "$(id -u)" != 0 ] || fail "run this as yourself, without sudo."
  [ "$(uname -m)" = x86_64 ] || fail "Open0 for Linux is for 64-bit Intel and AMD (x86_64) only so far."
  command -v systemctl >/dev/null 2>&1 || fail "it needs systemd."
  for tool in curl tar sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || fail "it needs $tool."
  done
  glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | cut -d' ' -f2)
  case "$glibc" in
    2.[0-9] | 2.[0-9].* | 2.[12][0-9] | 2.[12][0-9].* | 2.3[0-4] | 2.3[0-4].* | '')
      fail "it needs a newer Linux, such as Ubuntu 22.04 or later." ;;
  esac

  name="open0-linux-$LINUX_VERSION-x86_64"
  url="https://github.com/open0dev/open0/releases/download/linux-v$LINUX_VERSION/$name.tar.gz"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 1' HUP INT TERM

  say "Downloading Open0 for Linux $LINUX_VERSION..."
  curl -fL --proto '=https' --proto-redir '=https' --progress-bar -o "$tmp/open0.tar.gz" "$url" || fail "the download failed."
  [ "$(sha256sum "$tmp/open0.tar.gz" | cut -d' ' -f1)" = "$LINUX_SHA256" ] || fail "the download doesn't match its checksum."
  tar -xzf "$tmp/open0.tar.gz" -C "$tmp" || fail "the download didn't unpack."
  if [ "${OPEN0_AUTO_UPDATE:-}" = 1 ]; then
    # Nobody is at the computer: never ask the desktop anything.
    env -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE sh "$tmp/$name/install.sh" </dev/null || fail "its installer stopped (see above)."
  else
    sh "$tmp/$name/install.sh" </dev/null || fail "its installer stopped (see above)."
  fi
  mkdir -p "$(linux_data)" && printf '%s\n' "$LINUX_VERSION" > "$(linux_data)/version"
  if [ "${OPEN0_AUTO_UPDATE:-}" = 1 ]; then
    say "Updated Open0 for Linux to $LINUX_VERSION."
  elif [ "${OPEN0_AUTO_UPDATE:-}" = 0 ]; then
    say
    say "Automatic updates are off. Run this again to update."
  elif [ -f "$(linux_units)/open0-update.timer" ] && [ "$(systemctl --user is-enabled open0-update.timer 2>/dev/null)" = disabled ]; then
    say
    say "Automatic updates stay off, as you set. To turn them on:  systemctl --user enable --now open0-update.timer"
  elif linux_auto_update; then
    say
    say "Open0 updates itself: once a day it checks open0.dev for a newer version. To turn that off:"
    say "  systemctl --user disable --now open0-update.timer"
  fi
  case "$glibc" in
    2.3[5-8] | 2.3[5-8].*)
      say
      say "Screen sharing on Wayland needs Ubuntu 24.04 or a similar newer system. Here it works when you"
      say "sign in with an X11 session (\"Ubuntu on Xorg\"); the terminal works either way." ;;
  esac

  # Last, so it isn't scrolled away. The full path when this terminal can't find open0 yet.
  if [ "${OPEN0_AUTO_UPDATE:-}" != 1 ]; then
    bin=${OPEN0_BIN:-"$HOME/.local/bin"}
    case ":$PATH:" in
      *":$bin:"*) pair='open0 pair' ;;
      *) pair="$bin/open0 pair" ;;
    esac
    say
    say "To add your iPhone, iPad or Mac, run:  $pair"
  fi
}

case "$(uname -s)" in
  Linux) linux_main "$@" ;;
  *) main "$@" ;;
esac
