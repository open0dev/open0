# Open0 for Linux: plan

A Linux host that today's Open0 iPhone, iPad and Mac apps connect to. Unlike the Windows helper
([WINDOWS.md](WINDOWS.md), PR #21), the **terminal comes first**: most Linux machines people want to
reach from a phone are servers with no screen. Screen sharing and input come later. It speaks wire
protocol v1 ([PROTOCOL.md](PROTOCOL.md)) and, to a client, looks like a Mac host that offers a
terminal and no screen yet.

Status (Dec 8, 2026): plan agreed (decisions at the end). Milestones 0 and 1 are on main: the shared
`native/` workspace (PR #26) and a terminal over Tailcat with `open0 serve` (PR #28). Milestone 2
adds the service `open0d`, the `open0` CLI over a control socket, systemd units, Get Help, the
terminal switch, the audit log and the policy file. Tailscale mode (milestone 3) is next.
Dec 9: screen sharing plan agreed ("Screen and input"), and the first part is in: **X11 screen
sharing** inside `open0d` (MIT-SHM capture, XFixes pointer, XTest input and typing, Cisco's OpenH264),
tested under Xvfb in CI, and a first **Wayland** helper (`open0-wayland`: portal + PipeWire), not yet
run on a real desktop. A test tarball (`open0-linux-…-test`) is built
by the Linux workflow.

## What works today (milestones 0 to 2)

```
$ cd native && ./scripts/build-lib.sh && cargo build --release -p open0-linux
$ cp target/release/{open0,open0d,libtailcat.so} ~/.local/bin/
$ open0 install-service        # systemd user service; prints the `loginctl enable-linger` hint
$ open0 pair                   # QR code and link; allow the device with the code it shows
```

| Command | What it does |
| --- | --- |
| `open0 pair [--no-terminal]` | Adds a trusted device. Asks *"Allow? It will be able to open a shell as you (user …) whenever Open0 runs."* with the device's code; `--no-terminal` adds it with its terminal off |
| `open0 help` | Get Help: a one-time link; the helper gets a shell as you until Ctrl-C (or `open0 end-help`, or 2 minutes after their session drops). A separate, stronger warning; prints when they open a shell |
| `open0 devices [--ids]` · `open0 remove DEVICE` | List devices (kind, last used, terminal on/off, connected); remove one by name or ID, which ends its shell |
| `open0 terminal DEVICE on\|off` | The per-device terminal switch. Off ends its shell and refuses new ones ("Terminal is off for this device") |
| `open0 status` · `open0 config [auto-revoke DAYS] [name NAME]` | What's running and the policy; auto-revoke days (default 30, 0 = never) and the name devices see |
| `open0 install-service [--system] [--print]` · `open0 uninstall-service` | The systemd units from `native/linux/pkg`: `open0.service` (user) or `open0@.service` (system, `systemctl enable --now open0@USER`) |
| `open0 serve [--pair]` | The service in the foreground, pairing on this terminal the first time (containers, testing; also runs on macOS) |
| `open0d` | The service. Refuses root without `--allow-root` |

- **Control socket:** `$XDG_RUNTIME_DIR/open0/control.sock`, else `/tmp/open0-<uid>/control.sock` (a
  service started at boot may have no `XDG_RUNTIME_DIR`, so the CLI tries both). 0600 in a 0700 folder
  that must belong to the user, and each peer's uid is checked (`SO_PEERCRED`). One JSON object per
  line (`native/linux/src/control.rs`). `pair` and `help` keep the connection open: closing it cancels
  the link, or ends the help.
- **Audit log:** one line per device added or removed, answer (with the code), session opened or
  closed, help started or ended, terminal switch, config and policy change. On stdout, so under
  systemd it's the journal: `journalctl --user -u open0`.
- **Auto-revoke:** devices unused for the set days are removed at start and then every hour
  (the hourly check is in the shared engine, so Windows has it too).
- **Policy file** `/etc/open0/policy.json`, read at start and within seconds of a change:
  `{"terminal": false, "getHelp": false, "autoRevokeDays": 7, "allowRoot": false}`. It only takes
  away: `terminal: false` ends every shell and refuses new ones, `getHelp: false` refuses and ends
  help, `autoRevokeDays` caps the setting, `allowRoot: false` makes `--allow-root` refuse. A file that
  can't be read or parsed (unknown keys included) turns the terminal and Get Help off and says why in
  the log. It binds the service, not a determined user, who could run their own build.
- Paired devices open **Terminal** from today's iPhone, iPad and Mac apps, unchanged. A Screen session
  is refused with "This computer doesn't share its screen yet. Use Terminal."
- `open0 info` prints what the computer tells a device (name, `linux` kind, distribution, kernel).
- State: `~/.config/open0/host.json` (0600, in a 0700 folder), its secrets sealed with
  ChaCha20-Poly1305 by a key in `~/.config/open0/host.key` (0600).

Not yet: Tailscale mode, packages and install.sh, the desktop window. The "What the user sees"
section describes where this is going.

How it differs from the plan below:

- The engine's `Desktop` (screen and input) is an `Option`: a host offers a screen, terminals, or both.
  Terminals are a `Terminals` trait in `open0-host`; `open0-pty`'s `Shells` implements it, so the
  engine itself has no Unix code and Windows can plug in ConPTY later.
- The policy and the per-device terminal switch live in the shared engine (`Policy`,
  `set_device_terminal`), so Windows can use them when it gets terminals.
- The vault is the sealed file only, on desktops too. The Secret Service and `systemd-creds` come later.
- Tailcat is loaded as `libtailcat.so` next to `open0d` (or `--tailcat-lib`, `TAILCAT_LIB`). The static
  single binary (decision 5) comes with packaging (milestone 4).
- `open0 help` takes the place of `--help` for usage, as planned; `open0` alone or `open0 --help`
  prints usage.
- CI: `.github/workflows/linux.yml` on ubuntu-24.04 runs fmt, clippy, every test (real PTYs and the
  service over the in-memory network included), builds `libtailcat.so`, `open0` and `open0d`, runs the
  Tailcat tests over real relays (`terminal_tailcat`: pair, a command in a real shell, re-attach with
  replay, exit code, removal; `service_tailcat`: the same through the control socket, plus the
  terminal switch and Get Help), then starts the real `open0d` and drives it with the CLI. The Windows
  workflow and its `Open0-Setup-<version>.exe` / `Open0-Setup-unsigned` artifact are unchanged.
- Not yet tried from the real iPhone, iPad and Mac apps: so far test clients speak to it over real
  relays with the apps' messages.

## What the user sees

**A server (no desktop).** One command installs it, and one command pairs a phone:

```
$ curl -fsSL https://open0.dev/install.sh | sh
$ open0 pair
Scan this with Open0 on your iPhone, iPad or Mac, or send the link:
  ▄▄▄▄▄▄▄ ▄ ▄▄ ▄▄▄▄▄▄▄
  █ ▄▄▄ █ ▀█▄▀ █ ▄▄▄ █         (QR code drawn in the terminal)
  …
  porthole://pair?v=1&name=build-box&port=7300&tc=…&t=…
Waiting for a device (5 minutes)…
"Ann's iPhone" wants to connect. Code on that device: 4821
Allow? It will be able to open a shell as you (user ann). [y/N] y
Paired. Ann's iPhone can open a terminal here any time Open0 runs.
```

`open0 pair` talks to the background service (`open0d`), so the pairing outlives the command.
`open0 devices`, `open0 remove <name>`, `open0 status` and `open0 help` (one-time) work the same way.
On the phone the server shows up as a card with **Terminal**. Tapping it opens a shell that survives
network drops, like a Mac's terminal today.

**A desktop.** The same service, plus (later) a small window and tray icon with **Get Help**,
**Connect** and **Trusted devices**, as on Windows. Screen sharing comes from a desktop agent, `open0-desktop` (milestones 6 and 7).

## Reuse: one Rust workspace

The Windows helper's crates are platform-free except the app itself, so Linux should share them,
not copy them. Done in milestone 0: `Windows/` became the shared workspace `native/` (see `native/README.md`):

```
native/
  Cargo.toml       workspace, one Cargo.lock, one CI matrix (windows-2025, ubuntu, macOS for tests)
  proto/           open0-proto        unchanged. Later: a HID → evdev key table next to the scan code one
  tailcat/         open0-tailcat      loads libtailcat.so too (or links it statically, see Packaging)
  host/            open0-host         the engine. Grows terminals and Tailscale mode (below)
  pty/             open0-pty          Unix PTY + login shell, `Shells` (implements the engine's `Terminals`)
  windows/         open0-helper.exe   the Windows app
  linux/           open0              `open0 serve` today; later `open0d`, the CLI and the tray/window
  installer/       Inno Setup (Windows); linux packaging will live in linux/pkg
```

How much each piece carries over:

| Crate | Linux reuse | Work |
| --- | --- | --- |
| `open0-proto` | All of it: framing, messages (already has `SessionKind::Terminal`, `hostsTerminal`, `noTerminal`), pairing link and code, HMAC, HostProof | Add `terminalData/Resize/Replay/Exit` helpers and `TerminalSize` clamping if missing; `linux` in the known device kinds |
| `open0-tailcat` | All of it. Tailcat is userspace (no TUN, no root) | Library name per OS; build `libtailcat.so` with `go build -buildmode=c-shared` on x86_64 and aarch64 |
| `open0-host` | Pairing, Get Help, trusted devices, auto-revoke, sessions, store, in-memory test net: all reused | 1) `Desktop` becomes optional and a `Terminals` trait is added; 2) port the Mac's terminal session logic (below); 3) add Tailscale mode; 4) a host noun ("this PC" → "this computer"/hostname) |
| Store / vault | `Store` + `Vault` trait reused | Linux vault: Secret Service where there is one, else a 0600 file (Security) |

The engine stays std threads, no async runtime, as on Windows. Windows gets terminals (ConPTY) and
Tailscale mode almost for free once they are in the shared engine.

## Terminal first

### Same messages, no client change

A terminal session is the existing v1 flow: `hello {kind: "terminal", terminalSize}` → `challenge`/`auth`
(Tailcat) or `whois` (Tailscale) → `authOK {kind: "terminal", hostsTerminal: true, displays: []}` →
`terminalData` both ways, `terminalResize`, `terminalReplay` on attach, `terminalExit {code}` then close.
Today's iPhone, iPad and Mac apps (SwiftTerm, `xterm-256color`) work unchanged.

A **screen** session to a terminal-only host is refused with a plain reason: "This computer doesn't
share its screen yet. Use Terminal." (see Client changes for hiding the button instead).

### The PTY host (port of `TerminalShell.swift` + `HostServer` shells)

- **Spawn.** `openpty` (via `rustix`, MIT/Apache), then the shell through `std::process::Command` with a
  `pre_exec` that calls `setsid`, makes the PTY the controlling terminal (`TIOCSCTTY`), resets signal
  masks and dispositions, and closes every fd above 2 (`close_range`). The shell never inherits Open0's
  sockets, Tailcat's fds or the secret store.
- **Which shell.** The service user's login shell from `getpwuid_r` (not `$SHELL`), run as a login shell
  (`argv[0] = "-bash"`), in their home directory.
- **Environment.** Nothing from the service's own environment, as on the Mac: `HOME, USER, LOGNAME, SHELL,
  TERM=xterm-256color, COLORTERM=truecolor, TERM_PROGRAM=Open0, PATH` (a standard default), `LANG` from the
  system locale (`localectl`/`/etc/locale.conf`, else `C.UTF-8`). As a user service, also `XDG_RUNTIME_DIR`
  and `DBUS_SESSION_BUS_ADDRESS`, so `systemctl --user` and desktop tools work.
- **Survive drops.** Shells live in the engine, keyed by who opened them: `device:<id>` for Tailcat,
  `tailnet:<login>:<ip>` for Tailscale (or a throwaway key when whois can't say who it is, so it is
  never handed to someone else). A new connection from the same key re-attaches: the host sends
  up to 256 KiB of earlier output as `terminalReplay`, then resizes twice (rows−1, then rows) so
  full-screen programs redraw. A newer connection replaces an older one, as on the Mac.
- **Ends.** When the shell exits (`terminalExit {code}`), when the device is removed or auto-revoked,
  when its terminal permission is switched off, when the service stops, after 24 h with nobody
  attached, and when a Get Help session ends. Ending = `SIGHUP` to the foreground process group and
  the shell's group, `SIGKILL` 2 s later.
- **Back-pressure.** Output goes through the session's single writer with a bounded queue. When the
  queue is full the PTY reader stops reading, so a slow phone slows the program down instead of
  filling memory. `terminalData` is never dropped (it would corrupt the screen).
- **Limits.** One shell per key, at most 8 in all; frames from the client capped as today.
- **Liveness.** 20 s without a message ends the *session*, not the shell (protocol rule).
- **Not in v1:** shells surviving a restart of the service. An opt-in "use tmux when installed"
  setting (`tmux new -A -s open0-<device>`) would give that, and lets the same shell be joined over
  ssh. See decisions.

### Login model

**v1: the service runs as one ordinary user, and every shell is that user.** That is the Mac model
(a shell as whoever runs Open0) and needs no PAM, no setuid code and no root.

- `open0d` refuses to run as root unless started with `--allow-root`, and then prints a warning on
  every pairing. A root shell from a phone is possible but never the default.
- `sudo` in the shell works as it does over ssh, so the unit must **not** use `NoNewPrivileges` or
  the other systemd sandboxing that would break it (same reason the App Store Mac build can't host a
  terminal).
- Later, if wanted: a system service that maps each device to a local account
  (`open0 allow "Ann's iPhone" --as ann`) and starts the shell with a real login session
  (PAM `open_session`, `initgroups`, `setresuid`, utmp/wtmp, a logind session). That is re-implementing
  part of sshd and is its own milestone (see Security).

### Terminal on or off by default

On the Mac, terminal is off per device until switched on. On Linux it is the main feature and a
headless box has no window to switch it on in. Proposal (decision 2):

| How the device got in | Terminal default | Asked where |
| --- | --- | --- |
| Connect (`open0 pair`, trusted) | **On** | The Allow prompt says "will be able to open a shell as you". `--no-terminal` pairs without it; `open0 terminal <device> off` later |
| Get Help (`open0 help`, one-time) | **On** (it is the only feature in v1) | Separate y/N with a stronger warning; the shell dies when help ends |
| Tailscale mode (tailnet ACL) | **Off** | `open0 config tailnet-terminal on`; the docs recommend `only-my-tailnet-user` with it |

## Modes

### Get Help and Connect over Tailcat

Exactly the Windows engine: Connect devices use one long-lived Tailcat server with a pinned identity
and relay region (stable address); each Get Help gets its own server, its own host ID and
`pairResponse.oneTime: true`, and its server and key are dropped when help ends (Disconnect,
Ctrl-C in `open0 help`, or 2 min after the session drops). Pairing links are today's
`porthole://pair?…` links. Removing a trusted device restarts the trusted listener (Tailcat has no
`disallow`).

