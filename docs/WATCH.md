<!-- SPDX-License-Identifier: Apache-2.0 -->
# Apple Watch companion: plan

Status: **decisions made, awaiting approval**, Dec 5, 2026. Post-launch work (after Monday, Dec 7). No app code yet.

The owner asked for "an Apple Watch companion for easy things like approval of connections or other things you can
suggest". This plan picks the features, the way the Watch reaches a Mac, the security model, the screens, pricing and
milestones. It builds on [AI-NEXT.md](https://github.com/open0dev/open0/pull/35) (draft PR #35: approvals on the phone,
the `approve` session, the `attention` push and the AI Live Activity). Where this plan needs something from #35, it
says so.

## Summary

- **The Watch is a remote for the iPhone app, not a new client.** It never connects to a Mac itself. It talks to the
  iPhone app over WatchConnectivity, and the iPhone does the authenticated work over its existing `approve` session.
- **The Watch holds no secrets.** No device key, pairing secret, Tailcat address, HMAC secret or saved Mac password is
  ever on it, so the CLAUDE.md sync rule holds by construction.
- **No is one tap, yes needs the wrist.** Deny, Stop and Disconnect always work at once. Allow needs an unlocked Watch
  on the wrist (`LAPolicy.deviceOwnerAuthenticationWithWristDetection`), checked at the moment of the tap.
- **First:** approve or deny AI requests, Stop and a kill switch, and see who is connected and disconnect them. Smart
  Stack and Live Activity come almost free with #35.
