# Phase 1 spike — what to test

**Gate to start the MVP:** a direct path works and latency is acceptable.

## Run

```sh
./scripts/bootstrap.sh && swift build -c release && swift test
.build/release/open0-host --mode both --pair     # or run the PortholeMac app; Settings › General › Both
```

Run the iOS app on a real device (the simulator has no hardware HEVC decode).

## Test matrix

Write results into the plan doc. The HUD shows `route · path · latency · fps`.

| # | Setup | Expect |
| --- | --- | --- |
| 1 | Mac + iPhone on same Wi-Fi, Tailcat | `Tailcat · direct`, RTT < 10 ms, 60 fps when moving windows |
| 2 | iPhone on cellular, Tailcat | ideally `direct`; if `relay …`, note region and fps |
| 3 | Same as 1 with Tailscale on both | `Tailscale · tailnet`, similar RTT |
| 4 | Text readability on iPad (Retina capture, 20 Mbps) | small text legible when zoomed |
| 5 | Input: trackpad mode (iPhone), touch mode (iPad), Magic Keyboard (⌘-Tab via toolbar ⌘ + Tab) | clicks land where expected, double-click works, no stuck keys after disconnect |
| 6 | Kill the app mid-drag | Mac releases the mouse button |
| 7 | Restart `open0-host` | the phone reconnects without re-pairing (stable Tailcat address) |
| 8 | Unpaired second phone with the same `porthole://` link after it's used | pairing refused |
| 9 | Tailscale: add the Mac by name on a phone with no pairing | connects; Mac menu shows your Tailscale user + device |
| 10 | Tailscale ACL denies port 7300 to that phone | can't connect (and nothing to revoke on the Mac) |
| 11 | Remove a Tailcat device from the Mac menu while it's connected | session ends; it can't reconnect until it re-pairs |
| 12 | Set "remove after" to 7 days; change the device's `lastUsed` in host.json to 8 days ago; restart | device is removed at start |

Latency shown is network round trip. For glass-to-glass, film a stopwatch on
the Mac and the phone together with a 240 fps slow-mo video.

## Pass/fail

- **Pass:** #1 and #3 at ≤ 50 ms glass-to-glass and steady 60 fps; #5–#8 behave.
- **Investigate:** relay-only on #2 → plan the self-hosted DERP option early.
- **Fail:** Tailcat can't run inside the app (crash, App Store-blocking API) → Tailscale-only MVP.

## Known spike limitations

Single display, no audio, no clipboard, no terminal yet (Phase 3), cursor is
drawn into the video, one TCP stream (no QUIC yet), secrets on the Mac in a
file. See SECURITY.md.

## Get Help on a real iPhone (iOS 27)

The simulator has no ScreenCaptureKit and sends a generated picture. The log is under **Details for testing**.

| # | Do | Pass |
|---|----|------|
| 1 | Share, then open other apps for 5 min | Picture keeps moving; no "frozen" in the log |
| 2 | Lock and unlock | Capture resumes, or ends with a clear reason |
| 3 | Turn the phone, play a full-screen video | Picture is upright and not stretched |
| 4 | Switch Wi-Fi to cellular | Recovers, or ends within 20 s |
| 5 | Take a call | Same |
| 6 | Stop from the app, and from the system indicator | Helper's picture ends at once |
| 7 | Share 20 min | Battery under 5%, never hot |
| 8 | Type a password, open a banking app | Note what the helper sees |
| 9 | Upload a build to App Store Connect | `screen-capture` background mode is accepted |

## Accessibility audit (0.6.4)

Run on the iPhone simulator (iOS 27.2, iPhone 18 Pro) with `XCUIApplication.performAccessibilityAudit()`, the same
checks as Accessibility Inspector, at the default text size and at the largest (AX5). Screens: home with sample Macs
(`-sampleMacs YES`), Settings › Appearance (`-settings appearance`), and a demo session (`-demo screen`).

| Screen | Default size | AX5 | Notes |
| --- | --- | --- | --- |
| Home | 25 | 11 | See below |
| Settings › Appearance | 10 | 1 | Contrast "nearly passed" on grey section headers and footers (system style) |
| Session (demo) | 3 | 2 | Name and latency in the session bar stop growing at AX1 on purpose; the large content viewer shows them |

Fixed while auditing: the home screen's two-column cards cut names and status at AX5 (now one column, icon above the
text); the style and icon pickers in Appearance split words (wider cells as text grows); the practice surface had no
VoiceOver label.

Still open:

- **Contrast** on the home screen: the Demo and Practice labels on the glass bar, the computer cards' buttons, and
  "Show this iPhone's screen to someone on a Mac" in Settings. The High Contrast style passes; the Standard style needs a
  design pass.
- **Hit area** (4 at the default size, none at AX5) and **text clipped** (3 to 5, behind the floating bar while
  scrolling) on the home screen; the audit names no element for these.
- **Dynamic Type stops** on the floating bar (Add, Demo, Practice) at xxxLarge, like the system tab bar. Touch and hold
  shows the large content viewer.