### Tailscale mode

New in the shared engine (the Windows plan lists it as a follow-up):

- **Detect** `tailscaled` through its LocalAPI socket (`/var/run/tailscale/tailscaled.sock`), with the
  `tailscale` CLI as fallback. Auto mode: Tailscale if it is running, else Tailcat; `both` allowed.
- **Bind** only to the tailnet IPv4/IPv6 on port 7300, and rebind when they change (watch the IPN bus).
  No socket on the LAN or the internet.
- **Identify** each peer with LocalAPI `whois` (read-only, which ordinary users can call; to be checked
  in the spike). Unknown peer → refused, as on the Mac.
- **`onlyMyTailnetUser`.** A Linux server is often a *tagged* node with no owner, so there is no "my
  user" to compare. Add `allowed-logins` (a list) in config; with a tagged node and an empty list,
  Tailscale-mode terminals stay off.
- **Adding it on the phone.** `open0 pair --tailscale` prints the existing quick-add link
  (`porthole://pair?v=1&name=…&port=7300&ts=<ip:port>`, no secret) as a QR code. Today's clients take it.
  The Mac's "find my Macs" list filters on `OS == "macOS"`, so Linux peers aren't offered there; that's
  fine for v1.

### Headless (CLI + systemd) vs desktop

- **`open0d`** is the engine. **`open0`** is the CLI. They talk over a Unix control socket
  (`$XDG_RUNTIME_DIR/open0/control.sock`, 0600, peer uid checked with `SO_PEERCRED`) with small JSON
  messages: pair, help, answer, devices, remove, terminal on/off, config, status, events. The future
  tray app uses the same socket. `open0 serve` runs the engine in the foreground (containers, testing).
