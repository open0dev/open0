#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Installs Open0 for Mac (formerly Porthole): downloads the disk image, checks it, copies the app. Never uses sudo.
# Read it first, or set OPEN0_APPS to install somewhere other than /Applications.
set -eu

VERSION=0.6.9
SHA256=fd6c264fc29056371d708a9f857e3c45b64e4eeb2b1cb6215311992bb560cc93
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

# Open0 for Linux (beta): the host, so a Mac, iPhone or iPad can open a terminal or share this
# computer's screen. Installs for this user only (~/.local/bin and a systemd user service).
LINUX_VERSION=0.2.0-beta.1
LINUX_SHA256=99f38726d8ac692c3c505fb64cb3ce313014150f3ad3a9a63dbc36279a1ab0d2

linux_main() {
  say "Open0 for Linux is a beta: the terminal works; screen sharing is new, so tell us what breaks"
  say "(support@open0.dev or github.com/open0dev/open0/issues)."
  say
  [ "$(id -u)" != 0 ] || fail "run this as yourself, without sudo."
  [ "$(uname -m)" = x86_64 ] || fail "the Linux beta is for 64-bit Intel and AMD (x86_64) only so far."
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

  say "Downloading Open0 for Linux $LINUX_VERSION (beta)..."
  curl -fL --proto '=https' --proto-redir '=https' --progress-bar -o "$tmp/open0.tar.gz" "$url" || fail "the download failed."
  [ "$(sha256sum "$tmp/open0.tar.gz" | cut -d' ' -f1)" = "$LINUX_SHA256" ] || fail "the download doesn't match its checksum."
  tar -xzf "$tmp/open0.tar.gz" -C "$tmp" || fail "the download didn't unpack."
  sh "$tmp/$name/install.sh" </dev/null || fail "its installer stopped (see above)."
  case "$glibc" in
    2.3[5-8] | 2.3[5-8].*)
      say
      say "Screen sharing on Wayland needs Ubuntu 24.04 or a similar newer system. Here it works when you"
      say "sign in with an X11 session (\"Ubuntu on Xorg\"); the terminal works either way." ;;
  esac
}

case "$(uname -s)" in
  Linux) linux_main "$@" ;;
  *) main "$@" ;;
esac
