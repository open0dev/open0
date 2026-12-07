// SPDX-License-Identifier: Apache-2.0
// One AI app connected to the socket: reads MCP lines, runs tools under the policy, writes answers.

import AppKit
import ApplicationServices
import Darwin
import Foundation
import PortholeCore

final class AIConnection: MCPToolProvider, @unchecked Sendable {
    let id = UUID()
    let connectedAt = Date()
    let peer: AIPeer
    private let fd: Int32
    private weak var host: AIHost?
    private var server: MCPServer!
    private let writes = DispatchQueue(label: "app.porthole.ai.write")
    private let lock = NSLock()
    private var closed = false
    private var didControl = false

    // Only touched inside tool calls, which MCPServer runs one at a time.
    private var policy = AIPolicy()
    private var shots: [CGDirectDisplayID: AIShot] = [:]
    /// The last full screenshot of each display, for changed_since.
    private var frames: [CGDirectDisplayID: AIFrame] = [:]
    /// What the last elements call listed; ids index into it.
    private var list: AIElementList?
    /// When the AI last looked: a screenshot, elements or read_text.
    private var lastScreenshot = Date.distantPast
    private var lastLogged: [String: Date] = [:]
    /// When the person last allowed something: the click on Allow isn't "the person took over".
    private var answeredAt = Date.distantPast
    private let injector = InputInjector()

    static let scrollLine: Double = 40

    init(fd: Int32, peer: AIPeer, host: AIHost) {
        self.fd = fd
        self.peer = peer
        self.host = host
        injector.marker = AIWatch.marker
        server = MCPServer(provider: self, version: host.version, instructions: AITools.instructions) { [weak self] data in
            self?.write(data)
        }
    }

    var says: String? { server.client.map { $0.version.isEmpty ? $0.name : "\($0.name) \($0.version)" } }

    var status: AIStatus {
        AIStatus(id: id, peer: peer, says: says, startedAt: connectedAt, controlling: lock.withLock { didControl },
                 paused: host?.phoneInControl() ?? false)
    }

    var tools: [MCPTool] { AITools.all }

    // MARK: I/O