- **User unit (recommended):** `~/.config/systemd/user/open0.service`, installed by `open0 install-service`,
  plus `loginctl enable-linger` so it runs at boot without anyone logged in (asked, since it needs polkit
  or sudo on some distros).
- **System unit:** `open0@.service` templated by user (`systemctl enable --now open0@ann`), `User=%i`.
  For admins who prefer `/etc`. Same process and permissions as the user unit, just started by PID 1.
- **Logs:** journald. Each session start/end (device, via, kind) is one line: the audit log.
- **Desktop:** later (milestone 5). A tray icon via StatusNotifierItem (`ksni`) where the desktop
  shows one, and a small GTK4 window for Get Help / Connect / Allow, since stock GNOME has no tray.
  Autostart via `~/.config/autostart`. The window is only a client of `open0d`.

## Screen and input (plan, Dec 9, 2026)

Agreed Dec 9, 2026 (the open questions below were settled as recommended). Built so far: X11 (below). The screen plugs into the engine's
existing `Desktop` trait, reuses the Windows video path (`pixels.rs`, `h264.rs`) and needs no protocol
or client change. About 9.5 weeks to GNOME, KDE, wlroots and X11 with hardware encoding.

### What is built (Dec 10, beta)

- `open0d` shares an **X11** desktop itself: it finds
  the signed-in session from its own environment or the systemd user manager's
  (`systemctl --user show-environment`), and `open0 install-service` adds an autostart entry that
  passes `DISPLAY`/`XAUTHORITY` there at sign-in. No desktop: Screen is refused
  with a reason and `hostsScreen: false` is advertised. `--no-screen` turns it off.