- **The Watch app is free, with every feature** (owner's decision, Dec 5, 2026).

## 1. Features

### What "approve a connection" means today

Open0 has three moments where a person says yes or no, and none of them is a per-session "Allow" in Tailscale mode:

| Moment | Where it is today | Watch fit |
|---|---|---|
| **Tailcat pairing**: the Mac shows "<device> wants to control this Mac", a 4-digit code and Don't Allow / Codes Match, Allow (`PairingView`, `HostServer.answerPairing`). | Mac only, 90 s | Fair. The person is usually at the Mac to scan its QR, so the Watch helps mostly with a copied pairing link. Show the same code on the Watch. |
| **AI consent**: an AI app asks for See, Control or Clipboard (AI-CONNECTOR.md). | Mac, and phone with #35 | Very good. The person has often walked away while the AI works. |
| **AI "are you sure?"**: `ask_person` and sensitive buttons (Send, Buy, Pay, Delete, Submit…) from #35. | Mac, and phone with #35 | Very good, the best case for a wrist. |
| *(new, optional)* **Ask before each connection**: a host setting that holds every new screen or terminal session until a chosen device says yes. | Doesn't exist | Good. It adds a gate in Tailscale mode, where the tailnet ACL is the only gate today, so it's opt-in and off by default. Approved by the owner, Dec 5, 2026; built in M2. |

### Candidates, ranked

Value: how often it helps and how much. Effort: Watch, iPhone and Mac work together, assuming #35 Part 2 has shipped.

| # | Feature | Value | Effort | When |
|---|---|---|---|---|
| 1 | **Approve or deny AI requests**: consent, `ask_person`, sensitive buttons. Request text, the app's name, a countdown; Deny or Allow. | High | M | **M1** |
| 2 | **Stop AI** on one Mac, from the app, a notification or the Live Activity. | High | S | **M1** |
| 3 | **Kill switch**: end every screen, terminal and AI session on every reachable Mac. Also offers "pause remote access for 1 hour", unchecked by default, which only the person at the Mac or the timer can undo (decided Dec 5, 2026). | High | S–M | **M1** |
| 4 | **Who is connected**, per Mac, with **Disconnect** per session. | High | S | **M1** |
| 5 | **AI Live Activity in the Smart Stack**, with Stop. watchOS shows iPhone Live Activities in the Smart Stack; we add `.supplementalActivityFamilies([.small])` and a compact layout. Needs no Watch app. | High | S | **M0** |
| 6 | **Actionable notifications**: Allow / Deny on the AI notification, which the Watch shows for the iPhone's notifications. Needs no Watch app. | High | S | **M0** |
| 7 | **Tailcat pairing approval** with the 4-digit code. | Medium | S (after 1) | M1 |
| 8 | **Complications and Smart Stack widgets**: Macs, last known state, active sessions, "AI working". | Medium | M | M2 |
| 8b | **Ask before each connection** (opt-in host setting): a new screen or terminal session waits until a chosen iPhone or Watch allows it, or the person at the Mac does. The Mac's prompt always shows as well; 60 s without an answer refuses. | Medium–High | M | M2 |
| 9 | **Job finished**: a terminal command run with `open0-host notify -- <cmd>` (or a shell's OSC 9 / 777 notification) tells the Watch when it ends, with its exit status. | Medium–High for terminal users | M | M2 |
| 10 | **Siri, Action button and Control Center control** (watchOS 26+ controls): "Stop Open0", "Who's on my Mac?". | Medium | S | M2 |
| 11 | **Lock a Mac** (Lock Screen now). Mac side via the existing input path or a public API found in the spike. Not in the Mac App Store build if the sandbox blocks it. | Medium | S–M | M3 |
| 12 | **Run a named action** on a Mac: a Shortcut or a saved terminal command that the person defined *on the Mac*. The Watch sends only the action's id, never text to run. Not in the Mac App Store build (no terminal hosting). | Medium | M–L | M3 |
| 13 | **Wake a Mac.** A sleeping Mac is off the tailnet, so Open0 can't reach it to wake it. "Keep awake" (exists) is the real answer. Wake-on-LAN needs a machine on the same LAN. | Low | L, unreliable | Not planned |
| 14 | **Unlock a Mac** with a saved password. The password stays on the iPhone (`Unlock.swift`), and macOS already unlocks with an Apple Watch nearby. | Low | — | Not planned |
| 15 | **See the screen** on the Watch. A still thumbnail of a request (if the person turned on previews in #35) is fine; video isn't. | Low | L | Not planned |

## 2. Architecture

### Options

| Path | Works when | Verdict |
|---|---|---|
| **A. Watch → iPhone app (WatchConnectivity) → Mac** over the iPhone's `approve` session | The iPhone is on and reachable: nearby over Bluetooth, or both online over Wi-Fi/cellular | **Use it.** It has no new secrets on the Watch and no new server path, and the Mac sees an identity it already trusts. |
| **B. Watch → Mac directly** over Tailscale or Tailcat | — | **Not possible.** Tailscale has no watchOS app. Tailcat is a userspace WireGuard node that needs UDP and long-lived sockets; watchOS allows Network framework and stream/WebSocket tasks only to audio-streaming and VoIP apps (Apple TN3135). It would also mean a device key on the Watch. |
| **C. Push with buttons** | The iPhone gets the push | **Use it with A**: the iPhone's notification is shown on the Watch with its actions, and the answer runs on the iPhone. |
| **D. End-to-end sealed relay** through the private backend: the Mac seals the request to the Watch's own key; the Watch fetches it over HTTPS and posts a signed answer that the Mac picks up | The iPhone is off or dead, the Watch is online | **Not planned** (owner's decision, Dec 5, 2026). It would be the only way to answer with the phone away, but it adds a content path through the backend, a PRIVACY.md change and a key on the Watch. |

### Flow (paths A + C)

```
Mac (HostServer)                 Backend (private)          iPhone app                     Watch app
     |  AI asks / pairing / connect     |                          |                               |
     |-- push kind "attention" -------->|-- APNs ----------------->|  generic alert, mirrored ----->|  (if phone locked
     |                                  |                          |                               |   and Watch on wrist)
     |<========== approve session (Tailscale or Tailcat, host key pinned, HMAC) ==========|         |
     |-- aiPending / pairingPending / sessions ------------------->|-- WCSession ----------------->|  shows request
     |                                  |                          |<- answer {id, allow, via:watch}|  wrist auth for Allow
     |<-- aiAnswer {id, consent, via: watch} ----------------------|                               |
     |  audit log: "allowed on Apple Watch via <phone>"            |                               |
```

- **The push stays one fixed kind** (`attention`, from #35) with no Mac, device or content in it. PRIVACY.md is
  unchanged by M0–M2.
- **Who opens the `approve` session:** the iPhone, when the person taps the alert (on either device), or when the
  Watch app asks for it with `WCSession.sendMessage`, which wakes the iPhone app in the background. Whether a
  background wake gives enough time to start Tailcat and finish the session is **spike item 1**. Tailscale mode only
  needs a TCP connection through the system VPN, which is fast.
- **Richer alerts (spike item 2):** a Notification Service Extension on the iPhone may open a short `approve` session
  to replace the generic text with "Claude wants to press Send in Mail on Studio". The text is made on the device,
  never sent through the push. Tailscale mode should fit; Tailcat depends on TailcatKit fitting the extension's memory
  limit. If it doesn't fit, the alert stays generic and opens the app.
- **The Mac prompt always shows too.** Whichever answer comes first wins, the others close, and #35's 120 s timeout
  still denies. A Watch that can't reach anything changes nothing.

### Phone away

| Situation | What works |
|---|---|
| iPhone in another room, on Wi-Fi | Everything (WatchConnectivity relays over Wi-Fi). |
| iPhone elsewhere but online, Watch with cellular or on known Wi-Fi | Expected to work through Apple's relay; **spike item 3** confirms latency and background wakes. |
| iPhone off or dead | Nothing from the Watch. The Mac prompt and the timeout cover it. |

### Security model

**Never on the Watch:** a device or WireGuard key, a pairing secret, a Tailcat address or identity, a host key, the
HMAC session secret, a saved Mac password or unlock key, a push send token (`PushGrant`), a pairing link or QR.
WatchConnectivity carries only what's below, so nothing secret can reach the Watch by mistake. iCloud sync is not
used on the Watch at all.

**Allowed on the Watch:** the Mac list as in `ListedMac` (id, name, kind, symbol, last used), last known state per Mac
(reachable, session count, AI working), and pending requests while they are pending. Requests are deleted when
answered or expired. The Watch has no key of its own.

**Rules for answers:**

- **Deny, Stop, Disconnect and the kill switch need no authentication.** They only take access away, and they must be
  fast.
- **Allow** (consent, sensitive button, `ask_person`, pairing) evaluates
  `LAPolicy.deviceOwnerAuthenticationWithWristDetection` at the tap: the Watch must have a passcode, be unlocked and be
  on the wrist. Without a Watch passcode, Allow is hidden and the Watch says "Answer on your iPhone or Mac".
  Notification actions use `.authenticationRequired` for Allow and nothing for Deny.
- **Double Tap** (`handGestureShortcut(.primaryAction)`) may only Deny or Stop, never Allow.
- **Pairing approval shows the 4-digit code.** Allow only if the new device shows the same code, as on the Mac.
- **The iPhone checks too.** "Answer from Apple Watch" is a setting on the iPhone (on when a Watch app is installed,
  can be turned off), and when the app lock (`LockPolicy`) is on, Watch answers need it on as well. Answers carry the
  request id and are refused after it expires or after a first answer.
- **The Mac decides what a Watch may do.** Answers arrive as the phone's identity with `via: watch`. Settings › AI gets
  "Answers from Apple Watch: Everything / Deny and Stop only", **Everything** by default (owner's decision, Dec 5, 2026). Get Help devices can never answer, and in Tailscale mode
  only devices signed in as the Mac's own Tailscale user can (as in #35). The audit log records the device and
  `via: watch`.
- **Who can disconnect whom:** the same devices that may answer AI requests. A device that can only connect can't
  disconnect others.

### What we reuse

| Code | Reuse on the Watch |
|---|---|
| `Apps/PortholeLinks/MacList.swift` | `ListedMac` as is: it was made to hold "never an address, key or secret". The iPhone sends the list with `updateApplicationContext`; the Watch keeps it in its own app group store. `OpenLink` and its link secret are not used (the Watch opens no sessions). |
| `Apps/PortholeLinks/MacIntents.swift` | `MacEntity` and `MacQuery` compile into the Watch app for Siri and the Action button. New intents: `StopAIIntent`, `EndAllSessionsIntent`, `WhoIsConnectedIntent`, all `supportedModes: .background`. The Open intents stay iOS-only. |
| `Apps/PortholeLinks/SessionAttributes.swift` and #35's `AIActivity` | Shown in the Smart Stack by adding `supplementalActivityFamilies([.small])` and a small layout in `PortholeWidgets`. The Stop button reuses #35's `LiveActivityIntent`. |
| `Apps/PortholeWidgets/PortholeWidgets.swift` | The `MacsWidget` accessory views (circular, rectangular, inline) move to a file shared with a new Watch widget extension, which adds `accessoryCorner` and Smart Stack relevance. |
| `Apps/PortholeShared/AppLock.swift` | The LocalAuthentication pattern, with the wrist-detection policy. |
| `Sources/PortholeCore` | **Not linked on the Watch**: it re-exports TailcatKit. The Watch↔iPhone messages are a small Codable `WatchMessage` enum in a new shared folder, `Apps/PortholeWatchShared`. |
| `Sources/PortholeHostKit` | Mac side: `HostServer` events and snapshots already list sessions and pairing requests; `disconnectSession()` exists. New: per-session disconnect by id if missing, `endAll`, the `via` field, the setting above, and `open0-host notify`. |

**Protocol additions** (written into `docs/PROTOCOL.md` when built, on #35's `approve` session): `sessions` (snapshot
of connected peers: name, kind, since; no addresses), `disconnect {session}`, `endAll {pauseMinutes?}`, `askConnect {id, peer, kind}` / `askConnectAnswer {id, allow}`,
`pairingPending {id, name, code}` / `pairingAnswer {id, allow}`, `jobDone {id, exit}` and `via: watch` on answers. A
host that doesn't know a message refuses it, and the Watch says "Update Open0 on this Mac".

## 3. Design

Current watchOS design (watchOS 26 and later): `NavigationStack`, system materials (Liquid Glass), actions as
toolbar items in the corners, vertical pages instead of long scrolls, large tap targets, and SF Symbols everywhere.
Text follows the apps' style: short, plain, the Mac's name in bold.

### Screens

```
┌ Home ───────────────┐  ┌ Request ────────────┐  ┌ Mac ────────────────┐  ┌ Kill switch ────────┐
│ Open0          [⏹]  │  │ ◷ 1:42              │  │ ‹ Studio            │  │ End every session?  │
│ ┌─────────────────┐ │  │ Claude wants to     │  │ ● Online            │  │                     │
│ │ ! Claude asks   │ │  │ press **Send**      │  │ iPad Pro · Screen   │  │ 2 Macs · 3 sessions │
│ │   Studio · 1:42 │ │  │ in Mail on          │  │   since 10:04  [✕]  │  │ ☐ Pause access 1 h  │
│ └─────────────────┘ │  │ **Studio**          │  │ Claude · Control    │  │                     │
│ ● Studio   2 on     │  │                     │  │   working     [⏹]  │  │ [ Cancel ] [ End ]  │
│ ○ MacBook  —        │  │ [ Deny ] [ Allow ]  │  │ ─────────────────── │  └─────────────────────┘
│ ◌ Mini     11:20    │  └─────────────────────┘  │ Stop AI · Lock (M3) │
└─────────────────────┘                           └─────────────────────┘
```

- **Home:** pending requests first, as cards with a countdown; then Macs with their last known state (● online with
  sessions, ○ online, ◌ last seen time). The top-trailing toolbar button is the kill switch (`stop.circle.fill`, red).
  Stale state says so ("as of 11:20"). Pull down to refresh asks the iPhone.
- **Request:** the app or device, the action in plain words, the Mac in bold, a countdown ring; an opt-in thumbnail
  (#35) at the top if the person turned previews on. Deny is a bordered button on the left, Allow the prominent one on
  the right, with the wrist check before it's sent. Pairing requests show the code in large monospaced digits: "Allow
  only if your device shows the same code."
- **Mac:** connected sessions, each with Disconnect (also as a swipe action); Stop AI when an AI app is connected;
  later Lock and named actions on a second page.
- **Kill switch:** a confirmation sheet with counts; End is destructive red. Double Tap confirms End (it only takes
  access away). Afterwards: "Ended 3 sessions on 2 Macs. MacBook didn't answer." Never claim more than happened.
- **Settings** (on the iPhone, not the Watch): "Answer from Apple Watch", which requests reach the Watch.

### Notifications

- **Short look:** the app icon and "Open0 on one of your Macs needs you" (the push is generic); the rich text when the
  iPhone could fill it in (spike item 2).
- **Long look:** the request, then actions: **Deny** (destructive style, no auth) and **Allow** (auth required). For
  `connected` pushes (today's kind): "Someone connected to one of your Macs" with **See who**.
- **Job finished:** "A command finished on Studio (exit 0)", made on the iPhone after it fetched `jobDone`; the push
  stays the generic fixed kind.
- Haptics: `.notification` for requests, nothing for routine state. Time-sensitive interruption level for approvals
  only, so Focus can still let them through if the person chooses.

### Smart Stack, complications, controls

- **Live Activity** (M0): "Claude on Studio: working / waiting for you / done", with Stop. Name hidden when the app lock
  is on, as on the phone.
- **Widget** (M2): "Studio · 2 connected", or "Claude waiting" with high relevance while a request is pending, so the
  Smart Stack brings it up.
- **Complications** (M2): circular (number of active sessions, red when an AI app is working), corner, rectangular
  (Mac name and state), inline.
- **Control and Action button** (M2): "Stop Open0", which runs `EndAllSessionsIntent` after the confirmation sheet.

## 4. Pricing, target and IDs

**Pricing (owner's decision, Dec 5, 2026): the Watch app is free, with every feature.**

The Watch never checks Premium. Every Watch feature in this plan works for everyone: approvals, Stop, the kill switch,
who is connected, complications and widgets, job-finished alerts, named actions and Lock. Nothing is sold on the Watch.

The Watch works with the Macs added in the iPhone app, and adding a Mac on the iPhone stays Premium (owner's
decision, Dec 5, 2026): there is no "Watch only" way to add a Mac. So in practice the Watch is for people with Premium
on the iPhone, at no extra cost. The Mac prompt still works for everyone. Builds from source have everything, as today.

**Target and IDs:**

- A single-target watchOS app embedded in the iOS app, shipped in the same App Store record. No separate listing, no
  separate price. "Supports running without iOS app installation": **NO** (it needs the iPhone).
- Bundle IDs under the iOS app's, as Apple requires: `app.porthole.ios.watchkitapp` and
  `app.porthole.ios.watchkitapp.widgets`. App group `group.app.porthole.ios.watch` (Watch side only; the iOS app group
  is not shared across devices anyway). The person sees "Open0".
- Xcode target names `PortholeWatchApp` and `PortholeWatchWidgets` (not "PortholeWatcher", which is the Mac crash
  helper), added to `Apps/project.yml`. Folders `Apps/PortholeWatch`, `Apps/PortholeWatchShared`.
- watchOS 11 minimum (owner's decision, Dec 5, 2026: Smart Stack Live Activities and the current widget APIs), watchOS 26 features (controls, Liquid
  Glass) when available. Pairs with the iOS 17+ app only on iOS 18+, which the Watch requires anyway.
- Strings in the existing catalogs (`Apps/Strings`, `scripts/strings.py`), same languages.
- `SPDX-License-Identifier: Apache-2.0` headers and Apache-2.0, like the iOS app's code. Apple frameworks only.
- App Review: the Watch app must do something on its own. The request list, Stop and the kill switch do.

## 5. Milestones

All after #35 Part 2 (the `approve` session, `attention` push and AI Live Activity), which is the base.

| Milestone | What | Estimate |
|---|---|---|
| **M0: no Watch app** | Allow/Deny actions on the iPhone's AI notification (auth on Allow); `supplementalActivityFamilies` on the AI and session Live Activities with a small layout. Ships with or just after #35. | 2–3 days |
| **Spike** | Items 1–3 below, on a real Watch (Series 9 or later) and iPhone, Tailscale and Tailcat, phone near and far. Go/no-go for the background `approve` session. | 2–3 days |
| **M1: Watch app** | Home, Request, Mac and Kill switch screens; WatchConnectivity bridge; wrist auth; `sessions`, `disconnect`, `endAll`, `via: watch`; Mac setting and audit; pairing approval; tests and strings. | ~2 weeks |
| **M2: glanceable** | Watch widget extension and complications; Siri, Action button and control; `open0-host notify` and `jobDone`; "Ask before each connection" on the Mac with `askConnect`. | ~2 weeks |
| **M3** | Lock; named actions. | ~1.5 weeks |

Rough total for M0–M2: about 4.5 weeks of one person; M3 another 1.5.

### Spike items

1. A Watch `sendMessage` wakes the iPhone app in the background; can it start Tailcat (or use Tailscale) and finish an
   `approve` round trip within the background time? If not, Watch actions need the iPhone app open ("Open on iPhone" with Handoff).
2. Can a Notification Service Extension open an `approve` session to make the alert text (memory and time limits)?
3. Latency and reliability of WatchConnectivity with the phone far away and both online.
4. Which public macOS API locks the screen from a sandboxed and a non-sandboxed host (for M3).

## Risks

- **Background limits.** iOS may not give the iPhone app enough time for a Tailcat session after a Watch message. The
  fallback is "Open on iPhone" with Handoff, and the Mac prompt always shows.
- **Approval fatigue.** A wrist buzz for every sensitive button trains people to tap Allow. Requests on the Watch are
  opt-in per kind, the countdown shows, and Deny is the safe default when the person doesn't answer.
- **Stale state.** The Watch knows only what the iPhone last fetched; every state shows its time.
- **Product rule change.** "Ask before each connection" and "pause remote access" change how Open0 behaves in
  Tailscale mode. The owner approved both (Dec 5, 2026); both stay opt-in, and CLAUDE.md's product decisions get a line
  when they ship.
- **Locking yourself out.** A paused Mac or one that asks before each connection can't be reached if no approver
  answers. The pause has a timer, and the person at the Mac can always answer or resume.
- **No Watch to test on in CI.** UI tests run in the watchOS simulator; the spike and releases need a real Watch.

## 6. Decisions

Decided by the owner, Dec 5, 2026:

1. ~~Ask before each connection~~: yes, as an opt-in host setting, off by default, in M2.
2. ~~Phone-away approvals through a sealed relay (path D)~~: no. With the iPhone off, the Mac prompt and the timeout
   cover it.
3. ~~Kill switch scope~~: also offer "pause remote access for 1 hour", unchecked by default.
4. ~~Pricing~~: the Watch app is free, with every feature.
5. ~~What a Watch may allow by default~~: Everything; the Mac can narrow it to Deny and Stop only.
6. ~~Minimum watchOS~~: watchOS 11.

7. ~~May a free iPhone add a Mac for Watch use only?~~: no. Adding a Mac needs Premium, as today.

All decisions are made; the plan is ready to build once the owner approves this PR (after #35 Part 2).

## Sources

- Low-level networking limits: [TN3135: Low-level networking on watchOS](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos).
- [WatchConnectivity](https://developer.apple.com/documentation/watchconnectivity).
- Wrist detection: [LAPolicy.deviceOwnerAuthenticationWithWristDetection](https://developer.apple.com/documentation/localauthentication/lapolicy/deviceownerauthenticationwithwristdetection).
- Live Activities on Apple Watch: [supplementalActivityFamilies](https://developer.apple.com/documentation/widgetkit/widgetconfiguration/supplementalactivityfamilies(_:)).
- Notifications on Apple Watch: [Enabling and receiving notifications](https://developer.apple.com/documentation/watchos-apps/enabling-and-receiving-notifications).
- Double Tap: [handGestureShortcut](https://developer.apple.com/documentation/swiftui/view/handgestureshortcut(_:isenabled:)).
- Watch app bundle IDs and companion apps: [Creating independent watchOS apps](https://developer.apple.com/documentation/watchos-apps/creating-independent-watchos-apps).
