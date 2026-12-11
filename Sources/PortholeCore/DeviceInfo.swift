// SPDX-License-Identifier: Apache-2.0
// What kind of device this is, for its icon and a line of text on the other end.
// Nothing that tells two devices of the same model apart.

import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

public struct DeviceInfo: Codable, Sendable, Hashable {
    /// A `Kind`, as text: a newer version may send one this version doesn't know.
    public var kind: String
    public var model: String?           // "MacBook Air", "iPhone 17 Pro"
    public var os: String?              // "macOS 27.2"

    public enum Kind: String, CaseIterable, Sendable {
        /// `pc` is Windows (Open0 for Windows), `linux` Open0 for Linux. Both send these from the Rust host.
        case macbook, macmini, macstudio, macpro, imac, mac, iphone, ipad, linux, pc
    }

    /// The system the other end runs, for wording and the shortcuts a session offers.
    public enum Platform: Sendable {
        case mac, windows, linux
        /// A kind this version doesn't know (a newer host, or one an older version saved blank).
        case other
    }

    public var platform: Platform {
        switch Kind(rawValue: kind) {
        case .macbook, .macmini, .macstudio, .macpro, .imac, .mac, .iphone, .ipad: .mac
        case .pc: .windows
        case .linux: .linux
        case nil: .other
        }
    }

    public init(kind: Kind, model: String?, os: String?) {
        self.kind = kind.rawValue
        self.model = model
        self.os = os
    }

    public var symbol: String {
        switch Kind(rawValue: kind) {
        case .macbook: "macbook"
        case .macmini: "macmini"
        case .macstudio: "macstudio"
        case .macpro: "macpro.gen3"
        case .iphone: "iphone"
        case .ipad: "ipad"
        case .pc: "pc"
        case .imac, .mac, .linux, nil: "desktopcomputer"
        }
    }

    /// "MacBook Air · macOS 27.2"
    public var summary: String? {
        let parts = [model, os].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The same, safe to show and store: it comes from the other end.
    public var checked: DeviceInfo {
        var d = self
        d.kind = Kind(rawValue: kind)?.rawValue ?? ""
        d.model = model.flatMap(Self.clean)
        d.os = os.flatMap(Self.clean)
        return d
    }

    private static func clean(_ s: String) -> String? {
        let ok = s.unicodeScalars.prefix(200).filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || " -.,()".unicodeScalars.contains($0)) }
        let t = String(String(String.UnicodeScalarView(ok)).prefix(40)).trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    // Apple platforms only. Linux builds the decoding part, for the fuzz target in Fuzz/.
    #if canImport(UniformTypeIdentifiers)
    /// From a model code: "Mac16,12" or "iPhone18,1".
    public static func describe(code: String) -> (kind: Kind, model: String?) {
        let type = UTType(tag: code, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil)
        // An unknown code gives a made-up type, with no name.
        let known = type.flatMap { $0.isDynamic ? nil : $0 }
        let ids = [code.lowercased()] + (known.map { t in
            ([t] + t.supertypes).map(\.identifier).compactMap { $0.components(separatedBy: "com.apple.").last?.lowercased() }
        } ?? [])
        for (prefix, kind) in [("macbook", Kind.macbook), ("macmini", .macmini), ("macstudio", .macstudio), ("macpro", .macpro),
                               ("imac", .imac), ("iphone", .iphone), ("ipad", .ipad)] where ids.contains(where: { $0.hasPrefix(prefix) }) {
            return (kind, known?.localizedDescription)
        }
        if ids.contains("mac.laptop") { return (.macbook, known?.localizedDescription) }
        return (.mac, nil)
    }

    public static let current: DeviceInfo = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        #if os(macOS)
        let (kind, model) = describe(code: sysctl("hw.model") ?? "")
        return DeviceInfo(kind: kind, model: model, os: "macOS \(version)").checked
        #else
        let code = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? sysctl("hw.machine") ?? ""
        let (kind, model) = describe(code: code)
        let pad = kind == .ipad
        return DeviceInfo(kind: pad ? .ipad : .iphone, model: model ?? (pad ? "iPad" : "iPhone"), os: "\(pad ? "iPadOS" : "iOS") \(version)").checked
        #endif
    }()

    private static func sysctl(_ name: String) -> String? {
        var n = 0
        guard sysctlbyname(name, nil, &n, nil, 0) == 0, n > 1 else { return nil }
        var b = [CChar](repeating: 0, count: n)
        guard sysctlbyname(name, &b, &n, nil, 0) == 0 else { return nil }
        return String(cString: b)
    }
    #endif
}
