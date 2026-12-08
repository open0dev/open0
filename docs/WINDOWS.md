# Open0 for Windows (helper app): plan

A small Windows app that today's Open0 iPhone, iPad and Mac apps can connect to, so someone on a
Mac or iPhone can help a Windows user. It speaks wire protocol v1 ([PROTOCOL.md](PROTOCOL.md)) over
Tailcat only. To a client, it looks like a Mac host with most extras turned off.

Status (Dec 4, 2026): skeleton in `native/` (see [its README](../native/README.md)). No video yet.
It builds, tests and packages on a Windows runner, and today's iPhone app pairs and controls the engine
(on a Mac, without a picture). The app itself hasn't been run by a person on a Windows PC yet: see
"What is verified" below.

## What the user sees

1. **Install.** A normal per-user installer, with no admin prompt. It puts an Open0 icon on the
   desktop and in the Start menu. Uninstall is in Settings › Apps.
2. **First start.** It asks "Open Open0 when you sign in to Windows?" (Yes / No). The answer is
   stored, and the tray menu has a "Open at sign-in" check item to change it.
3. **Main window.** Two big buttons, a list, and a status line:
   - **Get Help.** Starts a one-time session. It shows a link to send to the helper, with a
     **Copy** button. When the helper's device knocks, it shows their name and the 4-digit code
     their device shows too. The user clicks **Allow**. Then it shows "*Name* can see and control
     this PC" with **Disconnect**. Access ends when the user clicks Disconnect, closes the window,
     or the helper's session ends and doesn't come back within 2 minutes (network blips). The
     helper's device is then removed: its key, its secret, and the Tailcat server it used.
   - **Connect.** Lasting access for a trusted person, like pairing with a Mac. Same link, code
     and Allow. Then the device is kept and can connect any time Open0 runs. Below the button
     is **Trusted devices**, with name, kind, last used, and **Remove**. As on the Mac, a device
     unused for 30 days is removed on its own.
   - While anyone is connected, the tray icon changes and the window shows who, with
     **Disconnect**.
4. **Tray.** Open Open0, Open at sign-in ✓, Quit. Closing the window keeps the tray icon while
   trusted devices exist. Otherwise it quits.

## How it maps onto the protocol

No new messages and no new link format; one optional field. It reuses everything a Mac already does over Tailcat:

| Piece | Windows helper |
| --- | --- |
| Pairing link | `porthole://pair?v=1&name=…&port=7300&tc=<throwaway addr>&t=<token>`, as the Mac makes it |
| Pairing | `pairRequest` → 4-digit code (`PairingCode`) → Allow within 90 s → `pairResponse` (with `oneTime: true` for Get Help) |
| Sessions | `hello` → `challenge` → `auth` (HMAC-SHA256) → `authOK` with `hostKey` + `hostProof` (Ed25519) |
| Device kind | `device: {kind: "pc", model: "Windows PC", os: "Windows 11"}`. Today's clients don't know `pc`, so they show a generic computer icon and the text. |
| `authOK` | `acceptsQuality` only. No clipboard, audio, displays, fit, unlock or push. `hostsTerminal: false`. One display. |
| Video | H.264 (`codec 2`), Annex-B from Media Foundation converted to 4-byte length-prefixed NAL units, SPS/PPS in `videoFormat` |
| Input | `InputEvent` → `SendInput`. HID usage → scan code table. Mac keyboard habits: **Command is sent as Ctrl** by default, so Cmd+C/V/Z/A work. A setting turns that off. |

**Get Help vs Connect on the host.** Trusted devices use one long-lived Tailcat server. Its
identity and relay region are pinned, so its address never changes, as on the Mac. Each Get Help
session gets **its own** Tailcat server, with a new identity and only that device on its allowlist.
`pairResponse.routes.tailcatAddress` points at it. Ending help closes that server and discards its
key. So revoking help never restarts the trusted listener, and a leaked help address is dead.
Each Get Help also answers with **its own host ID**, so on the helper's device it never merges with this
PC's trusted entry, and a leftover entry from an older client can't clash with the next help.
(Tailcat has no `disallow`, so the Mac restarts its listener to revoke. This avoids that for the
common case.) Removing a trusted device restarts the trusted listener, as on the Mac.

## Decisions (agreed Dec 4, 2026)

- Stack: Rust with windows-rs, Tailcat's C DLL.
- The Get Help "code" is today's `porthole://pair` link, sent as text. No lookup service.
- Installer and signing: the best that's free (Inno Setup, SignPath Foundation).
- Client changes: only "forget one-time hosts", in a separate small PR.

## Stack

- **Rust**, with the `windows` crate (windows-rs, MIT/Apache) for Win32, WinRT and Media Foundation.
  It has no runtime and makes a small single exe. Its tests run on macOS CI for the protocol part.
