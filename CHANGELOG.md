# Changelog

## Windows and Linux (next version)

- Windows and Linux: while the iPhone or iPad draws the pointer on a slow connection, the computer leaves its own out of
  the picture, so no second pointer trails behind. Needs 0.6.13 on the iPhone or iPad. Linux with Wayland needs a
  desktop that can send the pointer apart from the picture, as GNOME does.

## 0.6.13

- iPhone and iPad: on a slow connection the pointer now follows your finger at once. The app draws it where it is
  going and the picture catches up. When the network falls behind, waiting pointer moves are skipped instead of
  replayed, so the pointer goes straight to where your finger is. This works with any version on the computer.
- Mac: while the iPhone or iPad draws the pointer, the Mac leaves its own out of the picture, so no second pointer
  trails behind. Needs this version on both.
- iPhone and iPad: move the on-screen trackpad by the strip on top and resize it with the arrows at either end. It
  keeps its place, one for upright and one for sideways. Double-tap the strip, or More > Reset Trackpad, to put it back.

## Linux (early, build from source)

The first parts of Open0 for Linux (docs/LINUX.md, milestones 0 to 2). No app update is needed.

- Linux: Open0 runs as a background service (`open0d`), and the `open0` command talks to it: `open0 pair` adds a
  device, `open0 devices` lists them, `open0 remove` removes one, and `open0 status` shows what's running.
  `open0 install-service` sets it up with systemd, so it starts at boot.
- Linux: Get Help. `open0 help` gives someone helping you a shell as you, after a clear warning, until you press
  Ctrl-C. Their access and shell end with it.
- Linux: `open0 terminal DEVICE off` stops a device from opening a terminal and ends its shell; `open0 pair
  --no-terminal` adds a device with it off.
- Linux: devices unused for 30 days are removed, now also while the computer stays on (`open0 config auto-revoke`
  changes the days). Windows checks every hour too.
- Linux: a log line for each device added or removed, each session, and each help, in the systemd journal.
- Linux: administrators can turn off the terminal or Get Help, cap the days, or forbid running as root in
  `/etc/open0/policy.json`.
- `native/`: the Windows app's Rust code is now one workspace shared by Windows and Linux. The engine can offer a
  screen, terminals, or both. Windows 0.2.0 builds and installs as before.
- Linux: `open0 serve` gives the Open0 apps on iPhone, iPad and Mac a terminal on a Linux computer over Tailcat. It
  pairs a device with a QR code in the terminal, asks before allowing it, and runs as you (never root unless you
  pass `--allow-root`). Each device gets its own login shell, which keeps running when the phone drops and shows
  what you missed when it comes back. Removing a device ends its shell. Screen sharing comes later.
- Linux: saved devices and keys live in `~/.config/open0`, sealed with a key that only you can read.

## 0.6.5

Premium badges (iPhone and iPad):

- Every Premium option now shows a small Premium badge, wherever it is: the terminal button on each computer, the
  clipboard and Send buttons in a session, Move to Group, clipboard history, Siri, Spotlight and widgets, the Lock
  Screen, Apple Watch and iCloud sync. Without Premium the badge is gray with a lock, the option is grayed and
  tapping it explains what Premium adds. With Premium the badge is green with a check, so you can see what it gives you.
- Saved computers beyond the free one show the same badge by their name, and the Add button shows a lock once your
  free computer is added.
- VoiceOver reads "Premium" for locked options and "Premium, included" for ones you have. The badge follows the text
  size and gets an outline with Increase Contrast.
- Builds from source have everything and show no badges.

## 0.6.4

Accessibility basics (Part 1 of docs/ACCESSIBILITY.md):

- iPhone, iPad, Mac and Apple Watch: text and icons follow the system text size everywhere, including codes, icons
  and status lights. At the largest sizes the home screen shows one computer per row, so names and status wrap instead
  of being cut short.
