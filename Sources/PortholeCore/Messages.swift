// SPDX-License-Identifier: Apache-2.0
// Control messages (JSON payloads).

import Foundation

public enum ConnectionMode: String, Codable, Sendable {
    case tailscale
    case tailcat
}

/// One session is one kind: a screen session carries no terminal, and the reverse.
public enum SessionKind: String, Codable, Sendable, CaseIterable {
    case screen
    case terminal
    /// Questions the Mac's person can answer from this device (docs/PROTOCOL.md). No video, no input, no shell.
    case approve
}

public struct TerminalSize: Codable, Sendable, Equatable {
    public var cols: Int
    public var rows: Int
    public init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }
    /// The same size, forced into a range every shell can handle.
    public var clamped: TerminalSize { TerminalSize(cols: min(max(cols, 10), 500), rows: min(max(rows, 4), 300)) }
}

public struct TerminalExit: Codable, Sendable {
    public var code: Int32
    public init(code: Int32) { self.code = code }
}

// MARK: Handshake

public struct Hello: Codable, Sendable {
    public var protocolVersion: Int
    /// Set for Tailcat-paired devices. Over Tailscale the tailnet ACL is the
    /// gate, so a device may connect without ever pairing (deviceID = nil).
    public var deviceID: String?
    public var deviceName: String
    /// Probe only: authenticate and return AuthOK (Mac name/ID), no session.
    public var probe: Bool?
    /// Nil = screen.
    public var kind: SessionKind?
    public var terminalSize: TerminalSize?
    /// With `probe`, over Tailscale: also name your other Macs on the tailnet.
    public var findMacs: Bool?
    public var device: DeviceInfo?
    /// 32 random bytes the Mac signs in `AuthOK.hostProof`.
    public var hostNonce: Data?
    /// Stable for this install of the app (derived from its device key, never the key itself).
    /// Over Tailscale the Mac remembers which devices its person allowed by this, together with the Tailscale login.
    public var installID: String?
    /// The client understands `waiting` and will wait for the Mac's person to answer.
    public var canWait: Bool?
    /// The client can take part in calls (docs/VIDEO-CALL.md). A host sends no invite to a client that didn't say so.
    public var acceptsCalls: Bool?
    /// The client puts large messages back together from `fragment` pieces, so the host may split them.
    public var acceptsFragments: Bool?
    public init(protocolVersion: Int = portholeProtocolVersion, deviceID: String?, deviceName: String, probe: Bool? = nil,
                kind: SessionKind? = nil, terminalSize: TerminalSize? = nil, findMacs: Bool? = nil,
                device: DeviceInfo? = nil, hostNonce: Data? = nil, installID: String? = nil, canWait: Bool? = nil) {
        self.installID = installID
        self.canWait = canWait
        self.hostNonce = hostNonce
        self.device = device
        self.findMacs = findMacs
        self.kind = kind
        self.terminalSize = terminalSize
        self.protocolVersion = protocolVersion
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.probe = probe
    }
}

public struct Challenge: Codable, Sendable {
    public var protocolVersion: Int
    public var hostName: String
    public var nonce: Data      // 32 random bytes
    public init(protocolVersion: Int = portholeProtocolVersion, hostName: String, nonce: Data) {
        self.protocolVersion = protocolVersion
        self.hostName = hostName
        self.nonce = nonce
    }
}

public struct Auth: Codable, Sendable {
    public var deviceID: String
    public var mac: Data        // HMAC-SHA256(deviceSecret, nonce || context)
    public init(deviceID: String, mac: Data) {
        self.deviceID = deviceID
        self.mac = mac
    }
}

