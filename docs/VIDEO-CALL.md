<!-- SPDX-License-Identifier: Apache-2.0 -->
# Video calls during a session: plan

Status: agreed plan (decisions taken Dec 8, 2026). No code yet.

## Goal

While a screen or terminal session is open, either side can invite the other to a call with camera and microphone, so
the helper and the person being helped can see and hear each other without opening another app. The call rides on the
session that is already open: same connection, same sign-in, same pinned Mac key. It ends when the session ends.

The rules:

- **Free:** a call starts only when one side asks and the other says yes. Every time.
- **Premium:** a setting to answer calls automatically, per computer (on the iPhone or iPad) or per device (on the
  Mac). It is **off by default**, even with Premium: nothing answers on its own until the person turns it on for that
  computer or device. Example: you turn it on for your own Mac at home, so a call from your iPhone starts at once.
- **Never recorded.** Not by Open0, on either side, in any build.

## What exists

- A session is one `MessageChannel` over one reliable byte stream (`Transport.swift`). One writer task sends in order.
  Screen video is queued as droppable with no limit (`maxPending: .max`); `ScreenStreamer.shouldEncode`
  (`channel.pendingDroppable < 2` in `Session.makeStreamer`) skips *encoding* when the link is behind, so an encoded
  frame is never dropped, and `BitrateController` turns the skips into a lower bitrate.
- The Mac's sound already travels apart from the picture: `AudioStreamer` → AAC-ELD → `sendSound`, with its own
  pending count (`pendingSound`, at most 12), so neither starves the other. `AudioPlayer` plays it on the device.
- `FrameEncoder` (`PortholeCore`) turns pixel buffers into HEVC with the same never-drop rule. Get Help on the iPhone
  uses it, so the device side already has a hardware encoder.
- Capabilities are negotiated with `accepts…` flags in `hello` and `authOK` (`acceptsAudio`, `acceptsClipboard`, …).
- Questions to the Mac's person already have a home: the device-approval panel (`DeviceApproval.swift`), the
  approve session and `ApprovalHub`, the in-use bar (`InUseBar.swift`) and the audit log (`AuditLog.swift`).
- Premium is iOS and iPadOS only (`Premium.swift`, `FreeTier.swift`, `PaywallReason`). The Mac app is free.
- Another change adds `PremiumBadge`: a lock and "Premium" when locked, a check and "Premium" when unlocked. This plan
  uses it for every Premium-only call option.

Missing: no camera or microphone use anywhere except the pairing-code scanner, no microphone usage string, no camera
or audio-input entitlement on the Mac, and a single write queue in which a big screen keyframe delays everything behind it.

## What people see

### iPhone and iPad, in a session

- **Call button** in the session bar, next to sound and the keyboard (screen) or the toolbar (terminal). Shown only
  when the host says `acceptsCalls`.
- **Calling.** Tap Call: a small card "Calling Mac mini…" with Cancel. The first time, iOS asks for the camera and the
  microphone (permission asked here, not at launch). Mic only is a choice in the card's menu ("Voice only").
- **Being called.** A banner over the screen: "Dana at Mac mini wants a video call" with **Decline** and **Answer**
  (and a smaller **Answer without video**). No answer in 30 seconds counts as declined. Nothing turns on before Answer.
- **In the call.** A picture-in-picture tile over the shared screen, dragged to any corner, snapping clear of the session
  bar. It shows the other side; your own camera is a small inset in its corner. Tap the tile for its controls:
  **Mute**, **Camera off**, **Flip camera** (iPhone), **End**. Pinch the tile to make it bigger or smaller; double-tap
  hides it to a pill showing who is talking (the call keeps going).
- **Gestures.** The tile takes its own touches; touches anywhere else still go to the Mac as today
  (`InputSurfaceView`). With a trackpad layout, the tile stays above the trackpad.
- **Leaving the app.** Voice keeps going (with the `audio` background mode). iOS stops the camera when Open0 leaves
  the screen; the other side sees "Camera paused" until it comes back. The other side's picture moves to system
  picture-in-picture (`AVPictureInPictureController` with a video-call content source) so it stays visible over other
  apps.
