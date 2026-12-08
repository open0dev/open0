<!-- SPDX-License-Identifier: Apache-2.0 -->
# Accessibility and on-device intelligence: plan

Status: Part 1 built in 0.6.4 (audit results in `docs/SPIKE.md`). Parts 2 to 4 are proposals. Owner decisions are at the end.

## Goal

Open0 sends the Mac's screen to the phone as video. Video is just pixels, so VoiceOver on the iPhone can't read the
Mac, and people who can't see it well, can't make precise gestures or can't hear it get less from Open0 than other
people. This plan does two things:

1. Make the Mac usable from an iPhone or iPad with VoiceOver, Switch Control, Voice Control, Zoom, larger text and
   captions.
2. Use Apple's on-device models (Foundation Models, iOS 26 and later) where they help everyone: describing a screen,
   doing a short task, explaining an error. Everything stays on the device, which keeps Open0's promise of no server.

## What exists

- Labels on most controls (`accessibilityLabel` in about 23 files), a VoiceOver `announce()` helper (`Polish.swift`),
  controls that stay open while VoiceOver or Switch Control runs (`SessionView`), and custom actions in two places.
- Reduce Motion honored in a few places (`Polish.swift`, `SessionView`, the tutorial, the Watch).
- On the Mac, #39's `AXRead` and `AIElements` read the front window's controls and text, without password values, and
  `press` / `set_value` act on them, with the cover check, the person-wins check and the sensitive-button check.
- `textFocus` (wire type 37) already tells the phone when a text field on the Mac has focus.

Missing: fixed font sizes in about 12 files (they ignore Dynamic Type), no Bold Text, Increase Contrast or Differentiate
Without Color handling, no way for VoiceOver to read the Mac's screen, no captions, no Apple Intelligence.

## Part 1: the basics (small, do first)

Built in 0.6.4. What remains from the audit (contrast over glass, Mac and Watch audits) is listed in `docs/SPIKE.md`.

- **Dynamic Type everywhere.** Replace `.font(.system(size:))` with text styles, or `@ScaledMetric` where a size must be
  fixed (the session bar, the Watch). Check every screen at the largest accessibility size.
- **Bold Text, Increase Contrast, Differentiate Without Color.** Status shown only as a colored dot (the Mac list, the
  Watch) gets a symbol or word too. Thin strokes thicken with Increase Contrast.
- **Reduce Motion** for every animation, not just some: the home cards, sheets, the comet trail and the 0 (already).
- **Switch Control and Voice Control.** Named custom actions on the input surface: Click, Right Click, Double Click,
  Scroll Up/Down, Keyboard, Trackpad, Close Session. Voice Control then works by name ("Tap Right Click").
- **Spoken status.** `announce()` for connected, reconnecting, disconnected (with the reason), and when the Mac asks for
  permission.
- **Audit with Accessibility Inspector** on iPhone, iPad, Mac and Watch, and add the results to `docs/SPIKE.md`.

Effort: about a week. No protocol change.

## Part 2: VoiceOver for the Mac (the headline)

A VoiceOver user on the iPhone swipes through the Mac's front window: buttons, text, fields, in order, each with its
role and label. Double-tap presses it on the Mac. Typing goes into the focused field.

### How it works

- **Host.** A new `elements` message (host to client, JSON), sent when the session asks for it and again when the front
  window changes (debounced, at most a few times a second). It carries what #39's `AIElements` makes: id, role, label,
  value (never for password fields), frame in video coordinates, enabled, focused. The existing redaction rules apply
  unchanged.
- **Client.** The video view becomes an accessibility container. Each element is a `UIAccessibilityElement` placed over
  its frame in the picture (following zoom and pan). Activate sends a new `press` input event with the element id;
  adjustable fields send `set_value`. The host re-validates the id like the AI tools do.
- **Safety.** A person driving their own Mac from their own phone is not an AI, so no consent prompt. The same refusals
  still apply: password fields are never read or filled, covered elements and stale ids are refused.
- **Negotiation.** `acceptsElements` in Hello, like `acceptsAudio`. Old hosts and clients keep working: no message, no
  container, the plain video view.
- **Zoom follows focus.** `textFocus` gains the focused element's frame. With Zoom on (or a new setting), the picture
  zooms to the focus while typing.
- **Mac App Store build.** Reading other apps needs the Accessibility permission, which the sandboxed build can't use.
  Like the AI tools, this is direct-download only at first. Open decision below.

Effort: two to three weeks: one for the message and host side, one to two for the client container, gestures and
testing with VoiceOver users.

## Part 3: captions

Open0 already streams the Mac's audio (`audioFormat` / `audioPacket`). The phone transcribes it on-device with the
Speech framework (`SpeechAnalyzer` on iOS 26 and later) and shows captions over the picture. Off by default, in
Settings › Sessions. Nothing leaves the phone.

Effort: about a week.

## Part 4: on-device intelligence

All of these use Foundation Models, run only on devices with Apple Intelligence and iOS 26 or later, and hide themselves
elsewhere (the app still supports iOS 17). Nothing is sent to a server, and nothing here is shown to the Mac.

- **"What's on my Mac?"** A short spoken or written summary of the front window, built from the Part 2 elements and the
  host's existing text recognition (`AIText`), not from the video. Example: "Mail. A draft to Dana. Send is at the
  bottom right." Needs Part 2.
- **Plain-language errors.** Turn connection errors into a sentence and a next step ("Your Mac went to sleep. Turn on
  Wake for network access."). Small, and works without Part 2: the model only sees the error and the connection mode.
- **Ask it to do something.** "Turn on Do Not Disturb", "Reply 'sounds good'". The on-device model plans with the same
  tools as #39 (`elements`, `press`, `set_value`, `type`, `wait_for`), through the host, so every refusal and the
  sensitive-button check still apply. Starts as a preview, with each step shown before it runs.
- **Siri and Shortcuts.** More App Intents next to the existing ones: Connect to a Mac, End All Sessions, Describe My
  Mac.
- **Translate the Mac's screen.** Apple's Translation framework (new to Open0) over the Part 2 text, shown as an overlay.

Effort: errors and intents about a week; describe about a week after Part 2; ask-to-do two to three weeks.

## Privacy

- Elements and captions stay on the phone and are never written to disk or sent to the backend.
- Password values never leave the Mac (unchanged from #39).
- PRIVACY.md gains a paragraph on captions and on-device models; run `scripts/privacy-page.py` after.

## Order

1. Part 1, the basics.
2. Plain-language errors and the new intents (Part 4, small pieces).
3. Part 2, VoiceOver for the Mac, with a beta group of VoiceOver users.
4. "What's on my Mac?" and translation, on top of Part 2.
5. Captions.
6. Ask-to-do, last, once the rest is solid.

## Risks

- **Element churn.** Busy apps change their trees often; debouncing and diffing keep VoiceOver focus from jumping.
- **Coordinates.** Elements must line up with the picture through zoom, pan, display switches and scaling; the
  `ScreenZoom` tests extend to cover it.
- **Store review.** Describing Accessibility use in the Mac App Store build needs a clear review note, or the feature
  stays direct-download only.
- **Model quality.** On-device summaries can be wrong. They say what they're based on and never act on their own.

## Open decisions (owner)

1. Bring Part 2 to the Mac App Store build later, or keep it direct-download only?
2. Is VoiceOver for the Mac free (accessibility) or Premium? Recommendation: free.
3. Ship ask-to-do at all, or stop at describe?
4. Captions: Premium or free? Recommendation: free.
