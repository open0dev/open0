# Security

Open0 gives a remote device control of your Mac, so security is a core feature.

## Reporting a vulnerability

Please report privately through a GitHub Security Advisory on this repository
(Security tab › Report a vulnerability). Do not open public issues for
vulnerabilities, and leave real hostnames, addresses, keys and QR codes out of the report.
If you can't use GitHub, email support@open0.dev. Email is not encrypted, so ask for a
private channel first and leave exploit details out of that first message.
You'll get a reply within 7 days. Once a fix is ready, it ships in a new release and the advisory is
published with credit to you, unless you prefer otherwise.

Only the latest release is supported: fixes go into a new version, not into older ones.

## Verifying a download

Every Mac release is signed with a Developer ID and notarized by Apple, and lists its
checksums in `SHA256SUMS`. To check a download, put it next to that file and run
`shasum -a 256 -c SHA256SUMS --ignore-missing`. `SHA256SUMS.sig` signs that file: check it with
`ssh-keygen -Y verify -f docs/keys/allowed_signers -I open0-release -n file -s SHA256SUMS.sig < SHA256SUMS`
(using this repository's `docs/keys/allowed_signers`). Then run `spctl -a -vv /Applications/Open0.app`,
which should say `Notarized Developer ID`. The install script on open0.dev checks the
disk image's checksum before installing.

## Keeping this repository clean

A commit hook and CI run `scripts/check-leaks.sh`, which looks for keys, pairing links,
tailnet names, private and tailnet addresses, emails and home paths. It is a safety
net, not a guarantee. If something leaks, rotate it first: removing a commit does not
recall copies. For Open0 itself, remove the affected devices and, if `host.json`
leaked, quit Open0, delete that file, and pair again.

## Access model

**Tailscale.** The tailnet ACL is the gate. Open0 binds only to the Mac's
tailnet IP and drops any peer outside Tailscale's address ranges, and any program on
the Mac itself, which no ACL covers. The direct download identifies every connection with
`tailscale whois` and refuses peers Tailscale doesn't know. The App Store version is sandboxed and
can't ask, so it shows the name a device gives itself, marked unverified. The user and device appear in the menu,
in a notification, and in the log. *Also require my own Tailscale user* adds a
user check on top of the ACL for shared tailnets. Settings › Access › Tailscale › Advanced
can add a rule to the policy with a key you paste. It goes only to api.tailscale.com, redirects are refused, and
it is never stored. Open0 only adds entries, shows them first, and saves only if the policy is still the one it
read. It won't change a policy that has no rules, is managed elsewhere, or belongs to another tailnet. Tailscale devices need no
secret, so there is nothing to steal from the phone. Each Mac has a signing key in its Keychain; a device pins it when it
adds the Mac and then refuses to go on, before sending any input or password, when whatever answers at that address can't
sign a fresh challenge with it.

**Tailcat.**

| Layer | What it does |
| --- | --- |
| Pairing | The QR code or link holds a 192-bit one-time token, valid 5 minutes, single use. It points at a throwaway Tailcat server that only speaks pairing and is shut down afterwards. The Mac's long-lived address is sent only over that channel, after the person at the Mac compares a 4-digit code with the device and allows it. |
| Device allowlist | Each iPhone/iPad has its own WireGuard key in its Keychain (this-device-only). Pairing adds it to the Mac's Tailcat allowlist. Unpaired keys can't even open a tunnel, also when no device is paired. |
| Session | HMAC-SHA256 challenge–response with a 256-bit per-device secret, verified in constant time. |
| Expiry | A device stays trusted while it's used. After *N* days without a session (default 30) it's revoked automatically. |
| Revocation | Deletes the secret, then restarts the Tailcat listener without that key (same identity and region, so other devices are unaffected). Takes effect immediately. |

**iCloud sync (off by default).** One iCloud Keychain item per Mac, end-to-end encrypted by Apple, readable only by
Open0 apps from the same developer. It holds an ID, names, the Tailscale address and port, and whether pairing is offered.
It never holds a device key, pairing secret or Tailcat address, so each device still needs its own access and removing one
works as before. An address you added on a device never changes through sync. Someone who can add a device to your
iCloud Keychain can read and change the list, but a changed address must still be on your tailnet.

**Logging in with a saved password (optional, per Mac).** The password is a this-device-only Keychain item that needs
biometrics each time and becomes unreadable when enrolled faces or fingers change. Saving it creates a random 256-bit key that the
device and the Mac share. The password is sealed (AES-256-GCM, key from HKDF-SHA256 with a nonce the Mac picks per session, bound to the
Mac's ID, fixed length), so something else answering at the Mac's address can't read it. Exception: the key itself travels at the first connection
after saving, protected like the rest of that session. The Mac types the password only while its lock screen is showing, checked before every key, at most
once per session, and never stores or logs it. After a failure the device doesn't try again by itself. Removing a paired device, or
Remove All in the Mac's Settings › Access, makes saved passwords useless. It can't log in before Open0 runs (after a restart, or FileVault).
A person who controls the Mac's own account, or passes biometrics on the device, can of course get in. macOS could in theory end its
lock screen between the check and one key.

**Clipboard, files, sound and displays.** Screen sessions only, nothing while the Mac is locked, and each has a switch in the
Mac's Settings › Access. The Mac's clipboard is read only when the person asks, never in the background, and
not if it is marked concealed or transient, as password managers do. The client refuses clipboard contents and files it didn't ask for.
File names are reduced to a visible name inside Downloads, existing files are never replaced, received files are quarantined on the Mac, and sizes and unacknowledged data are
limited. A display resized for a session gets its size back when the session ends or Open0 quits. A person who controls the screen could already
do all this by hand; the switches limit the shortcuts, not that person.

**Siri, Spotlight, widgets and links.** They know only an ID, a name, whether there is a terminal, and the time of last use. They only ask the app to open a Mac:
the app lock and Premium are checked as when tapping the Mac. `porthole://open` links need a random key known only to this installation.
The Lock Screen shows no Mac name while the app lock is on. Settings turns these off.

**Get Help (iPhone and iPad, iOS 27).** Someone with the link can ask once, within 10 minutes, and sees nothing
until the codes match, Allow is tapped and the screen is chosen in Apple's picker. View-only, up to 60 minutes, and
nothing is paired. The helper sees everything on the screen, so it relies on sharing only with someone you trust.

**Always.** One controlling session at a time. A notification and a menu bar
indicator show while someone is connected, with a one-click Disconnect. Held keys
and buttons are released when a session ends.

## Post-quantum

A large enough quantum computer would break today's key exchange and signatures (X25519, Ed25519) but not
symmetric crypto. The urgent risk is someone recording sessions now to decrypt them later.

| Part | Today |
| --- | --- |
| Tailscale mode | WireGuard by Tailscale. Tailscale 1.106 and later add a hybrid ML-KEM-768 exchange, on by default, between devices that both have it; otherwise it is classical. Use 1.106 or later on the Mac and the device. |
| Tailcat mode | WireGuard plus a random 256-bit pre-shared key that travels in the Mac's address. While that address stays secret, recorded sessions stay safe. The Mac checks at start that its key has one. |
| Pairing | The link or QR code holds the throwaway pairing server's address, so it carries that server's pre-shared key. Someone who records the pairing and also gets the link could, with a quantum computer, learn the Mac's address and the device secret, and then read the sessions they recorded. Scan the code in person, or send the link only in an end-to-end encrypted chat such as Messages. |
| Session sign-in, saved passwords | HMAC-SHA256, HKDF-SHA256 and AES-256-GCM with 256-bit keys: already fine. |
| Mac identity (pinned key) | Ed25519. Forging it needs a quantum computer at the time of the attack, not later. It moves to Ed25519 with ML-DSA-65 once the apps need iOS and macOS 26. |
| Backend and push | HTTPS through URLSession, which uses hybrid post-quantum TLS on iOS and macOS 26 when the server offers it. |

Tailcat also has an experimental hybrid ML-KEM handshake whose protection doesn't depend on the address staying
secret. TailcatKit's Swift API doesn't expose it yet; Open0 will use it once it does.

## Backend (official apps only)

The backend takes no part in connecting or granting access, so compromising it cannot open a session.
Feature flags can only switch off push or usage counts. A Mac contacts only the host built
into it, never one supplied by a phone. A phone creates a separate send token per Mac; whoever holds it can
only trigger four fixed messages, with limits, until the phone removes it. Anyone allowed to connect to a Mac
can ask it for these generic notices; turn them off in the Mac's settings.
APNs and database keys exist only as environment variables on the server.

## Known gaps

- The Mac keeps its secrets (Tailcat private key, device secrets, push send tokens, unlock keys) in the login
  keychain. Where that can't be used, such as a locked keychain over SSH, they stay in its 0600 state file.
- There is no encryption inside the stream beyond WireGuard's, for screens and calls alike. The Mac's pinned key proves who answered, but over
  Tailscale a peer that is itself allowed to reach the Mac could relay the connection and read it. Over Tailcat both ends
  are pinned by WireGuard keys, so that doesn't apply.
- The pairing code is 4 digits and derived from the link's token and the device's key. It stops a photographed
  code from being used unnoticed, not someone who also chooses what your device shows.
- Over Tailcat, post-quantum protection depends on the pairing link staying private (see Post-quantum).
- Tailcat's API can add allowlist keys but not remove them, so revocation restarts
  the listener and briefly drops other Tailcat sessions. An upstream `disallow`
  call would remove that step.

## Terminal

A terminal can do anything the Mac's user can, so it is off until allowed on the Mac: a switch per
paired device, and one for tailnet devices. Over the tailnet, whoever your ACL lets in can use it once
that switch is on; limit it with the ACL or "Also require my own Tailscale user".

- Screen and terminal are never open in the same session, and one session runs at a time.
- The shell inherits none of Open0's files, sockets or environment.
- It survives a dropped connection so the same device can return. It ends on removal, when its switch
  is turned off, when Open0 quits, or after a day unattended. A tailnet device Open0 can't
  identify gets a shell that ends with the connection.
- macOS privacy prompts for things the shell touches name Open0, and permissions given to Open0
  apply to it.
- The other end can't read or write the phone's clipboard or open links by itself.
- The App Store version is sandboxed and can't host a terminal.

## AI apps (Mac)

Settings › AI lets AI apps on the same Mac, such as Claude Code, see the screen and, if allowed, use the mouse and
keyboard through `open0-host mcp` (plan: `docs/AI-CONNECTOR.md`). It is off by default, and the App Store version
doesn't have it.

- **No network listener.** AI apps reach Open0 through a Unix socket in Open0's folder, created 0600 only while
  Settings › AI is on. Connections from another user are refused.
- **A local door is still a door.** Elsewhere Open0 refuses programs on the Mac itself; this socket is the exception.
  Any program running as you could connect, and Open0 holds Screen Recording and Accessibility, so it must not become a
  way around macOS's own prompts. Every app needs the person's *Allow* on the Mac, scope by scope (seeing,
  control, clipboard), each behind its own switch in Settings. The prompt names the app found by walking up the
  connecting process's parents. "Always Allow" is remembered by the app's code-signing team and identifier, or its path
  if it has none, never by the name a client gives itself, which is shown only as "it says it is …". With the app lock
  on, "Always Allow" and control ask for it.
- **Visible and stoppable.** A bar that can't be hidden shows the connected app, with Stop; ⌃⌥⌘. stops it too. Stop
  releases every key and button and makes the app ask again. Real mouse use pauses AI input, and the AI has to take a
  new screenshot before acting again. A connected device always comes first, and only one AI app acts at a time.
- **Out of reach, in code:** the lock screen (no screenshots, no input, and never the saved-password unlock), password
  fields (secure input), Open0's own windows, system approval dialogs, and apps on the blocked list (password managers
  to start with), which are also left out of screenshots. A control grant lapses after 30 minutes without use.
- **Limits:** 10 actions and 2 screenshots a second, 1000 characters per `type`.
- **Log:** connections, answers, refusals and every action go to the connection log, without typed text or clipboard
  contents. Screenshots are logged at most once a minute.
- **What it can't stop:** with control on, an AI app that is fooled by something on screen (prompt injection) can do in
  other apps whatever you could do with the mouse and keyboard. Keep control off unless you need it, and watch the bar.

## App lock

Optional, off by default. iPhone and iPad: opening the app asks for Face ID, Touch ID or the passcode.
Mac: controlling another Mac, adding a device, Settings and granting access ask for Touch ID, Apple
Watch or the password. You choose how soon it asks again; a Mac screen lock or sleep always asks again.
Changing the lock asks too. It protects the app on an unlocked device. It isn't encryption, and on a
Mac someone with your password, or control of your account, can get past it.

## Calls

Video and voice calls (docs/VIDEO-CALL.md) travel inside an authenticated session, after `authOK` and the pinned-key
check, so they get exactly its protection and its gaps above. In Get Help, only after the codes match and Allow.

- Each side asks for the camera and microphone the first time it starts or answers a call. The system's camera and
  microphone indicators always show; the Mac also shows its call window and a row in the in-use bar.
- Calls are never recorded: frames go from the encoder to the connection and from the decoder to the screen. The picture
  on the iPhone and iPad is a protected layer that screen recording doesn't see, and the Mac's call window is left out of
  Open0's own screen capture.
- Answering automatically is off by default and per device. The Mac answers by itself only for a device it can identify
  (a paired device, or a tailnet device whose Tailscale login whois confirms on this connection; an install ID alone is
  only what the device says, so where whois can't run, as in the App Store build, such a device rings) that has Premium, only while its screen is unlocked and someone used its keyboard or mouse in the last 2 minutes (input
  the remote sends doesn't count), and only if the camera and microphone were already allowed. Its camera starts off
  unless that device's "camera on" choice is set. Never in Get Help. Removing a device drops its setting.
- The Mac's audit log records who called, which kind, whether it was answered (and whether automatically), who ended it
  and how long it lasted. Never pictures or sound.

## Updates and restarting (Mac)

The direct download installs an update only if it is signed by the same developer as the running copy, notarized
by Apple, the same app, and newer. A copy built from source never replaces itself. Automatic updates are off until
turned on, and wait until nobody is connected. A small helper opens Open0 again after a crash; it does
nothing else and leaves when Open0 quits.
