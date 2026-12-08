# Open0 native hosts (Windows, Linux)

One Rust workspace for the hosts that aren't Macs: a small Windows app that the Open0 apps on Mac,
iPhone and iPad connect to, so someone can help a Windows user, and (in progress) a Linux host
that offers a terminal first. Plans, decisions and status: [docs/WINDOWS.md](../docs/WINDOWS.md),
[docs/LINUX.md](../docs/LINUX.md).

```
proto/     open0-proto: wire protocol v1 (framing, messages, video payloads, pairing link,
           pairing code, session HMAC, HostProof, HID → scan codes). Runs and tests anywhere.
tailcat/   open0-tailcat: safe wrapper over libtailcat's C ABI, loaded at run time
pty/       open0-pty: login shells on a PTY, kept per device for re-attach (Unix)
host/      open0-host: the engine (pairing, Get Help, trusted devices, screen and terminal sessions),
           no platform code. Each app says what it offers: a screen (Desktop), terminals, or both
windows/   open0-helper.exe: window, tray, sign-in prompt, DPAPI store, SendInput (Windows only)
linux/     open0d (the service) and open0 (its CLI): Open0 for Linux, a terminal for paired devices
installer/ Inno Setup script and icon (Windows)
scripts/   build-dll.ps1 (Windows) and build-lib.sh (Linux, macOS): libtailcat from the Tailcat
           commit pinned in scripts/bootstrap.sh
```

## Build on Windows

Needs Rust (MSVC toolchain), Go, MinGW-w64 `gcc` (cgo can't use MSVC) and Inno Setup 6.

```powershell
cd native
cargo test --workspace
./scripts/build-dll.ps1
cargo build --release -p open0-helper
iscc /DBuildDir=..\target\release installer\open0.iss   # → installer\Output\Open0-Setup-0.2.0.exe
```

CI (`.github/workflows/windows.yml`) does the same on every change under `native/` and keeps the
unsigned installer as a build artifact.

## Build on Linux

Needs Rust, Go and a C compiler.

```sh
cd native
cargo test --workspace
./scripts/build-lib.sh                 # → target/release/libtailcat.so
cargo build --release -p open0-linux   # → target/release/open0 and open0d
cp target/release/libtailcat.so target/release/open0 target/release/open0d ~/.local/bin/
open0 install-service                  # runs open0d as a systemd user service
open0 pair                             # adds a device (QR code and link)
```

`open0 --help` lists the rest (`help`, `devices`, `remove`, `terminal`, `status`, `config`).
`open0 serve` runs the service in the foreground instead. It runs as you and refuses root unless
given `--allow-root`. Every device you allow can open a shell as you. State lives in
`~/.config/open0` (`host.json` sealed with `host.key`, both 0600). It also runs on macOS, for
trying it with the apps during development.

CI (`.github/workflows/linux.yml`) does the same on ubuntu, then runs the Tailcat tests below over
real relays.

## Test anywhere

```sh
cd native
cargo test --workspace                                       # protocol, engine (in-memory network), wrapper
cargo check -p open0-helper --target x86_64-pc-windows-msvc  # the Windows app type-checks on a Mac
```

With a `libtailcat` built for your system (`scripts/build-lib.sh` on Linux and macOS), these run
over real Tailcat relays:

```sh
TAILCAT_LIB=/path/to/libtailcat.dylib cargo test -p open0-tailcat --test real -- --ignored
TAILCAT_LIB=/path/to/libtailcat.dylib cargo test -p open0-host --test real_tailcat -- --ignored
TAILCAT_LIB=/path/to/libtailcat.dylib cargo test -p open0-linux --test terminal_tailcat -- --ignored
TAILCAT_LIB=/path/to/libtailcat.dylib cargo test -p open0-linux --test service_tailcat -- --ignored
```

`cargo run -p open0-host --example serve -- /path/to/libtailcat.dylib [help|connect]` runs the engine
with no screen and prints a pairing link, so the Open0 apps can pair with it and connect.
