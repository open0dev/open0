#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Installs Open0 for Mac (formerly Porthole): downloads the disk image, checks it, copies the app. Never uses sudo.
# Read it first, or set OPEN0_APPS to install somewhere other than /Applications.
set -eu

VERSION=0.6.0
SHA256=1eea79778486ea6179fe5eeabbc5ccaa1323e3e950f836e4e0cb5b984c5270c2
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

main "$@"
