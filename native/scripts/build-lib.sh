#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Builds libtailcat.so (Linux) or libtailcat.dylib (macOS) from the Tailcat commit pinned in
# scripts/bootstrap.sh, with the same trimmed build tags as the other builds. Needs Go and a C compiler.
#   native/scripts/build-lib.sh [out-dir]     (default: native/target/release)
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
out=${1:-"$root/native/target/release"}
commit=$(sed -n 's/^TAILCAT_COMMIT="\([0-9a-f]\{40\}\)".*/\1/p' "$root/scripts/bootstrap.sh")
[ -n "$commit" ] || { echo "No TAILCAT_COMMIT in scripts/bootstrap.sh" >&2; exit 1; }
vendor="$root/vendor/tailcat"

if [ ! -d "$vendor/.git" ]; then
  git clone https://github.com/tailscale/tailcat "$vendor"
fi
git -C "$vendor" fetch -q origin
git -C "$vendor" checkout -q "$commit"

case "$(uname -s)" in
  Darwin) name=libtailcat.dylib ;;
  *) name=libtailcat.so ;;
esac
tags=$(tr -d '[:space:]' < "$vendor/build-tags.txt")
mkdir -p "$out"
# -trimpath keeps the builder's paths out of the library.
(cd "$vendor" && CGO_ENABLED=1 GOTOOLCHAIN=auto go build -trimpath -tags "$tags" -ldflags "-s -w" \
  -buildmode=c-shared -o "$out/$name" ./cmd/libtailcat)
# The generated header isn't needed: open0-tailcat loads the library by name and ABI version.
rm -f "$out/libtailcat.h"
echo "Built $out/$name from Tailcat $commit"