- **Ending the session ends the call.** Ending the call leaves the session alone.

### Mac (menu bar app, both builds), as the host

- **Being called.** The in-use bar grows a row: "Ann's iPhone wants a video call" with **Decline** and **Answer**,
  plus a notification with the same buttons and a short ring. With the app lock on, Answer asks for Touch ID first.
- **Calling.** The in-use bar gets a **Call** button while a device is connected. The person at the Mac can call
  the person on the phone (Mac-side invites, the second half of the rule "either side").
- **In the call.** A small floating window (always on top, all Spaces) with the other side's camera and the same
  controls: Mute, Camera off, End. It is **left out of the screen capture** (`SCContentFilter` excluding that window),
  so the phone never sees itself in a loop. The in-use bar shows "On a call with Ann's iPhone".
- **Mac App Store build** (`PortholeMacStore`): the same, with the camera and audio-input entitlements (see below).
- **`open0-host` CLI:** no calls. It has no window to show the call in or to ask the person.

### Mac, as the client

`ClientView` gets the same Call button and floating tile over the remote screen. Being free on the Mac, it gets the
free rules (ask and approve). See decision 3.

### Windows helper (later)

Speaks the same messages. Media Foundation does the camera, H.264 and AAC decode; the call window is a small always-on-top
window left out of its own capture. Comes after the Apple apps; not part of the first milestones.

### Get Help

This is where calls matter most: the person being helped is often not technical, and talking them through it beats
typing.

