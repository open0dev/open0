// SPDX-License-Identifier: Apache-2.0
// Versions of Porthole and its releases on GitHub.

import Foundation

public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    public let parts: [Int]
    /// The release candidate number of "0.5.0-rc1"; nil for a final release.
    public let candidate: Int?
    /// "0.2.1", "v0.2.1" or a release candidate like "v0.5.0-rc1"; nil for anything else.
    public init?(_ text: String) {
        var t = text.hasPrefix("v") ? Substring(text.dropFirst()) : Substring(text)
        var rc: Int?
        if let dash = t.firstIndex(of: "-") {
            let tail = t[t.index(after: dash)...]
            guard tail.hasPrefix("rc") else { return nil }
            let n = tail.dropFirst(2)
            guard !n.isEmpty, n.count < 4, n.allSatisfy({ $0.isASCII && $0.isNumber }), let c = Int(n), c > 0 else { return nil }
            rc = c
            t = t[..<dash]
        }
        let p = t.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(p.count) else { return nil }
        var out: [Int] = []
        for s in p {
            guard !s.isEmpty, s.count < 10, s.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(s) else { return nil }
            out.append(n)
        }
        parts = out
        candidate = rc
    }
    public var isCandidate: Bool { candidate != nil }
    private func at(_ i: Int) -> Int { i < parts.count ? parts[i] : 0 }
    /// A release candidate comes before its final release: 0.5.0-rc1 < 0.5.0-rc2 < 0.5.0.
    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<4 where a.at(i) != b.at(i) { return a.at(i) < b.at(i) }
        switch (a.candidate, b.candidate) {
        case let (x?, y?): return x < y
        case (_?, nil): return true
        default: return false
        }
    }
    public static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }
    public var description: String {
        parts.map(String.init).joined(separator: ".") + (candidate.map { "-rc\($0)" } ?? "")
    }
}

public struct GitHubRelease: Decodable, Sendable {
    public struct Asset: Decodable, Sendable {
        public var name: String
        public var browser_download_url: String
    }
    public var tag_name: String
    public var draft: Bool
    public var assets: [Asset]

    public static let repository = "open0dev/open0"
    /// Where a release may live: the repo moved here from h4ux/open0, whose address GitHub redirects.
    public static let repositories = [repository, "h4ux/open0"]
    public static let list = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=20")!
    public static let page = URL(string: "https://github.com/\(repository)/releases")!

    /// The newest release with a Mac app, and where to get it. Release candidates count only with `candidates`.
    public static func newest(in releases: [GitHubRelease], candidates: Bool = false) -> (version: AppVersion, download: URL)? {
        releases.compactMap { r -> (version: AppVersion, download: URL)? in
            guard !r.draft, let v = AppVersion(r.tag_name), candidates || !v.isCandidate else { return nil }
            let expected = repositories.map { "https://github.com/\($0)/releases/download/\(r.tag_name)/Open0-\(v)-mac.zip" }
            guard let found = r.assets.first(where: { expected.contains($0.browser_download_url) }),
                  let u = URL(string: found.browser_download_url) else { return nil }
            return (version: v, download: u)
        }.max { $0.version < $1.version }
    }
}