public struct AuthOK: Codable, Sendable {
    public var hostID: String
    public var hostName: String
    public var via: ConnectionMode
    /// How the host identified you (e.g. "you@example.com · iPhone"), for display.
    public var peerDescription: String?
    public var displays: [DisplayInfo]
    /// Tailcat only: days without use before the host removes this device. Nil or 0 = never.
    public var autoRevokeDays: Int?
    /// The host can use a `pushGrant`.
    public var acceptsPush: Bool?
    /// The kind of session the host opened. A client that asked for a terminal must check it:
    /// hosts from before terminals leave it out and open the screen.
    public var kind: SessionKind?
    /// The host can change picture quality during the session.
    public var acceptsQuality: Bool?
    /// Whether this build of the host can open a terminal at all, allowed or not.
    /// Nil = a host from before this was reported.
    public var hostsTerminal: Bool?
    /// Answer to `findMacs`.
    public var macs: [TailnetMac]?
    /// Probe answer only: the Mac's person hasn't allowed this device yet; a session will ask them.
    public var needsApproval: Bool?
    /// Probe answer only: permissions Open0 lacks on the Mac, so it can't show ("screenRecording") or control ("accessibility").
    public var missingPermissions: [String]?
    /// The host says when it is locked and can log in with a password the device sealed for it.
    public var acceptsUnlock: Bool?
    /// The host's clipboard can be read and set, and files can be sent.
    public var acceptsClipboard: Bool?
    /// The host can send what it plays.
    public var acceptsAudio: Bool?
    /// The host answers `selectDisplay`. `displays` then lists every display and `display` the one shown.
    public var acceptsDisplays: Bool?
    public var display: UInt32?
    /// The host can change a display's size to suit the client.
    public var acceptsFit: Bool?
    /// The host can leave its pointer out of the picture (`PointerRequest`).
    public var acceptsPointer: Bool?
    /// What the host is.
    public var device: DeviceInfo?
    /// The Mac's public signing key, and its signature over `Hello.hostNonce` (see `HostProof`).
    public var hostKey: Data?
    public var hostProof: Data?
    /// The host can take part in calls: a person is there to answer (the app, not the CLI).
    public var acceptsCalls: Bool?
    /// The host puts large messages back together from `fragment` pieces, so the client may split them.
    public var acceptsFragments: Bool?
    public init(hostID: String, hostName: String, via: ConnectionMode, peerDescription: String?, displays: [DisplayInfo],
                autoRevokeDays: Int? = nil, acceptsPush: Bool? = nil, kind: SessionKind? = nil, acceptsQuality: Bool? = nil,
                hostsTerminal: Bool? = nil, macs: [TailnetMac]? = nil, acceptsUnlock: Bool? = nil) {
        self.acceptsUnlock = acceptsUnlock
        self.macs = macs
        self.hostsTerminal = hostsTerminal
        self.acceptsQuality = acceptsQuality
        self.hostID = hostID
        self.hostName = hostName
        self.via = via
        self.peerDescription = peerDescription
        self.displays = displays
        self.autoRevokeDays = autoRevokeDays
        self.acceptsPush = acceptsPush
        self.kind = kind
    }
}

/// A Mac on the tailnet, which may or may not run Porthole.
public struct TailnetMac: Codable, Sendable, Equatable {
    public var name: String             // "studio.example.ts.net"
    public init(name: String) { self.name = name }
    /// A DNS name and nothing else: no port, path or address.
    public static func isValidName(_ s: String) -> Bool {
        s.utf8.count <= 253 && s.contains(".")
            && s.range(of: "^[a-z0-9]([a-z0-9-]{0,62})(\\.[a-z0-9][a-z0-9-]{0,62})+$", options: [.regularExpression, .caseInsensitive]) != nil
            && s.contains { $0.isLetter }
    }
}

/// Lets a host ask the push backend to notify this phone. Holds no address: the
/// host only ever contacts the backend built into it.
public struct PushGrant: Codable, Sendable, Equatable {
    public var id: String
    public var token: String
    public init(id: String, token: String) {
        self.id = id
        self.token = token
    }
    public var isValid: Bool {
        UUID(uuidString: id) != nil && token.utf8.count == 43 && token.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
    }
}