- Capture: MIT-SHM into a memfd (GetImage when refused), the pointer from XFixes drawn in, NV12 by
  `pixels.rs`. Encoding: OpenH264 (Constrained Baseline, BT.709, screen content), loaded from the
  distribution's `libopenh264.so.8` or from `open0 get-openh264`, which downloads Cisco's 2.6.0 build
  and checks Cisco's SHA-256. Input: XTest with the HID → evdev table; text typed with the keyboard
  map, remapping a spare key code for characters it lacks.
- **Wayland (GNOME, KDE, others with xdg-desktop-portal):** `open0d` starts `open0-wayland` (a
  separate program, since it links PipeWire) for each screen session. It opens one RemoteDesktop
  portal session with a monitor ScreenCast source (the pointer as metadata, which it draws in or leaves out; embedded
  where that isn't offered), asks to keep the choice
  (`persist_mode = 2`; the restore token is kept in `~/.config/open0/portal-token`, 0600), reads the
  PipeWire stream in shared memory (BGRx/BGRA/RGBx/RGBA), encodes with the same OpenH264 path, and
  sends input with the portal's `Notify*` calls (text as keysyms). `open0 allow-screen` asks once at
  the computer so later sessions need nobody there. It registers as `dev.open0.Open0` through the
  portal's host `Registry` (`install-service` writes a hidden desktop entry for it) and asks again
  without a kept choice when the portal refuses one. Works on Ubuntu GNOME (Dec 10).
- Until OpenH264 is installed and (on Wayland) sharing is allowed, a screen session is refused with
  what to run at the computer, rather than showing nothing.
- **Lock screen:** a locked desktop shows nothing (GNOME blanks shared screens while locked), so the
  host takes part in the app's saved-password unlock (`lockState`, `unlockKey`, `unlock`,
  `unlockResult`, docs/PROTOCOL.md): it reads logind's `LockedHint`, checks the password with
  `unix_chkpwd` (PAM's own helper for checking a user's own password, local accounts only), then
  runs `loginctl unlock-session` and restarts the picture. One try per session; keys go with their
  device.
