// SPDX-License-Identifier: Apache-2.0
// A Model Context Protocol server over newline-delimited JSON-RPC 2.0 (the MCP stdio transport).
// It knows nothing about the Mac: tools come from an MCPToolProvider. See docs/AI-CONNECTOR.md.

import Foundation

public struct MCPTool: Sendable {
    public var name: String
    public var title: String
    public var description: String
    public var inputSchema: JSONValue
    public var readOnly: Bool
    public var destructive: Bool
    public var idempotent: Bool

    public init(name: String, title: String, description: String, inputSchema: JSONValue,
                readOnly: Bool, destructive: Bool = false, idempotent: Bool = false) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
    }

    var json: JSONValue {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": [
                "title": .string(title),
                "readOnlyHint": .bool(readOnly),
                "destructiveHint": .bool(!readOnly && destructive),
                "idempotentHint": .bool(idempotent),
                "openWorldHint": false,
            ],
        ]
    }
}

public struct MCPToolResult: Sendable {
    public enum Content: Sendable, Equatable {
        case text(String)
        case image(Data, mimeType: String)
    }
    public var content: [Content]
    public var structured: JSONValue?
    public var isError: Bool

    public init(content: [Content], structured: JSONValue? = nil, isError: Bool = false) {
        self.content = content
        self.structured = structured
        self.isError = isError
    }

    public static func error(_ message: String) -> MCPToolResult { MCPToolResult(content: [.text(message)], isError: true) }

    var json: JSONValue {
        var o: [String: JSONValue] = [
            "content": .array(content.map {
                switch $0 {
                case .text(let t): return ["type": "text", "text": .string(t)]
                case .image(let d, let mime): return ["type": "image", "data": .string(d.base64EncodedString()), "mimeType": .string(mime)]
                }
            }),
            "isError": .bool(isError),
        ]
        if let structured { o["structuredContent"] = structured }
        return .object(o)
    }
}

public protocol MCPToolProvider: AnyObject, Sendable {
    var tools: [MCPTool] { get }
    func call(_ name: String, arguments: [String: JSONValue]) async -> MCPToolResult
}

public final class MCPServer: @unchecked Sendable {
    /// Newest first. A client asking for one we don't know gets the first.
    public static let protocolVersions = ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26"]
    /// Longer lines are refused before they are parsed.
    public static let maxLineBytes = 1 << 20

    public struct ClientInfo: Sendable, Equatable { public var name: String; public var version: String }

    /// Weak: the provider usually owns this server.
    private weak var provider: MCPToolProvider?
    private var tools: [MCPTool] { provider?.tools ?? [] }
    private let version: String
    private let instructions: String
    private let send: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var running: [String: Task<Void, Never>] = [:]
    private var _client: ClientInfo?
    /// What the client said it is, in `initialize`. Only a label: anything can say anything.
    public var client: ClientInfo? { lock.withLock { _client } }
    /// Tool calls run one at a time, in order, so input arrives in the order it was asked for.
    private let turn = AsyncTurn()

    /// `send` gets one JSON message per call, without the newline, from any thread, one call at a time per message.
    public init(provider: MCPToolProvider, version: String, instructions: String, send: @escaping @Sendable (Data) -> Void) {
        self.provider = provider
        self.version = version
        self.instructions = instructions
        self.send = send
    }

    /// One line from the client (without the newline).
    public func receive(_ line: Data) {
        guard line.count <= Self.maxLineBytes else { return reply(.null, error: (-32600, "Message too large")) }
        guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { return }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: line) else {
            return reply(.null, error: (-32700, "Parse error"))
        }
        guard let object = message.object, object["jsonrpc"]?.string == "2.0" else {
            return reply(.null, error: (-32600, "Invalid request"))
        }
        let id = object["id"]
        guard let method = object["method"]?.string else { return }   // a response from the client: we never ask, so ignore it
        let params = object["params"]?.object ?? [:]

        guard let id, id != .null else { return notification(method, params) }
        guard id.string != nil || id.int != nil else { return reply(.null, error: (-32600, "Invalid request id")) }

        switch method {
        case "initialize": reply(id, result: initialize(params))
        case "ping": reply(id, result: [:])
        case "tools/list": reply(id, result: ["tools": .array(tools.map(\.json))])
        case "tools/call":
            guard let name = params["name"]?.string else { return reply(id, error: (-32602, "Missing tool name")) }
            guard tools.contains(where: { $0.name == name }) else { return reply(id, error: (-32602, "Unknown tool: \(name)")) }
            let arguments = params["arguments"]?.object ?? [:]
            let key = Self.key(id)
            // Held until the task is recorded, so it can't finish before it's known to be running.
            lock.lock()
            defer { lock.unlock() }
            running[key] = Task { [weak self, provider, turn] in
                var result = MCPToolResult.error("Cancelled")
                await turn.take {
                    guard !Task.isCancelled, let provider else { return }
                    result = await provider.call(name, arguments: arguments)
                }
                guard let self else { return }
                // A cancelled request gets no answer (MCP cancellation).
                let wasRunning = self.lock.withLock { self.running.removeValue(forKey: key) != nil }
                if wasRunning, !Task.isCancelled { self.reply(id, result: result.json) }
            }
        default:
            reply(id, error: (-32601, "Method not found: \(method)"))
        }
    }

    /// The connection is gone: stop whatever is still running.
    public func close() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in defer { running.removeAll() }; return Array(running.values) }
        tasks.forEach { $0.cancel() }
    }

    private func notification(_ method: String, _ params: [String: JSONValue]) {
        guard method == "notifications/cancelled", let id = params["requestId"] else { return }
        let task = lock.withLock { running.removeValue(forKey: Self.key(id)) }
        task?.cancel()
    }

    private func initialize(_ params: [String: JSONValue]) -> JSONValue {
        if let info = params["clientInfo"]?.object {
            let c = ClientInfo(name: String((info["name"]?.string ?? "").prefix(80)), version: String((info["version"]?.string ?? "").prefix(40)))
            lock.withLock { _client = c }
        }
        let asked = params["protocolVersion"]?.string
        let version = asked.flatMap { Self.protocolVersions.contains($0) ? $0 : nil } ?? Self.protocolVersions[0]
        return [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": "open0", "title": "Open0", "version": .string(self.version)],
            "instructions": .string(instructions),
        ]
    }

    private static func key(_ id: JSONValue) -> String {
        if let s = id.string { return "s:" + s }
        return "n:\(id.int ?? 0)"
    }

    private func reply(_ id: JSONValue, result: JSONValue) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func reply(_ id: JSONValue, error: (code: Int, message: String)) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(error.code)), "message": .string(error.message)]])
    }

    private func write(_ message: JSONValue) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(message) else { return }
        send(data)
    }
}
