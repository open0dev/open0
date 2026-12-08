# CLAUDE.md: Porthole

Screen sharing or a terminal from iPhone/iPad/Mac to Macs over **Tailscale**
or the built-in **Tailcat**. No VNC. Owner: the open0dev organization (h4ux). Plan doc (decisions,
roadmap, risks) lives in Claude Docs: "Mac Remote — iOS screen sharing +
terminal over Tailscale/Tailcat: plan".

## Status (Dec 2, 2026)

The package, tests and both apps build (Xcode 27.2). Both apps launch on a Mac and
the iPhone Duo simulator. A full session and the `docs/SPIKE.md` matrix are still untested.

Repo: github.com/open0dev/open0 (was h4ux/porthole, then h4ux/open0; GitHub redirects both, and 0.3.x/0.4.x
updaters use them, so never create a repo named `porthole` or `open0` under h4ux again).

Public repo: never commit real hostnames, tailnet names, IPs, emails, home paths,
team IDs or pairing links. Run `./scripts/check-leaks.sh --all`.

## Renaming to Open0 (open0.dev)

Porthole is becoming **Open0** ("Open access. Zero exposure."). Rename only names people read. Keep `app.porthole.*`
bundle and purchase IDs, the keychain service, iCloud container, app group, `porthole://`, the `porthole-v1` protocol labels
and the Swift module names: installed apps depend on them.

## Product decisions (don't change without asking)

- **Tailscale mode:** the tailnet ACL is the *only* gate. No pairing, no secret on
  the phone. Host binds only to its tailnet IP, rejects non-tailnet peers, and identifies
  peers with `tailscale whois`. Optional `onlyMyTailnetUser`.
- **Tailcat mode:** pair once via QR/link (5-min, single-use token over a throwaway
  Tailcat server). Device WireGuard key goes on the Tailcat allowlist, plus HMAC
  session auth. Trusted while used; **auto-revoked after N days unused (default 30)**.
  Revoke = delete secret + restart the Tailcat listener (same identity + pinned
  relay region, so the address is stable). Tailcat has no `disallow` API; an upstream
  PR to add one would be welcome.
- Auto mode: Tailscale if running on the Mac, else Tailcat. `both` is available.
- **Open source** (Apache-2.0): Mac host, CLI, protocol, core. The iPhone/iPad
  app is free for Get Help and ONE computer (the first added) with full screen sharing, no time limit (`FreeTier.swift`).
  Premium (yearly with a 7-day trial, or lifetime; StoreKit 2, no server) adds unlimited computers, terminal, file
  transfer, clipboard, groups, widgets/controls/Live Activity, Apple Watch and turning on iCloud sync. Never delete
  saved computers that aren't free: they show a lock and open the paywall.
  `PORTHOLE_PREMIUM = YES` in Local.xcconfig turns that on; builds from source have everything. Not sold in France or mainland China yet. The Mac app is free, hosts and connects, and
  ships twice: Mac App Store (`PortholeMacStore`, sandboxed: no terminal hosting, no tailscale CLI)
  and direct download (`PortholeMac`, everything).
- No GPL dependencies (App Store). Don't use "Tailscale"/"Tailcat" in product naming.

## Layout

```
Sources/PortholeCore      wire framing, messages (JSON control + binary video), transports
                          (TailcatStream, NWStream), MessageChannel (single writer task,
                          droppable media frames), pairing links, HMAC, HID→mac keymap
Sources/PortholeHostKit   Mac engine: HostServer (listeners, access rules, pairing,
                          revocation, idle sweep, events + snapshots), Session,
                          ScreenStreamer (ScreenCaptureKit → VideoToolbox HEVC),
                          InputInjector (CGEvent), TailscaleDetector (+ whois), QRCode
Sources/PortholeHost      open0-host CLI (same engine)
Apps/PortholeShared       client code both apps use (hosts, session, video, terminal)
Apps/PortholeLinks        App Intents, link + Mac list shared by the iOS app and widgets (names and kinds only, never secrets)
Apps/PortholeWidgets      iOS widget extension: widgets, control, Live Activity
Apps/Strings              string catalogs; `scripts/strings.py` syncs and checks them
Apps/PortholeMac          SwiftUI MenuBarExtra app (panel, pairing window, settings)
Apps/PortholeWatcher      helper inside the Mac app that reopens it after a crash
Apps/PortholeiOS          SwiftUI + UIKit app (home cards, add flow, session view,
                          InputSurfaceView gestures/keyboard, VideoRenderer)
Apps/PortholeWatch        Apple Watch app (docs/WATCH.md): a remote for the iPhone app over WatchConnectivity
                          (WatchBridge.swift on the iPhone). Never reaches a Mac, holds no secrets
Apps/PortholeWatchShared  WatchMessage: what the iPhone and Watch say to each other (names, kinds, times only)
Apps/project.yml          XcodeGen spec for both apps → Apps/Porthole.xcodeproj
vendor/tailcat            (gitignored) pinned github.com/tailscale/tailcat; TailcatKit
                          Swift package at vendor/tailcat/swift
native/                   Rust workspace: protocol port, engine, Tailcat wrapper; Windows app (windows/), Linux (linux/); docs/WINDOWS.md, docs/LINUX.md
site/                     open0.dev (Vercel project open0-site, root site/, builds on site/ changes)
Fuzz/                     libFuzzer target for the wire decoder (scripts/fuzz.sh, Linux)
docs/PROTOCOL.md          wire protocol v1;  docs/SPIKE.md  test matrix + pass/fail gate
```

## Conventions

- The official apps' optional backend (push, flags, usage count) lives in a separate private repo.
  `PORTHOLE_BACKEND_HOST` in Local.xcconfig turns it on; empty means no contact. Never add its keys or address here.
- Swift 5 language mode for now (`swiftLanguageModes: [.v5]`); move to Swift 6 later.
- macOS 14+, iOS 17+. Apple frameworks only, plus TailcatKit and later SwiftTerm (MIT).
- `PortholeCore` re-exports TailcatKit (`@_exported import`).
- Every file starts with `// SPDX-License-Identifier: Apache-2.0`.
- `site/privacy.html` (open0.dev/privacy) is made from PRIVACY.md: after editing PRIVACY.md run `scripts/privacy-page.py` (CI checks it).
- Host state: `~/Library/Application Support/Porthole/host.json` (0600). Its secrets live in
  one login-keychain item (`HostSecrets.swift`); the file has them blanked.
- Never drop *encoded* video frames (that breaks the P-frame chain). Back-pressure skips
  encoding instead (`ScreenStreamer.shouldEncode`).

## Next (roadmap)

1. Compile + spike tests (above).
2. Terminal: done (TerminalShell, SwiftTerm client, off by default; Nerd Font icons via TerminalFont). Next: file transfer.
3. Security gaps from SECURITY.md: done (Keychain, host key pinning `HostProof`, SAS code,
   Face ID gate, audit log). Inner stream encryption only if a threat needs it.
4. Transport: QUIC/datagrams for video when TailcatKit exposes UDP. Adaptive bitrate: done (BitrateController).
5. iCloud sync of saved connections: done (MacSync, SyncStore; items live in iCloud Keychain). Never sync a device key,
   pairing secret or Tailcat address: each device pairs on its own, so removing one device still works.
6. CI. Clipboard, files, audio, displays, demo, intents/widgets, languages: done.
