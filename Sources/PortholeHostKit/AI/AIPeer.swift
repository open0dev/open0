// SPDX-License-Identifier: Apache-2.0
// Who is on the other end of the AI socket: the same user, and which app started the relay.
// The name is a label for the person at the Mac, not proof (docs/AI-CONNECTOR.md §3).

import AppKit
import Darwin
import Foundation
import Security

public struct AIPeer: Sendable, Equatable {
    /// What "Always Allow" is remembered by: "team:TEAMID:identifier" when signed with a team, else "path:/path".
    public var id: String
    /// "Claude", "Terminal", or an executable name.
    public var name: String
    /// The chain that led here, nearest app first, for the prompt: "claude in Terminal".
    public var detail: String
    public var pid: pid_t
}

enum AIPeerLookup {
    /// Processes that only pass the connection on. Skipped when looking for the app that asked.
    static let passThrough: Set<String> = ["open0-relay", "open0-host", "sh", "bash", "zsh", "dash", "fish", "env", "login",
                                           "sudo", "launchd", "nohup", "timeout", "caffeinate", "script", "tmux", "screen"]

    /// The peer's user, which must be this user, and its process ID.
    static func credentials(_ fd: Int32) -> (uid: uid_t, pid: pid_t)? {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else { return nil }
        return (uid, pid)
    }

    static func identify(pid: pid_t) -> AIPeer {
        var chain: [(pid: pid_t, path: String)] = []
        var p = pid
        for _ in 0..<12 {
            guard p > 1, let path = executablePath(p) else { break }
            chain.append((p, path))
            guard let parent = parentPID(p), parent != p else { break }
            p = parent
        }
        // The first process that isn't a relay or a shell is the one that asked.
        let asker = chain.first { !passThrough.contains(URL(fileURLWithPath: $0.path).lastPathComponent) } ?? chain.first
        guard let asker else { return AIPeer(id: "pid:\(pid)", name: "Unknown app", detail: "", pid: pid) }
        let app = appBundle(asker.path)
        let name = app.flatMap(displayName) ?? URL(fileURLWithPath: asker.path).lastPathComponent
        // The app it runs in, when that's a different one (a command-line tool in Terminal, say).
        let host = chain.drop { $0.pid != asker.pid }.dropFirst()
            .lazy.compactMap { appBundle($0.path) }.first { $0 != app }.flatMap(displayName)
        let detail = host.map { "\(name) in \($0)" } ?? name
        return AIPeer(id: identity(app?.path ?? asker.path), name: name, detail: detail, pid: asker.pid)
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return n > 0 ? String(cString: buffer) : nil
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// The outermost .app around an executable, if any.
    static func appBundle(_ path: String) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let i = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return URL(fileURLWithPath: parts[...i].joined(separator: "/"))
    }

    static func displayName(_ app: URL) -> String? {
        let b = Bundle(url: app)
        return (b?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (b?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? app.deletingPathExtension().lastPathComponent
    }

    /// The code-signing identity of an app or executable on disk, checked to be intact.
    static func identity(_ path: String) -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
              // Resources aren't hashed: a big app would take seconds. The code signature itself is checked.
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), nil) == errSecSuccess
        else { return "path:" + path }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any], let identifier = dict[kSecCodeInfoIdentifier as String] as? String,
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty else { return "path:" + path }
        return "team:\(team):\(identifier)"
    }
}