- Tests: `desktop` unit tests and `tests/screen_tailcat.rs` under Xvfb in CI (OpenH264 built from
  source for tests only, feature `openh264-source`).

### A desktop agent, not the service

Capture and input need the graphical session (Wayland socket, session bus, portal), which comes and goes
as people log in and out, while `open0d` runs from boot. So the screen lives in **`open0-desktop`**:

- Started by the session: user unit `app-dev.open0.Open0.service` (`WantedBy=graphical-session.target`),
  XDG autostart as fallback. The unit name gives the portal a stable app ID, `dev.open0.Open0`; the agent
  also registers through the portal's host `Registry` before any other portal call.
- Connects to `open0d` over the control socket and registers as the engine's `Desktop`; video goes back
  over the socket. Only `open0d` listens on the network, so auth, Tailcat and Tailscale mode are unchanged.
- No agent, no screen: Screen sessions get "Nobody is signed in to this computer's desktop. Use
  Terminal." `hostsScreen` is advertised only while an agent is attached.
- Packaged separately (`open0-desktop` depends on `open0`), so servers don't pull PipeWire or GUI libraries.

### Capture and input per desktop

| Desktop | Capture | Input | Get Help | Connect, nobody there |
| --- | --- | --- | --- | --- |
| GNOME 46+ (Wayland) | RemoteDesktop portal session with ScreenCast sources → PipeWire | Same session: `NotifyPointerMotionAbsolute`, `NotifyKeyboardKeycode`…; libei (`ConnectToEIS`, `reis`) later | One portal dialog | After one click at the computer: `persist_mode = 2` restore token, kept in the vault |
| KDE Plasma 6.3+ (Wayland) | Same portal | Same | No dialog once pre-granted | Pre-grant: `flatpak permission-set kde-authorized remote-desktop dev.open0.Open0 yes`, plus the restore token |
| wlroots, COSMIC | `ext-image-copy-capture-v1` (or `wlr-screencopy`) | `zwlr_virtual_pointer_v1`, `zwp_virtual_keyboard_v1` | No dialog | Works |
| X11 (XFCE, MATE, Cinnamon, older LTS) | XShm + XDamage, cursor from XFixes (`x11rb`) | XTest | No dialog | Works |

