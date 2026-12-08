// SPDX-License-Identifier: Apache-2.0
// Persistent host state: settings, Tailcat identity, pinned relay region,
// paired (Tailcat) devices.
//
// Stored as a 0600 JSON file in ~/Library/Application Support/Porthole. Secrets are kept
// out of it, in the login keychain (HostSecrets.swift).

import Foundation
import PortholeCore

public struct HostSettings: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case auto, tailscale, tailcat, both
    }

    /// auto = Tailscale if it is running on this Mac, otherwise Tailcat.
    public var mode: Mode = .auto
    public var port: UInt16 = 7300
    /// Tailcat devices unused for this many days are revoked. 0 = never.
    public var autoRevokeDays: Int = 30
    /// Tailscale: on top of the ACL, only accept devices of this Mac's own Tailscale user.
    public var onlyMyTailnetUser = false
    public var bitrateMbps = 20
    public var fps = 60
    public var maxWidth = 3024
    /// Send access notices to phones that asked for them (official builds only).
    public var pushToPhones = true

    /// Devices on the tailnet may open a terminal. (Paired devices have their own switch.)
    public var tailnetTerminal = false

    public enum KeepAwake: String, Codable, CaseIterable, Sendable {
        case never, onPower, always
    }
    /// Stop the Mac from going to sleep by itself. Sessions always do, while they last.
    public var keepAwake = KeepAwake.never

    /// What a connected device may do besides seeing and controlling the screen.
    public var shareClipboard = true
    public var shareAudio = true
    public var allowResize = true

    /// AI apps on this Mac, through the local MCP socket. Off by default.
    public var ai = AISettings()

    /// The name devices see. Empty uses the Mac's own name.
    public var displayName = ""

    /// Over Tailscale, devices signed in as this Mac's owner come in without asking.
    public var trustMyTailnetDevices = false

    public init() {}

    public init(from decoder: Decoder) throws {
        // Every field optional so older/newer state files still load.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HostSettings()
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? d.mode
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? d.port
        autoRevokeDays = try c.decodeIfPresent(Int.self, forKey: .autoRevokeDays) ?? d.autoRevokeDays
        onlyMyTailnetUser = try c.decodeIfPresent(Bool.self, forKey: .onlyMyTailnetUser) ?? d.onlyMyTailnetUser
        bitrateMbps = try c.decodeIfPresent(Int.self, forKey: .bitrateMbps) ?? d.bitrateMbps
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? d.fps
        maxWidth = try c.decodeIfPresent(Int.self, forKey: .maxWidth) ?? d.maxWidth
        pushToPhones = try c.decodeIfPresent(Bool.self, forKey: .pushToPhones) ?? d.pushToPhones
        keepAwake = (try? c.decodeIfPresent(KeepAwake.self, forKey: .keepAwake)) ?? d.keepAwake
        tailnetTerminal = try c.decodeIfPresent(Bool.self, forKey: .tailnetTerminal) ?? d.tailnetTerminal
        shareClipboard = try c.decodeIfPresent(Bool.self, forKey: .shareClipboard) ?? d.shareClipboard
        shareAudio = try c.decodeIfPresent(Bool.self, forKey: .shareAudio) ?? d.shareAudio
        allowResize = try c.decodeIfPresent(Bool.self, forKey: .allowResize) ?? d.allowResize
        ai = (try? c.decodeIfPresent(AISettings.self, forKey: .ai)) ?? d.ai
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? d.displayName
        trustMyTailnetDevices = try c.decodeIfPresent(Bool.self, forKey: .trustMyTailnetDevices) ?? d.trustMyTailnetDevices
    }

    var streamConfig: ScreenStreamer.Config {
        ScreenStreamer.Config(maxWidth: maxWidth, fps: fps, bitrate: bitrateMbps * 1_000_000)
    }
}