- Differentiate Without Color: status shown only by a colored dot also gets a symbol (the Mac's menu and Settings, the
  status lights next to each computer, the Watch's list).
- Increase Contrast: thicker, brighter outlines on the session controls, trackpad, status lights and the Mac's pairing
  countdown.
- Reduce Motion: groups on the home screen, the list of requests, the Mac's status dot and countdown, and the comet
  trail no longer move; things change in place.
- Switch Control and Voice Control: the Mac's screen has named actions: Click, Right Click, Double Click, Scroll Up,
  Scroll Down, Keyboard, Trackpad and Close Session. With Voice Control, say "Tap Right Click".
- VoiceOver says when a session connects, reconnects, ends (and why), is waiting for the Mac to allow this device, or
  when the Mac may be asking for permission in a terminal.

## 0.6.3

- iPhone and iPad: the bar at the bottom of the home screen looks like a tab bar, and adding a computer is a "+" button (VoiceOver reads "Add a computer").
- iPhone and iPad: groups on the home screen. Touch and hold a computer, then Move to Group › New Group… to start one; move computers in and out the same way. Tap a group's name to fold it away; touch and hold it to rename or delete it (its computers stay). Groups are kept on this device and aren't synced.
- iPhone and iPad: one computer is free, with full screen sharing (picture, keyboard and pointer) and no time limit, as well as Get Help. Premium (7 days free, then yearly, or once for life) adds more computers, the terminal, copy and paste, sending files, groups, widgets, controls, the Live Activity, Apple Watch and turning on iCloud sync. Without Premium, the first computer you added is the free one; any others stay saved with a lock, and open the paywall. Builds from source still have everything.

## 0.6.2

- iPhone and iPad: the session controls stay readable over light windows on the Mac; before, the glass turned white and some buttons seemed to vanish.
- Mac App Store version: clicking a text box from the iPhone or iPad opens their keyboard. That version can't read other apps, so it goes by the pointer: the text pointer after a click opens the keyboard.

## 0.6.1

- iPhone, iPad and Mac: sessions over Tailcat no longer end after a few seconds with "The connection was lost." The status lights and answering for your Macs now share the session's connection to the Mac instead of opening their own.
- Security: SECURITY.md explains Open0's post-quantum protection. The Mac's pairing window and `open0-host` say to treat a pairing link like a password, and the Mac checks at start that its Tailcat key keeps its pre-shared key.
- Mac: AI apps see less and miss less. New tools: `elements` lists the front window's controls and text (password
  fields without their values), `press` and `set_value` act on them by id without moving the pointer, `read_text`
  reads text on screen on the Mac, and `wait_for` waits for text or a still screen. `click`, `type` and `scroll` take an
  element id; `screenshot` takes a `region` and `changed_since`. Same refusals and log as before; the log records
  counts, never what's on screen. Details: docs/AI-NEXT.md.
- Mac: before an AI app presses or clicks a button such as Send, Buy, Pay or Delete, Open0 asks you, on the Mac and on
  the devices with a bell. On by default; Settings › AI turns it off or edits the words, and so does
  `open0-host --ai-confirm-buttons on|off`. The log keeps the kind of control and the app, never its label.
- Mac: element actions are refused when something covers the element, when it's off screen, or when its id no longer
  names the same element in the same window.
- `bench/`: a benchmark of screenshot-only against elements-first, on ten tasks.
- iPhone, iPad and Apple Watch: a few hidden surprises, with hints in Settings › About (where a switch turns them off).
  They only change what your device shows; the Mac never sees them.

## 0.6.0

