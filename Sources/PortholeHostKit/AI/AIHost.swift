// SPDX-License-Identifier: Apache-2.0
// AI apps on this Mac: a Unix socket (0600, this user only) that speaks MCP, one connection in control at a time,
// consent from the person at the Mac, and every action in the audit log. No network listener.
// See docs/AI-CONNECTOR.md.

import AppKit
import Darwin
import Foundation
import PortholeCore

/// "Claude wants to control this Mac's mouse and keyboard." Answer with `HostServer.answerAI`.
public struct AIRequest: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public var peer: AIPeer
    public var scope: AIScope
    /// What the client called itself in `initialize`. Only a label.
    public var says: String?
}

/// A yes/no question from an AI app (`ask_person`). Answer with `HostServer.answerAIQuestion`.
public struct AIQuestion: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public var peer: AIPeer
    /// The app's own words. Shown as they are, never acted on. When `byOpen0`, Open0's words.
    public var text: String
    /// Open0 asks before the app presses a button such as Send (`AISettings.confirmButtons`), not the app.
    public var byOpen0 = false
}

/// The connected AI app, for the bar, the menu and the log.
public struct AIStatus: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var peer: AIPeer
    public var says: String?
    public var startedAt: Date
    /// It has used the mouse or keyboard in this connection.
    public var controlling: Bool
    /// A device is connected, so AI input waits.
    public var paused: Bool
}

final class AIHost: @unchecked Sendable {
    static let consentTimeout: TimeInterval = 120
    let socketURL: URL
    private let store: HostStore
    private let emit: @Sendable (HostEvent) -> Void
    /// A device is controlling the screen: it wins, AI input waits.
    let phoneInControl: @Sendable () -> Bool
    let version: String
    let watch = AIWatch()

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var connections: [UUID: AIConnection] = [:]
    /// The one connection that may act; others get "in use".
    private var active: AIConnection?
    private var pending: (request: AIRequest, answer: CheckedContinuation<AIConsent, Never>)?
    private var asking: (question: AIQuestion, answer: CheckedContinuation<Bool?, Never>)?
    /// Also shows consent prompts and questions on the devices the person chose.
    let approvals: ApprovalHub
    /// Apps stopped by the person: "Always" doesn't cover them until the person allows them again.
    private var stopped: Set<String> = []

    init(directory: URL, store: HostStore, approvals: ApprovalHub = ApprovalHub(), phoneInControl: @escaping @Sendable () -> Bool,
         emit: @escaping @Sendable (HostEvent) -> Void) {
        self.approvals = approvals
        socketURL = directory.appendingPathComponent("ai.sock")
        self.store = store
        self.phoneInControl = phoneInControl
        self.emit = emit
        version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    var settings: AISettings { store.snapshot.settings.ai }
    var isListening: Bool { lock.withLock { listenFD >= 0 } }

    // MARK: Socket

    func start() throws {
        guard lock.withLock({ listenFD < 0 }) else { return }
        let path = socketURL.path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < capacity else { throw WireError.unexpected("The path for Open0's AI socket is too long.") }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Created 0600 from the start, not chmod-ed afterwards.
        let old = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard bound == 0, listen(fd, 4) == 0 else {
            let e = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "app.porthole.ai.accept"))
        src.setEventHandler { [weak self] in self?.acceptAll(fd) }
        src.setCancelHandler { close(fd) }
        lock.withLock { listenFD = fd; source = src }
        src.resume()
        hostLog("AI socket listening")
    }

    func stop() {
        let (src, all) = lock.withLock { () -> (DispatchSourceRead?, [AIConnection]) in
            defer { source = nil; listenFD = -1 }
            return (source, Array(connections.values))
        }
        src?.cancel()
        unlink(socketURL.path)
        all.forEach { $0.close() }
    }

