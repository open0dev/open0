// SPDX-License-Identifier: Apache-2.0
// `open0-host mcp`: what an MCP client starts. It pipes stdin and stdout to the Open0 host's AI socket and knows
// nothing about MCP, so the tools, the policy and the person's consent all stay in the host (docs/AI-CONNECTOR.md §1).

import Darwin
import Foundation

public enum AIRelay {
    /// Where the host listens. Same folder as host.json, kept under the old name after the rename to Open0.
    public static var defaultSocketPath: String {
        if let dir = HostStore.overrideDirectory { return dir.appendingPathComponent("ai.sock").path }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Porthole/ai.sock").path
    }

    static let notRunning = "Open0 isn't running on this Mac, or AI access is off. Open Open0 › Settings › AI and turn on "
        + "“Let AI apps on this Mac use Open0”. Get Open0 at https://open0.dev"

    /// Runs until either side closes. Never returns.
    public static func run(socketPath: String = defaultSocketPath) -> Never {
        signal(SIGPIPE, SIG_IGN)
        guard let sock = connect(socketPath) else { answerNotRunning() }
        Thread.detachNewThread {
            pump(from: STDIN_FILENO, to: sock)
            shutdown(sock, SHUT_WR)          // the client is done asking; answers may still come
        }
        pump(from: sock, to: STDOUT_FILENO)
        exit(0)
    }

    static func connect(_ path: String) -> Int32? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { close(fd); return nil }
        return fd
    }

    static func pump(from: Int32, to: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(from, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return }
            var offset = 0
            while offset < n {
                let w = buffer.withUnsafeBytes { write(to, $0.baseAddress! + offset, n - offset) }
                if w < 0, errno == EINTR { continue }
                guard w > 0 else { return }
                offset += w
            }
        }
    }

    /// No host: answer every request with an error that says what to do, so the client can show it.
    static func answerNotRunning() -> Never {
        FileHandle.standardError.write(Data((notRunning + "\n").utf8))
        while let line = readLine() {
            guard let data = line.data(using: .utf8), let message = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let id = message["id"], id != .null, message["method"] != nil else { continue }
            let reply: JSONValue = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": .string(notRunning)]]
            if let out = try? JSONEncoder().encode(reply) {
                FileHandle.standardOutput.write(out + Data([0x0A]))
            }
        }
        exit(0)
    }
}
