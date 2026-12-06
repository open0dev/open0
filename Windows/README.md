# Open0 for Windows

A small Windows app that the Open0 apps on Mac, iPhone and iPad connect to, so someone can help
a Windows user. Plan, decisions and status: [docs/WINDOWS.md](../docs/WINDOWS.md).

```
proto/     open0-proto: wire protocol v1 (framing, messages, video payloads, pairing link,
           pairing code, session HMAC, HostProof, HID → scan codes). Runs and tests anywhere.
tailcat/   open0-tailcat: safe wrapper over libtailcat's C ABI, loaded at run time
host/      open0-host: the engine (pairing, Get Help, trusted devices, sessions), no Windows code
helper/    open0-helper.exe: window, tray, sign-in prompt, DPAPI store, SendInput (Windows only)
installer/ Inno Setup script and icon
scripts/   build-dll.ps1: libtailcat.dll from the Tailcat commit pinned in scripts/bootstrap.sh
```

## Build on Windows

Needs Rust (MSVC toolchain), Go, MinGW-w64 `gcc` (cgo can't use MSVC) and Inno Setup 6.

```powershell
cd Windows
cargo test --workspace
./scripts/build-dll.ps1
cargo build --release -p open0-helper
iscc /DBuildDir=..\target\release installer\open0.iss   # → installer\Output\Open0-Setup-0.1.0.exe
```

CI (`.github/workflows/windows.yml`) does the same on every change under `Windows/` and keeps the
unsigned installer as a build artifact.

## Test anywhere

```sh
cd Windows
cargo test --workspace                                       # protocol, engine (in-memory network), wrapper
cargo check -p open0-helper --target x86_64-pc-windows-msvc  # the Windows app type-checks on a Mac
```

With a `libtailcat` built for your system (`go build -buildmode=c-shared` in `vendor/tailcat`),
these run over real Tailcat relays:

```sh
TAILCAT_LIB=/path/to/libtailcat.dylib cargo test -p open0-tailcat --test real -- --ignored
TAILCAT_LIB=/path/to/libtailcat.dylib cargo test -p open0-host --test real_tailcat -- --ignored
```

`cargo run -p open0-host --example serve -- /path/to/libtailcat.dylib [help|connect]` runs the engine
with no screen and prints a pairing link, so the Open0 apps can pair with it and connect.