    private func acceptAll(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            // Accepted sockets inherit the listener's O_NONBLOCK on macOS; the connection reads blocking.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard let cred = AIPeerLookup.credentials(client), cred.uid == getuid() else {
                close(client)
                emit(.refused("An AI connection from another user"))
                continue
            }
            let peer = AIPeerLookup.identify(pid: cred.pid)
            let conn = AIConnection(fd: client, peer: peer, host: self)
            let first = lock.withLock { () -> Bool in
                connections[conn.id] = conn
                if active == nil { active = conn; return true }
                return false
            }
            if first { started(conn) }
            conn.run()
        }
    }

    private func started(_ conn: AIConnection) {
        store.update { state in
            if let i = state.aiApps.firstIndex(where: { $0.id == conn.peer.id }) { state.aiApps[i].lastUsed = Date() }
        }
        if settings.allowControl { watch.start() }
        emit(.aiStarted(conn.status))
    }

    func ended(_ conn: AIConnection) {
        let (wasActive, waiting, question, next) = lock.withLock {
            () -> (Bool, CheckedContinuation<AIConsent, Never>?, CheckedContinuation<Bool?, Never>?, AIConnection?) in
            connections[conn.id] = nil
            guard active === conn else { return (false, nil, nil, nil) }
            // The next app still connected, if any, gets its turn.
            active = connections.values.min { $0.connectedAt < $1.connectedAt }
            defer { pending = nil; asking = nil }
            return (true, pending?.answer, asking?.answer, active)
        }
        waiting?.resume(returning: .deny)
        question?.resume(returning: nil)
        guard wasActive else { return }
        watch.stop()
        emit(.aiEnded(conn.status))
        if let next { started(next) }
        emit(.stateChanged)
    }

    func isActive(_ conn: AIConnection) -> Bool { lock.withLock { active === conn } }
    var activeName: String? { lock.withLock { active?.peer.name } }

    // MARK: State for the app

    var status: AIStatus? { lock.withLock { active }?.status }
    var request: AIRequest? { lock.withLock { pending?.request } }
    var question: AIQuestion? { lock.withLock { asking?.question } }

    /// "Always Allow" for this app, unless the person stopped it since.
    func remembered(_ peer: AIPeer) -> AIApp? {
        guard !lock.withLock({ stopped.contains(peer.id) }) else { return nil }
        return store.snapshot.aiApps.first { $0.id == peer.id }
    }

    // MARK: Consent

    func ask(_ conn: AIConnection, _ scope: AIScope) async -> AIConsent {
        let request = AIRequest(peer: conn.peer, scope: scope, says: conn.says)
        let answer = await withCheckedContinuation { (c: CheckedContinuation<AIConsent, Never>) in
            let previous = lock.withLock { () -> CheckedContinuation<AIConsent, Never>? in
                defer { pending = (request, c) }
                return pending?.answer
            }
            previous?.resume(returning: .deny)
            emit(.aiRequested(request))
            // A device can say yes for this time only. "Always" is a choice made at the Mac.
            approvals.open(ApprovalRequest(id: request.id.uuidString, kind: .aiAccess, from: conn.peer.name, scope: scope.rawValue,
                                           secondsLeft: Int(Self.consentTimeout)),
                           deadline: Date().addingTimeInterval(Self.consentTimeout)) { [weak self] allow in
                self?.answer(request, allow ? .once : .deny)
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.consentTimeout))
                self?.answer(request, .deny)
            }
        }
        approvals.close(request.id.uuidString)
        record(conn.peer.name, answer == .deny ? "not allowed to \(scope.phrase)"
               : "allowed to \(scope.phrase)\(answer == .always ? " (always)" : " (this time)")")
        if answer != .deny { lock.withLock { _ = stopped.remove(conn.peer.id) } }
        if answer == .always {
            store.update { state in
                if let i = state.aiApps.firstIndex(where: { $0.id == conn.peer.id }) {
                    state.aiApps[i].scopes.insert(scope)
                    state.aiApps[i].name = conn.peer.name
                } else {
                    state.aiApps.append(AIApp(id: conn.peer.id, name: conn.peer.name, scopes: [scope], allowedAt: Date(), lastUsed: Date()))
                }
            }
        }
        if scope == .control, answer != .deny, settings.allowControl { watch.start() }
        emit(.stateChanged)
        return answer
    }

    func answer(_ request: AIRequest, _ consent: AIConsent) {
        let c = lock.withLock { () -> CheckedContinuation<AIConsent, Never>? in
            guard pending?.request.id == request.id else { return nil }
            defer { pending = nil }
            return pending?.answer
        }
        c?.resume(returning: consent)
    }

    // MARK: Questions (`ask_person`)

    /// Asks the person yes or no, at the Mac and on the devices they chose. Nil: nobody answered in time,
    /// or a newer question replaced it.
    func askPerson(_ conn: AIConnection, _ text: String) async -> Bool? {
        let answer = await askQuestion(AIQuestion(peer: conn.peer, text: String(text.prefix(ApprovalRequest.maxQuestion))))
        // The log keeps that a question was asked and how it ended, never its words.
        record(conn.peer.name, "asked the person a question: " + (answer.map { $0 ? "yes" : "no" } ?? "no answer"))
        return answer
    }

    /// Open0's own check before an AI presses a sensitive button: at the Mac and on the chosen devices.
    /// True only on the person's yes. The log gets the kind and app, never the label.
    func confirmPress(_ peer: AIPeer, label: String, kind: String, app: String?) async -> Bool {
        let place = app.map { " in \($0)" } ?? ""
        let text = "Open0 checks first: let \(peer.name) press the \(kind) \u{201C}\(AIElements.clip(label, 60))\u{201D}\(place)?"
        let answer = await askQuestion(AIQuestion(peer: peer, text: String(text.prefix(ApprovalRequest.maxQuestion)), byOpen0: true))
        record(peer.name, "Open0 asked before it pressed a sensitive \(kind)\(place): "
               + (answer.map { $0 ? "allowed" : "not allowed" } ?? "no answer, not pressed"))
        return answer == true
    }

    private func askQuestion(_ question: AIQuestion) async -> Bool? {
        let answer = await withCheckedContinuation { (c: CheckedContinuation<Bool?, Never>) in
            let previous = lock.withLock { () -> CheckedContinuation<Bool?, Never>? in
                defer { asking = (question, c) }
                return asking?.answer
            }
            previous?.resume(returning: nil)
            emit(.aiAsked(question))
            approvals.open(ApprovalRequest(id: question.id.uuidString, kind: .question, from: question.peer.name, question: question.text,
                                           secondsLeft: Int(Self.consentTimeout)),
                           deadline: Date().addingTimeInterval(Self.consentTimeout)) { [weak self] yes in
                self?.answer(question, yes)
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.consentTimeout))
                self?.answer(question, nil)
            }
        }
        approvals.close(question.id.uuidString)
        emit(.stateChanged)
        return answer
    }

    func answer(_ question: AIQuestion, _ yes: Bool?) {
        let c = lock.withLock { () -> CheckedContinuation<Bool?, Never>? in
            guard asking?.question.id == question.id else { return nil }
            defer { asking = nil }
            return asking?.answer
        }
        c?.resume(returning: yes)
    }

    // MARK: Stop

    /// The kill switch: ends the connection, lets go of every key and button, and needs the person's Allow again.
    func stopActive() {
        let conn = lock.withLock { () -> AIConnection? in
            if let a = active { stopped.insert(a.peer.id) }
            return active
        }
        guard let conn else { return }
        record(conn.peer.name, "stopped by the person at the Mac")
        conn.close()
    }

    /// A device took over the screen: let go of everything, so nothing stays pressed.
    func phoneTookOver() {
        lock.withLock { active }?.releaseInput()
        emit(.stateChanged)
    }

    /// Control was switched off: let go at once. The next control call is refused.
    func controlTurnedOff() {
        lock.withLock { active }?.releaseInput()
        watch.stop()
    }

    func forget(appID: String) {
        store.update { $0.aiApps.removeAll { $0.id == appID } }
    }

    func record(_ name: String, _ what: String) {
        emit(.aiAction(name: name, what: what))
    }
}