- **iPhone shows its screen to a Mac** (today's Get Help). After the codes match and the person taps Allow, the helper's
  Mac can tap **Call**, and the phone shows the same Answer banner. Once answered, the helper sees the phone's screen
  and a small tile with the person's face; the person sees the helper in system picture-in-picture over whatever app
  they are in. Since the person is usually in another app, expect **voice plus the helper's face**, and the person's
  camera only while Open0 is in front.
- **A PC or Mac getting help from an iPhone** (Get Help on Windows, `oneTime`): an ordinary screen session, so the
  section above applies.
- Get Help is free and one-time, so calls in Get Help are always ask-and-approve. Auto-answer never applies to it.
- The help protocol today lets the helper send only `ping` and `requestKeyframe`. It gains the call messages, and only
  those, when both sides say `acceptsCalls`.

## Protocol

New in `docs/PROTOCOL.md`, all both ways, in a range nothing uses yet:

| Type | Payload |
| --- | --- |
| `callInvite` 88 | `{id, video, premium?}`: `id` is 16 random bytes; `video: false` for voice only |
| `callAnswer` 89 | `{id, accept, video?, reason?}`: `reason` is `declined`, `busy`, `timeout`, `noPermission`, `unavailable` |
| `callEnd` 90 | `{id, reason?}`: either side, any time; also cancels an invite |
| `callState` 91 | `{id, mic, camera}`: shown as "muted" and "camera off" on the other side |
| `callVideoFormat` 92 | same layout as `videoFormat` (codec, size, parameter sets) |
| `callVideoFrame` 93 | same layout as `videoFrame` |
| `callKeyframe` 94 | empty: ask the other side's camera encoder for a keyframe |
| `callAudioFormat` 95 | same layout as `audioFormat` plus a codec byte (see below) |
| `callAudioPacket` 96 | one packet; may be dropped |

- **Capability.** `acceptsCalls: true` in `hello` and `authOK`, and in the help session's messages. A side that didn't
  say it gets no invite; an old host or client sees nothing new.
- **One call per session**, and only after `authOK` (after the pinned-key check). A second invite while one is open
  gets `busy`. An invite not answered in 30 s gets `timeout`.
- **Media flows only between `callAnswer {accept: true}` and `callEnd`.** A receiver drops call media outside that
  window, and a sender starts the camera and mic only after accept.
- **Answering automatically is the receiver's own choice.** The invite never says "start now"; it asks. The receiver's
  settings decide whether to ask its person. `premium` tells the Mac the calling device has Premium (decision 2).
- **Approve sessions** carry no calls.

### Media: our own framing on the session, not WebRTC

Recommendation: send call media over the existing session channel, framed like the screen video and Mac sound already
are, with Apple frameworks:

- **Camera:** `AVCaptureSession` → `FrameEncoder`, set for **H.264** (every device and Windows decode it cheaply; codec 2
  already exists in `VideoFormat`), 640×480 or 480p, 15 to 24 fps, 300 to 800 kbit/s, low-latency, no B-frames.
- **Microphone:** `AVAudioEngine` with voice processing on (echo cancellation, noise suppression, automatic gain).
  The Mac's own sound (`AudioPlayer`) has to play through the same engine so the echo canceller hears it. Codec:
  AAC-ELD, which we already encode and decode (`Audio.swift`), 20 ms packets. Opus through AudioToolbox if the spike
  shows it encodes on iOS 17 and macOS 14 (better at low bitrates, and the Windows helper can use the BSD `libopus`).
  The codec byte in `callAudioFormat` leaves room for both.

Why not WebRTC:

- It wants its own transport (ICE, DTLS, SRTP) over UDP. Tailcat gives us a TCP stream today, so WebRTC would need its
  own path, which means a second set of keys and a second door that the pairing, HMAC sign-in, host-key pinning and audit
  log don't cover.
- `libwebrtc` is BSD (no GPL problem), but it is a large non-Apple dependency to build, update and review, which goes
  against "Apple frameworks only".
- Its strengths (congestion control over UDP, jitter buffers, simulcast) matter most on the open internet. Our link is
  already one encrypted stream; what we need is fair sharing of that stream, which is our code either way.

Reconsider WebRTC-style media (or plain RTP over datagrams) when TailcatKit exposes UDP and v2 moves video to QUIC
datagrams ("Planned for v2" in `PROTOCOL.md`).

### Sharing one stream fairly

Order of importance: **call audio, then the screen, then the camera.** A choppy face is fine; a frozen screen or
broken voice is not.

- **Separate counts.** Like `sendSound`, call media gets its own pending counts in `MessageChannel`
  (`sendCallAudio`, `sendCallVideo`), so it never changes `pendingDroppable`, which `shouldEncode` and
  `BitrateController` read. The screen's back-pressure stays exactly as it is.
- **Never drop an encoded camera frame either.** Same rule as the screen: the camera encoder skips encoding when its own
  frames are still waiting (at most 1 queued), and re-encodes the newest picture when the link clears.
- **The camera yields to the screen.** While the screen's `BitrateController` is cutting (skips above its `behind`
  share), the camera halves its frame rate, then its bitrate, then pauses with "Camera paused: slow connection" until
  3 calm seconds. Audio is never paused for bandwidth.
- **The screen's ceiling drops a little.** During a call the screen's bitrate ceiling goes down by the camera's budget,
  so the two don't fight at the top.
- **Audio jumps the queue.** Today the writer sends in order, so a voice packet waits behind a whole screen keyframe
  (hundreds of KB, close to a second on a slow link). The writer gets two lanes: pings, call signalling and call audio
  first, everything else after. Input stays in the normal lane: Command-V must never pass the clipboard sent before it. A frame already being written finishes; the next one comes from the urgent lane if it
  has anything. Pings in the urgent lane also make the latency readout honest.
- **Big frames go in pieces.** The spike showed the lanes don't help with the keyframe already being written (about a
  second at 2 Mbit/s). When the other side says `acceptsFragments`, a frame over 16 KB is written as `fragment` pieces
  and urgent messages go between them: voice waits about 30 ms instead of 900 (`docs/SPIKE.md`). A frame once started
  is always finished, so no encoded frame is ever dropped. During a call the screen's encoder also caps any quarter
  second at 96 KB (or 1.5x the quarter second's average on a faster link, so the average bitrate isn't lowered), so a
  keyframe stays small and the picture sharpens over the next frames.