- Mac: Settings is a sidebar window, like System Settings: General, Connections, Devices, Permissions, Screen Sharing, AI Apps, Security & Privacy, Notifications, Other Macs, Updates and About. It opens on the page you used last.
- Mac: Connections decides how devices reach this Mac (Tailscale, Tailcat or both); the Tailcat switch in the menu is gone. Devices lists every device with its terminal switch, Add a Device…, auto-remove and Remove All….
- Mac: Screen Sharing quality presets: Smooth, Balanced, Sharp or Custom.
- Mac: General can set the name devices see for this Mac.
- Mac: a new menu panel: status at the top, the live session first, Add Device, Control a Mac and Help Someone, and your three most recent devices.
- Mac: Add a Device shows a countdown for the code and Share Link…; the Allow prompt and the AI prompt are smaller and centred; Liquid Glass on macOS 26 and later.
- iPhone and iPad: Settings regrouped into Appearance, Sessions, Security & Privacy, Notifications, Siri and widgets, iCloud, Help & Tips and About. New: Start with Trackpad or Touch, a lower quality on cellular data, and the list of saved Mac passwords.
- iPhone and iPad: the list is now called Macs, with a Tailscale chip, one status line per Mac, and ⋯ for Mac Info: rename, Connect using, saved password and Forget. Add a Mac is one sheet: Macs found on your tailnet first, then the camera, then typing a name.
- iPhone and iPad: in a session, one bar at the bottom holds quality, pointer, keyboard, trackpad, clipboard and the click buttons; Mission Control, App Windows, Practice Gestures and Keep Controls Open are under ≡. Close is always one tap.
- iPhone, iPad and Mac: a Mac that allows only one session (the coming Windows helper's Get Help) is forgotten when that session ends.
- The demo Mac answers faster.
- Every Mac now asks Allow or Don't Allow the first time a new device connects, over Tailscale too (the tailnet ACL still decides who can reach it). Settings › Devices lists the allowed tailnet devices, with a switch to let your own devices in without asking.
- Removing a device on a Mac now reaches the device: it forgets that Mac, and with iCloud sync on, your other devices forget it too unless the Mac allows them on their own.
- Each Mac in your list has a light: grey when it can't be reached, red when it answers but this device can't use it (not allowed yet, or Open0 there lacks Screen Recording or Accessibility), green when it's ready.
- Connection history on both sides: when, how long, Tailscale or Tailcat, screen or terminal, and how smooth it was. On iPhone and iPad in Mac Info, on a Mac under History… for each Mac and in Settings › Devices.
- Apple Watch: Open0 for Apple Watch comes with the iPhone app. It shows your Macs with their lights and the sessions open from this iPhone, ends them, and has a kill switch that ends every session and can pause access for an hour. It talks only to the iPhone, never to a Mac, and holds no keys.
- Answer your Macs from your iPhone and Apple Watch. On the Mac, Settings › Devices has a bell next to each device (Touch ID to turn it on). A new device asking to use the Mac, an AI app asking for access and an AI's yes/no question then also show on that device while Open0 is open on it. The first answer wins and the Mac's panel closes. Allow asks for Face ID on the iPhone and needs the Watch on your wrist; a device's Allow for an AI app is for this time only. Tailcat pairing codes are still compared on the Mac.
- AI apps can ask you a yes/no question with the new `ask_person` tool. The log records that a question was asked and how it ended, never its words.
- iPhone and iPad: themes. Settings › Appearance has five styles that set the backgrounds, cards, lights and session controls together (Standard, High Contrast, Midnight for OLED, Paper and Dusk), ten accent colors plus one you pick, a Compact layout next to Cards and List, matching app icons, and a live preview. The Watch follows the accent. Free for everyone.
- iPhone, iPad and Mac: each light has a shape as well as a color (a dot when ready, a diamond when it answers but can't be used, a ring when off), so they stay apart without color.
- Command line: `open0-host --ask-on NAME` and `--dont-ask-on NAME` choose which devices answer this Mac's questions.

## 0.5.0

- Mac: AI apps on the same Mac, such as Claude Code, can see the screen and, if you allow it, use the mouse, keyboard and
  clipboard through Open0 (`open0-host mcp`, the Model Context Protocol). Off by default, in Settings › AI. You approve each
  app on the Mac; a bar shows while one is connected; Stop or ⌃⌥⌘. ends it; moving the mouse pauses it; password
  fields, the lock screen, password managers and Open0 itself are off-limits; everything is in the connection log.
  GitHub version only. Details: docs/AI-CONNECTOR.md.
- Command line: `open0-host mcp`, and `--ai`, `--ai-control` and `--ai-clipboard`.
- Mac (download from GitHub): Settings › About › Updates has "Get beta updates". With it on, the Mac also updates to release candidates (tags like v0.5.0-rc1); a release candidate comes before its final release.

## 0.4.2

- iPhone, iPad and Mac: Mission Control and App Windows buttons in a screen session, and an option to pin the session controls so they stay open.
- Mac: Control with the arrow keys, Home, End and the function keys now trigger the Mac's own shortcuts (Mission Control, switching Spaces) when sent from another device.
- The source moved to https://github.com/open0dev/open0. Old links redirect there. Macs on 0.4.0 or 0.4.1 don't find this update by themselves: download it once from https://open0.dev.

## 0.4.1

- Mac: over Tailscale, the Mac refused other devices with "Tailscale on the Mac couldn't identify this device." when Open0 was started from the Finder, at login or after an update. It now asks Tailscale correctly, so devices connect again, and "Only my Tailscale user" and finding your other Macs work.

## 0.4.0

- Porthole is now Open0. The website is https://open0.dev and the source is https://github.com/h4ux/open0.
- Mac: copies of 0.3.x don't find this update by themselves, because the repository moved. Download it once; later versions update as before.
- iPhone, iPad and Mac: the apps are called Open0, with a new icon and menu bar symbol. Pairings, saved Macs and settings carry over.
- Mac: the app is now Open0.app. The install script replaces Porthole.app; if you drag Open0 from the DMG instead, quit and delete Porthole.app.
- Help: email support@open0.dev, linked from Settings › About on every device and from https://open0.dev/support.
- Command line: `porthole-host` is now `open0-host`.
- iPhone, iPad and Mac: copy and paste between your device and the Mac, and send files both ways. Nothing moves until you ask.
- iPhone, iPad and Mac: hear the Mac's sound, switch displays, and fit the Mac's display to your screen while connected.
- Mac: Settings › Access has a switch for each: clipboard and files, sound, and resizing a display.
- iPhone and iPad: a demo Mac to try without a Mac or a connection.
- iPhone and iPad: open a Mac from Siri, Shortcuts, Spotlight, a widget or Control Center, and see open sessions on the Lock Screen. Settings turns this off.
- iPhone and iPad: Liquid Glass controls, tips, keyboard shortcuts in the list of Macs, and Apple Pencil: double-tap or squeeze to right-click. A Pencil or mouse now points and drags directly in trackpad mode too.
- iPhone, iPad and Mac: each Mac, iPhone and iPad shows its own icon (MacBook, Mac mini, Mac Studio, iMac and so on), model and system version, once connected with this version on both ends.
- Mac: when the synced list includes the Mac you are on, it is marked This Mac and can't be opened.
- Better VoiceOver, larger text and Reduce Motion support.
- iPhone, iPad and Mac: an optional clipboard history in the menu and while connected. Picking an item copies it here and on the Mac.
- Mac: a log of pairings, sessions and refused connections, in Settings › Access › Activity.
- Mac: its keys move from its state file into the login keychain.
- iPhone, iPad and Mac: each Mac proves it is the one you added, so something else answering at its address is refused. If you reset Porthole on a Mac, remove it from your devices and add it again.
- The picture adapts its bitrate to the connection by itself, up to the quality you chose.
- Terminal: icons from shell prompts such as oh-my-zsh, starship and powerlevel10k (on the Mac, in regular-weight text).
- German, Spanish, French, Italian, Japanese and Brazilian Portuguese.
- The sharing features need this version on both ends. Older versions still work together as before.

## 0.3.6

- iPhone, iPad and Mac: save a Mac's password behind Face ID or Touch ID, and Porthole logs in when the Mac is locked. Off until you save one; needs this version on the Mac too.
- iPhone, iPad and Mac: sync your list of Macs through iCloud Keychain, end-to-end encrypted. Off by default, and pairings are never shared. Needs an official build.

## 0.3.5

- Mac: Settings › Access › Tailscale › Advanced can add Porthole's rule to your tailnet policy with a key you paste, after showing the exact change.
- Mac: Settings › Access asks macOS to list Porthole under Full Disk Access, shows when it is on, and can show the app in Finder to drag in.

## 0.3.4

- iPhone, iPad and Mac: an on-screen trackpad with click and right-click buttons you can hold to drag.
- iPhone Duo: the half-folded layout is now called Nano mode.

## 0.3.3

- Mac: connecting turns the display on and keeps it on, so a locked Mac shows its lock screen instead of black. Capture restarts by itself if the display goes away.
- Mac: typing a password on the lock screen from the iPhone keyboard sends real keys.
- Mac: Settings › General can keep the Mac awake when plugged in, or always.
- iPhone and iPad: Settings › About shows the version, and whether it came from the App Store or TestFlight.
- Adding a Mac finds your other Macs on the tailnet that run Porthole.

## 0.3.2

- iPhone and iPad: the keyboard opens when you click something to type in on the Mac (Settings turns this off; needs the new Mac version from GitHub).
- iPhone: held upright, the Mac's screen moves above the keyboard.
- iPhone Duo: half folded, it works like a small laptop, with the Mac's screen above and a keyboard and trackpad below.

## 0.3.1 (iPhone and iPad)

- iPhone and iPad: pinch or tap Zoom to enlarge the Mac's screen. The view follows the pointer, and three fingers move it.

## 0.3.0

- iPhone and iPad: Get Help is free, and the rest is Premium in the App Store app. Builds from source have everything.
- Terminal: a ⌃C button, with more control keys when held, and a note when the Mac may be waiting for a permission answer.
- Mac: Settings › Access explains Full Disk Access, which avoids folder questions in terminals.
- Rename a Mac in your list, show Macs as cards or a list, and choose a color and light or dark look.

## 0.2.2 and earlier

- First build that compiles: Mac menu bar app, `porthole-host`, iPhone and iPad app.
- Pointer mode follows the available space, including folding an iPhone Duo, until you choose one.
- A drag in progress is released when the pointer mode changes.
- A refused Tailscale peer is no longer told the owner's login name.
- Leak checks in a commit hook and CI; signing team moved to a gitignored file.
- App icon, privacy manifest and fastlane lanes for TestFlight. Builds no longer embed the builder's home path.
- New logo, app icons, menu bar mark and green accent.
- Local notifications: connection events on the Mac, and a reminder on the phone before an unused pairing is removed.
- Optional backend for the official apps: push, feature flags and an anonymous usage count. Off in builds from source.
- Tailcat switch in the Mac menu, and a connection choice for each Mac on the phone.
- Clicks hold briefly so apps notice them, finger taps no longer compete with mouse right-click, on-screen click buttons, and a gesture tutorial on first connection.
- Terminal sessions: choose Screen or Terminal for each connection. Off until allowed on the Mac.
- The Mac app can control other Macs.
- A bar on the Mac shows who is connected, how, and a Disconnect button.
- Sandboxed Mac App Store target (no terminal hosting).
- A peer that stops answering is disconnected on both sides.
- App lock with Face ID, Touch ID or passcode on iPhone, iPad and Mac, with a choice of how soon to ask again.
- Picture quality can be changed during a session, with a suggestion when the connection gets slow or fast.
- A Mac reports whether it can open terminals, so Terminal is hidden for Macs with the App Store version.
- Get Help: an iPhone or iPad (iOS 27) can show its screen, view-only, to someone using Porthole on a Mac. Tried on one iPhone; rotation and folding still need testing.
- Security: pairing now needs Allow on the Mac, after comparing a 4-digit code. A removed device can no longer reach
  the Mac when it was the last one. Programs on the Mac itself can't connect to Porthole. Malformed traffic can't crash
  either side, a silent peer can't hold a connection open, and a link can't change a saved Mac's address or lead
  off the tailnet. Disconnect stops input at once.
- Mac: About shows the version and where it came from, checks for updates, and can update itself (direct download).
- Mac: Porthole opens again after a crash and tells you.