    func run() {
        Thread.detachNewThread { [self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(fd, &chunk, chunk.count)
                guard n > 0 else { break }
                buffer.append(contentsOf: chunk[0..<n])
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer = Data(buffer[buffer.index(after: nl)...])
                    server.receive(Data(line))
                }
                if buffer.count > MCPServer.maxLineBytes { break }   // no newline in a megabyte: not MCP
            }
            close()
        }
    }

    private func write(_ data: Data) {
        writes.async { [self] in
            guard !lock.withLock({ closed }) else { return }
            var out = data
            out.append(0x0A)
            out.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n <= 0 { if errno == EINTR { continue }; return }
                    offset += n
                }
            }
        }
    }

    func close() {
        guard lock.withLock({ () -> Bool in defer { closed = true }; return !closed }) else { return }
        server.close()
        releaseInput()
        shutdown(fd, SHUT_RDWR)
        writes.async { [fd] in Darwin.close(fd) }
        host?.ended(self)
    }

    func releaseInput() { injector.releaseEverything() }

    // MARK: Tools

    func call(_ name: String, arguments a: [String: JSONValue]) async -> MCPToolResult {
        guard let host else { return .error("Open0 stopped.") }
        guard host.isActive(self) else {
            return .error("Another AI app (\(host.activeName ?? "unknown")) is using Open0 on this Mac. Try again when it disconnects.")
        }
        if name == "ask_person" {
            // Needs no scope: it only asks. It works while the Mac is locked, since a device may answer.
            guard case .string(let q)? = a["question"], !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .error("question is required.")
            }
            let answer = await host.askPerson(self, q.trimmingCharacters(in: .whitespacesAndNewlines))
            let word = answer.map { $0 ? "yes" : "no" } ?? "no answer"
            return MCPToolResult(content: [.text(word)], structured: ["answer": .string(word)])
        }
        let scope = AITools.scope(of: name)
        if LockScreen.isLocked {
            return .error("This Mac is locked. Open0 never shows the lock screen or types on it; the person at the Mac has to unlock it.")
        }
        switch policy.check(scope, settings: host.settings, app: host.remembered(peer)) {
        case .allowed: break
        case .refused(let why): return refuse(name, why)
        case .askPerson:
            switch await host.ask(self, scope) {
            case .deny: return .error("The person at the Mac didn't allow this.")
            case .once, .always:
                policy.grant(scope)
                answeredAt = Date()
            }
        }
        guard !Task.isCancelled, host.isActive(self) else { return .error("Cancelled.") }
        do {
            switch name {
            case "list_displays": return await listDisplays(host)
            case "screenshot": return try await screenshot(host, a)
            case "elements": return try elements(host, a)
            case "read_text": return try await readText(host, a)
            case "wait_for": return try await waitFor(host, a)
            case "clipboard_read": return clipboardRead()
            case "clipboard_write": return clipboardWrite(a)
            default: return try await control(host, name, a)
            }
        } catch let e as Refusal {
            return refuse(name, e.message, logged: e.logged)
        } catch {
            return .error("\(error)")
        }
    }

    struct Refusal: Error {
        var message: String
        /// What the log keeps instead, when the message quotes something the AI sent or the screen shows.
        var logged: String? = nil
    }

    private func refuse(_ tool: String, _ why: String, logged: String? = nil) -> MCPToolResult {
        host?.record(peer.name, "\(tool) refused: \(logged ?? why)")
        return .error(why)
    }

    // MARK: See

    private func listDisplays(_ host: AIHost) async -> MCPToolResult {
        let main = CGMainDisplayID()
        let list = await MacDisplays.list()
        let displays: [JSONValue] = list.map { d in
            let b = CGDisplayBounds(d.id)
            return ["id": .number(Double(d.id)), "name": .string(d.name), "main": .bool(d.id == main),
                    "width_points": .number(b.width), "height_points": .number(b.height),
                    "width_pixels": .number(Double(d.pixelWidth)), "height_pixels": .number(Double(d.pixelHeight))]
        }
        let s = host.settings
        let allowed = AIScope.allCases.filter { scope in
            switch scope {
            case .see: return s.enabled
            case .control: return s.allowControl
            case .clipboard: return s.allowClipboard
            }
        }
        let structured: JSONValue = ["displays": .array(displays), "locked": .bool(LockScreen.isLocked),
                                     "allowed": .array(allowed.map { .string($0.rawValue) })]
        let text = list.map { "\($0.id): \($0.name)\($0.id == main ? " (main)" : "")" }.joined(separator: "\n")
            + "\nAllowed by the person at the Mac: \(allowed.map(\.rawValue).joined(separator: ", "))"
        return MCPToolResult(content: [.text(text)], structured: structured)
    }

    private func screenshot(_ host: AIHost, _ a: [String: JSONValue]) async throws -> MCPToolResult {
        guard policy.admitScreenshot() else { throw tooManyLooks }
        let display = try displayID(a) ?? CGMainDisplayID()
        let maxSize = min(max(a["max_size"]?.int ?? AIScreen.defaultMaxSize, 256), AIScreen.maxMaxSize)
        let jpeg = a["format"]?.string == "jpeg"
        logLook(host, "screenshot", "took a screenshot")

        if let r = a["region"] {
            guard let shot = currentShot(display) else {
                throw Refusal(message: "Take a screenshot of this display (or call elements) first: region is in pixels of it.")
            }
            let rect = try pixelRect(r, in: shot)
            let image = try await grab(host, display: display, maxSize: maxSize, region: shot.points(rect)).image
            let (data, mime) = try AIScreen.encode(image, jpeg: jpeg)
            lastScreenshot = Date()
            return MCPToolResult(content: [.image(data, mimeType: mime),
                                           .text("Region \(Self.rect(rect)) of display \(display), shown at \(image.width)×\(image.height). Coordinates stay pixels of your \(shot.width)×\(shot.height) screenshot.")])
        }

        let old = frames[display]
        let (image, shot) = try await fullShot(host, display: display, maxSize: maxSize)
        let full = MCPToolResult(content: [try Self.content(image, jpeg: jpeg),
                                           .text("Screenshot of display \(shot.display), \(shot.width)×\(shot.height) pixels.")],
                                 structured: ["display": .number(Double(shot.display)), "width": .number(Double(shot.width)),
                                              "height": .number(Double(shot.height))])
        guard a["changed_since"]?.bool == true, let old, old.shot == shot, let new = frames[display] else { return full }
        guard let box = new.changed(since: old) else {
            return MCPToolResult(content: [.text("Nothing changed since your last screenshot of display \(display).")])
        }
        if box.width * box.height > Double(shot.width * shot.height) / 3 { return full }
        let padded = box.insetBy(dx: -8, dy: -8).intersection(CGRect(x: 0, y: 0, width: shot.width, height: shot.height)).integral
        guard let crop = image.cropping(to: padded) else { return full }
        return MCPToolResult(content: [try Self.content(crop, jpeg: jpeg),
                                       .text("Only the part that changed: \(Self.rect(padded)) of your \(shot.width)×\(shot.height) screenshot of display \(display). The rest is as before.")])
    }

    private var tooManyLooks: Refusal {
        Refusal(message: "Too many looks: at most \(AIPolicy.screenshotsPerSecond) screenshots, elements or read_text calls a second.")
    }

    private static func content(_ image: CGImage, jpeg: Bool) throws -> MCPToolResult.Content {
        let (data, mime) = try AIScreen.encode(image, jpeg: jpeg)
        return .image(data, mimeType: mime)
    }

    /// A full screenshot whose geometry the next coordinates refer to.
    private func fullShot(_ host: AIHost, display: CGDirectDisplayID?, maxSize: Int = AIScreen.defaultMaxSize) async throws -> (CGImage, AIShot) {
        let (image, id) = try await grab(host, display: display, maxSize: maxSize)
        let shot = AIShot(display: id, bounds: CGDisplayBounds(id), width: image.width, height: image.height)
        shots[id] = shot
        frames[id] = AIFrame(image, shot: shot)
        lastScreenshot = Date()
        return (image, shot)
    }

    private func grab(_ host: AIHost, display: CGDirectDisplayID?, maxSize: Int,
                      region: CGRect? = nil) async throws -> (image: CGImage, display: CGDirectDisplayID) {
        do {
            return try await AIScreen.image(display: display, maxSize: maxSize, region: region, blocked: Set(host.settings.blockedApps))
        } catch AIScreen.Failure.noDisplay {
            throw Refusal(message: "No such display. Use list_displays for the ids.")
        } catch {
            throw Refusal(message: "The screenshot failed: \(error). Open0 needs the Screen Recording permission on the Mac.")
        }
    }

    /// The last screenshot's geometry for a display, if the display hasn't changed since.
    private func currentShot(_ display: CGDirectDisplayID) -> AIShot? {
        guard let shot = shots[display], CGDisplayBounds(display) == shot.bounds else { return nil }
        return shot
    }

    /// The geometry positions are given in: the last screenshot's, or a default one that a screenshot would have.
    private func shot(for display: CGDirectDisplayID) -> AIShot {
        if let s = currentShot(display) { return s }
        let s = AIScreen.geometry(display)
        shots[display] = s
        frames[display] = nil
        return s
    }

    private func pixelRect(_ v: JSONValue, in shot: AIShot) throws -> CGRect {
        guard let x = v["x"]?.double, let y = v["y"]?.double, let w = v["width"]?.double, let h = v["height"]?.double,
              [x, y, w, h].allSatisfy(\.isFinite), w >= 1, h >= 1 else {
            throw Refusal(message: "region needs x, y, width and height in pixels.")
        }
        let r = CGRect(x: x, y: y, width: w, height: h).intersection(CGRect(x: 0, y: 0, width: shot.width, height: shot.height))
        guard !r.isNull, r.width >= 1, r.height >= 1 else {
            throw Refusal(message: "region must be inside your last screenshot (\(shot.width)×\(shot.height)).")
        }
        return r
    }

    private func logLook(_ host: AIHost, _ kind: String, _ what: String) {
        guard Date().timeIntervalSince(lastLogged[kind] ?? .distantPast) > 60 else { return }
        lastLogged[kind] = Date()
        host.record(peer.name, "\(what) (logged at most once a minute)")
    }

    // MARK: Elements and text

    private static let needsAccessibility = "Open0 needs the Accessibility permission on this Mac to read controls and use the mouse and keyboard. The person at the Mac can allow it in System Settings › Privacy & Security › Accessibility."

    /// The app an AI means: by name or bundle id, or the one in front. Never Open0, an approval dialog or a blocked app.
    private func targetApp(_ name: String?, _ host: AIHost) throws -> (pid: pid_t, name: String) {
        let app: NSRunningApplication?
        if let name, !name.isEmpty {
            let apps = NSWorkspace.shared.runningApplications
            app = apps.first { $0.bundleIdentifier?.caseInsensitiveCompare(name) == .orderedSame }
                ?? apps.filter { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }
                    .min { a, _ in a.activationPolicy == .regular }
            guard app != nil else {
                throw Refusal(message: "No running app is called “\(name)”.", logged: "no running app by the name it gave")
            }
        } else {
            app = NSWorkspace.shared.frontmostApplication
            guard app != nil else { throw Refusal(message: "No app is in front.") }
        }
        let pid = app!.processIdentifier
        if let why = AIGuard.refusal(pid: pid, blocked: Set(host.settings.blockedApps)) { throw Refusal(message: why) }
        return (pid, app!.localizedName ?? app!.bundleIdentifier ?? "The app")
    }

    private func elements(_ host: AIHost, _ a: [String: JSONValue]) throws -> MCPToolResult {
        guard InputInjector.hasAccessibility(prompt: false) else { throw Refusal(message: Self.needsAccessibility) }
        guard policy.admitScreenshot() else { throw tooManyLooks }
        // A new call ends the old ids, even when it fails.
        list = nil
        let (pid, name) = try targetApp(a["app"]?.string, host)
        guard let window = AXRead.window(of: AXRead.app(pid: pid)) else {
            throw Refusal(message: "\(name) has no window open, or doesn't answer Accessibility.")
        }
        let limit = min(max(a["limit"]?.int ?? AIElements.defaultLimit, 1), AIElements.maxLimit)
        let query = a["query"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let (refs, total) = AXRead.walk(window: window, pid: pid, query: query, limit: limit)
        let frame = AXRead.frame(window) ?? .zero
        let title = AXRead.attribute(window, kAXTitleAttribute as String) as? String ?? ""
        list = AIElementList(app: name, pid: pid, window: window, windowTitle: title, windowFrame: frame, refs: refs, total: total)
        lastScreenshot = Date()

        let home = AIScreen.display(at: CGPoint(x: frame.midX, y: frame.midY)) ?? CGMainDisplayID()
        let homeShot = shot(for: home)
        var lines = ["\(name), window \u{201C}\(AIElements.clip(title, 80))\u{201D} on display \(home). Positions are the centers, in pixels of a \(homeShot.width)×\(homeShot.height) screenshot of it."]
        for (i, r) in refs.enumerated() {
            let c = CGPoint(x: r.node.frame.midX, y: r.node.frame.midY)
            let d = AIScreen.display(at: c) ?? home
            let px = shot(for: d).pixels(r.node.frame)
            lines.append(AIElements.line(id: i + 1, r.node, center: CGPoint(x: px.midX, y: px.midY), size: px.size,
                                         note: d == home ? "" : " on display \(d)"))
        }
        if total > refs.count { lines.append("… and \(total - refs.count) more. Use query to narrow it down, or a higher limit.") }
        if refs.isEmpty {
            lines.append(query.map { "Nothing matches \u{201C}\($0)\u{201D}." } ?? "This window exposes no controls: use read_text or a screenshot.")
        }
        // Counts only: labels and values can be anything on screen.
        logLook(host, "elements", "listed \(total) elements in \(name)")
        return MCPToolResult(content: [.text(lines.joined(separator: "\n"))])
    }

    private func readText(_ host: AIHost, _ a: [String: JSONValue]) async throws -> MCPToolResult {
        guard policy.admitScreenshot() else { throw tooManyLooks }
        let display = try displayID(a) ?? CGMainDisplayID()
        let shot = shot(for: display)
        let area = try a["region"].map { shot.points(try pixelRect($0, in: shot)) } ?? shot.bounds
        let image = try await grab(host, display: display, maxSize: 3200, region: a["region"] == nil ? nil : area).image
        let found = try AIText.recognize(image)
        lastScreenshot = Date()
        let sx = area.width / Double(image.width), sy = area.height / Double(image.height)
        var lines = ["Text on display \(display), positions are centers in pixels of your \(shot.width)×\(shot.height) screenshot:"]
        for l in found.prefix(600) {
            let global = CGRect(x: area.minX + l.frame.minX * sx, y: area.minY + l.frame.minY * sy,
                                width: l.frame.width * sx, height: l.frame.height * sy)
            let px = shot.pixels(global)
            lines.append("\u{201C}\(l.text)\u{201D} at \(Int(px.midX.rounded())),\(Int(px.midY.rounded()))")
        }
        if found.isEmpty { lines.append("No text found.") }
        if found.count > 600 { lines.append("… and \(found.count - 600) more lines. Use region to read part of the screen.") }
        logLook(host, "read_text", "read text on the screen (\(found.count) lines)")
        return MCPToolResult(content: [.text(lines.joined(separator: "\n"))])
    }

    private func waitFor(_ host: AIHost, _ a: [String: JSONValue]) async throws -> MCPToolResult {
        guard policy.admitScreenshot() else { throw tooManyLooks }
        let timeout = min(max(a["timeout"]?.double ?? 10, 0.5), 30)
        let start = Date()
        func took() -> String { String(format: "%.1f", Date().timeIntervalSince(start)) }

        if a["still"]?.bool == true {
            let display = try displayID(a) ?? CGMainDisplayID()
            var previous: AIFrame?
            while Date().timeIntervalSince(start) < timeout, !Task.isCancelled {
                let image = try await grab(host, display: display, maxSize: 400).image
                let frame = AIFrame(image, shot: AIShot(display: display, bounds: .zero, width: image.width, height: image.height))
                if let previous, let frame, frame.changed(since: previous) == nil {
                    return MCPToolResult(content: [.text("The screen stopped changing after \(took()) s.")])
                }
                previous = frame
                try? await Task.sleep(for: .milliseconds(300))
            }
            return MCPToolResult(content: [.text("The screen was still changing after \(took()) s.")])
        }

        guard let text = a["text"]?.string, !text.isEmpty else { throw Refusal(message: "Give text to wait for, or still: true.") }
        let gone = a["gone"]?.bool ?? false
        let ocr = a["read_text"]?.bool ?? false
        let ax = InputInjector.hasAccessibility(prompt: false)
        guard ax || ocr else { throw Refusal(message: Self.needsAccessibility) }
        let display = try displayID(a) ?? CGMainDisplayID()
        var lastOCR = Date.distantPast
        var ocrSaw = false
        while !Task.isCancelled {
            var seen = false
            if ax, let (pid, _) = try? targetApp(a["app"]?.string, host), let window = AXRead.window(of: AXRead.app(pid: pid)) {
                seen = AXRead.walk(window: window, pid: pid, query: text, limit: 1).total > 0
            }
            if !seen, ocr {
                if Date().timeIntervalSince(lastOCR) >= 1 {
                    lastOCR = Date()
                    let image = try await grab(host, display: display, maxSize: 3200).image
                    ocrSaw = try AIText.recognize(image).contains { $0.text.localizedCaseInsensitiveContains(text) }
                }
                seen = ocrSaw
            }
            if seen != gone {
                return MCPToolResult(content: [.text(gone ? "Gone after \(took()) s." : "Found after \(took()) s.")])
            }
            if Date().timeIntervalSince(start) >= timeout { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return MCPToolResult(content: [.text(gone ? "Still there after \(took()) s." : "Not found after \(took()) s.")])
    }

    /// The element an id names, if it's still there.
    private func element(_ a: [String: JSONValue]) throws -> AIElementRef {
        guard let n = a["element"]?.int else { throw Refusal(message: "element must be an id from your last elements call.") }
        guard let list else { throw Refusal(message: "Call elements first: element ids come from it.") }
        guard n >= 1, n <= list.refs.count else { throw Refusal(message: "There's no element #\(n) in your last elements call.") }
        var ref = list.refs[n - 1]
        let gone = Refusal(message: "That element is gone: call elements again.")
        guard NSRunningApplication(processIdentifier: ref.pid) != nil, list.window.map(AXRead.alive) ?? true else { throw gone }
        // Read it again: an id names the element it named when listed, in the same window, or nothing.
        let (now, _) = AXRead.read(ref.element, depth: ref.node.depth)
        guard now.role == ref.node.role, now.role != "AXUnknown" else { throw gone }
        if let listed = list.window, let current = AXRead.window(containing: ref.element), !CFEqual(listed, current) { throw gone }
        // What it is now decides: a field that became a password field is one.
        ref.node.subrole = now.subrole
        ref.node.title = now.title
        ref.node.desc = now.desc
        ref.node.placeholder = now.placeholder
        ref.node.value = now.value
        ref.node.actions = now.actions.isEmpty ? ref.node.actions : now.actions
        if now.frame.width >= 1, now.frame.height >= 1 { ref.node.frame = now.frame }
        return ref
    }

    /// Where an action on an element would land, refused unless it's on screen and nothing covers it: what a click
    /// there reaches must be the element's own app and window.
    private func reach(_ ref: AIElementRef, _ blocked: Set<String>) async throws -> (AIShot, CGPoint) {
        let (shot, p) = try point(of: ref)
        if let why = await settled({ AIGuard.coverRefusal(top: AIGuard.windowOwner(at: p), element: ref.pid, blocked: blocked) }) {
            throw Refusal(message: why)
        }
        // Another window of the same app, such as a sheet, on top of it.
        if let hit = AXRead.element(at: p, pid: ref.pid), let hitWindow = AXRead.window(containing: hit),
           let own = AXRead.window(containing: ref.element), !CFEqual(hitWindow, own) {
            throw Refusal(message: "Another window covers that element. Deal with it first, then call elements again.")
        }
        return (shot, p)
    }

    private func reachOrTarget(_ ref: AIElementRef?, _ a: [String: JSONValue], _ blocked: Set<String>) async throws -> (AIShot, CGPoint) {
        if let ref { return try await reach(ref, blocked) }
        return try target(a, "x", "y")
    }

    /// Open0's sensitive-button check (docs/AI-NEXT.md): Send, Buy, Delete and the like need the person's yes,
    /// asked at the Mac and on the chosen devices. Throws when they don't say yes.
    /// True when it asked, so the caller checks the element again: the wait may have been long.
    @discardableResult
    private func confirmSensitive(_ host: AIHost, _ node: AINode, pid: pid_t) async throws -> Bool {
        let s = host.settings
        guard s.confirmButtons, AIElements.isSensitive(node, words: s.sensitiveWords) else { return false }
        let label = node.label
        let app = NSRunningApplication(processIdentifier: pid)?.localizedName
        guard await host.confirmPress(peer, label: label, kind: node.kind, app: app) else {
            throw Refusal(message: "The person at the Mac didn't allow pressing that. Don't try another way; ask them what to do.",
                          logged: "the person didn't allow a sensitive \(node.kind)")
        }
        // Their click on Yes isn't "the person took over", and the panel may still be in front for a moment.
        answeredAt = Date()
        guard !Task.isCancelled, host.isActive(self) else { throw Refusal(message: "Cancelled.") }
        return true
    }

    /// Where an element is now, and the screenshot geometry of its display.
    private func point(of ref: AIElementRef) throws -> (AIShot, CGPoint) {
        let frame = AXRead.frame(ref.element) ?? ref.node.frame
        let c = CGPoint(x: frame.midX, y: frame.midY)
        guard frame.width >= 1, frame.height >= 1, let d = AIScreen.display(at: c) else {
            throw Refusal(message: "That element isn't on screen. Scroll it into view, then call elements again.")
        }
        return (shot(for: d), c)
    }

    private static func axFailure(_ e: AXError) -> String {
        switch e {
        case .actionUnsupported, .attributeUnsupported: return "That element can't do that. Try click with element."
        case .cannotComplete: return "The app didn't answer. Try again, or take a screenshot."
        case .apiDisabled: return needsAccessibility
        case .invalidUIElement: return "That element is gone: call elements again."
        default: return "The app refused (\(e.rawValue))."
        }
    }

    // MARK: Control

    /// Right after the person approves (Touch ID or password), the approval sheet is still in front for a moment.
    /// Within a few seconds of an answer, give it up to two seconds to go away before refusing.
    private func settled(_ check: () -> String?) async -> String? {
        var why = check()
        let deadline = Date().addingTimeInterval(2)
        while why != nil, Date().timeIntervalSince(answeredAt) < 4, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            why = check()
        }
        return why
    }

    private func control(_ host: AIHost, _ name: String, _ a: [String: JSONValue]) async throws -> MCPToolResult {
        // Without it macOS drops posted events silently, and every action would claim to be done.
        guard InputInjector.hasAccessibility(prompt: false) else {
            throw Refusal(message: Self.needsAccessibility)
        }
        if host.phoneInControl() {
            throw Refusal(message: "A device is using this Mac through Open0. AI input waits until it disconnects.")
        }
        let human = host.watch.lastHumanInput
        if human > answeredAt, Date().timeIntervalSince(human) < AIWatch.quiet {
            throw Refusal(message: "The person at the Mac is using the mouse. Wait a few seconds, then take a new screenshot.")
        }
        if human > max(lastScreenshot, answeredAt) {
            throw Refusal(message: "The person at the Mac used the mouse since your last screenshot. Take a new screenshot first.")
        }
        guard policy.admitInput() else { throw Refusal(message: "Too fast: at most \(AIPolicy.inputPerSecond) actions a second.") }
        let blocked = Set(host.settings.blockedApps)
        let what: String
        var shotDisplay: CGDirectDisplayID?

        switch name {
        case "move":
            let (shot, p) = try target(a, "x", "y")
            injector.displayID = shot.display
            send([.pointerMove(x: shot.normalized(p).x, y: shot.normalized(p).y)])
            what = "moved the pointer to \(Self.xy(a, "x", "y"))"
            shotDisplay = shot.display

        case "press", "set_value":
            var ref = try element(a)
            let kind = ref.node.kind
            if let why = AIGuard.refusal(pid: ref.pid, blocked: blocked) { throw Refusal(message: why) }
            // Only what the person can see: on screen, and not under another window, an approval dialog or Open0.
            shotDisplay = try await reach(ref, blocked).0.display
            let appName = NSRunningApplication(processIdentifier: ref.pid)?.localizedName.map { " in \($0)" } ?? ""
            if name == "press" {
                let wanted = AIElements.axAction(a["action"]?.string)
                guard !wanted.isEmpty else { throw Refusal(message: "action must be press, show_menu, increment, decrement, confirm or cancel.") }
                if ["press", "confirm"].contains(a["action"]?.string ?? "press"),
                   try await confirmSensitive(host, ref.node, pid: ref.pid) {
                    // The wait may have been long: check it again before acting.
                    ref = try element(a)
                    _ = try await reach(ref, blocked)
                }
                var names: CFArray?
                AXUIElementCopyActionNames(ref.element, &names)
                let has = (names as? [String]) ?? []
                guard let action = wanted.first(where: has.contains) else {
                    throw Refusal(message: "That \(kind) has no \(a["action"]?.string ?? "press") action. Try click with element.")
                }
                let r = AXUIElementPerformAction(ref.element, action as CFString)
                guard r == .success else { throw Refusal(message: Self.axFailure(r)) }
                // The kind and app, never the label: it's screen content.
                what = "pressed a \(kind)\(appName)"
            } else {
                guard let text = a["text"]?.string, text.count <= 10_000 else { throw Refusal(message: "text is required, at most 10,000 characters.") }
                if ref.node.secure { throw Refusal(message: "That's a password field. Open0 never fills it in.") }
                guard AIElements.settable.contains(ref.node.role) else {
                    throw Refusal(message: "set_value is for text fields. Use press for a \(kind).")
                }
                var settable: DarwinBoolean = false
                guard AXUIElementIsAttributeSettable(ref.element, kAXValueAttribute as CFString, &settable) == .success,
                      settable.boolValue else {
                    throw Refusal(message: "That \(kind) can't be set. Click it and use type.")
                }
                let r = AXUIElementSetAttributeValue(ref.element, kAXValueAttribute as CFString, text as CFString)
                guard r == .success else { throw Refusal(message: Self.axFailure(r)) }
                what = "set the text of a \(kind) (\(text.count) characters)\(appName)"
            }

        case "click":
            var ref = a["element"] == nil ? nil : try element(a)
            if let r = ref, let why = AIGuard.refusal(pid: r.pid, blocked: blocked) { throw Refusal(message: why) }
            var (shot, p) = try await reachOrTarget(ref, a, blocked)
            if let why = await settled({ AIGuard.refusal(at: p, blocked: blocked) }) { throw Refusal(message: why) }
            // A click that would press Send, Buy or Delete, by element or by position.
            if let r = ref {
                if try await confirmSensitive(host, r.node, pid: r.pid) {
                    ref = try element(a)
                    (shot, p) = try await reach(ref!, blocked)
                }
            } else if host.settings.confirmButtons, let owner = AIGuard.windowOwner(at: p),
                      let hit = AXRead.sensitive(at: p, pid: owner, words: host.settings.sensitiveWords) {
                try await confirmSensitive(host, hit.node, pid: owner)
                if let why = await settled({ AIGuard.refusal(at: p, blocked: blocked) }) { throw Refusal(message: why) }
                // The screen may have changed while the person decided.
                guard AIGuard.windowOwner(at: p) == owner,
                      AXRead.sensitive(at: p, pid: owner, words: host.settings.sensitiveWords)?.label == hit.label else {
                    throw Refusal(message: "The screen changed while the person decided. Take a new screenshot.")
                }
            }
            let button: MouseButton
            switch a["button"]?.string ?? "left" {
            case "left": button = .left
            case "right": button = .right
            case "middle": button = .middle
            default: throw Refusal(message: "button must be left, right or middle.")
            }
            let count = min(max(a["count"]?.int ?? 1, 1), 3)
            let mods = try (a["modifiers"]?.array ?? []).map { v -> UInt16 in
                guard let n = v.string, let m = AIKeys.modifiers[n] else { throw Refusal(message: "Unknown modifier.") }
                return m
            }
            let n = shot.normalized(p)
            injector.displayID = shot.display
            var events: [InputEvent] = mods.map { .key(hidUsage: $0, down: true) } + [.pointerMove(x: n.x, y: n.y)]
            for i in 1...count { events += [.button(button, down: true, clickCount: i), .button(button, down: false, clickCount: i)] }
            events += mods.reversed().map { .key(hidUsage: $0, down: false) }
            send(events)
            what = "\(count == 2 ? "double-" : count == 3 ? "triple-" : "")\(button == .left ? "" : "\(button) ")clicked \(ref.map { "a \($0.node.kind)" } ?? "at \(Self.xy(a, "x", "y"))")\(Self.app(at: p))"
            shotDisplay = shot.display

        case "drag":
            let (shot, from) = try target(a, "from_x", "from_y")
            let (_, to) = try target(a, "to_x", "to_y")
            for p in [from, to] { if let why = await settled({ AIGuard.refusal(at: p, blocked: blocked) }) { throw Refusal(message: why) } }
            injector.displayID = shot.display
            let f = shot.normalized(from), t = shot.normalized(to)
            send([.pointerMove(x: f.x, y: f.y), .button(.left, down: true, clickCount: 1)])
            for i in 1...12 {
                try? await Task.sleep(for: .milliseconds(16))
                let k = Double(i) / 12
                send([.pointerMove(x: f.x + (t.x - f.x) * k, y: f.y + (t.y - f.y) * k)])
            }
            send([.button(.left, down: false, clickCount: 1)])
            what = "dragged from \(Self.xy(a, "from_x", "from_y")) to \(Self.xy(a, "to_x", "to_y"))\(Self.app(at: from))"
            shotDisplay = shot.display

        case "scroll":
            let ref = a["element"] == nil ? nil : try element(a)
            if let r = ref, let why = AIGuard.refusal(pid: r.pid, blocked: blocked) { throw Refusal(message: why) }
            let (shot, p) = try await reachOrTarget(ref, a, blocked)
            if let why = await settled({ AIGuard.refusal(at: p, blocked: blocked) }) { throw Refusal(message: why) }
            let dx = min(max(a["dx"]?.double ?? 0, -100), 100), dy = min(max(a["dy"]?.double ?? 0, -100), 100)
            let n = shot.normalized(p)
            injector.displayID = shot.display
            // Positive dy shows content further down: the fingers move up, so the injector's dy is negative.
            send([.pointerMove(x: n.x, y: n.y), .scroll(dx: -dx * Self.scrollLine, dy: -dy * Self.scrollLine, phase: .began),
                  .scroll(dx: 0, dy: 0, phase: .ended)])
            what = "scrolled \(Self.num(dx)), \(Self.num(dy)) lines \(ref.map { "over a \($0.node.kind)" } ?? "at \(Self.xy(a, "x", "y"))")\(Self.app(at: p))"
            shotDisplay = shot.display

        case "type":
            guard let text = a["text"]?.string else { throw Refusal(message: "text is required.") }
            guard text.count <= AIPolicy.maxTypeLength else { throw Refusal(message: "At most \(AIPolicy.maxTypeLength) characters per call.") }
            if a["element"] != nil {
                let ref = try element(a)
                if ref.node.secure { throw Refusal(message: "That's a password field. Open0 never types into it.") }
                if let why = AIGuard.refusal(pid: ref.pid, blocked: blocked) { throw Refusal(message: why) }
                // Keys go to the app in front: focusing a field in another app would type somewhere else.
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ref.pid else {
                    throw Refusal(message: "That element's app isn't in front, so typing would go elsewhere. Click it first.")
                }
                let r = AXUIElementSetAttributeValue(ref.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                guard r == .success else { throw Refusal(message: "Couldn't focus that element. Click it, then type.") }
                try? await Task.sleep(for: .milliseconds(150))
            }
            if let why = await settled({ AIGuard.typingRefusal(blocked: blocked) }) { throw Refusal(message: why) }
            send([.text(text)])
            // Never what was typed: it could be anything.
            what = "typed \(text.count) characters\(Self.frontApp)"

        case "key":
            guard let keys = a["keys"]?.string else { throw Refusal(message: "keys is required.") }
            if let why = await settled({ AIGuard.typingRefusal(blocked: blocked) }) { throw Refusal(message: why) }
            let combo: AIKeys.Combo
            do { combo = try AIKeys.parse(keys, layout: AIKeys.layoutKey(KeyStrokes.current())) } catch {
                throw Refusal(message: "Unknown key in “\(keys)”. Use names such as cmd, shift, option, control, return, escape, tab, space, up, f5, or one character.")
            }
            let times = min(max(a["repeat"]?.int ?? 1, 1), 20)
            send(Array(repeating: AIKeys.events(combo), count: times).flatMap { $0 })
            // Key names are logged; they are shortcuts, not text.
            what = "pressed \(keys.lowercased().prefix(40))\(times > 1 ? " ×\(times)" : "")\(Self.frontApp)"

        default:
            throw Refusal(message: "Unknown tool.")
        }

        policy.usedControl()
        lock.withLock { didControl = true }
        host.record(peer.name, what)
        var content: [MCPToolResult.Content] = [.text("Done: \(what).")]
        if a["screenshot_after"]?.bool == true {
            try? await Task.sleep(for: .milliseconds(250))     // let the app redraw
            content.insert(try Self.content(try await fullShot(host, display: shotDisplay).0, jpeg: false), at: 0)
        }
        return MCPToolResult(content: content)
    }

    private func send(_ events: [InputEvent]) {
        events.forEach(injector.handle)
        injector.waitUntilDone()
    }

    private func displayID(_ a: [String: JSONValue]) throws -> CGDirectDisplayID? {
        guard let v = a["display"] else { return nil }
        guard let n = v.int, n >= 0, n <= Int(UInt32.max) else { throw Refusal(message: "display must be an id from list_displays.") }
        return CGDirectDisplayID(n)
    }

    /// The screenshot the coordinates refer to, and the point they name.
    private func target(_ a: [String: JSONValue], _ xKey: String, _ yKey: String) throws -> (AIShot, CGPoint) {
        let display = try displayID(a) ?? CGMainDisplayID()
        guard let shot = shots[display] else { throw Refusal(message: "Take a screenshot of this display first: coordinates are pixels of it.") }
        guard CGDisplayBounds(display) == shot.bounds else {
            throw Refusal(message: "The display changed since your last screenshot. Take a new one.")
        }
        guard let x = a[xKey]?.double, let y = a[yKey]?.double, let p = shot.point(x: x, y: y) else {
            throw Refusal(message: "Give \(xKey) and \(yKey) inside your last screenshot (\(shot.width)×\(shot.height)), or element.")
        }
        return (shot, p)
    }

    // MARK: Clipboard

    private func clipboardRead() -> MCPToolResult {
        switch MacClipboard.read() {
        case .content(.text(let t)):
            host?.record(peer.name, "read the clipboard (\(t.count) characters)")
            return MCPToolResult(content: [.text(String(t.prefix(100_000)))])
        case .content(.png): return .error("The clipboard holds an image, which isn't returned.")
        case .files(let urls): return .error("The clipboard holds \(urls.count) file(s), which aren't returned.")
        case .content(.unavailable(let why)): return .error(why)
        }
    }

    private func clipboardWrite(_ a: [String: JSONValue]) -> MCPToolResult {
        guard let text = a["text"]?.string, text.count <= 100_000 else { return .error("text is required, at most 100,000 characters.") }
        MacClipboard.write(.text(text))
        host?.record(peer.name, "wrote the clipboard (\(text.count) characters)")
        return MCPToolResult(content: [.text("Done.")])
    }

    // MARK: Words for the log

    private static func num(_ v: Double) -> String { v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v) }
    private static func xy(_ a: [String: JSONValue], _ x: String, _ y: String) -> String {
        "\(num(a[x]?.double ?? 0)),\(num(a[y]?.double ?? 0))"
    }
    private static func rect(_ r: CGRect) -> String {
        "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))"
    }
    private static func app(at p: CGPoint) -> String {
        AIGuard.windowOwner(at: p).flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }.map { " in \($0)" } ?? ""
    }
    private static var frontApp: String {
        NSWorkspace.shared.frontmostApplication?.localizedName.map { " in \($0)" } ?? ""
    }
}
