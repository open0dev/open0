// SPDX-License-Identifier: Apache-2.0

import Darwin
import XCTest
@testable import PortholeCore
@testable import PortholeHostKit

// MARK: - MCP server

private final class FakeTools: MCPToolProvider, @unchecked Sendable {
    var tools: [MCPTool] = [
        MCPTool(name: "look", title: "Look", description: "", inputSchema: ["type": "object"], readOnly: true),
        MCPTool(name: "poke", title: "Poke", description: "", inputSchema: ["type": "object"], readOnly: false, destructive: true),
        MCPTool(name: "slow", title: "Slow", description: "", inputSchema: ["type": "object"], readOnly: true),
    ]
    func call(_ name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        switch name {
        case "poke": return .error("no")
        case "slow":
            try? await Task.sleep(for: .seconds(2))
            return MCPToolResult(content: [.text("late")])
        default: return MCPToolResult(content: [.text("saw \(arguments["what"]?.string ?? "")")], structured: ["n": 1])
        }
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [JSONValue] = []
    func add(_ d: Data) { if let v = try? JSONDecoder().decode(JSONValue.self, from: d) { lock.withLock { all.append(v) } } }
    var values: [JSONValue] { lock.withLock { all } }
    func wait(for count: Int, timeout: TimeInterval = 5) -> [JSONValue] {
        let end = Date().addingTimeInterval(timeout)
        while values.count < count, Date() < end { usleep(10_000) }
        return values
    }
}

final class MCPServerTests: XCTestCase {
    private let provider = FakeTools()   // the server holds it weakly

    private func make() -> (MCPServer, Lines) {
        let lines = Lines()
        let server = MCPServer(provider: provider, version: "9.9", instructions: "hi") { lines.add($0) }
        return (server, lines)
    }

    private func send(_ s: MCPServer, _ json: String) { s.receive(Data(json.utf8)) }

    func testInitializeNegotiatesVersionAndRemembersClient() {
        let (s, out) = make()
        send(s, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"claude-code","version":"2.1"}}}"#)
        send(s, #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        let r = out.wait(for: 2)
        XCTAssertEqual(r[0]["result"]?["protocolVersion"], "2025-06-18")
        XCTAssertEqual(r[0]["result"]?["serverInfo"]?["name"], "open0")
        XCTAssertEqual(r[1]["result"]?["protocolVersion"]?.string, MCPServer.protocolVersions[0])
        XCTAssertEqual(s.client, MCPServer.ClientInfo(name: "claude-code", version: "2.1"))
    }

