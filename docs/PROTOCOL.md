# Open0 protocol v1 (draft)

One reliable byte stream per session (TCP over Tailscale, or a Tailcat TCP
stream). Every message is framed:

```
length: u32 big-endian (type + payload)  |  type: u8  |  payload
```

Unknown types are skipped. Max frame 16 MiB (64 KiB from a peer that hasn't proved who it is; pings over 256 bytes are not answered). Control payloads are JSON;
`Data` fields are base64 (Foundation `JSONEncoder` default).

## Adding a Mac

**Tailscale:** no pairing. The device connects to `<mac>:7300` on the tailnet and
sends `hello {probe: true}`. The host replies with `authOK` (Mac ID and name) and
closes. The ACL already decided whether the device could reach the Mac.

**Tailcat:** pair once over the throwaway address in the QR code:

```
client → host   pairRequest  {protocolVersion, token, deviceName, tailcatPublicKey}
host   → client pairResponse {hostID, hostName, deviceID, deviceSecret, routes{tailcatAddress?, tailscaleEndpoint?}, port, hostsTerminal?, oneTime?}
                or refused   {reason, noTerminal?}
```

Before answering, the person at the Mac is shown a 4-digit code, the first 4 bytes of
SHA-256("porthole-v1-pairing-code" ‖ token ‖ tailcatPublicKey) as a big-endian number mod 10000, and must
allow it within 90 s. The device shows the same code.

`oneTime: true` (Get Help on a PC, see [WINDOWS.md](WINDOWS.md)) means the access lasts for one session: the client forgets the
host when that session closes, and never syncs it. Clients that don't know the field keep the entry, which then fails to connect.

Links: `porthole://pair?v=1&name=…&port=…&tc=<pairing tailcat addr>&t=<token b64url>[&ts=<ip:port>]`
(Tailcat), or `porthole://pair?v=1&name=…&port=…&ts=<ip:port>` (Tailscale quick-add, no secret).

## Session handshake

```
client → host   hello     {protocolVersion, deviceID?, deviceName, probe?, kind?, findMacs?, device?, hostNonce?, installID?, canWait?, acceptsCalls?, acceptsFragments?}

over Tailscale (ACL already passed; host runs `tailscale whois`):
host   → client authOK    {hostID, hostName, via, peerDescription, displays, autoRevokeDays? (Tailcat only), acceptsPush?, device?, hostKey?, hostProof?, acceptsCalls?, acceptsFragments?}

over Tailcat:
host   → client challenge {protocolVersion, hostName, nonce(32)}
client → host   auth      {deviceID, mac = HMAC-SHA256(deviceSecret, nonce ‖ "porthole-v1-session")}
host   → client authOK    {…}
```

**Which Mac answered.** `hostNonce` is 32 random bytes. The Mac answers with `hostKey`, its Ed25519 public key (32 bytes), and
`hostProof` = Ed25519 signature over "porthole-v1-host" ‖ hostNonce ‖ UTF-8 hostID. The device pins `hostKey` when it adds the Mac
(or, for a Mac saved earlier, the first time a proof checks out for that Mac's ID) and from then on sends nothing after `authOK`
unless the proof checks out against the pinned key. A Mac that leaves the proof out counts as a different Mac. The private key
stays in the Mac's Keychain; resetting Open0 there makes a new one, and devices must remove and add that Mac again.

`device` is `{kind, model?, os?}` (also in `pairRequest` and `pairResponse`), such as `{macbook, "MacBook Air", "macOS 27.2"}`.
It is shown next to the name and decides nothing; receivers keep only plain short text and the kinds they know.

**Allowing devices (0.6.1).** The Mac's person allows each device once, over Tailscale too: the tailnet ACL decides who can
reach the Mac, and the Mac decides who may use it. A device sends `installID`, 32 hex characters of SHA-256 over
"porthole-v1-install" ‖ its device public key, the same on every connection from this install. Over Tailscale the Mac keys an
allowed device by `installID` and the Tailscale login `whois` reports (or the device name, where whois can't run). A device
it doesn't know gets, for `probe`, the usual `authOK` with `needsApproval: true`; for a session, the Mac asks its person, first sending
`waiting` (type 8, empty) if the hello said `canWait: true`, and the client then waits up to 100 seconds for `authOK` or
`refused {code: notAllowed}`. A setting lets devices signed in to Tailscale as the Mac's owner in without asking.

When the person removes a device, the Mac remembers that for 30 days (for Tailcat, it keeps the device's key on the
allowlist that long) and answers that device's hellos, probe or not, with `refused {code: removed}` until 10 minutes after
the first such answer, so each of its connections (a check, the approvals listener, a session) hears it and a lost answer is
sent again. After that the device is unknown, and its Tailcat key leaves the allowlist at the next listener restart that
drops no session. A device told `removed`, by any of its connections, forgets the Mac and, with iCloud sync on, its other
devices forget it too unless the Mac allows them on their own. Over Tailcat, an unknown `deviceID` is also `removed`.
Hosts that never send `removed` (Macs before 0.6.1, the Windows helper so far) leave the client timing out; see
docs/REMOVED-DEVICES.md.

Either path may end in `refused {reason, code?}`. `hostsTerminal` (in `authOK` and `pairResponse`) and
`noTerminal` say whether this build of the host can open terminals at all; clients hide Terminal when it can't. With `probe: true` the host sends
`authOK` with no displays and closes without starting a session. With `findMacs: true` too, over Tailscale and only for a peer
`whois` shows is signed in as the host's own Tailscale user, it adds `macs: [{name}]`: that user's other online Macs, by tailnet
name. The client connects to each on port 7300 to see which run Open0.

## Session messages

| Type | Dir | Payload |
| --- | --- | --- |
| `ping`/`pong` 16/17 | both | `{t}` sender's monotonic µs, echoed |
| `pushGrant` 49 | client→host | `{id, token}`, if `acceptsPush`. Lets the host notify this phone. No address: the host uses its own backend |
| `videoFormat` 32 | host→client | `codec u8 (1 HEVC, 2 H.264) · width u16 · height u16 · n u8 · (len u32 · parameter set)×n` |
| `videoFrame` 33 | host→client | `pts µs u64 · flags u8 (bit0 keyframe) · length-prefixed NAL units (4-byte)` |
| `requestKeyframe` 34 | client→host | empty |
| `quality` 35 | client→host | `{level: low\|balanced\|high}`, if `acceptsQuality`. High is the host's own settings; a client can only go below them |
| `textFocus` 37 | host→client | `{typing}`, after a click: whether it landed in something to type in. Nothing else about the field. Not sent by sandboxed hosts |
| `lockState` 38 | host→client | `{locked, nonce(32)}` at the start of a screen session and on change, if `acceptsUnlock` in `authOK` |
| `unlockKey` 50 | client→host | `{id, key(32)}`, shared when a password is saved. Answered by `unlockReady` 39 `{id}` |
| `unlock` 51 | client→host | `{id, sealed}`, once per session: AES-256-GCM of `len u16 · password · zeros` (258 bytes), key = HKDF-SHA256(key, salt nonce, "porthole-v1-unlock"), AAD = `id ‖ "\n" ‖ hostID` |
| `unlockResult` 40 | host→client | `{outcome: unlocked\|wrongPassword\|notLocked\|unknownKey\|cantType\|refused}` |
| `terminalData` 64 | both | raw bytes. Terminal sessions only |
| `terminalResize` 65 | client→host | `{cols, rows}` |
| `terminalReplay` 66 | host→client | earlier output, up to 256 KiB. Show it, but don't answer terminal queries in it |
| `terminalExit` 67 | host→client | `{code}`, then close |
| `audioFormat` 41, `audioPacket` 42 | host→client | AAC-ELD: `sampleRate u32 · channels u8 · framesPerPacket u16 · cookie`, then packets. Packets may be dropped |
| `displays` 43 | host→client | `{displays, current, fitted}` after a change |
| `clipboardRequest` 52 | client→host | empty, if `acceptsClipboard`. Answered by `clipboard` or a file offer |
| `audio` 53 | client→host | `{on}`, if `acceptsAudio` |
| `selectDisplay` 54 | client→host | `{id?, fitWidth?, fitHeight?}`, if `acceptsDisplays` (`acceptsFit` for a size; 0×0 gives the display its own size back) |
| `pointer` 55 | client→host | `{shown}`, if `acceptsPointer`: whether the picture shows the host's pointer. Shown at the start of every session. A client hides it while it draws the pointer itself |
| `clipboard` 72 | both | `kind u8 (0 unavailable, 1 text, 2 PNG) · bytes`. Text to 1 MiB, pictures to 8 MiB. From the host only as an answer |
| `fileOffer` 73, `fileAnswer` 74 | both | `{id, name, size}`, `{id, ok, fromSender, reason?}`. The host offers only as an answer |
| `fileData` 75, `fileAck` 76 | both | 32 KiB chunks and `{id, written}`; at most 256 KiB unacknowledged, 4 GB per file, one at a time |
| `input` 48 | client→host | JSON `InputEvent` (see below) |

`InputEvent` (Swift enum, synthesized Codable):
`pointerMove{x,y}` normalized 0…1 · `pointerDelta{dx,dy}` Mac points ·
`button{_0: left|right|middle, down, clickCount}` · `scroll{dx,dy,phase}` points,
dy>0 = fingers moved down · `key{hidUsage, down}` USB HID page 7 ·
`text(String)` · `releaseAll`.

A client that is behind may skip `pointerMove`s that a newer one directly follows; it never skips anything else.

## Fragments (0.6.6)

One TCP stream carries everything, so a large message being written holds up everything behind it, call audio included.
A side that can put pieces back together says `acceptsFragments: true` (client in `hello`, host in `authOK`; in Get Help,
the helper in `pairRequest` and the phone in `authOK`). The other side may then send any message over 16 KiB as pieces:

| Type | Payload |
| --- | --- |
| `fragment` 97 | `type u8 · total u32 · offset u32 · bytes` (at most 16 KiB of bytes) |

- `type` and `total` are the whole message's type and payload length; `offset` says where these bytes go. Pieces of one
  message come in order with no gaps, and a second message's pieces never start before the first is whole. Other
  (whole) messages may come between pieces: that is the point, so urgent ones (`ping`, call signalling, call audio) wait for one
  piece at most. Messages whose order matters against the ones before them (`input` after `clipboard`, for example)
  are never sent between the pieces of an earlier message.
- The receiver ends the connection on a piece out of order, a different `type` or `total` mid-message, bytes past
  `total`, a `fragment` inside a fragment, or a `total` over its frame limit (64 KiB before the peer is known, 16 MiB
  after). The whole message is then handled as if it came in one frame; an unknown `type` is skipped.
- A sender that starts a message finishes it, so an encoded video frame is never half sent or dropped.
- Without `acceptsFragments` from the other side, nothing is split: older hosts and clients see no change.

## Help sessions (an iPhone shows its screen)

Separate from pairing, always over a throwaway Tailcat server on the phone. The link
`porthole://help?i=…` holds its address and a 192-bit token: valid 10 minutes, single use.

```
helper → phone  pairRequest {token, name, commitment = SHA-256(nonce), acceptsFragments?, acceptsCalls?}
phone  → helper challenge   {hostName, nonce}
helper → phone  auth        {nonce}
                both show the same 4 digits, from HMAC(token, both nonces)
phone  → helper authOK      {minutes, acceptsFragments?, acceptsCalls?}   after Allow and Apple's screen picker
phone  → helper videoLayout {turns, x, y, width, height}, videoFormat, videoFrame
```

`videoLayout` (36) says which part of the frame is the screen (0…1 from the top left) and how many quarter turns
clockwise make it upright. It is sent again when the phone turns or folds.

The helper may send only `ping` and `requestKeyframe`; anything else ends the session. 60 minutes at most. Nothing is stored.

**Calls in Get Help (0.6.6).** A helper that takes calls adds `acceptsCalls: true` to `pairRequest`; a phone that also does
answers `authOK {minutes, acceptsCalls: true}`. Only then, and only after Allow, may either side send the call messages
below as well. A phone or helper that doesn't say it gets no calls. Calls in Get Help are always answered with a tap.

## Calls (0.6.6)

A video or voice call rides on a screen or terminal session (see docs/VIDEO-CALL.md). The client says `acceptsCalls: true`
in `hello` (not for `probe` or `approve`); the host says it in `authOK`. Only the Mac app says it, never the CLI. Either side
may invite once both said it. JSON unless shown otherwise; `id` is the call's 16 random bytes.

| Type | Dir | Payload |
| --- | --- | --- |
| `callInvite` 88 | both | `{id, video, premium?}`. `premium` only from an iPhone or iPad that has it; the Mac reads it for auto-answer |
| `callAnswer` 89 | both | `{id, accept, video?, reason?: declined\|busy\|timeout\|noPermission\|unavailable}`. `video`: the answerer sends its camera |
| `callEnd` 90 | both | `{id, reason?: hungUp\|sessionEnded\|failed}`. Also cancels an invite |
| `callState` 91 | both | `{id, mic, camera, cameraPaused?: background\|slowConnection}` on any change |
| `callVideoFormat` 92 | both | as `videoFormat`, codec 2 (H.264 Constrained Baseline) |
| `callVideoFrame` 93 | both | as `videoFrame` |
| `callKeyframe` 94 | both | empty: send a keyframe |
| `callAudioFormat` 95 | both | `codec u8 (1 AAC-ELD, 2 Opus) · sampleRate u32 · channels u8 · framesPerPacket u16 · cookie` (Opus: no cookie) |
| `callAudioPacket` 96 | both | one packet, at most 4 KiB. May be dropped |

Rules:

- One call per session. An invite while one is open is answered `busy`. Nobody answering for 30 seconds is `timeout`; the
  inviter gives up after 35. A locked Mac answers `unavailable` and never rings.
- Both sides inviting at once: the invite whose `id` is lower (byte by byte) wins. The side whose invite lost drops it
  and rings for the other one; the winner ignores the losing invite. Neither answers `busy`.
- Media flows only while the call is live; anything that arrives otherwise is ignored. Ending the session ends the call.
  A side ending a call drops that call's media still queued, so none of it reaches a later call. Call messages from a
  side that didn't say `acceptsCalls` are ignored.
- **Two lanes.** The writer sends `ping`, `pong`, the call control messages and call audio before anything else queued,
  keeping order within each lane. Everything else, `input` included, keeps its order: Command-V never passes the
  `clipboard` sent before it. A frame already being written still finishes first,
  so with a peer that says `acceptsFragments` large frames go in 16 KiB pieces (see Fragments) and voice waits for one
  piece at most; during a call the host also keeps screen keyframes small (docs/SPIKE.md).
- Encoded call video is never dropped, like screen video: the sender skips encoding instead. Queued call audio is dropped
  oldest first after 6 packets. The camera steps down (half frame rate, half bitrate, paused) while the screen's bitrate
  is being cut, and back up after 3 calm seconds.

## Planned for v2

Separate QUIC streams (video as datagrams), video of several displays at once.

## Session kinds

`hello.kind` is `screen` (default), `terminal` (with an optional `terminalSize`) or `approve` (below). A session is one
kind: a terminal session carries no video or input events. The host repeats the kind in `authOK`;
a client that asked for a terminal must check it, because older hosts open the screen. A host ends a
session after 20 s without any message, and clients ping every second.

## Approve sessions (0.6.2)

A Mac can be waiting on its person: a new tailnet device asking to use it, an AI app asking for See, Control or Clipboard,
or an AI app's yes/no question (`ask_person`, docs/AI-CONNECTOR.md). The Mac shows each in a panel, and the person can also
choose, per device in Settings › Devices (the bell), devices that get them over an **approve session**. The first answer from
anywhere wins; every other place is told it's closed.

```
client → host   hello     {…, kind: "approve"}
host   → client authOK    {…, kind: "approve", acceptsPush?}       or refused {code: notAsked | needsApproval | removed}
host   → client approvalPending (80) {id, kind: device|aiAccess|question, from, scope?, question?, secondsLeft}
client → host   approvalAnswer  (81) {id, allow}
host   → client approvalClosed  (82) {id, yours?}
```

- **Who may listen.** A Tailcat-paired device the person turned the bell on for; or a tailnet device with an `installID` that
  `whois` shows signed in as the Mac's own Tailscale user, with the bell on. Anyone else gets `refused {code: notAsked}`.
  An approve session never asks the person whether a device may connect: a device not allowed yet gets `needsApproval`.
- **What it carries.** Control messages only: no video, input, shell, clipboard or files. It never takes over the screen,
  ends another session, counts as a session in the Mac's history, or pauses an AI app. `pushGrant` and `ping` are accepted.
  The host ends it after 60 s without a message; clients ping every 20 s. A newer approve session from the same device
  replaces the older one, and at most 8 devices listen at once.
- **Requests.** On connecting, the host sends every request still waiting, then each new one. `from` is a name for display
  (at most 80 characters), `scope` is `see`, `control` or `clipboard` for `aiAccess`, `question` is the app's own words for
  `question` (at most 300 characters), and `secondsLeft` is relative, so clocks needn't agree. No screenshot is sent.
- **Answers.** `allow: true` means Allow (for `aiAccess`, this time only: "Always Allow" is only offered at the Mac) or Yes.
  The answer that arrives first while the request is waiting is taken; the host then sends `approvalClosed` to every
  listener, with `yours: true` to the one whose answer it took. A late answer gets `approvalClosed` without `yours`.
  Answering counts as using the Mac for auto-removal; merely listening doesn't.
- **Clients** ask for Face ID (or the passcode) before sending Allow; the Apple Watch needs an unlocked Watch on the wrist,
  and Double Tap can only say no.
- **Pairing codes stay at the Mac.** A Tailcat pairing request shows a code the person compares with the new device's screen,
  so it is never sent to other devices.
- **Older Macs** don't know `approve` and close the connection; clients try again much later.
- **Push.** When a request opens and a chosen device isn't listening, the Mac sends that device's push grant the fixed
  `attention` kind ("Open0 on one of your Macs needs you"), at most once a minute. It never names the Mac, the app or the
  question; the device opens the app, which connects and gets the request over this session.