- Not yet audited: iPad, the Mac app (Accessibility Inspector on macOS), the Apple Watch app, widgets, and VoiceOver,
  Switch Control and Voice Control by hand on a device.

`AccessibilityTests` (iOS unit tests) checks that the Mac's screen in a session has the actions Click, Right Click,
Double Click, Scroll Up, Scroll Down, Keyboard, Trackpad and Close Session, in that order.

## Video calls (milestone 0, Dec 8, 2026)

The spike for `docs/VIDEO-CALL.md`. Run on a Mac (macOS 27.2, Apple silicon) with Xcode 27.2. Items that need a camera,
a microphone or a real iPhone are listed under "Still to run on devices".

| # | Question | Result |
| --- | --- | --- |
| 1 | H.264 for the camera through VideoToolbox | Pass. 640×480, 24 fps, 600 kbit/s target, Constrained Baseline, real time, no reordering: hardware encoder, median 1.1 ms per frame (worst 16 ms), 589 to 603 kbit/s, keyframes 9 to 10 KB. Every frame decoded again by `VTDecompressionSession`. `FrameEncoder` now takes `codec: .h264`; `VideoRenderer` already decodes codec 2. The low-latency rate control spec gives no gain at this size (and no hardware flag), so it isn't used. |
| 2 | Opus in AudioToolbox | Pass on macOS 27. `AVAudioConverter` encodes Opus at 48 kHz (960 frames, 20 ms) and 16 kHz: 24 kbit/s asked, 23 to 28 kbit/s out, 10 ms to encode one second. It decodes again **only without the encoder's magic cookie** (with it the decoder fails with -1), so `callAudioFormat` sends Opus with an empty cookie. AAC-ELD at 48 kHz, 480 frames: 35 kbit/s. Not checked on iOS 17 or macOS 14 (no such device here), so the sender falls back to AAC-ELD when the Opus encoder can't be made, and every receiver decodes both. Decision 6: **Opus, with AAC-ELD as the fallback**. |
| 3 | Voice delay with a screen keyframe in flight, one lane vs two | Measured in `TwoLaneChannelTests.testVoiceDelayBehindAKeyframe`: a 2 Mbit/s link that holds nothing, a 250 KB keyframe being written and two 20 KB P-frames waiting. One lane: **1068 ms**. Two lanes: **896 ms**. The urgent lane skips what waits in Open0's queue, but not the frame already being written, and on a slow link the keyframe *is* that frame. See the finding below. |
| 4 | The tile hidden from the iPhone's screen recording | `AVSampleBufferDisplayLayer.preventsCapture` (iOS 13, macOS 10.15) is public API, so the call picture's layer can be left out of screenshots, recordings and AirPlay mirroring. To confirm on a device. |
| 5 | System picture-in-picture for the incoming picture | `AVPictureInPictureController.ContentSource(activeVideoCallSourceView:contentViewController:)` with an `AVPictureInPictureVideoCallViewController` is in the iOS 27 SDK and needs no entitlement to show the other side. The camera in the background still needs the multitasking camera entitlement (decision 4). To confirm on a device. |
| 6 | Echo canceller with the Mac's sound | `AVAudioInputNode.setVoiceProcessingEnabled` (macOS 10.15, iOS 13) and the ducking setting for other sound (macOS 14, iOS 17) exist on both. The Mac's sound must play through the same engine's output for the canceller to hear it. To measure on a device. |

### Finding: the two lanes don't cover the frame in flight

The plan expected the urgent lane to stop voice waiting behind a screen keyframe. It only helps with what is still
queued. A frame already being written finishes (the framing can't interleave), and on a slow link that frame is the
keyframe: about a second at 2 Mbit/s. TCP's own send buffer adds to it on a real link, which the test leaves out. The
lane still helps everywhere a queue builds: P-frames behind a keyframe, file chunks (64 KB each, many queued) and
terminal output, and it makes the latency readout honest.

Decided (Dec 8, 2026) and built in milestone 1: big frames go on the wire in pieces of 16 KB (`fragment`, only when the
other side says `acceptsFragments`), and urgent messages go between the pieces. During a call the screen's encoder also
gets a quarter-second cap of 96 KB, so a keyframe stays small.

Same test, third run (`testVoiceDelayBehindAKeyframe`, 2 Mbit/s, 250 KB keyframe in flight, two P-frames waiting):

| Writer | Voice waits |
| --- | --- |
| One lane (before) | 1063 ms |
| Two lanes | 899 ms |
| Two lanes, fragments | **32 ms** |

At most one piece is ahead of the voice: 16 KB is 65 ms at 2 Mbit/s and 130 ms at 1 Mbit/s. The pieces cost 14 bytes
each (under 0.1%). TCP's own send buffer still sits under all of this on a real link; only QUIC datagrams (v2) remove it.

### Still to run on devices

Camera to `VideoRenderer` between two Macs and an iPhone over Tailcat, glass to glass; the echo canceller with the Mac's
sound playing; system PiP; `preventsCapture` against a screen recording; battery and heat (screen decode, camera encode
and decode together for 20 minutes).