- **Late audio isn't sent.** Like `sendSound`: at most about 6 packets (120 ms) waiting; older ones are dropped, and the
  receiver's jitter buffer (40 to 120 ms, adaptive) covers the gaps.
- **Terminal sessions** carry no screen video, so the call gets the whole link, but terminal output (`TerminalShell`
  throttles at 32 pending) keeps its own count.

## Security and privacy

- **Permissions when first needed.** iOS and macOS ask for the camera and the microphone the first time you start or
  answer a call, not at launch. Refused permission sends `callAnswer {accept: false, reason: noPermission}` (or
  voice only, if only the camera was refused) and shows how to turn it on in Settings.
- **Indicators that can't be hidden.** The system's own green (camera) and orange (microphone) dots on iOS and macOS,
  and the Mac's camera light, are on whenever Open0 uses them; Open0 can't and won't hide them. On top of that, the Mac
  always shows the call window and the "On a call" row in the in-use bar, and the iPhone always shows the tile or pill.
- **Never recorded.** Frames go from the encoder to the channel and from the decoder to the screen. Nothing is written to
  disk, kept in a buffer beyond the jitter buffer, sent to the backend or included in connection-quality logs. No
  "record call" feature, and the iPhone's screen recording doesn't see the tile (it's a protected layer, to check in
  the spike). The Mac's call window is left out of Open0's own capture.
- **Who can call.** Only the two ends of an authenticated session, after `authOK` and, on the device, after the
  host-key pin checks out (`HostProof`): a call never goes to something else answering at the Mac's address. In Get
  Help, only after the 4-digit codes match and Allow. Nothing new to pair.