public struct DisplayInfo: Codable, Sendable, Hashable {
    public var id: UInt32
    public var name: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    public init(id: UInt32, name: String, pixelWidth: Int, pixelHeight: Int) {
        self.id = id
        self.name = name
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct PairRequest: Codable, Sendable {
    public var protocolVersion: Int
    public var token: Data              // one-time token from the QR code
    public var deviceName: String
    /// The device's Tailcat node key ("nodekey:…"). The host adds it to the
    /// WireGuard allowlist, so only paired devices can even reach the Mac.
    public var tailcatPublicKey: String?
    public var device: DeviceInfo?
    public init(protocolVersion: Int = portholeProtocolVersion, token: Data, deviceName: String, tailcatPublicKey: String?,
                device: DeviceInfo? = nil) {
        self.device = device
        self.protocolVersion = protocolVersion
        self.token = token
        self.deviceName = deviceName
        self.tailcatPublicKey = tailcatPublicKey
    }
}

public struct HostRoutes: Codable, Sendable, Hashable {
    /// Main (long-lived) Tailcat address. Secret: treat like a password.
    public var tailcatAddress: String?
    /// "studio.example.ts.net:7300" or "100.x.y.z:7300", when Tailscale is on.
    public var tailscaleEndpoint: String?
    public init(tailcatAddress: String?, tailscaleEndpoint: String?) {
        self.tailcatAddress = tailcatAddress
        self.tailscaleEndpoint = tailscaleEndpoint
    }
}

public struct PairResponse: Codable, Sendable {
    public var hostID: String
    public var hostName: String
    public var deviceID: String
    public var deviceSecret: Data       // 32 bytes; stored in the iOS Keychain
    public var routes: HostRoutes
    public var port: UInt16
    /// As in `AuthOK`.
    public var hostsTerminal: Bool?
    public var device: DeviceInfo?
    /// Access for one session only (Get Help on a PC): the client forgets the host when the session closes.
    public var oneTime: Bool?
    public init(hostID: String, hostName: String, deviceID: String, deviceSecret: Data, routes: HostRoutes, port: UInt16,
                hostsTerminal: Bool? = nil, device: DeviceInfo? = nil, oneTime: Bool? = nil) {
        self.oneTime = oneTime
        self.device = device
        self.hostsTerminal = hostsTerminal
        self.hostID = hostID
        self.hostName = hostName
        self.deviceID = deviceID
        self.deviceSecret = deviceSecret
        self.routes = routes
        self.port = port
    }
}

public struct Refused: Codable, Sendable {
    public enum Code: String, Codable, Sendable {
        /// The Mac's person removed this device. The device should forget the Mac.
        case removed
        /// The Mac's person hasn't allowed this device yet. Connecting (not probing) asks them.
        case needsApproval
        /// The Mac's person said no, or didn't answer.
        case notAllowed
        /// `approve` only: the Mac's person hasn't chosen this device to answer its questions.
        case notAsked
    }
    public var reason: String
    /// This build of the host can't open terminals, so asking again won't help.
    public var noTerminal: Bool?
    /// Nil from hosts before 0.6.1, and for every other reason.
    public var code: Code?
    public init(reason: String, noTerminal: Bool? = nil, code: Code? = nil) {
        self.reason = reason
        self.noTerminal = noTerminal
        self.code = code
    }
}

// MARK: Session

public struct Ping: Codable, Sendable {
    /// Sender's monotonic clock in microseconds; echoed back unchanged in Pong.
    public var t: UInt64
    public init(t: UInt64) { self.t = t }

    public static func nowMicros() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000
    }
}

/// After a click from the client: whether it landed in something to type in.
public struct TextFocusState: Codable, Sendable, Equatable {
    public var typing: Bool
    public init(typing: Bool) { self.typing = typing }
}

/// Whether the picture shows the host's pointer. A client on a slow connection draws the pointer itself while it
/// moves, and the one in the picture would trail behind it. Every session starts with it shown.
public struct PointerRequest: Codable, Sendable, Equatable {
    public var shown: Bool
    public init(shown: Bool) { self.shown = shown }
}

public enum MouseButton: String, Codable, Sendable {
    case left, right, middle
}

public enum ScrollPhase: String, Codable, Sendable {
    case began, changed, ended, momentum
}

/// Input from the client. Positions are normalized (0…1) to the streamed display.
public enum InputEvent: Codable, Sendable, Equatable {
    /// Absolute pointer move (direct touch, Pencil, iPad pointer hover).
    case pointerMove(x: Double, y: Double)
    /// Relative pointer move in display points (trackpad mode, captured mouse).
    case pointerDelta(dx: Double, dy: Double)
    /// Button press/release at the current pointer position.
    case button(MouseButton, down: Bool, clickCount: Int)
    /// Pixel-precise scroll in points. dy > 0 means the fingers moved down, which
    /// (with natural scrolling) reveals content above — like a Mac trackpad.
    case scroll(dx: Double, dy: Double, phase: ScrollPhase)
    /// Physical key by USB HID usage (page 7). The host applies its own layout.
    case key(hidUsage: UInt16, down: Bool)
    /// Text from the soft keyboard, dictation or an IME.
    case text(String)
    /// Release every key and button the host believes is down.
    case releaseAll
}
