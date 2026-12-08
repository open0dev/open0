#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds and runs the wire fuzz target (Fuzz/WireFuzz.swift). Needs a Linux Swift toolchain:
# Xcode's has no libFuzzer. On a Mac, run it in a container:
#   docker run --rm -v "$PWD:/src" -w /src swift:6.1 scripts/fuzz.sh 60
# The argument is how many seconds to fuzz (default 60). Crashes are saved as Fuzz/crash-*.
set -euo pipefail
cd "$(dirname "$0")/.."
seconds="${1:-60}"
core=Sources/PortholeCore
swiftc -sanitize=fuzzer,address -parse-as-library -O -o .build/wirefuzz \
  "$core/Wire.swift" "$core/Messages.swift" "$core/DeviceInfo.swift" "$core/Video.swift" "$core/Clipboard.swift" \
  "$core/AudioFormat.swift" "$core/Call.swift" "$core/Fragment.swift" \
  Fuzz/WireFuzz.swift
mkdir -p .build/fuzz-corpus
.build/wirefuzz .build/fuzz-corpus -max_total_time="$seconds" -artifact_prefix=Fuzz/ -print_final_stats=1