- **Auto-answer scope.**
  - On the iPhone or iPad: per computer, in that computer's settings ("Answer calls from Mac mini automatically").
    Stored with the saved computer on this device only; not synced through iCloud (an auto-answer that appears on a
    new device by itself would be a surprise).
  - On the Mac: per device, in Settings › Devices next to the bell and the terminal switch ("Answer calls from Ann's
    iPhone automatically"). Stored in `host.json`.
  - **Never** for tailnet devices Open0 can't identify, never in Get Help, never for a `oneTime` host.
  - **Never on an empty or locked Mac.** The Mac answers by itself only when its screen is unlocked and it was used in the
    last 2 minutes (keyboard or mouse that wasn't the remote's). Otherwise it rings like a free call, and an invite to a
    locked Mac is declined with `unavailable`. This stops auto-answer from becoming a way to watch a room.
  - **Starts with the Mac's camera off** unless the person at the Mac turned on "with camera" for that device: a second,
    separate switch.
  - **Revocation.** Removing a device, or the auto-removal after N days unused, drops its auto-answer with everything
    else. Turning the switch off takes effect on the next invite. Ending a call is always one click on either side.
- **Audit log.** New events: call asked (by whom, which way), answered or declined (and whether automatically), ended
  (who ended it, how long). Never pictures, sound or anything said. Shown in the Mac's connection log like
  `sessionStarted`.
- **Encryption.** Calls travel inside the session, so they get exactly its protection (WireGuard, the HMAC sign-in,
  the pinned key) and its known gaps (`SECURITY.md`: no inner encryption; over Tailscale, a peer the ACL lets reach the
  Mac could relay the connection). The SECURITY.md "Known gaps" entry gains "and calls".
- **PRIVACY.md** changes (then run `scripts/privacy-page.py`):
  - "Camera is used only to scan a pairing code" becomes: the camera scans pairing codes and, during a call you start
    or answer, sends your picture to the other side.
  - A new bullet: **Calls** go encrypted between your device and the computer (or the person helping you), only after
    you or a setting you turned on answers. Open0 never records them and its developers receive nothing.
- **Usage strings.** iOS: `NSCameraUsageDescription` gains calls ("Scan pairing codes, and show you in video calls
  you start or answer."); new `NSMicrophoneUsageDescription`. Mac: both strings, new.

## Free and Premium

| | Free | Premium |
| --- | --- | --- |
| Invite and answer calls (video or voice) in a session with the free computer | yes | yes |
| Calls in Get Help | yes | yes |
| Mute, camera off, flip, end, picture-in-picture | yes | yes |
| Calls in a terminal session | no (the terminal is Premium) | yes |
| Calls with other computers | no (they're locked) | yes |
| Answer automatically, per computer (iPhone, iPad) | shown grayed with `PremiumBadge`, opens the paywall | yes |
| Answer automatically, per device (Mac) | needs the calling device to have Premium (decision 2) | yes |

So a call is free wherever the session is free; the only Premium-only call feature is answering automatically.

In code:

- `FreeTier` stays pure. A new rule, `FreeTier.canAutoAnswer(_ host:, premium:) -> Bool`, returns `premium &&
  host.oneTime != true && host.id != DemoMac.id`. Calls themselves need no new rule: if `canOpen` let the session open,
  the call is allowed.
- `PaywallReason` gains `.autoAnswer` ("Answering calls automatically is part of Premium. Calls with a tap stay free.").
- The auto-answer switch in a computer's settings is always shown and starts off, with or without Premium. Without
  Premium it is grayed (but still tappable), with
  `PremiumBadge` beside it; tapping the row opens `PaywallView(reason: .autoAnswer)`. With Premium, the badge shows the
  check. Any later Premium-only call option (decision 5) follows the same pattern.
- When Premium lapses (`Premium.unlocked` false), saved auto-answer switches stay saved but are ignored, and calls ask
  again, as locked computers wait today. `keepsExtras` covers the time before StoreKit answers.
- The device puts `premium: true` in `callInvite` only when `Premium.shared.unlocked`.

## Mac App Store build

The sandboxed `PortholeMacStore` can use the camera and microphone. It needs, in `Store.entitlements` and
`StoreSync.entitlements`:

- `com.apple.security.device.camera`
- `com.apple.security.device.audio-input`

The direct download (`PortholeMac`, hardened runtime) needs the same two keys, or macOS blocks the camera without
asking. It has no entitlements file by default (`PORTHOLE_MAC_ENTITLEMENTS` is empty in `Shared.xcconfig`; the iCloud
build uses `Sync.entitlements`), so it gets a new `Direct.entitlements` with these two keys, and `Sync.entitlements`
gains them too. Both need `NSCameraUsageDescription` and `NSMicrophoneUsageDescription`. App Review will ask
why a menu bar app uses the camera: the review note says "video calls inside a remote session, only after the person
answers, never recorded". No other sandbox limits apply: calls need no Accessibility, no tailscale CLI and no terminal, so
both builds behave the same. Floating windows and leaving a window out of our own capture work in the sandbox.

## App Store (for 0.6.6)

Nothing here is submitted by the code; whoever uploads 0.6.6 uses it.

- **Privacy labels** (both apps): no change to what is collected. Camera and microphone data, and audio and video in
  calls, are **not collected**: they go only between the two ends of a session, encrypted, and never reach Open0's
  developers. So no new data type in App Store Connect; the privacy policy (PRIVACY.md) says it in words.
- **Review note, iPhone and iPad:** "Open0 can make video and voice calls inside a remote session, between this device and
  the user's own Mac, or with the person helping them in Get Help. The camera and microphone are used only during a call
  the user starts or answers. Calls are encrypted end to end between the two devices (they may pass through a relay,
  which can't read them); they are never recorded and never reach our servers. Answering automatically is an optional Premium setting, off by default, per computer. To try it,
  open the demo Mac and tap the phone button."
- **Review note, Mac:** "The menu bar app can take a video or voice call from the user's own iPhone, iPad or Mac while
  that device is connected, so the two people can talk while one helps on the other's screen. It can also start a call
  as a client, while it shows another Mac's screen, and call the person it helps in Get Help (their iPhone or iPad,
  which they answer with a tap). A call starts only after the
  person at the Mac answers (a notification and the in-use bar ask). A per-device auto-answer setting is off by default
  and works only while someone is using the unlocked Mac. The call window is always visible and the system's camera
  indicator always shows. Calls are encrypted end to end between the two devices (they may pass through a relay, which
  can't read them), are never recorded and never reach our servers."
- `PrivacyInfo.xcprivacy`: no change; the camera and microphone aren't required-reason APIs.

## Effort and milestones

0. **Spike (3 to 4 days).** Camera → `FrameEncoder` (H.264) → channel → `VideoRenderer` between two Macs and an iPhone
   over Tailcat. Measure voice delay with a big screen keyframe in flight, with and without the two-lane writer. Check
   Opus encoding in AudioToolbox, the echo canceller with the Mac's sound playing, system PiP for the incoming picture,
   and whether screen recording sees the tile. Results go in `docs/SPIKE.md`.
1. **Protocol and channel (1 week).** Message types, `acceptsCalls`, the two-lane writer, `fragment` pieces
   (`acceptsFragments`) and the screen's keyframe cap during a call, call pending counts, the camera-yields-to-screen
   rule, tests in `PortholeCoreTests` (framing, the never-drop rule, queue priority, reassembly) and the fuzz target.
2. **iPhone and iPad as caller and answerer, Mac host (2 weeks).** The tile, banner, controls, background audio and
   system PiP; on the Mac, the in-use bar row, the floating window left out of the capture, entitlements, usage
   strings, audit log events. Ask-and-approve only.
3. **Premium auto-answer (3 to 4 days).** `FreeTier.canAutoAnswer`, `PaywallReason.autoAnswer`, the `PremiumBadge`
   rows, the Mac's per-device switches with the presence and lock checks.
4. **Get Help (1 week).** Calls in the help protocol, the helper's Call button in `HelpSomeoneView`, the iPhone's banner
   while it shares its screen.
5. **Mac as client (3 to 4 days).** `ClientView` tile and button.
6. **Docs and store (2 to 3 days).** `PROTOCOL.md`, `SECURITY.md`, `PRIVACY.md` and the privacy page, App Store privacy
   labels (camera and microphone: not collected, not linked), review notes, string catalogs.
7. **Windows helper (later, about 2 weeks).** Media Foundation camera and H.264, AAC (or `libopus`) and the call window.

About 6 weeks for the Apple apps, plus the Windows helper later.

## Risks

- **One TCP stream.** A lost packet stalls everything behind it, voice included. The two lanes and the fragments help
  with our own queue (voice waits for at most one 16 KB piece), not with TCP's send buffer or retransmits. Real fix: QUIC
  datagrams in v2. Older hosts and clients don't say `acceptsFragments`, so with them voice can still wait for a whole
  keyframe.
- **Echo.** The Mac's sound, the helper's voice and the phone's speaker all meet in one room. Everything played must go
  through the voice-processing engine, or the other side hears itself.
- **Battery and heat.** Screen decode, camera encode and decode at once on an iPhone. The spike measures it; the camera
  drops to 15 fps on a warm phone (`ProcessInfo.thermalState`).
- **iOS background camera.** The person in Get Help is usually in another app, so their camera is mostly off. Getting
  multitasking camera access from Apple would change that (decision 4).
- **Store review.** A remote-control app that turns on a Mac's camera will get questions. The presence check, the
  camera-off start and the always-visible window are the answers.

## Decisions (agreed Dec 8, 2026)

1. **Voice-only calls:** offered as a choice beside video.
2. **Auto-answer on the free Mac app:** the Mac honors its per-device switch only when the calling device says
   `premium: true` (option a). Builds from source have everything anyway.
3. **Mac as a client:** ask-and-approve only, until the Mac has Premium.
4. **Multitasking camera access:** ask Apple for it after milestone 4 shows people use calls.
5. **More Premium call options** (background blur, higher camera quality, calls that outlast the session): none in the
   first release; decide from feedback.
6. **Audio codec:** decided after the spike (AAC-ELD, which we have, or Opus where available).
7. **Ring on the Mac:** twice when nobody answers.
8. **Auto-answer is a setting, off by default.** Premium makes the switch available; it never answers on its own until
   the person turns it on.
