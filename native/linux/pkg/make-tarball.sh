#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Packs a built open0, open0d and libtailcat.so with the test installer:
#   native/linux/pkg/make-tarball.sh NAME [bin-dir]   → NAME.tar.gz and NAME.tar.gz.sha256 here
set -eu

name=$1
bin=${2:-target/release}
pkg=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
mkdir "$dir/$name"
cp "$bin/open0" "$bin/open0d" "$bin/open0-wayland" "$bin/libtailcat.so" "$dir/$name/"
cp "$pkg/install-test.sh" "$dir/$name/install.sh"
cp "$pkg/../../../LICENSE" "$dir/$name/LICENSE" 2>/dev/null || true
tar -C "$dir" -czf "$name.tar.gz" --owner=0 --group=0 "$name"
sha256sum "$name.tar.gz" > "$name.tar.gz.sha256"
rm -rf "$dir"
cat "$name.tar.gz.sha256"
