# SPDX-License-Identifier: Apache-2.0
# Builds libtailcat.dll from the Tailcat commit pinned in scripts/bootstrap.sh, with the same
# trimmed build tags as the Apple builds. Needs Go and MinGW-w64 gcc (cgo can't use MSVC).
#   pwsh Windows/scripts/build-dll.ps1 [-Out Windows/target/release]
param([string]$Out = "")
$ErrorActionPreference = "Stop"

$root = (Resolve-Path "$PSScriptRoot/../..").Path
if (-not $Out) { $Out = Join-Path $root "Windows/target/release" }
$commit = (Select-String -Path (Join-Path $root "scripts/bootstrap.sh") -Pattern 'TAILCAT_COMMIT="([0-9a-f]{40})"').Matches[0].Groups[1].Value
$vendor = Join-Path $root "vendor/tailcat"

if (-not (Test-Path (Join-Path $vendor ".git"))) {
    git clone https://github.com/tailscale/tailcat $vendor
}
git -C $vendor fetch -q origin
git -C $vendor checkout -q $commit

$tags = (Get-Content (Join-Path $vendor "build-tags.txt") -Raw).Trim()
$env:CGO_ENABLED = "1"
$env:GOTOOLCHAIN = "auto"
# Keep the builder's paths out of the DLL.
$env:GOFLAGS = "-trimpath"
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Push-Location $vendor
try {
    go build -tags $tags -ldflags "-s -w" -buildmode=c-shared -o (Join-Path $Out "libtailcat.dll") ./cmd/libtailcat
    if ($LASTEXITCODE -ne 0) { throw "go build failed" }
} finally {
    Pop-Location
}
# The generated header isn't needed: open0-tailcat loads the DLL by name and ABI version.
Remove-Item -ErrorAction SilentlyContinue (Join-Path $Out "libtailcat.h")
Write-Host "Built $(Join-Path $Out 'libtailcat.dll') from Tailcat $commit"