- One portal session for capture and input: one dialog, one token, pointer coordinates on the stream.
  `cursor_mode` metadata where offered, drawn in by `pixels.rs`, so the pointer can be left out while the
  device draws its own (`pointer` in PROTOCOL.md); else embedded.
- GNOME 50 removed the X11 session, so Wayland is the release gate; X11 is the first backend in code
  only because it has no consent step and runs under Xvfb in CI.
- Keys: a HID usage → evdev table in `open0-proto` next to the scan code table; Command → Ctrl as on
  Windows; release all keys and buttons when the session ends.
- A token that stops working (portal reset, monitor change) refuses the session with "Someone needs to
  allow screen sharing at the computer once more", and the agent shows a notification with the button.
  `open0 pair` on a desktop ends with "Allow screen sharing now" while the person is at the computer.
- Out of reach: the login screen (GDM, SDDM), other users' sessions, and protected dialogs. After a reboot
  without auto-login there is no session to share. Later option: a virtual display mode that starts a
  headless session (`gnome-shell --headless`, `kwin_wayland --virtual`). Rejected: a root helper that reads
  the framebuffer from DRM/KMS and injects with `uinput`, which bypasses the desktop's consent.
- Policy: `/etc/open0/policy.json` gains `"screen": false` and `"unattendedScreen": false`.
- Tailscale mode: screen is off for tailnet peers until `open0 config tailnet-screen on`, like the terminal.

### Encoding

H.264 Constrained Baseline (`codec 2`), as on Windows.

- **v1: OpenH264, Cisco's binary**, loaded with `dlopen` (Fedora ships it from Cisco's repository;
  Debian and Ubuntu have `libopenh264`). Cisco covers the H.264 royalties only for its own binary, so Open0
  never builds its own. Missing: the agent says so and offers to fetch Cisco's build, checked against its
  published hash. Pipeline: PipeWire shared-memory BGRx → `pixels.rs` (scale, pointer, NV12) → OpenH264 →
  `h264.rs`, CPU-sized levels as on Windows.
- **Later: VA-API and NVENC** with DMA-BUF frames (`cros-codecs`, or GStreamer `vah264enc`/`nvh264enc`,
  LGPL, loaded at run time). Fedora's Mesa ships without H.264 encode, so software stays the fallback.
- **Never** x264 or a GPL FFmpeg. Signal BT.709 in the SPS.

### Phases

