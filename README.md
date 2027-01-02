<div align="center">

<img src="docs/brand/logo.png" width="140" alt="Open0 logo: a glass ring with a mint bead">

# Open0

**Your computer's screen, terminal and calls, on your iPhone, iPad and Mac.**<br>
Reach a Mac, a Windows PC or a Linux computer, over Tailscale (Mac) or the built-in Tailcat. No VNC, no port forwarding, nothing exposed to the internet.

[![License](https://img.shields.io/github/license/open0dev/open0?color=006B47)](LICENSE)
[![Release](https://img.shields.io/github/v/release/open0dev/open0?include_prereleases&color=006B47)](https://github.com/open0dev/open0/releases)
[![CI](https://github.com/open0dev/open0/actions/workflows/ci.yml/badge.svg)](https://github.com/open0dev/open0/actions/workflows/ci.yml)
[![CodeQL](https://github.com/open0dev/open0/actions/workflows/codeql.yml/badge.svg)](https://github.com/open0dev/open0/actions/workflows/codeql.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/open0dev/open0/badge)](https://scorecard.dev/viewer/?uri=github.com/open0dev/open0)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/17476/badge)](https://www.bestpractices.dev/projects/17476)
[![Downloads](https://img.shields.io/github/downloads/open0dev/open0/total?color=006B47)](https://github.com/open0dev/open0/releases)
[![Stars](https://img.shields.io/github/stars/open0dev/open0?style=flat&color=006B47)](https://github.com/open0dev/open0/stargazers)
<br>
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111?logo=apple)
![iOS and iPadOS 17+](https://img.shields.io/badge/iOS%20%26%20iPadOS-17%2B-111?logo=apple)
![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)
![SwiftUI](https://img.shields.io/badge/SwiftUI-0A84FF?logo=swift&logoColor=white)
![Tailscale](https://img.shields.io/badge/works%20with-Tailscale-242424?logo=tailscale)
[![PRs welcome](https://img.shields.io/badge/PRs-welcome-006B47)](CONTRIBUTING.md)

[**Website**](https://open0.dev/) · [**Download for Mac, Windows or Linux**](https://open0.dev/#get) · [**iPhone and iPad**](https://apps.apple.com/app/id6841967633) · [**How to use it**](#use-it) · [**Security**](SECURITY.md) · [**Support**](mailto:support@open0.dev)

<sub>Mac App Store: coming soon.</sub>

<br>

<img src="docs/screenshots/ipad-screen.webp" width="780" alt="An iPad showing a Mac's desktop in Open0">

</div>

> [!NOTE]
> **Early release.** It works, and it is still changing. Known gaps are listed in [SECURITY.md](SECURITY.md).

## What it does

<div align="center">
<img src="docs/screenshots/demo.gif" width="720" alt="An iPhone controlling the demo Mac: the pointer moves, a list scrolls, and a pinch zooms in to 3.7 times">
<br><sub>The built-in demo Mac on an iPhone: move the pointer, click, scroll, pinch to zoom.</sub>
</div>

- **Screen:** HEVC video with touch, trackpad, keyboard and Pencil. Quality can be changed while connected.
- **Nano mode:** half fold an iPhone Duo and it works like a tiny laptop, with your Mac above and a keyboard and trackpad below.
- **Video calls:** talk with the person at the Mac, with video or voice only, without leaving the session. Calls are free.
- **Windows and Linux too:** see and control a Windows PC, or a Linux computer's screen and terminal. Clipboard, files, sound and calls work with a Mac only for now.
- **Terminal:** a real shell on a Mac or a Linux computer that survives a dropped connection. Off until you allow it.
- **Clipboard, files, sound and displays:** copy and paste both ways, exchange files, hear the Mac, switch displays or fit the Mac to your screen.
- **Siri, Shortcuts, Spotlight, widgets and Control Center** open a Mac, and open sessions show on the Lock Screen.
- **Demo Mac:** try it all without a Mac or a connection.
- **Mac to Mac:** the Mac app both shares its screen and connects to other Macs.
- **Get Help:** show your iPhone or iPad screen, view-only, to someone on a Mac (iOS 27).
- **You stay in charge:** the Mac shows who is connected and how, with a Disconnect button. Unused devices lose access by themselves.
- **iCloud sync** of your list of Macs, as an option: end-to-end encrypted in iCloud Keychain, without pairings or keys. Not in builds from source unless you set a keychain group.
- **Log in to a locked Mac** with a password saved behind Face ID or Touch ID, as an option.
- **App lock** with Face ID, Touch ID or a passcode.

<div align="center">
<table>
<tr>
<td align="center"><img src="docs/screenshots/iphone-macs.webp" width="220" alt="The list of Macs on an iPhone"><br><sub>Your Macs</sub></td>
<td align="center"><img src="docs/screenshots/iphone-terminal.webp" width="220" alt="A terminal on an iPhone"><br><sub>Terminal</sub></td>
<td align="center"><img src="docs/screenshots/iphone-get-help.webp" width="220" alt="Get Help asking to compare a code"><br><sub>Get Help</sub></td>
</tr>
</table>
<img src="docs/screenshots/mac-screen.webp" width="660" alt="A Mac controlling another Mac"><br>
<sub>From another Mac</sub>
<br><br>
<img src="docs/screenshots/iphone-duo.webp" width="560" alt="Open0 on an open iPhone Duo"><br>
<sub>iPhone Duo</sub>
<br><br>
<sub>All names and content in the screenshots are made up.</sub>
</div>

## How it connects

```mermaid
flowchart LR
  D["iPhone / iPad"] -->|"Tailscale: your tailnet ACL decides"| M["Open0 on your Mac"]
  D -->|"Tailcat: paired once by QR code"| M
  M -->|encoded video| D
```

More diagrams are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Two ways to connect

| | Tailscale | Tailcat (built in) |
| --- | --- | --- |
| Needs | Tailscale on the Mac and the iPhone/iPad, same tailnet | Nothing extra; no account |
| Getting access | **Your tailnet ACL is the only gate.** No pairing. On the phone, type the Mac's name. | **Scan a QR code (or open a link) once.** |
| Staying trusted | As long as your ACL allows it | As long as the device keeps using it |
| Losing access | Change the ACL | Remove it from the Mac's menu, or automatically after **30 days** unused (configurable: 7–90 days or never) |
| Who's connected | The Mac shows the Tailscale user and device | The Mac shows the paired device's name |

Optional: **Also require my own Tailscale user** (Settings › Access) for shared tailnets.
To restrict access in your tailnet policy, add a grant like this (the Mac app generates it for you):

```json
"grants": [
  { "src": ["you@example.com"], "dst": ["you@example.com"], "ip": ["tcp:7300"] }
]
```

## Apps

| App | Price | License | Where |
| --- | --- | --- | --- |
| **Open0 for Mac**: menu bar app, needed on every Mac you want to reach | Free | Apache-2.0 | `Apps/PortholeMac` + `Sources/PortholeHostKit` |
| `open0-host`: headless CLI with the same engine | Free | Apache-2.0 | `Sources/PortholeHost` |
| **Open0 for iPhone & iPad** | Free to get help and to share one computer's screen. More computers, the terminal, clipboard, files, widgets and Apple Watch are Premium: yearly with 7 days free, or a one-time purchase. It funds the project | Apache-2.0 (build it yourself if you like) | `Apps/PortholeiOS` |
| Protocol + core library | Free | Apache-2.0 | `Sources/PortholeCore`, `docs/PROTOCOL.md` |

## Install

Put Open0 on every Mac you want to reach. The Mac app is free and comes in two versions. Pick one per Mac:

| | Mac App Store | GitHub download |
| --- | --- | --- |
| Share this Mac's screen | Yes | Yes |
| Connect to other Macs | Yes | Yes |
| **Open a terminal on this Mac from other devices** | **No** | **Yes**, off until you allow it |
| Check which Tailscale user is connecting | No | Yes |

**Want a terminal? Use the GitHub version.** Apple's sandbox doesn't let the App Store version open one,
so Open0 doesn't show the Terminal option for Macs that run it.

- **Mac App Store:** coming soon.
- **GitHub download:** get the latest notarized build from the
  [Releases](https://github.com/open0dev/open0/releases) page. Open the DMG and drag Open0 to Applications.
  Or install it from Terminal. The script checks the checksum, signature and notarization, and never uses sudo:

  ```sh
  curl -fsSL https://open0.dev/install.sh -o install-open0.sh
  less install-open0.sh      # read it first
  sh install-open0.sh
  ```

Open0 lives in the menu bar and has no Dock icon.

Switching versions? Quit and delete the old one first, and allow the permissions again: macOS treats them as
different apps. Paired (Tailcat) devices must pair again. Macs added
by name over Tailscale keep working; open the screen once and the Terminal option updates.

On **iPhone or iPad**, get it from the [App Store](https://apps.apple.com/app/id6841967633): Get Help and one computer's screen are free; more computers and the rest need Premium. Built from source, it has everything.

## Use it

**1. Set up the Mac you want to reach.** Open Open0 from the menu bar and allow Screen Recording and Accessibility.

<div align="center">
<img src="docs/screenshots/mac-panel.webp" width="300" alt="The Open0 menu on a Mac">
</div>

**2. Connect.** Pick one:

- **Tailscale on both devices:** tap **+**, choose *On my tailnet* and type the Mac's name. That's all.
  Tailscale 1.106 or later on both adds post-quantum encryption.
- **No Tailscale:** choose **Add a Device…** on the Mac and scan the code with **+ › Scan code**.
  If you send the link instead, use an end-to-end encrypted chat such as Messages.
  Check that both show the same 4-digit code, then allow it on the Mac.

<div align="center">
<img src="docs/screenshots/mac-add-device.webp" width="360" alt="The pairing code on a Mac">
<img src="docs/screenshots/mac-allow.webp" width="360" alt="The Mac asking to allow a device, with a 4-digit code">
</div>

**3. Choose Screen or Terminal.** To allow terminals, use Settings › Terminal for your tailnet, or the terminal button
next to a paired device. Terminals need the GitHub version on that Mac.

**Getting help:** tap **Get help** on the iPhone or iPad and share the link with someone who has Open0 on a Mac.
Compare the code with them, then allow it. They can see the screen but can't touch it.

**AI apps (Mac, GitHub version):** turn on Settings › AI to let an AI app on the same Mac, such as Claude Code, see the
screen and, if you allow it, use the mouse and keyboard. You approve each app on the Mac, a bar shows while one is
connected, and ⌃⌥⌘. stops it. In Claude Code, add the [Open0 plugin](https://github.com/open0dev/claude-plugin):
`/plugin marketplace add open0dev/claude-plugin`, then `/plugin install open0@open0`. Other MCP apps run
`/Applications/Open0.app/Contents/MacOS/open0-host mcp` as a local (stdio) server.
Details: `docs/AI-CONNECTOR.md`.

**Updates:** Settings › About shows your version and where it came from, checks for updates, and can install them.

## Build

Requirements: macOS 14+ on Apple silicon, Xcode 16+ with the iOS platform,
`brew install go xcodegen`, an iPhone/iPad on iOS 17+.

```sh
./scripts/bootstrap.sh          # builds Tailcat's XCFramework, generates Apps/Porthole.xcodeproj
swift test                      # core unit tests
open Apps/Porthole.xcodeproj
```

* Scheme **PortholeMac**: run it, then allow Screen Recording and Accessibility
  from the menu bar panel.
* Scheme **PortholeiOS**: put your `DEVELOPMENT_TEAM` in `Apps/Local.xcconfig` (gitignored), then run on a real device. The simulator has no
  hardware HEVC decode.
* On the phone, tap **+**. Choose *On my tailnet* (type the Mac's name) or *Scan code*.
  For Scan code, use **Add a Device…** in the Mac's menu to show the code.

## Privacy

- No Open0 account. Your screen, input and keys never go to an Open0 server.
- The official apps use a small backend for optional push, feature flags and
  an anonymous daily usage count you can turn off. Builds from source have no backend address
  and contact no Open0 service. No key or account detail is in this repo.
- Tailscale and Tailcat use their own coordination or relay servers, as each describes.
- The Mac's keys stay in its login keychain, and its settings and paired devices in
  `~/Library/Application Support/Porthole/host.json`. Never share either. A pairing QR code or link is a credential while it is valid.
- Logs can contain device names and peer addresses. Redact them before posting.

## Roadmap

- Video over QUIC datagrams.

## Layout

```
Sources/PortholeCore      framing, messages, transports (Tailcat + Tailscale/TCP), pairing links, keymap
Sources/PortholeHostKit   Mac engine: access rules, pairing, revocation, capture/encode, input injection
Sources/PortholeHost      open0-host CLI
Apps/PortholeMac          SwiftUI menu bar app
Apps/PortholeShared       Client code both apps use
Apps/PortholeLinks        What Siri, Spotlight and the widgets may know, and opening a Mac from them
Apps/PortholeWidgets      Widgets, Control Center button, Live Activity
Apps/Strings              Translations (scripts/strings.py). Drafts until a native speaker has reviewed them
Apps/PortholeWatcher      Reopens the Mac app after a crash
Apps/PortholeiOS          SwiftUI/UIKit iPhone + iPad app
Apps/project.yml          XcodeGen spec for both apps
```

See [SECURITY.md](SECURITY.md), [docs/PROTOCOL.md](docs/PROTOCOL.md), and
[docs/SPIKE.md](docs/SPIKE.md) for the performance tests.
To contribute, read [CONTRIBUTING.md](CONTRIBUTING.md). Changes are in [CHANGELOG.md](CHANGELOG.md).

## Support

Email support@open0.dev, or open an issue on GitHub without personal details.
The website is https://open0.dev.

## License

Not affiliated with Tailscale or Apple.

[Apache-2.0](LICENSE). The apps also include [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (MIT)
and the Symbols Nerd Font for terminal icons (MIT, icon sets under their own licenses:
[Apps/PortholeShared/Fonts](Apps/PortholeShared/Fonts)).
