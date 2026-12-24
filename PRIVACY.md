# Privacy policy

Open0 has no accounts, ads or tracking across apps, and its developers do not
receive your screen, input, keys, Mac names or the addresses of your Macs.

- **Screen and input** travel between your device and your Mac, encrypted in transit, only while you're connected.
  The screen is never recorded or saved, and isn't shared with anyone else.
  After a click, the Mac tells the device whether it landed in something to type in: yes or no, nothing else.
- **Clipboard, files and sound** go encrypted between your device and your Mac, only when you ask.
- **Kind of device:** your devices and Macs tell each other their model and system version, such as "MacBook Air, macOS 27.2", to show
  the right icon. No serial number or other ID, and nothing goes to Open0's developers.
- **Siri, Spotlight and widgets:** the names and kinds of your Macs and when you used them are given to iOS on this device so it can show them. Settings turns this off.
- **Tailscale rules (Mac, only if you use it):** Settings › Access › Tailscale › Advanced sends the key you paste to
  api.tailscale.com, reads your tailnet's policy and device list, and saves a rule if you confirm. The key, policy and
  list stay in memory, are never stored, and never go to Open0's developers.
- **Finding Macs:** when you add a Mac over Tailscale, a Mac you already added can name your other Macs on the tailnet.
  It answers only devices signed in to Tailscale as you, and nothing goes to Open0's developers.
- **Get Help** shows your screen to one person you allow, encrypted in transit, until you stop or 60 minutes pass. It is not recorded by Open0. A local log of connection quality, without names or pictures, stays on the device unless you share it.
- **On your device:** your list of Macs and your pairing keys are kept in the Keychain.
- **iCloud sync (off by default):** shares the names and Tailscale addresses of your Macs between your devices through
  iCloud Keychain, which Apple encrypts end to end. Pairings, keys and screens are never shared, and nothing goes to
  Open0's developers. Settings can remove the list from iCloud.
- **Saved Mac passwords (only if you save one)** stay in this device's Keychain behind Face ID, Touch ID or Optic ID, and are never
  synced. When you log in, the password goes encrypted to that Mac only, which types it on its lock screen and doesn't keep it.
- **On your Mac:** settings, keys and paired devices are kept in a file only your user can read.
- **AI apps (Mac, off by default):** when you allow an AI app such as Claude Code in Settings › AI, Open0 gives it
  screenshots, and clipboard text if you allowed that, over a local connection on the Mac. That app sends what it
  gets to its AI service under that provider's terms; Open0 itself sends nothing and its developers receive nothing.
- **Calls** go encrypted between your device and the computer (or the person helping you), only after you, or a setting
  you turned on, answer. Open0 never records them and its developers receive nothing.
- **Camera** scans pairing codes and, during a call you start or answer, sends your picture to the other side. **Microphone**
  is used only during calls. Images and sound are not saved.
- **Local network** access is used to connect directly to your Macs.

## What the official apps send to the Open0 backend

Apps you build from source send nothing.

- **Usage count**, once a day: a random install ID, app version, system version and device type
  (phone, tablet or Mac). The ID is stored as a keyed hash. Turn it off under Privacy on the phone or
  Settings on the Mac and what was sent is deleted. Daily records are kept 90 days, and
  install records 13 months after last use.
- **Push**, only if you turn it on: your device's Apple push token and a random token per Mac.
  Your Mac sends one of five fixed messages through it. They never name a Mac or device. The fifth, "Open0 on one of your
  Macs needs you", goes only to devices you chose to answer that Mac's questions; the question itself reaches the app over
  Open0's own encrypted connection when you open it, never through the push.
  Turning it off deletes both. They are also deleted 180 days after your device last checked in.
- **Feature flags:** the app version and platform, to switch off a broken feature. Not stored.

As with any web service, your IP address reaches the server. Open0 stores it only as a keyed hash
that changes daily, to limit abuse. Expired ones are deleted daily. The hosting provider may keep its own short-lived logs.

## Purchases

Premium is bought from Apple. The app asks Apple, on your device, whether you have it. Nothing about a purchase is
sent to Open0's developers by the app; Apple gives them sales reports without your name.

## Checking for updates (Mac and Windows)

When you press Check for Updates, or once a day if you turn on automatic updates (off by default), the
direct download asks GitHub for the list of releases, and the App Store version asks Apple. Nothing about you or
your Macs is in the request.

Open0 for Windows asks GitHub for the list of releases once a day while automatic updates are on (the default;
turn them off in its settings). The request carries only Open0's version, and new versions are downloaded from GitHub.

## Others

- **Vercel** hosts the backend and **Neon** stores its data.
- **Apple** delivers push notifications, and may give developers crash and TestFlight data if you choose to share it.
- **Tailscale** and the relays used by Tailcat help connect your devices. They may process
  connection details such as IP addresses under their operators' own policies.

Forget a Mac in the app or remove a device on the Mac to delete its pairing there.
Questions: email support@open0.dev, or open an issue on GitHub without personal details.