/// A device the person allowed over Tailscale. The tailnet ACL decides who can reach the Mac; this decides who may use it.
public struct TailnetDevice: Codable, Identifiable, Hashable, Sendable {
    /// The device's `InstallID`, or "name:" and the device name where it sent none.
    public var id: String
    public var name: String
    /// The Tailscale login whois reported when it was allowed. Nil where whois can't run (App Store build).
    public var login: String?
    public var allowedAt: Date
    public var lastUsed: Date?
    public var info: DeviceInfo?
    /// The person chose this device to answer the Mac's questions too. Only for devices signed in as the
    /// Mac's own Tailscale user that sent an install ID. Nil = no.
    public var asks: Bool?
    /// "Answer calls automatically" (docs/VIDEO-CALL.md). Nil = no. Only for devices with a real install ID.
    public var autoAnswer: Bool?
    /// With `autoAnswer`: start with this Mac's camera on. Nil = camera off.
    public var autoAnswerCamera: Bool?

    public var lastActivity: Date { lastUsed ?? allowedAt }
    /// Auto-answer needs to know which device is calling: a real install ID and the Tailscale login whois saw when it
    /// was allowed. Never for one known only by its name, or where whois can't run (the App Store build): an install
    /// ID alone is only what the device says about itself.
    public var canAutoAnswer: Bool { InstallID.isValid(id) && login != nil }
    /// This connection is that device for auto-answer: whois sees the same login now as when it was allowed.
    public func autoAnswers(whoisLogin: String?) -> Bool {
        guard canAutoAnswer, let login, let whoisLogin else { return false }
        return login.caseInsensitiveCompare(whoisLogin) == .orderedSame
    }
    /// Whether "Ask on this device" can be offered: a real install ID, and the Mac's own Tailscale user.
    public func canAsk(ownerLogin: String?) -> Bool {
        guard InstallID.isValid(id), let login, let ownerLogin else { return false }
        return login.caseInsensitiveCompare(ownerLogin) == .orderedSame
    }
}

/// A device the person removed, kept so the device can be told.
struct RemovedDevice: Codable, Hashable, Sendable {
    var deviceID: String?
    var installID: String?
    var login: String?
    /// Kept on the Tailcat allowlist while current, so the device can hear it.
    var tailcatPublicKey: String?
    var removedAt: Date
    /// When the device first heard it. It is told again for `toldGrace` after that, so each of its connections
    /// (a check, the approvals listener, a session) hears it, and a lost answer is sent again.
    var toldAt: Date?

    static let keepDays = 30
    static let toldGrace: TimeInterval = 600
    var current: Bool { isCurrent(at: Date()) }
    func isCurrent(at now: Date) -> Bool {
        removedAt > now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
            && (toldAt.map { $0 > now.addingTimeInterval(-Self.toldGrace) } ?? true)
    }
}

/// One finished session, for the history in Settings › Devices.
public struct ConnectionRecord: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var deviceName: String
    /// `PairedDevice.id` or `TailnetDevice.id`.
    public var deviceKey: String?
    public var startedAt: Date
    public var seconds: Int
    public var via: ConnectionMode
    public var kind: SessionKind
    /// Average picture sent, when it was a screen session.
    public var averageMbps: Double?
    public var averageFPS: Double?

    public init(deviceName: String, deviceKey: String?, startedAt: Date, seconds: Int, via: ConnectionMode,
                kind: SessionKind, averageMbps: Double? = nil, averageFPS: Double? = nil) {
        (self.deviceName, self.deviceKey, self.startedAt, self.seconds, self.via, self.kind, self.averageMbps, self.averageFPS)
            = (deviceName, deviceKey, startedAt, seconds, via, kind, averageMbps, averageFPS)
    }
    static let keep = 300
}

/// What a Mac does with a hello over Tailscale.
enum TailnetAccess: Equatable {
    /// The person removed it: say so, once.
    case removed
    case allowed
    /// Signed in as the Mac's owner, and the person lets those in without asking.
    case allowOwner
    /// A probe from a device not allowed yet: answer, flagged.
    case needsApproval
    /// A session from a device not allowed yet: ask the person.
    case ask
}

