// SPDX-License-Identifier: Apache-2.0
// open0-host — headless Mac host (the menu bar app in Apps/PortholeMac uses the same engine).

import CoreGraphics
import Foundation
import PortholeCore
import PortholeHostKit

setvbuf(stdout, nil, _IOLBF, 0)

// What an MCP client (Claude Code, Cowork, …) starts: a pipe to the running host's AI socket.
// Checked first: it must not load or lock the host's state, which the running host owns.
if CommandLine.arguments.dropFirst().first == "mcp" { AIRelay.run() }

let usage = """
usage: open0-host mcp            relay for AI apps (MCP over stdio) to the running Open0 host
       open0-host [--pair] [--mode auto|tailscale|tailcat|both] [--port N]
                     [--auto-revoke-days N] [--only-my-user on|off]
                     [--bitrate MBPS] [--fps N] [--max-width PX]

  --tailnet-terminal on|off     let devices on the tailnet open a terminal (default off)
  --allow-terminal NAME         let this paired device open a terminal
  --deny-terminal NAME          take that back

  --ai on|off                   let AI apps on this Mac see the screen through `open0-host mcp` (default off)
  --ai-control on|off           also let them use the mouse and keyboard (default off)
  --ai-clipboard on|off         also let them read and write the clipboard (default off)
  --ai-confirm-buttons on|off   ask before an AI presses Send, Buy, Delete and the like (default on)
  --ask-on NAME                 also ask this device (paired or tailnet) when the Mac needs an answer
  --dont-ask-on NAME            take that back

  --pair      show a pairing QR code at start (also: type p + Return any time)
  Settings given here are saved and shared with the menu bar app.
  OPEN0_STATE_DIR=/path keeps state in that folder instead, for a second host while testing.
"""

let server: HostServer
do { server = try HostServer() } catch { print("Cannot load state: \(error)"); exit(1) }
var settings = server.settings
var pairAtStart = false
func setTerminal(_ on: Bool) {
    let name: String = next { $0 }
    let matches = server.snapshot().devices.filter { $0.name == name || $0.id == name }
    if matches.isEmpty { print("no paired device named \(name)"); exit(2) }
    if matches.count > 1 {
        print("more than one device is named \(name); use its ID:")
        matches.forEach { print("  \($0.id)") }
        exit(2)
    }
    for d in matches { server.setTerminalAllowed(on, deviceID: d.id) }
}

func setAsks(_ on: Bool) {
    let name: String = next { $0 }
    let snap = server.snapshot()
    let keys = snap.devices.filter { $0.name == name || $0.id == name }.map(\.id)
        + snap.tailnetDevices.filter { $0.name == name || $0.id == name }.map(\.id)
    if keys.isEmpty { print("no device named \(name)"); exit(2) }
    if keys.count > 1 { print("more than one device is named \(name); use its ID:"); keys.forEach { print("  \($0)") }; exit(2) }
    server.setAsks(on, key: keys[0])
}

var it = CommandLine.arguments.dropFirst().makeIterator()
func next<T>(_ parse: (String) -> T?) -> T {
    guard let v = it.next(), let t = parse(v) else { print(usage); exit(2) }
    return t
}
while let arg = it.next() {
    switch arg {
    case "--pair": pairAtStart = true
    case "--mode": settings.mode = next { HostSettings.Mode(rawValue: $0) }
    case "--port": settings.port = next { UInt16($0) }
    case "--auto-revoke-days": settings.autoRevokeDays = next { Int($0).flatMap { $0 >= 0 ? $0 : nil } }
    case "--only-my-user": settings.onlyMyTailnetUser = next { ["on": true, "off": false][$0] }
    case "--tailnet-terminal": settings.tailnetTerminal = next { ["on": true, "off": false][$0] }
    case "--allow-terminal": setTerminal(true)
    case "--ask-on": setAsks(true)
    case "--dont-ask-on": setAsks(false)
    case "--deny-terminal": setTerminal(false)
    case "--ai": settings.ai.enabled = next { ["on": true, "off": false][$0] }
    case "--ai-control": settings.ai.allowControl = next { ["on": true, "off": false][$0] }
    case "--ai-clipboard": settings.ai.allowClipboard = next { ["on": true, "off": false][$0] }
    case "--ai-confirm-buttons": settings.ai.confirmButtons = next { ["on": true, "off": false][$0] }
    case "--bitrate": settings.bitrateMbps = next { Int($0).flatMap { $0 > 0 ? $0 : nil } }
    case "--fps": settings.fps = next { Int($0).flatMap { (1...120).contains($0) ? $0 : nil } }
    case "--max-width": settings.maxWidth = next { Int($0).flatMap { $0 >= 320 ? $0 : nil } }
    case "-h", "--help": print(usage); exit(0)
    default: print("unknown option \(arg)\n\(usage)"); exit(2)
    }
}

print("Open0 host\n")
if !CGPreflightScreenCaptureAccess() {
    print("! Screen Recording permission is needed. Approve the prompt, then re-run.")
    _ = CGRequestScreenCaptureAccess()
}
if !InputInjector.hasAccessibility(prompt: true) {
    print("! Accessibility permission is needed for mouse/keyboard control.")
}

final class PendingPairing: @unchecked Sendable {
    private let lock = NSLock()
    private var request: HostServer.PairingRequest?
    func set(_ r: HostServer.PairingRequest) { lock.withLock { request = r } }
    func take() -> HostServer.PairingRequest? { lock.withLock { defer { request = nil }; return request } }
}
let pendingPairing = PendingPairing()