| # | Phase | Weeks |
| --- | --- | --- |
| S0 | Spike on GNOME 50, Plasma 6.5 and Sway: restore tokens across reboots and portal upgrades, lock screen, OpenH264 latency, KDE pre-grant by unit name. Rows in `docs/SPIKE.md` | 1 |
| S1 | `open0-desktop`, registration and video over the control socket, `hostsScreen`, HID → evdev, X11 capture + XTest, OpenH264. First sessions from the iPhone and Mac apps | 2.5 |
| S2 | Wayland portals on GNOME and KDE: one session, tokens in the vault, KDE pre-grant, "Allow screen sharing now", expired-token path, sharing notification, policy keys. **Release gate** | 3 |
| S3 | wlroots and COSMIC; CI end to end on headless Sway | 1 |
| S4 | VA-API and NVENC with DMA-BUF, OpenH264 fallback | 2 |

Later, each its own decision: libei, several displays, clipboard (the portal's Clipboard on the same
session), the virtual display mode, and Flatpak for the desktop agent.

### Open questions

1. Separate agent and package (recommended) or the screen inside `open0d`.
2. Linux app ID `dev.open0.Open0` (new; Apple ids stay `app.porthole.*`).
3. Release gate: GNOME and KDE on Wayland, with X11 and wlroots not blocking.
4. Timing: spike now, build after milestone 4 (packaging).

## Packaging, signing and updates

- **One binary if possible.** Link Tailcat as a Go `c-archive` into `open0d` behind a cargo feature, so
  servers get a single file (decision 5). Otherwise ship `libtailcat.so` next to it, as Windows ships the
  DLL. Built in an old-glibc container (glibc 2.31, Debian 11 / Ubuntu 20.04 and newer) for x86_64 and
  aarch64. Go's runtime rules out musl static builds with cgo; glibc is fine.
- **install.sh** (`https://open0.dev/install.sh`): detects arch, downloads the tarball from GitHub
  Releases, checks its SHA-256 and signature, installs to `~/.local/bin` (no root) or `/usr/local/bin`
  (root), and offers `open0 install-service`. It never pipes anything else to a shell.
- **.deb and .rpm** with `cargo-deb` / `cargo-generate-rpm`, from an APT and a DNF repository on
  open0.dev (static files, signed with an Open0 repository key), so `apt upgrade` / `dnf upgrade` update it.
- **AppImage** for the later desktop app. **Flatpak** only for the desktop app too: inside Flatpak a
  shell runs in the sandbox unless it uses `flatpak-spawn --host`, which Flathub reviews closely.
  **Snap:** skip (classic confinement needs manual approval).
- **Signing (free):** GitHub artifact attestations (Sigstore) on every release file
  (`gh attestation verify`), a minisign/OpenPGP signature checked by install.sh and the self-updater,
  and the repository key for APT/DNF.
- **Updates:** packages update through the package manager. Tarball installs get `open0 update`
  and an opt-in daily check, like the Mac's direct-download updater: GitHub Releases only, verified
  signature, never while someone has a session or shell open.

## Security

What changes compared with the Mac and Windows hosts:

- **Root vs user.** The service is an ordinary user and refuses root by default (above). A paired
  device = a shell as that user, the same blast radius as a Mac with terminal on. A stolen phone is
  stopped by Face ID in the app, removal (`open0 remove`), and auto-revoke after 30 days unused.
- **Overlap with sshd / Tailscale SSH.** Open0 is a second remote-shell door that does not go through
  PAM, so `pam_access`, MFA modules, `last`/wtmp and sshd's `AllowUsers` don't apply. Mitigations: the
  journald audit line per session; a root-owned `/etc/open0/policy.json` that admins can use to turn the
  terminal off, force `only-my-tailnet-user`, or forbid Get Help (the service reads it and can't change
  it); and docs that say plainly that it isn't sshd. What it adds over ssh: no keys or passwords on the
  phone, no inbound port at all with Tailcat, and shells that survive phone drops.
- **Network exposure.** Tailcat mode opens no port on any interface (userspace). Tailscale mode binds
  only the tailnet IPs. Get Help servers are per-session and die with it.