    func testToolsCarryAnnotations() {
        let (s, out) = make()
        send(s, #"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#)
        let tools = out.wait(for: 1)[0]["result"]?["tools"]?.array ?? []
        XCTAssertEqual(tools.count, 3)
        XCTAssertEqual(tools[0]["annotations"]?["readOnlyHint"], true)
        XCTAssertEqual(tools[1]["annotations"]?["destructiveHint"], true)
        XCTAssertEqual(tools[1]["annotations"]?["title"], "Poke")
    }

    func testCallsAndErrors() {
        let (s, out) = make()
        send(s, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"look","arguments":{"what":"x"}}}"#)
        send(s, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"poke"}}"#)
        send(s, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"nope"}}"#)
        send(s, #"{"jsonrpc":"2.0","id":4,"method":"bogus"}"#)
        send(s, "not json")
        send(s, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        let r = out.wait(for: 5)
        func reply(_ id: Int) -> JSONValue? { r.first { $0["id"]?.int == id } }
        XCTAssertEqual(reply(1)?["result"]?["content"]?.array?.first?["text"], "saw x")
        XCTAssertEqual(reply(1)?["result"]?["structuredContent"]?["n"], 1)
        XCTAssertEqual(reply(2)?["result"]?["isError"], true)
        XCTAssertEqual(reply(3)?["error"]?["code"], -32602)
        XCTAssertEqual(reply(4)?["error"]?["code"], -32601)
        XCTAssertTrue(r.contains { $0["error"]?["code"] == -32700 })
        XCTAssertEqual(r.count, 5, "a notification gets no answer")
    }

    func testCancelledCallGetsNoAnswer() {
        let (s, out) = make()
        send(s, #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"slow"}}"#)
        send(s, #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#)
        send(s, #"{"jsonrpc":"2.0","id":8,"method":"ping"}"#)
        _ = out.wait(for: 2, timeout: 3)
        XCTAssertEqual(out.values.map { $0["id"]?.int }, [8])
    }

    func testImageContentIsBase64() {
        let r = MCPToolResult(content: [.image(Data([1, 2, 3]), mimeType: "image/png")]).json
        XCTAssertEqual(r["content"]?.array?.first?["data"], "AQID")
        XCTAssertEqual(r["content"]?.array?.first?["type"], "image")
    }
}

// MARK: - Policy

final class AIPolicyTests: XCTestCase {
    private var on: AISettings { var s = AISettings(); s.enabled = true; return s }

    func testOffByDefault() {
        XCTAssertFalse(AISettings().enabled)
        XCTAssertFalse(AISettings().allowControl)
        XCTAssertFalse(AISettings().allowClipboard)
        guard case .refused = AIPolicy().check(.see, settings: AISettings(), app: nil) else { return XCTFail() }
    }

    func testOldSettingsFilesLoad() throws {
        let s = try JSONDecoder().decode(HostSettings.self, from: Data(#"{"mode":"auto"}"#.utf8))
        XCTAssertEqual(s.ai, AISettings())
        let a = try JSONDecoder().decode(AISettings.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertTrue(a.enabled)
        XCTAssertEqual(a.blockedApps, AISettings.defaultBlockedApps)
    }

    func testScopesNeedTheirSwitchAndThePerson() {
        var p = AIPolicy()
        XCTAssertEqual(p.check(.see, settings: on, app: nil), .askPerson)
        guard case .refused = p.check(.control, settings: on, app: nil) else { return XCTFail("control is off") }
        guard case .refused = p.check(.clipboard, settings: on, app: nil) else { return XCTFail("clipboard is off") }
        p.grant(.see)
        XCTAssertEqual(p.check(.see, settings: on, app: nil), .allowed)
        var s = on
        s.allowControl = true
        XCTAssertEqual(p.check(.control, settings: s, app: nil), .askPerson, "seeing doesn't grant control")
    }

    func testAlwaysAllowAndTheLapse() {
        var s = on
        s.allowControl = true
        let app = AIApp(id: "team:X:a", name: "A", scopes: [.see, .control], allowedAt: Date())
        var p = AIPolicy()
        let t0 = Date()
        XCTAssertEqual(p.check(.control, settings: s, app: app, now: t0), .allowed)
        p.usedControl(now: t0)
        XCTAssertEqual(p.check(.control, settings: s, app: app, now: t0.addingTimeInterval(29 * 60)), .allowed)
        XCTAssertEqual(p.check(.control, settings: s, app: app, now: t0.addingTimeInterval(31 * 60)), .askPerson,
                       "a quiet control grant lapses, Always included")
        p.grant(.control)
        XCTAssertEqual(p.check(.control, settings: s, app: app, now: t0.addingTimeInterval(31 * 60)), .allowed)
        XCTAssertEqual(p.check(.see, settings: s, app: app, now: t0.addingTimeInterval(31 * 60)), .allowed)
    }

    func testRateLimits() {
        var p = AIPolicy()
        let t = Date()
        for _ in 0..<AIPolicy.inputPerSecond { XCTAssertTrue(p.admitInput(now: t)) }
        XCTAssertFalse(p.admitInput(now: t))
        XCTAssertTrue(p.admitInput(now: t.addingTimeInterval(1)))
        XCTAssertTrue(p.admitScreenshot(now: t))
        XCTAssertTrue(p.admitScreenshot(now: t))
        XCTAssertFalse(p.admitScreenshot(now: t))
    }
}

// MARK: - Keys and coordinates

final class AIKeysTests: XCTestCase {
    func testCombos() throws {
        XCTAssertEqual(try AIKeys.parse("cmd+shift+t"), .init(modifiers: [0xE3, 0xE1], key: 0x17))
        XCTAssertEqual(try AIKeys.parse("Return"), .init(modifiers: [], key: 0x28))
        XCTAssertEqual(try AIKeys.parse("ctrl + up"), .init(modifiers: [0xE0], key: 0x52))
        XCTAssertEqual(try AIKeys.parse("f12"), .init(modifiers: [], key: 0x45))
        XCTAssertEqual(try AIKeys.parse("cmd+,"), .init(modifiers: [0xE3], key: 0x36))
        XCTAssertEqual(try AIKeys.parse("shift"), .init(modifiers: [], key: 0xE1))
        XCTAssertThrowsError(try AIKeys.parse("hyper+x"))
        XCTAssertThrowsError(try AIKeys.parse("cmd+"))
        XCTAssertThrowsError(try AIKeys.parse("cmd+notakey"))
    }

    func testLayoutDecidesCharacters() throws {
        // On AZERTY the key that types "a" is where US has "q".
        XCTAssertEqual(try AIKeys.parse("cmd+a", layout: { $0 == "a" ? 0x14 : nil }).key, 0x14)
    }

    func testEventsReleaseInReverse() {
        let e = AIKeys.events(.init(modifiers: [0xE3, 0xE1], key: 0x17))
        XCTAssertEqual(e, [.key(hidUsage: 0xE3, down: true), .key(hidUsage: 0xE1, down: true), .key(hidUsage: 0x17, down: true),
                           .key(hidUsage: 0x17, down: false), .key(hidUsage: 0xE1, down: false), .key(hidUsage: 0xE3, down: false)])
    }

    func testScreenshotSizeAndMapping() {
        // A 1512×982-point Retina display, 3024×1964 pixels, capped at 1280.
        let size = AIShot.size(points: CGSize(width: 1512, height: 982), pixels: CGSize(width: 3024, height: 1964), maxSize: 1280)
        XCTAssertEqual(size.width, 1280)
        XCTAssertEqual(size.height, 831)
        // Never bigger than the display's own pixels.
        XCTAssertEqual(AIShot.size(points: CGSize(width: 800, height: 600), pixels: CGSize(width: 800, height: 600), maxSize: 1568).width, 800)

        let shot = AIShot(display: 2, bounds: CGRect(x: -1512, y: 0, width: 1512, height: 982), width: 1280, height: 831)
        let p = shot.point(x: 0, y: 0)!
        XCTAssertEqual(p.x, -1512 + 0.5 * 1512 / 1280, accuracy: 0.001)
        let q = shot.point(x: 1279, y: 830)!
        XCTAssertLessThan(q.x, 0)
        XCTAssertLessThan(q.y, 982)
        XCTAssertNil(shot.point(x: 1280, y: 10))
        XCTAssertNil(shot.point(x: -1, y: 10))
        XCTAssertNil(shot.point(x: .nan, y: 10))
        let n = shot.normalized(CGPoint(x: -1512, y: 0))
        XCTAssertEqual(n.x, 0, accuracy: 0.0001)
    }
}

// MARK: - Socket, consent, log

final class AIHostTests: XCTestCase {
    private var dir: URL!
    private let service = "app.porthole.test.\(UUID().uuidString)"

    override func setUpWithError() throws {
        // Short: a Unix socket path must fit in 104 bytes.
        dir = URL(fileURLWithPath: "/tmp/o0-\(UUID().uuidString.prefix(8))")
        let probe = SecretVault(account: "probe", service: service)
        do { try probe.write(HostSecrets()) } catch { throw XCTSkip("no login keychain: \(error)") }
        probe.delete()
    }

    override func tearDownWithError() throws {
        if let data = try? Data(contentsOf: dir.appendingPathComponent("host.json")),
           let state = try? JSONDecoder().decode(HostState.self, from: data) {
            SecretVault(account: state.hostID, service: service).delete()
        }
        try? FileManager.default.removeItem(at: dir)
    }

    private final class Events: @unchecked Sendable {
        let lock = NSLock()
        var all: [HostEvent] = []
        /// Nil: the test answers some other way.
        var answer: AIConsent? = .once
        weak var host: AIHost?
        func add(_ e: HostEvent) {
            lock.withLock { all.append(e) }
            if case .aiRequested(let r) = e, let a = lock.withLock({ answer }) { host?.answer(r, a) }
        }
        var actions: [String] { lock.withLock { all.compactMap { if case .aiAction(_, let w) = $0 { return w }; return nil } } }
    }

    private func client(_ path: String) throws -> (Int32, (String) -> JSONValue?) {
        guard let fd = AIRelay.connect(path) else { throw XCTSkip("can't connect") }
        var pending = Data()
        func ask(_ line: String) -> JSONValue? {
            _ = (line + "\n").withCString { write(fd, $0, strlen($0)) }
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            while true {
                if let nl = pending.firstIndex(of: 0x0A) {
                    let one = pending[pending.startIndex..<nl]
                    pending = Data(pending[pending.index(after: nl)...])
                    return try? JSONDecoder().decode(JSONValue.self, from: Data(one))
                }
                let n = read(fd, &chunk, chunk.count)
                guard n > 0 else { return nil }
                pending.append(contentsOf: chunk[0..<n])
            }
        }
        return (fd, ask)
    }

    func testSocketConsentAndOneAppAtATime() async throws {
        let store = try HostStore(directory: dir, service: service)
        store.update { $0.settings.ai.enabled = true }
        let events = Events()
        let host = AIHost(directory: dir, store: store, phoneInControl: { false }, emit: { events.add($0) })
        events.host = host
        try host.start()
        defer { host.stop() }

        let mode = try FileManager.default.attributesOfItem(atPath: host.socketURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        let (fd, ask) = try client(host.socketURL.path)
        defer { close(fd) }
        let initialized = ask(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"test","version":"1"}}}"#)
        XCTAssertEqual(initialized?["result"]?["serverInfo"]?["name"], "open0")
        let tools = ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)?["result"]?["tools"]?.array?.compactMap { $0["name"]?.string }
        XCTAssertEqual(Set(tools ?? []), Set(AITools.all.map(\.name)))
        XCTAssertFalse(tools?.contains("run_command") ?? true, "no command tool in this release")

        // Seeing needs the person's Allow; the test answers "this time".
        let displays = ask(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_displays"}}"#)
        XCTAssertEqual(displays?["result"]?["isError"], false)
        XCTAssertTrue(events.all.contains { if case .aiRequested(let r) = $0 { return r.scope == .see && r.says == "test 1" }; return false })
        XCTAssertNotNil(host.status)

        // Control is off in settings: refused without asking, and the typed text is never logged.
        let typed = ask(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"type","arguments":{"text":"hunter2-secret"}}}"#)
        XCTAssertEqual(typed?["result"]?["isError"], true)
        XCTAssertFalse(events.actions.contains { $0.contains("hunter2") })

        // A second app waits its turn.
        let (fd2, ask2) = try client(host.socketURL.path)
        defer { close(fd2) }
        _ = ask2(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        let busy = ask2(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_displays"}}"#)
        XCTAssertEqual(busy?["result"]?["isError"], true)
        XCTAssertTrue(busy?["result"]?["content"]?.array?.first?["text"]?.string?.contains("Another AI app") ?? false)
    }

    func testAskPersonIsAnsweredFromADeviceAndTheMacPanelCloses() async throws {
        let store = try HostStore(directory: dir, service: service)
        store.update { $0.settings.ai.enabled = true }
        let events = Events()
        let hub = ApprovalHub()
        let host = AIHost(directory: dir, store: store, approvals: hub, phoneInControl: { false }, emit: { events.add($0) })
        events.host = host
        try host.start()
        defer { host.stop() }
        let (a, b) = PipeStream.pair()
        let device = MessageChannel(b)
        let listener = hub.attach(key: "phone", name: "iPhone", channel: MessageChannel(a))

        let (fd, ask) = try client(host.socketURL.path)
        defer { close(fd) }
        let reply = Task.detached { ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ask_person","arguments":{"question":"Send this email to 3 people?"}}}"#) }
        let pending = try await device.expect(.approvalPending, as: ApprovalRequest.self, timeout: .seconds(3))
        XCTAssertEqual(pending.kind, .question)
        XCTAssertEqual(pending.question, "Send this email to 3 people?")
        XCTAssertNotNil(host.question, "the Mac shows it too")
        XCTAssertTrue(hub.answer(ApprovalAnswer(id: pending.id, allow: true), from: listener))
        let closed = try await device.expect(.approvalClosed, as: ApprovalClosed.self, timeout: .seconds(3))
        XCTAssertEqual(closed, ApprovalClosed(id: pending.id, yours: true))
        let result = await reply.value
        XCTAssertEqual(result?["result"]?["content"]?.array?.first?["text"]?.string, "yes")
        XCTAssertNil(host.question)
        XCTAssertTrue(events.actions.contains { $0.contains("asked the person a question: yes") })
        XCTAssertFalse(events.actions.contains { $0.contains("3 people") }, "the log never keeps the words")

        // A consent prompt reaches the device too; a device's Allow is "this time", never "always".
        // A locked Mac refuses seeing before anyone is asked, so that half needs an unlocked session.
        if LockScreen.isLocked { return }
        events.answer = nil
        let shot = Task.detached { ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_displays"}}"#) }
        let consent = try await device.expect(.approvalPending, as: ApprovalRequest.self, timeout: .seconds(3))
        XCTAssertEqual(consent.kind, .aiAccess)
        XCTAssertEqual(consent.scope, "see")
        XCTAssertTrue(hub.answer(ApprovalAnswer(id: consent.id, allow: true), from: listener))
        let shown = await shot.value
        XCTAssertEqual(shown?["result"]?["isError"], false)
        XCTAssertTrue(store.snapshot.aiApps.isEmpty)
    }

    func testSensitiveButtonAsksTheMacAndDevicesAndLogsNoLabel() async throws {
        let store = try HostStore(directory: dir, service: service)
        store.update { $0.settings.ai.enabled = true }
        let events = Events()
        let hub = ApprovalHub()
        let host = AIHost(directory: dir, store: store, approvals: hub, phoneInControl: { false }, emit: { events.add($0) })
        let (a, b) = PipeStream.pair()
        let device = MessageChannel(b)
        let listener = hub.attach(key: "phone", name: "iPhone", channel: MessageChannel(a))
        let peer = AIPeer(id: "path:/test", name: "Claude", detail: "Claude", pid: getpid())

        let yes = Task.detached { await host.confirmPress(peer, label: "Send to Pat Doe", kind: "button", app: "Mail") }
        let pending = try await device.expect(.approvalPending, as: ApprovalRequest.self, timeout: .seconds(3))
        XCTAssertEqual(pending.kind, .question)
        XCTAssertEqual(pending.question, "Open0 checks first: let Claude press the button \u{201C}Send to Pat Doe\u{201D} in Mail?")
        XCTAssertEqual(host.question?.byOpen0, true, "the Mac shows it too, as Open0's question")
        XCTAssertTrue(hub.answer(ApprovalAnswer(id: pending.id, allow: true), from: listener))
        let allowed = await yes.value
        XCTAssertTrue(allowed)

        let no = Task.detached { await host.confirmPress(peer, label: "Delete Everything", kind: "button", app: nil) }
        try await Task.sleep(for: .milliseconds(200))
        guard let q = host.question else { return XCTFail("no question at the Mac") }
        host.answer(q, false)
        let refused = await no.value
        XCTAssertFalse(refused)

        let none = Task.detached { await host.confirmPress(peer, label: "Buy", kind: "link", app: nil) }
        try await Task.sleep(for: .milliseconds(200))
        guard let q2 = host.question else { return XCTFail("no question at the Mac") }
        host.answer(q2, nil)
        let unanswered = await none.value
        XCTAssertFalse(unanswered, "no answer is no")

        let log = events.actions
        XCTAssertTrue(log.contains("Open0 asked before it pressed a sensitive button in Mail: allowed"))
        XCTAssertTrue(log.contains("Open0 asked before it pressed a sensitive button: not allowed"))
        XCTAssertFalse(log.contains { $0.contains("Pat") || $0.contains("Everything") }, "the log never keeps the label")
        XCTAssertFalse(events.all.map { AuditLog.line(for: $0) ?? "" }.contains { $0.contains("Pat") })
    }

    func testElementToolsNeverLogWhatTheAISent() async throws {
        if LockScreen.isLocked { throw XCTSkip("Open0 refuses to see while the Mac is locked") }
        let store = try HostStore(directory: dir, service: service)
        store.update { $0.settings.ai.enabled = true; $0.settings.ai.allowControl = true }
        let events = Events()
        let host = AIHost(directory: dir, store: store, phoneInControl: { false }, emit: { events.add($0) })
        events.host = host
        try host.start()
        defer { host.stop() }
        let (fd, ask) = try client(host.socketURL.path)
        defer { close(fd) }
        let listed = ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"elements","arguments":{"app":"zz-secret-app-name"}}}"#)
        XCTAssertEqual(listed?["result"]?["isError"], true)
        // Without elements first, an id names nothing: refused, never acted on somewhere else.
        let pressed = ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"press","arguments":{"element":1}}}"#)
        XCTAssertEqual(pressed?["result"]?["isError"], true)
        let typed = ask(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_value","arguments":{"element":1,"text":"hunter2-secret"}}}"#)
        XCTAssertEqual(typed?["result"]?["isError"], true)
        XCTAssertFalse(events.actions.contains { $0.contains("zz-secret") || $0.contains("hunter2") })
        XCTAssertFalse(events.actions.contains { $0.hasPrefix("pressed") || $0.hasPrefix("set the text") })
    }

    func testDeniedAndAlwaysAndStop() async throws {
        let store = try HostStore(directory: dir, service: service)
        store.update { $0.settings.ai.enabled = true }
        let events = Events()
        let host = AIHost(directory: dir, store: store, phoneInControl: { false }, emit: { events.add($0) })
        events.host = host
        try host.start()
        defer { host.stop() }

        events.answer = .deny
        var (fd, ask) = try client(host.socketURL.path)
        XCTAssertEqual(ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_displays"}}"#)?["result"]?["isError"], true)
        XCTAssertTrue(store.snapshot.aiApps.isEmpty)

        events.answer = .always
        XCTAssertEqual(ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_displays"}}"#)?["result"]?["isError"], false)
        XCTAssertEqual(store.snapshot.aiApps.first?.scopes, [.see])
        close(fd)

        // Remembered: a new connection from the same app isn't asked again.
        let asked = events.all.count
        events.answer = .deny
        (fd, ask) = try client(host.socketURL.path)
        XCTAssertEqual(ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_displays"}}"#)?["result"]?["isError"], false)
        XCTAssertFalse(events.all[asked...].contains { if case .aiRequested = $0 { return true }; return false })

        // Stop: the connection ends and "Always" no longer covers the app until the person allows it again.
        host.stopActive()
        XCTAssertNil(ask(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
        close(fd)
        (fd, ask) = try client(host.socketURL.path)
        defer { close(fd) }
        XCTAssertEqual(ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_displays"}}"#)?["result"]?["isError"], true)
    }

    func testNoSocketWhenOff() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("ai.sock").path))
        XCTAssertNil(AIRelay.connect(dir.appendingPathComponent("ai.sock").path))
    }
}