final class PendingAI: @unchecked Sendable {
    private let lock = NSLock()
    private var request: AIRequest?
    func set(_ r: AIRequest) { lock.withLock { request = r } }
    func take() -> AIRequest? { lock.withLock { defer { request = nil }; return request } }
}
let pendingAI = PendingAI()

final class PendingQuestion: @unchecked Sendable {
    private let lock = NSLock()
    private var question: AIQuestion?
    func set(_ q: AIQuestion) { lock.withLock { question = q } }
    func take() -> AIQuestion? { lock.withLock { defer { question = nil }; return question } }
}
let pendingQuestion = PendingQuestion()

server.onEvent = { event in
    switch event {
    case .pairingOpened(let info):
        if info.kind == .tailcat {
            print("\nScan with Open0 on your iPhone/iPad (valid 5 minutes, one device):\n")
        } else {
            print("\nTailscale: any device your tailnet ACL allows can connect. Optional quick-add link:\n")
        }
        print(QRCode.terminal(info.url) ?? "")
        print(info.url + "\n")
        if info.kind == .tailcat {
            print("Treat this link like a password: scan the code in person, or send it only in an end-to-end encrypted chat such as Messages.\n")
        }
    case .pairingRequested(let r):
        pendingPairing.set(r)
        print("\n\(r.name) wants to pair. Code: \(r.code)\nType y + Return only if that device shows the same code; n to refuse.")
    case .paired(let name): print("✓ Paired \(name)")
    case .allowed(let name): print("✓ Allowed \(name) over Tailscale")
    case .revoked(let name, let reason): print("✗ Revoked \(name): \(reason)")
    case .sessionStarted(let s): print("▶︎ \(s.peerName) connected (\(s.kind.rawValue)) via \(s.via.rawValue)")
    case .sessionEnded(let s): print("■ \(s.peerName) disconnected")
    case .refused(let reason): print("! Refused a connection: \(reason)")
    case .error(let message): print("! \(message)")
    case .aiRequested(let r):
        pendingAI.set(r)
        let says = r.says.map { " (it says it is \($0))" } ?? ""
        print("\n\(r.peer.detail)\(says) wants to \(r.scope.phrase).\nType y + Return to allow this time, a to always allow \(r.peer.name), n to refuse.")
    case .aiStarted(let s): print("▶︎ AI: \(s.peer.detail) connected. Type s + Return to stop it.")
    case .aiEnded(let s): print("■ AI: \(s.peer.detail) disconnected")
    case .aiAction(let name, let what): print("  AI: \(name) \(what)")
    case .aiAsked(let q):
        pendingQuestion.set(q)
        print(q.byOpen0 ? "\n\(q.text)\nType y + Return to let it, n to refuse."
              : "\n\(q.peer.name) asks: \(q.text)\nType y + Return for yes, n for no.")
    case .approvalAnswered(let r, let by, let allow):
        print("  \(by) answered \(allow ? "yes" : "no") (\(r.kind.rawValue) from \(r.from))")
    case .approvalClosed: break
    case .call, .callAutoAnswered: break        // the CLI never says acceptsCalls
    case .pairingClosed, .stateChanged: break
    }
}

do {
    try await server.updateSettings(settings)
    try await server.start()
} catch {
    print("Failed to start: \(error)")
    exit(1)
}

let snap = server.snapshot()
print("• \(snap.tailscale.summary)")
if snap.tailscaleActive {
    print("✓ Tailscale: listening on \(snap.tailscaleEndpoint ?? "?") — access is controlled by your tailnet ACL"
          + (snap.settings.onlyMyTailnetUser ? " and limited to \(snap.tailscale.loginName ?? "your user")" : ""))
}
if snap.tailcatActive {
    let revoke = snap.settings.autoRevokeDays > 0 ? "unused devices are revoked after \(snap.settings.autoRevokeDays) days" : "devices never expire"
    print("✓ Tailcat: ready, \(snap.devices.count) paired device(s); \(revoke)")
}
if snap.aiListening {
    print("✓ AI: apps on this Mac can connect with `open0-host mcp`" + (snap.settings.ai.allowControl ? " and may ask to use the mouse and keyboard" : " (seeing only)"))
    if snap.settings.ai.allowControl, !snap.settings.ai.confirmButtons {
        print("! AI: buttons such as Send or Delete are pressed without asking you (--ai-confirm-buttons on to ask)")
    }
}
if pairAtStart || (snap.tailcatActive && snap.devices.isEmpty) {
    _ = try? await server.openPairing()
} else {
    print("Type p + Return to pair or add a device.")
}

Thread.detachNewThread {
    while let line = readLine() {
        let answer = line.trimmingCharacters(in: .whitespaces).lowercased()
        if ["y", "a", "n"].contains(answer), let r = pendingAI.take() {
            server.answerAI(r, answer == "a" ? .always : answer == "y" ? .once : .deny)
            continue
        }
        if ["y", "n"].contains(answer), let q = pendingQuestion.take() {
            server.answerAIQuestion(q, yes: answer == "y")
            continue
        }
        if answer == "s" { server.stopAI(); continue }
        if ["y", "n"].contains(answer), let r = pendingPairing.take() {
            server.answerPairing(r, allow: answer == "y")
            continue
        }
        if line.trimmingCharacters(in: .whitespaces).lowercased() == "p" {
            Task { _ = try? await server.openPairing() }
        }
    }
}

while true { try await Task.sleep(for: .seconds(3600)) }