- **Secrets at rest.** Device secrets, the Ed25519 host key and Tailcat keys go in the Secret Service
  (GNOME Keyring / KWallet via `oo7`, MIT) when a desktop session has one. Headless: in
  `~/.config/open0/host.json` at 0600 with the secret fields sealed by a key in a separate 0600 file, or
  by `systemd-creds` (TPM-bound) when available. Same honesty as ssh host keys: root can read them.
- **The shell itself.** Clean environment, all fds closed, own session and process group, killed on
  revoke, 24 h unattended limit, 8 shells at most.
- **What the host advertises** so clients hide what's missing: `hostsTerminal: true`, `displays: []`,
  no `accepts*` flags (no clipboard, audio, displays, quality, unlock, push) and `device {kind: "linux",
  model: "Ubuntu 26.04", os: "Linux 6.17"}`. The new optional `hostsScreen: false` lets newer clients hide
  Screen (below). Screen sessions are refused with a reason.
- **Get Help with a terminal** is more dangerous than Get Help with a screen: the helper can run
  anything, silently. Hence the separate prompt, the "*Name* has a shell open as ann" line printed by
  `open0 help` while it runs, and ending the shell with the help.

## Client changes (small, one PR)

None are required for the terminal MVP: today's apps pair, show the card, open Terminal, reconnect.

Recommended, in one small PR together with Windows' `pc` kind:

1. **`hostsScreen: false`** (optional, in `authOK` and `pairResponse`). The card then shows only
   **Terminal**, and tapping the card opens the terminal. Older clients ignore it and get the refusal
   message on Screen.
2. **Device kinds `linux` (and `pc`)** in `DeviceInfo.Kind` and the Rust list, with an icon. Older
   clients keep the generic computer icon and the text.
3. Strings that say "the Mac" for these hosts → "the computer" (can wait).

Left out: offering Linux peers in "find my Macs", Mission Control buttons (screen only, so moot now).

## Effort

Terminal MVP ≈ **7 weeks**; the screen is a separate, larger project. ✓ = done.

| # | Milestone | Weeks |
| --- | --- | --- |
| 0 ✓ | Shared workspace: move `Windows/` crates, optional `Desktop`, `Terminals` trait, Linux CI job (build, tests, real Tailcat e2e on ubuntu) | 1 |
| 1 ✓ | `open0-pty` + terminal sessions in the engine (shells by key, replay, resize, revoke, limits); `open0 serve` with pairing QR; Linux vault. Tested with the in-memory net, real PTYs, and today's iPhone and Mac apps | 2 |
| 2 ✓ | `open0d` + `open0` over the control socket; systemd user and system units; Get Help; auto-revoke; audit log; policy file | 1.5 |
| 3 | Tailscale mode in the shared engine (LocalAPI whois, tailnet bind, allowed logins, quick-add QR) | 1 |
| 4 | Packaging: tarball + install.sh, .deb/.rpm + repos, attestations and signatures, `open0 update`, site page; client PR (`hostsScreen`, kinds) | 1.5 |
| 5 | Desktop: GTK4 window + tray, autostart | 2 |
| 6 | Screen: spike, the `open0-desktop` agent, X11, OpenH264 (S0, S1 in Screen and input) | 3.5 |
| 7 | Screen: Wayland portals on GNOME and KDE, wlroots, hardware encoding (S2 to S4) | 6 |

Windows can pick up terminals (ConPTY behind the same trait) and Tailscale mode after milestones 1 and 3
for roughly a week.

## Decisions (agreed Dec 4, 2026)

1. **Workspace:** `Windows/` becomes the shared workspace `native/`, in a PR stacked on PR #21
   (milestone 0), so #21 itself doesn't change.
2. **Terminal defaults:** on for Connect and Get Help, off for Tailscale mode (table above).
3. **Login model:** v1 runs as one user and refuses root by default; per-device user mapping is a later
   root service.
4. **Get Help stays in v1**, terminal-only until the screen ships.
5. **Tailcat linking:** a static single binary (Go `c-archive`), with `libtailcat.so` as the fallback.
6. **Channels for v1:** install.sh + tarball and .deb/.rpm repositories; AppImage/Flatpak with the desktop app.
7. **Client PR now:** `hostsScreen` and the `linux`/`pc` kinds, in one small PR.
8. **tmux opt-in:** later, not v1.