extension HostState {
    /// Notes that a removed device heard it; the first time starts the grace period.
    mutating func markTold(_ matches: (RemovedDevice) -> Bool, now: Date = Date()) {
        for i in removedDevices.indices where removedDevices[i].toldAt == nil && matches(removedDevices[i]) {
            removedDevices[i].toldAt = now
        }
    }

    func tailnetAccess(installID: String?, key: String, login: String?, isOwner: Bool, probe: Bool) -> TailnetAccess {
        if let installID, removedDevices.contains(where: { $0.current && $0.installID == installID && $0.login == login }) { return .removed }
        if tailnetDevices.contains(where: { $0.id == key && $0.login == login }) { return .allowed }
        if settings.trustMyTailnetDevices && isOwner { return .allowOwner }
        return probe ? .needsApproval : .ask
    }
}

/// A device paired over Tailcat.
public struct PairedDevice: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    var secret: Data
    public var tailcatPublicKey: String?
    public var pairedAt: Date
    public var lastUsed: Date?
    /// Nil = not allowed.
    public var terminalAllowed: Bool?
    /// What the device said it is. Only for show.
    public var info: DeviceInfo?
    /// The person chose this device to answer the Mac's questions too (`approve` sessions). Nil = no.
    public var asks: Bool?
    /// "Answer calls automatically" (docs/VIDEO-CALL.md). Nil = no.
    public var autoAnswer: Bool?
    /// With `autoAnswer`: start with this Mac's camera on. Nil = camera off.
    public var autoAnswerCamera: Bool?

    public var lastActivity: Date { lastUsed ?? pairedAt }

    /// When this device will be revoked for inactivity, or nil if never.
    public func expiry(autoRevokeDays: Int) -> Date? {
        guard autoRevokeDays > 0 else { return nil }
        return lastActivity.addingTimeInterval(TimeInterval(autoRevokeDays) * 86_400)
    }
}

struct HostState: Codable {
    var hostID = UUID().uuidString
    var settings = HostSettings()
    var tailcatIdentityJSON: String?
    /// Signs `HostProof`s, so devices can tell this Mac from anything else at its address.
    var signingKey: Data?
    /// Pinned after the first start so the Tailcat address stays the same.
    var tailcatRegionID: Int?
    var devices: [PairedDevice] = []
    var pushGrants: [StoredPushGrant] = []
    var unlockKeys: [StoredUnlockKey] = []
    /// AI apps the person chose "Always Allow" for.
    var aiApps: [AIApp] = []
    var tailnetDevices: [TailnetDevice] = []
    var removedDevices: [RemovedDevice] = []
    var history: [ConnectionRecord] = []
    /// The secrets above are blanked in the file and kept in the Keychain.
    var secretsInKeychain = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = try c.decodeIfPresent(String.self, forKey: .hostID) ?? UUID().uuidString
        settings = try c.decodeIfPresent(HostSettings.self, forKey: .settings) ?? HostSettings()
        tailcatIdentityJSON = try c.decodeIfPresent(String.self, forKey: .tailcatIdentityJSON)
        signingKey = try c.decodeIfPresent(Data.self, forKey: .signingKey)
        tailcatRegionID = try c.decodeIfPresent(Int.self, forKey: .tailcatRegionID)
        devices = try c.decodeIfPresent([PairedDevice].self, forKey: .devices) ?? []
        pushGrants = try c.decodeIfPresent([StoredPushGrant].self, forKey: .pushGrants) ?? []
        unlockKeys = (try? c.decodeIfPresent([StoredUnlockKey].self, forKey: .unlockKeys)) ?? []
        aiApps = (try? c.decodeIfPresent([AIApp].self, forKey: .aiApps)) ?? []
        tailnetDevices = (try? c.decodeIfPresent([TailnetDevice].self, forKey: .tailnetDevices)) ?? []
        removedDevices = (try? c.decodeIfPresent([RemovedDevice].self, forKey: .removedDevices)) ?? []
        history = (try? c.decodeIfPresent([ConnectionRecord].self, forKey: .history)) ?? []
        secretsInKeychain = try c.decodeIfPresent(Bool.self, forKey: .secretsInKeychain) ?? false
    }
}