- **Tailcat:** `libtailcat.dll`, built with MinGW from the same pinned commit as `scripts/bootstrap.sh`.
  It is loaded at run time (`LoadLibraryW` via `libloading`), so the Rust code builds without it.
  The same wrapper loads `libtailcat.dylib` on macOS for tests.
- **Crates** (all MIT/Apache/BSD, no GPL): `serde`, `serde_json`, `base64`, `sha2`, `hmac`,
  `ed25519-dalek`, `rand`, `libloading`, `windows`.
- **UI:** plain Win32 (one window with buttons and a list view, plus a tray icon via
  `Shell_NotifyIconW`). It's a small UI, so no web view or UI framework.
- **Secrets:** device secrets, the host signing key and Tailcat keys are encrypted with DPAPI
  (`CryptProtectData`, current user) in `%APPDATA%\Open0\host.json`, which is the Windows
  version of the Mac's keychain item.
- **Capture:** DXGI Desktop Duplication of the primary display → copied to memory, pointer drawn
  in → NV12 (BT.709) → Media Foundation's software H.264 encoder: low latency, constant bitrate,
  Baseline, keyframe on `requestKeyframe`. Back-pressure skips encoding, never drops encoded frames.
  Desktop Duplication instead of the planned Windows Graphics Capture: no yellow border on Windows 10,
  no WinRT, and it hands over the pointer shape, which the picture must include. A hardware encoder
  (asynchronous MFT on GPU surfaces) comes later; until then quality levels are sized for the CPU
  (High 1920 px, Balanced 1600 px, Low 1280 px).
- **Run at sign-in:** `HKCU\Software\Microsoft\Windows\CurrentVersion\Run\Open0`. No admin needed.

Layout:

```
native/
  Cargo.toml            workspace
  proto/                open0-proto: wire framing, messages, video payloads, pairing link,
                        pairing code, HMAC auth, HostProof, HID → scan code. Platform-free, tested on macOS
  tailcat/              open0-tailcat: safe wrapper over libtailcat's C ABI (run-time loaded)
  host/                 open0-host: the engine, shared with Linux (docs/LINUX.md)
  linux/                open0: the Linux host
  windows/              open0-helper.exe: tray, window, settings, host engine (Windows only)
  installer/open0.iss   Inno Setup script
  scripts/build-dll.ps1 builds libtailcat.dll from vendor/tailcat
```

## Installer and signing

- **Inno Setup** (recommended). It's free, makes a single `.exe` installer, and is per-user with
  `PrivilegesRequired=lowest`. It installs into `%LOCALAPPDATA%\Programs\Open0`, makes a desktop
  icon, and has an uninstaller. WiX (MSI) can do per-user too, but needs more setup. MSIX
  needs a signed package, and its startup task and per-user Run key behave differently.
- **Code signing, free (decided).** Unsigned remote-control tools get SmartScreen's "Windows
  protected your PC" and are often quarantined by antivirus, so signing matters. The best free route
  is **SignPath Foundation's** program for open-source projects. It gives a free code-signing
  certificate and signs release builds made by GitHub Actions from this public repo, with an approval
  step per release. Apply once, with the Apache-2.0 repo. Sign `open0-helper.exe`, `libtailcat.dll`
  and the installer. Also submit each release to Microsoft's malware analysis portal and to the big
  antivirus vendors' false-positive forms (free). Until SignPath accepts the project, builds are
  unsigned, and the download page says how to get past SmartScreen ("More info" › "Run anyway").
  Later, free: a Microsoft Store listing (the individual developer account is free, and the Store
  signs the package). winget: `Open0.Open0`; `.github/workflows/winget.yml` sends each `windows-v*` release
  there as a pull request (needs the `WINGET_TOKEN` secret).

## iOS/Mac app changes

**None are needed for the MVP to work.** Checked against the code:

- **Paste sends Command-V** (`SessionExtras.paste`). It only runs when `hasClipboard`, and the
  helper doesn't set `acceptsClipboard`, so it never fires. The host also maps Command to Ctrl.
- **Unknown device kind.** `DeviceInfo.checked` keeps an unknown kind as `""`, which shows the
  generic computer icon with "Windows PC · Windows 11".
- **Mission Control / App Windows buttons** send Ctrl+↑ / Ctrl+↓. On Windows these do nothing
  harmful. They just look odd.
- **A finished Get Help session leaves an entry** in the helper's list. Opening it later fails to
  connect, and the user removes it by hand.

**The one client change (decided), in its own small PR:** forget one-time hosts. `PairResponse`
gets an optional `oneTime: true`. The client removes that host when its session ends, so no dead
entry is left. Older clients ignore the field and keep the entry, as above. `docs/PROTOCOL.md` documents it.

Left out for now: a `pc` device kind with its own icon, hiding Mission Control / App Windows for
PCs, and changing "the Mac" in strings to "the computer" for PCs.

## Not in the MVP

UAC prompts and the secure desktop (Ctrl+Alt+Del, the sign-in screen). Those need a SYSTEM service,
which needs an admin install. Clipboard, files, audio, several displays, unlock and terminal are
also left out, along with Tailscale mode (`tailscale whois` on Windows works, so it's an easy
follow-up) and ARM64 builds.

## Risks

- **SmartScreen and antivirus.** See above. This is the largest non-code risk.
- **Manifest.** Any exe that loads `libtailcat.dll` needs a manifest that declares Windows 10+ support, or Tailcat's
  Go code sees an old Windows version and panics (found by CI). The app embeds one, and so do the test binaries.
- **UAC.** While a UAC prompt is up, the helper sees a black screen and input is blocked. Tell the
  user, and show "Waiting for the person to answer a Windows prompt".
- **Windows N editions** have no Media Foundation until the Media Feature Pack is installed. The
  session then has no picture; the app should say so.
- **CPU encoding.** The software encoder costs CPU on old PCs. Hardware encoding is the fix.
- **Per-monitor DPI.** The process is per-monitor-v2 aware. Pointer positions are normalized to the
  captured monitor's physical pixels and sent with `SendInput` absolute coordinates over the virtual
  desktop.
- **Elevated windows.** A normal-integrity process can't send input to admin windows (UIPI).
  Same fix as UAC (a service), so out of scope.
- **App Store clients.** On iPhone/iPad, adding a computer needs Premium, as with a Mac. The free
  Mac app works.

## Milestones

1. **Skeleton (done).** Protocol crate, Tailcat wrapper, engine (pairing, Get Help, trusted
   devices, sessions, auto-revoke), DPAPI store, window with the two buttons, tray, sign-in prompt,
   SendInput, installer script, CI job on a Windows runner.
2. Run it on Windows: the first session from an iPhone and a Mac, with input but no picture.
   Fix what the Windows CI job and real use turn up. *Done so far:* the CI job passes (build, tests,
   real Tailcat from Windows, installer) and checks `SendInput` on the runner's desktop; the iPhone app
   (with the client PR) pairs, connects and sends input to the engine for Get Help and Connect, and
   forgets the Get Help entry when the session ends. *Left:* a person running the installed app on a
   Windows PC, and a session from the Mac app.
3. Capture + H.264, quality levels, DPI and several monitors. `docs/SPIKE.md` rows for Windows.
   *Done so far:* the primary display with the pointer, Desktop Duplication → Media Foundation
   (software), the three quality levels, keyframes on request, recovery after a desktop switch.
   *Left:* hardware encoding, several displays, rotated displays, adaptive bitrate.
4. Signing (SignPath), release builds, download page.

Effort: about 6–8 weeks to a usable MVP, as estimated before.

## What is verified

| What | How |
| --- | --- |
| Wire framing, JSON messages, video payloads, pairing link, pairing code, session HMAC, HostProof, key map | `cargo test` on macOS. Golden values come from the Swift code (`JSONEncoder`, `URLComponents`, CryptoKit) |
| Engine: pairing, the code prompt, single-use links, Get Help end and grace time, trusted devices, removal, terminal refusal | `cargo test` with an in-memory network, and a client that speaks like the apps |
| Tailcat wrapper and engine over real relays: Get Help pairs, connects, authenticates, keeps a stranger out, and ends | Ignored tests, run on macOS against `libtailcat.dylib` built from the pinned commit |
| Tailcat DLL on Windows | CI on `windows-2025`: builds `libtailcat.dll` from the pinned commit and runs the real-relay tests with it |
| `SendInput` (pointer, keys, Command as Ctrl, releaseAll) | CI: an ignored test run on the runner's desktop, checked with `GetCursorPos` and `GetAsyncKeyState` |
| Windows app (window, tray, DPAPI, Run key) | Built in release by CI. **Not run by a person yet** |
| Installer | Built by CI (`iscc`, uploaded unsigned). Not installed by hand yet |
| Today's iPhone app against this host | iOS Simulator, client PR build, against `examples/serve` on a Mac over real relays: Get Help and Connect pair (code shown), connect with HostProof, show a blank picture, send pointer, clicks and keys; the Get Help entry is removed when the session closes, the trusted one stays |
| Today's Mac app against this host | Not yet |
| Screen video (Desktop Duplication → NV12 → Media Foundation H.264) | CI: an ignored test on the runner's desktop (1024×768) gets `videoFormat` then frames, a keyframe on request, and a new format after a quality change. The uploaded stream decodes with ffmpeg on macOS (Constrained Baseline, no errors) and shows the desktop with the pointer. Colour is not signalled in the stream yet (no VUI), so decoders guess BT.601 or BT.709. Not yet seen in the iPhone app |