final class HostStore: @unchecked Sendable {
    private let lock = NSLock()
    private var state: HostState
    let url: URL
    private let vault: SecretVault
    /// What the Keychain item holds, so unchanged secrets aren't written again.
    private var savedSecrets: HostSecrets?

    convenience init() throws {
        if let dir = Self.overrideDirectory {
            // A second host for testing, apart from the app's state and Keychain item.
            try self.init(directory: dir, service: SecretVault.defaultService + ".test")
            return
        }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Porthole", isDirectory: true)   // kept after the rename to Open0: existing state lives here
        try self.init(directory: dir, service: SecretVault.defaultService)
    }

    /// `OPEN0_STATE_DIR`, for `open0-host` only: keep state in that folder instead.
    static var overrideDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["OPEN0_STATE_DIR"], path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// `service` names the Keychain item; tests use their own.
    init(directory dir: URL, service: String) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        url = dir.appendingPathComponent("host.json")
        try Self.claim(dir.appendingPathComponent("host.lock"))
        if let data = try? Data(contentsOf: url) {
            state = try JSONDecoder().decode(HostState.self, from: data)
        } else {
            state = HostState()
        }
        vault = SecretVault(account: state.hostID, service: service)
        if state.secretsInKeychain {
            let saved: HostSecrets?
            do { saved = try vault.read() } catch {
                // Never carry on without them: the next save would drop every paired device.
                hostLog("!! could not read the keys: \(error)")
                throw WireError.unexpected("Open0 can't read its keys from the Keychain. Unlock the login keychain and try again.")
            }
            if saved == nil { hostLog("!! the keys are missing from the Keychain; paired devices must pair again") }
            state.fill(saved ?? HostSecrets())
            savedSecrets = saved
        }
        if state.signingKey.flatMap(HostProof.publicKey) == nil { state.signingKey = HostProof.newKey() }
        // Moves the secrets of an older host.json into the Keychain.
        try write(state)
    }

    /// The menu bar app and the CLI share this state, so only one runs at a time.
    private static func claim(_ lockFile: URL) throws {
        let fd = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WireError.unexpected("Can't open Open0's state folder.") }
        for _ in 0..<30 {                       // an update relaunches while the old copy quits
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }     // held until the process ends
            usleep(100_000)
        }
        Darwin.close(fd)
        throw WireError.unexpected("Open0 is already running on this Mac.")
    }

    var snapshot: HostState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    func update(_ change: (inout HostState) -> Void) {
        // Written under the lock: an older copy landing last could bring back a removed device.
        lock.lock(); defer { lock.unlock() }
        change(&state)
        do { try write(state) } catch { hostLog("!! could not save state: \(error)") }
    }

    func device(id: String) -> PairedDevice? {
        snapshot.devices.first { $0.id == id }
    }

    private func write(_ s: HostState) throws {
        var file = s
        let secrets = s.secrets
        do {
            // Keychain first: if the file write then fails, the old file still matches (fill drops
            // what has no secret, so a removal is never undone).
            if secrets != savedSecrets {
                try vault.write(secrets)
                savedSecrets = secrets
            }
            file = s.withoutSecrets
            file.secretsInKeychain = true
        } catch {
            // No usable Keychain (a locked one over SSH, say): keep them in the 0600 file as before.
            hostLog("!! could not save the keys in the Keychain, keeping them in host.json: \(error)")
            file.secretsInKeychain = false
        }
        let data = try JSONEncoder().encode(file)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

func hostLog(_ message: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write(Data("[\(ts)] \(message)\n".utf8))
}
