// SPDX-License-Identifier: Apache-2.0
// Paired Macs, kept in the Keychain (they contain the device secret and the
// Mac's Tailcat address, which are both credentials), plus pairing/connecting.

import Foundation
import PortholeCore
import Security
#if os(iOS)
import UIKit
#endif

struct PairedHost: Codable, Identifiable, Hashable {
    var id: String              // host ID
    var name: String
    /// Only for Tailcat pairings. Tailscale-only Macs need no secret: the ACL decides.
    var deviceID: String?
    var deviceSecret: Data?
    var routes: HostRoutes
    var port: UInt16
    var pairedAt: Date
    var lastConnected: Date?
    /// Nil = automatic: Tailscale first, then Tailcat.
    var preferredRoute: ConnectionMode?
    /// Porthole on this Mac can't open terminals (App Store version). Nil = not known to.
    var noTerminal: Bool?
    /// The Mac's own name, when `name` is one you chose. Stays on this device.
    var macName: String?
    /// When the name or address last changed here, for iCloud sync. Nil = when it was added.
    var changed: Date?
    /// Came from another device through iCloud sync.
    var fromSync: Bool?
    /// The Mac is paired with one of your devices, so this one could pair too.
    var offersTailcat: Bool?
    /// What the Mac said it is, when last connected.
    var device: DeviceInfo?
    /// The Mac's signing key, pinned when it was added or first answered (see `HostProof`).
    /// Stays on this device.
    var hostKey: Data?
    /// Paired for one session only (Get Help on a PC): forgotten when that session closes, never synced.
    var oneTime: Bool?
    /// The Mac last said this device may use it (over Tailscale its person allowed it). Keeps the Mac here
    /// when another of your devices was removed from it.
    var allowed: Bool?
    /// The way this device last reached the Mac, in a check or a session. Stays on this device.
    var lastRoute: ConnectionMode?
    var symbol: String { device?.symbol ?? "desktopcomputer" }

    /// Synced from a device that pairs with it: this device has no way in yet.
    var needsPairing: Bool { !usesTailscale && !usesTailcat }

    var usesTailscale: Bool { routes.tailscaleEndpoint != nil }
    var usesTailcat: Bool { routes.tailcatAddress != nil && deviceSecret != nil }

    /// Both ways in: Tailscale, and a pairing for Direct (Tailcat).
    var hasBothRoutes: Bool { usesTailscale && usesTailcat }

    func offers(_ route: ConnectionMode) -> Bool { route == .tailscale ? usesTailscale : usesTailcat }

    /// The way the card names: the one chosen, else the one last used, else the one that would be tried first.
    var shownRoute: ConnectionMode? {
        if let p = preferredRoute, offers(p) { return p }
        if let r = lastRoute, offers(r) { return r }
        return usesTailscale ? .tailscale : (usesTailcat ? .tailcat : nil)
    }

    /// Routes to try. A preference that isn't available for this Mac is ignored.
    var activeRoutes: HostRoutes {
        switch preferredRoute {
        case .tailscale where usesTailscale: return HostRoutes(tailcatAddress: nil, tailscaleEndpoint: routes.tailscaleEndpoint)
        case .tailcat where usesTailcat: return HostRoutes(tailcatAddress: routes.tailcatAddress, tailscaleEndpoint: nil)
        default: return routes
        }
    }
}

extension PairedHost {
    /// What sync shares. Never a secret or a Tailcat address.
    var synced: SyncedMac {
        SyncedMac(id: id, name: String(name.prefix(60)), ownName: macName.map { String($0.prefix(255)) }, tailscaleEndpoint: routes.tailscaleEndpoint, port: port,
                  tailcat: usesTailcat || offersTailcat == true, changed: changed ?? pairedAt)
    }

    mutating func apply(_ m: SyncedMac) {
        (name, macName, routes.tailscaleEndpoint, port, changed) = (m.name, m.ownName, m.tailscaleEndpoint, m.port, m.changed)
        offersTailcat = m.tailcat ? true : nil
    }
}

extension ConnectionMode {
    /// What people read. Tailcat is called Direct in the apps: it needs nothing else installed.
    var label: String { self == .tailscale ? "Tailscale" : String(localized: "Direct") }

    /// A route as kept in the history ("Tailscale" or "Tailcat"), as people read it.
    static func label(stored: String) -> String { stored == "Tailcat" ? ConnectionMode.tailcat.label : stored }
}

enum Keychain {
    private static let service = "app.porthole"
    #if DEBUG
    /// Screenshot runs (`-sampleMacs`, `-sampleHost`) never read or change the real keychain.
    private static let off = UserDefaults.standard.bool(forKey: "sampleMacs") || UserDefaults.standard.bool(forKey: "sampleHost")
    #else
    private static let off = false
    #endif

    static func set(_ data: Data, for account: String) {
        guard !off else { return }
        let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        let value: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        // Updated in place, so a failure leaves the old value rather than nothing.
        if SecItemUpdate(item as CFDictionary, value as CFDictionary) == errSecItemNotFound {
            SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil)
        }
    }

    static func get(_ account: String) -> Data? { read(account).data }

    /// `missing` means there is no such item (an unsigned build can have none), as opposed to one that
    /// can't be read now.
    static func read(_ account: String) -> (data: Data?, missing: Bool) {
        guard !off else { return (nil, true) }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return (status == errSecSuccess ? out as? Data : nil, status == errSecItemNotFound || status == errSecMissingEntitlement)
    }

    static func delete(_ account: String) {
        guard !off else { return }
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class HostsModel: ObservableObject {
    @Published private(set) var hosts: [PairedHost] = []
    /// Each Mac's light: checked when the app comes to the front. Missing = not checked yet.
    @Published var status: [String: MacStatus] = [:]
    var statusTask: Task<Void, Never>?

    init() {
        #if DEBUG
        // Sample Macs only: never read the real saved Macs into a screenshot.
        if Self.samples { showSamples(); return }
        #endif
        if let data = Keychain.get("hosts"), let saved = try? JSONDecoder().decode([PairedHost].self, from: data) {
            hosts = saved
        }
        syncOn = SyncStore.shared != nil && UserDefaults.standard.bool(forKey: SyncStore.enabledKey)
        for stale in Self.staleDuplicates(hosts) { remove(stale) }
        sync()
        publish()
        removedObserver = NotificationCenter.default.addObserver(forName: Connector.removedNotification, object: nil,
                                                                 queue: .main) { [weak self] note in
            guard let id = note.object as? String else { return }
            MainActor.assumeIsolated { self?.removedByMac(hostID: id) }
        }
    }

    private var removedObserver: NSObjectProtocol?

    /// Same Tailscale address, ignoring case and a trailing dot.
    static func sameAddress(_ a: String?, _ b: String?) -> Bool {
        func norm(_ s: String) -> String {
            var s = s.lowercased()
            if let colon = s.lastIndex(of: ":"), s[s.index(before: colon)] == "." { s.remove(at: s.index(before: colon)) }
            return s
        }
        guard let a, let b else { return false }
        return norm(a) == norm(b)
    }

    /// One Porthole answers at an address. When a Mac's Porthole starts over (reset, or the App Store
    /// and direct versions taking turns) it gets a new ID, and the entry under its old ID stays behind.
    /// Of the entries that share an address, the one used last stays.
    static func staleDuplicates(_ hosts: [PairedHost]) -> [PairedHost] {
        var stale: [PairedHost] = []
        for h in hosts where h.routes.tailscaleEndpoint != nil && !stale.contains(where: { $0.id == h.id }) {
            let same = hosts.filter { sameAddress($0.routes.tailscaleEndpoint, h.routes.tailscaleEndpoint) }
            guard same.count > 1 else { continue }
            let keep = same.max { ($0.lastConnected ?? $0.pairedAt) < ($1.lastConnected ?? $1.pairedAt) }!
            stale += same.filter { $0.id != keep.id && !stale.contains($0) }
        }
        return stale
    }

    // MARK: iCloud sync

    @Published private(set) var syncOn = false
    @Published private(set) var syncProblem: String?
    /// Forgotten here, until iCloud Keychain has it.
    private static let forgottenKey = "sync.forgotten"

    func setSync(_ on: Bool) {
        guard SyncStore.shared != nil else { return }
        syncOn = on
        syncProblem = nil
        UserDefaults.standard.set(on, forKey: SyncStore.enabledKey)
        // Forgetting while off is only for this device.
        if !on { UserDefaults.standard.removeObject(forKey: Self.forgottenKey) }
        sync()
    }

    func eraseSync() {
        guard let store = SyncStore.shared else { return }
        setSync(false)
        do { try store.removeAll() } catch { syncProblem = String(localized: "Couldn't remove the list from iCloud Keychain. Try again.") }
    }

    /// iCloud Keychain sends no notice of changes, so this runs when the app comes to the front and after edits.
    func sync() {
        guard syncOn, let store = SyncStore.shared else { return }
        do {
            var (remote, unreadable) = try store.read()
            var forgotten = UserDefaults.standard.dictionary(forKey: Self.forgottenKey) as? [String: Date] ?? [:]
            for (id, date) in forgotten where !hosts.contains(where: { $0.id == id }) && !unreadable.contains(id) {
                let old = remote.first { $0.id == id }
                if old?.deleted != true, (old?.changed ?? .distantPast) <= date {
                    // Nothing about the Mac but its ID stays in the list.
                    let gone = SyncedMac(id: id, name: "", tailscaleEndpoint: nil, port: 7300, tailcat: false, changed: date, deleted: true)
                    try store.write(gone)
                    remote.removeAll { $0.id == id }
                    remote.append(gone)
                }
                forgotten[id] = nil
            }
            forgotten = forgotten.filter { f in !hosts.contains { $0.id == f.key } }
            UserDefaults.standard.set(forgotten, forKey: Self.forgottenKey)

            let local = hosts.filter { $0.oneTime != true }.map { h in
                MacSync.Local(mac: h.synced, paired: h.deviceSecret != nil || h.allowed == true, fromSync: h.fromSync == true)
            }
            let result = MacSync.merge(local: local, remote: remote, unreadable: unreadable)
            let before = hosts
            for id in result.remove { if let h = hosts.first(where: { $0.id == id }) { drop(h) } }
            for m in result.update { if let i = hosts.firstIndex(where: { $0.id == m.id }) { hosts[i].apply(m) } }
            for m in result.add {
                var h = PairedHost(id: m.id, name: m.name, deviceID: nil, deviceSecret: nil,
                                   routes: HostRoutes(tailcatAddress: nil, tailscaleEndpoint: nil), port: m.port, pairedAt: Date(), fromSync: true)
                h.apply(m)
                hosts.append(h)
            }
            if hosts != before { save() }
            for m in result.upload { try store.write(m) }
            syncProblem = nil
        } catch {
            if case SyncStore.Failure.keychain(let status) = error, status == errSecInteractionNotAllowed { return }   // locked: next time
            syncProblem = String(localized: "Couldn't reach iCloud Keychain. Your computers here are unchanged.")
        }
    }

    /// Tailcat QR/link → pair. Tailscale-only link → just add (no secret).
    func add(_ invite: PairingInvite, onCode: @escaping @MainActor (String) -> Void = { _ in }) async throws -> PairedHost {
        let host = invite.isTailcatPairing
            ? try await Connector.pair(invite, onCode: onCode)
            : try await Connector.addTailnetMac(endpoint: invite.tailscaleEndpoint ?? "", port: invite.port)
        try upsert(host)
        return host
    }

    /// Adds a Mac on your tailnet by name ("studio", "studio.example.ts.net") or 100.x IP.
    func addTailnetMac(name: String) async throws -> PairedHost {
        var target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var port: UInt16 = 7300
        if let colon = target.lastIndex(of: ":"), let p = UInt16(target[target.index(after: colon)...]) {
            port = p
            target = String(target[..<colon])
        }
        let host = try await Connector.addTailnetMac(endpoint: "\(target):\(port)", port: port)
        try upsert(host)
        return host
    }

    /// `hostKey`: the key the Mac proved, pinned if none is yet. `answeredAs`: the ID the Mac gave.
    /// `via`: the way the session went.
    func markConnected(_ host: PairedHost, device: DeviceInfo? = nil, hostKey: Data? = nil, answeredAs: String? = nil,
                       via: ConnectionMode? = nil) {
        // This address now answers as another Mac in the list: this entry is left over from before.
        if let other = answeredAs, other != host.id, host.deviceSecret == nil, hosts.contains(where: { $0.id == other }) {
            if let stale = hosts.first(where: { $0.id == host.id }) { remove(stale) }
            markConnected(PairedHost(id: other, name: host.name, deviceID: nil, deviceSecret: nil, routes: host.routes,
                                     port: host.port, pairedAt: host.pairedAt), device: device, via: via)
            return
        }
        guard let i = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[i].lastConnected = Date()
        hosts[i].allowed = true
        if let via { hosts[i].lastRoute = via }
        status[host.id] = .ready
        if let device { hosts[i].device = device }
        if hosts[i].hostKey == nil, let hostKey { hosts[i].hostKey = hostKey }
        save()
    }

    func setLastRoute(_ route: ConnectionMode, for host: PairedHost) {
        guard let i = hosts.firstIndex(where: { $0.id == host.id }), hosts[i].lastRoute != route else { return }
        hosts[i].lastRoute = route
        save()
    }

    func setAllowed(_ value: Bool, for host: PairedHost) {
        guard let i = hosts.firstIndex(where: { $0.id == host.id }), hosts[i].allowed != (value ? true : nil) else { return }
        hosts[i].allowed = value ? true : nil
        save()
    }

    func setHostsTerminal(_ value: Bool, for host: PairedHost) {
        guard let i = hosts.firstIndex(where: { $0.id == host.id }), (hosts[i].noTerminal != true) != value else { return }
        hosts[i].noTerminal = value ? nil : true
        save()
    }

    func setPreferredRoute(_ route: ConnectionMode?, for host: PairedHost) {
        guard let i = hosts.firstIndex(where: { $0.id == host.id }), hosts[i].preferredRoute != route else { return }
        hosts[i].preferredRoute = route
        save()
    }

    /// An empty name goes back to the Mac's own.
    func rename(_ host: PairedHost, to text: String) {
        guard let i = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        let new = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        let own = hosts[i].macName ?? hosts[i].name
        hosts[i].name = new.isEmpty ? own : new
        hosts[i].macName = hosts[i].name == own ? nil : own
        hosts[i].changed = Date()
        save()
        sync()
    }

    /// The Mac this app runs on, which can't control itself. Listed when it came from sync, but only to see.
    @Published var ownHostID: String?
    @Published var ownEndpoints: [String] = []
    func isThisMac(_ host: PairedHost) -> Bool {
        host.id == ownHostID || MacSync.isOwn(host.routes.tailscaleEndpoint, own: ownEndpoints)
    }

    func upsert(_ host: PairedHost) throws {
        guard host.id != ownHostID else { throw ConnectorError.noRoute(String(localized: "That's this Mac.")) }
        if let i = hosts.firstIndex(where: { $0.id == host.id }) {
            // Merge: a Mac can be reachable both ways.
            var merged = hosts[i]
            // A Mac's ID is not a secret, so a link can claim to be one you have. Its saved
            // addresses never change by themselves.
            let old = merged.routes
            if host.deviceSecret == nil, let a = old.tailscaleEndpoint, let b = host.routes.tailscaleEndpoint, a != b {
                throw ConnectorError.noRoute(String(localized: "You already have \(merged.name), with another address. To use the new one, forget that computer first."))
            }
            if host.deviceSecret != nil, let a = old.tailcatAddress, a != host.routes.tailcatAddress {
                throw ConnectorError.noRoute(String(localized: "You already have \(merged.name), with another address. If you reset Open0 on it, forget that computer first."))
            }
            if let a = merged.hostKey, let b = host.hostKey, a != b {
                throw ConnectorError.noRoute(String(localized: "You already have \(merged.name), and this computer couldn't prove it's the same one. If you reset Open0 on it, forget that computer first."))
            }
            if merged.hostKey == nil { merged.hostKey = host.hostKey }
            if merged.macName != nil { merged.macName = host.name } else { merged.name = host.name }
            if old.tailscaleEndpoint == nil { merged.routes.tailscaleEndpoint = host.routes.tailscaleEndpoint }
            if host.deviceSecret != nil {
                merged.deviceID = host.deviceID
                merged.deviceSecret = host.deviceSecret
                merged.routes.tailcatAddress = host.routes.tailcatAddress
            }
            merged.port = host.port
            merged.changed = Date()
            if host.routes.tailscaleEndpoint != nil { merged.fromSync = nil }
            merged.noTerminal = host.noTerminal
            if let d = host.device { merged.device = d }
            hosts[i] = merged
        } else {
            // Added again at an address another entry has: that one is the same Mac from before.
            if host.deviceSecret == nil {
                for stale in hosts where Self.sameAddress(stale.routes.tailscaleEndpoint, host.routes.tailscaleEndpoint) { remove(stale) }
            }
            hosts.append(host)
        }
        save()
        sync()
    }

    func remove(_ host: PairedHost) {
        drop(host)
        save()
        guard syncOn, host.oneTime != true else { return }
        var forgotten = UserDefaults.standard.dictionary(forKey: Self.forgottenKey) as? [String: Date] ?? [:]
        forgotten[host.id] = Date()
        UserDefaults.standard.set(forgotten, forKey: Self.forgottenKey)
        sync()
    }

    private func drop(_ host: PairedHost) {
        UnlockStore.remove(host.id)
        AutoAnswerStore.forget(host.id)
        ConnectionHistory.forget(hostID: host.id)
        #if os(iOS)
        AccessReminder.cancel(hostID: host.id)
        Task { await PushModel.shared.forget(hostID: host.id) }
        #endif
        hosts.removeAll { $0.id == host.id }
    }

    /// After a session window closes: a one-time host's access has ended, so it goes.
    func sessionClosed(_ host: PairedHost) {
        guard let h = hosts.first(where: { $0.id == host.id }), h.oneTime == true else { return }
        remove(h)
    }

    /// Siri, Spotlight and widgets follow the list, without one-time hosts.
    func publish() {
        #if os(iOS)
        SystemLinks.update(hosts.filter { $0.oneTime != true })
        #endif
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hosts) { Keychain.set(data, for: "hosts") }
        publish()
    }
}

/// An authenticated connection to a Mac.
struct OpenedSession {
    let channel: MessageChannel
    let tailcatClient: TailcatClient?
    /// "Tailscale" or "Tailcat", as kept in the history (`ConnectionMode.label` is what people read).
    let route: String
    let authOK: AuthOK
    /// The key the Mac proved it holds, if it did.
    var hostKey: Data? = nil

    var mode: ConnectionMode { tailcatClient != nil ? .tailcat : .tailscale }
}

enum ConnectorError: LocalizedError {
    case noRoute(String)
    /// The Mac's person removed this device.
    case removed(String)
    /// The Mac's person didn't allow this device.
    case notAllowed(String)
    /// The Mac said no for another reason.
    case refused(String)
    /// `approve` only: the Mac's person hasn't chosen this device to answer its questions.
    case notAsked(String)
    case notPaired
    case noTerminal(String)
    case notThisMac
    var errorDescription: String? {
        switch self {
        case .notThisMac:
            return String(localized: "This isn't the computer you added: it couldn't prove it's the same Open0. If Open0 was reinstalled or reset on that computer, remove it here and add it again.")
        case .noRoute(let why), .noTerminal(let why), .removed(let why), .notAllowed(let why), .refused(let why), .notAsked(let why): return why
        case .notPaired: return String(localized: "This computer needs a pairing code for Direct. Scan one from the computer's Open0 menu.")
        }
    }
}

enum Connector {
    /// Posted on the main queue when any connection (a check, the approvals listener, a session) hears that a Mac
    /// removed this device. `object` is the host ID. The Mac says so only for a few minutes, so whoever hears it
    /// must pass it on: `HostsModel` forgets that Mac.
    static let removedNotification = Notification.Name("app.porthole.removedByMac")

    /// This device's Tailcat identity (WireGuard key). The Mac allowlists its
    /// public key at pairing time. Kept in the Keychain, never leaves the device.
    static func deviceIdentity() throws -> Identity {
        if let data = Keychain.get("tailcat.identity"), let json = String(data: data, encoding: .utf8),
           let identity = try? Identity(json: json) {
            return identity
        }
        let identity = try Identity.generate()
        Keychain.set(Data(identity.json.utf8), for: "tailcat.identity")
        return identity
    }

    static func deviceName() async -> String {
        #if os(iOS)
        return await MainActor.run { UIDevice.current.name }
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

    /// Tailscale first (if this device is on a tailnet and the Mac offers it), then Tailcat.
    static func open(tailscaleEndpoint: String?, tailcatAddress: String?, port: UInt16,
                     identity: Identity) async throws -> (ByteStream, TailcatClient?, String) {
        var lastError: Error?
        if tailscaleEndpoint != nil && tailcatAddress == nil && TailscaleInterface.tailnetIPv4() == nil {
            throw ConnectorError.noRoute(String(localized: "Turn on Tailscale on this device (same tailnet as the computer), then try again."))
        }
        if let endpoint = tailscaleEndpoint, TailscaleInterface.tailnetIPv4() != nil,
           let colon = endpoint.lastIndex(of: ":"), let p = UInt16(endpoint[endpoint.index(after: colon)...]) {
            let host = String(endpoint[..<colon])
            do {
                let stream = try await NWStream.connect(host: host, port: p, timeout: 6)
                // A name can resolve to anywhere, and only the tailnet encrypts this connection.
                guard let remote = stream.connection.currentPath?.remoteEndpoint,
                      TailscaleInterface.tailnetIP(remote) != nil else {
                    await stream.close()
                    throw ConnectorError.noRoute(String(localized: "\(host) isn't on your tailnet, so Open0 didn't connect."))
                }
                return (stream, nil, "Tailscale")
            } catch {
                lastError = error
            }
        }
        if let text = tailcatAddress, let address = TailcatAddress(rawValue: text) {
            // Shared with this app's other connections to the Mac: a second client would take over this device's
            // traffic and stall a session that's open (TailcatClients).
            let client = try await TailcatClients.shared.acquire(address, identity: identity)
            do {
                let conn = try await client.connect(port: port, timeout: .seconds(20))
                return (TailcatStream(conn, owner: client), client, "Tailcat")
            } catch {
                await TailcatClients.shared.release(client)
                throw error
            }
        }
        if let lastError { throw lastError }
        throw ConnectorError.noRoute(tailscaleEndpoint != nil
            ? String(localized: "This computer uses Tailscale. Turn on Tailscale on this device (same tailnet) and try again.")
            : String(localized: "No way to reach this computer. Pair it again."))
    }

    /// Tailcat pairing: always over the throwaway pairing address in the QR.
    /// `onCode` gets the code to compare with the one on the Mac.
    static func pair(_ invite: PairingInvite, onCode: @escaping @MainActor (String) -> Void) async throws -> PairedHost {
        guard let token = invite.token, let pairingAddress = invite.pairingTailcatAddress else {
            throw ConnectorError.noRoute(String(localized: "That isn't a pairing code for Direct."))
        }
        let identity = try deviceIdentity()
        let (stream, client, _) = try await open(tailscaleEndpoint: nil, tailcatAddress: pairingAddress,
                                                 port: invite.port, identity: identity)
        let channel = MessageChannel(stream)
        defer {
            channel.close()
            if let client { Task { await TailcatClients.shared.release(client) } }
        }
        let name = await deviceName()
        channel.send(.pairRequest, json: PairRequest(token: token, deviceName: name,
                                                     tailcatPublicKey: identity.publicKey.rawValue, device: .current))
        await onCode(PairingCode.digits(token: token, deviceKey: identity.publicKey.rawValue))
        let r = try await channel.expect(.pairResponse, as: PairResponse.self, timeout: .seconds(100))
        return PairedHost(id: r.hostID, name: r.hostName, deviceID: r.deviceID, deviceSecret: r.deviceSecret,
                          routes: r.routes, port: r.port, pairedAt: Date(), noTerminal: r.hostsTerminal == false ? true : nil,
                          device: r.device?.checked, oneTime: r.oneTime == true ? true : nil)
    }

    /// Tailscale: no pairing. Connect once to learn the Mac's ID and name.
    static func addTailnetMac(endpoint: String, port: UInt16) async throws -> PairedHost {
        let probe = PairedHost(id: "", name: endpoint, deviceID: nil, deviceSecret: nil,
                               routes: HostRoutes(tailcatAddress: nil, tailscaleEndpoint: endpoint),
                               port: port, pairedAt: Date())
        let session = try await connect(probe, probeOnly: true)
        session.channel.close()
        if let c = session.tailcatClient { await TailcatClients.shared.release(c) }
        return PairedHost(id: session.authOK.hostID, name: session.authOK.hostName, deviceID: nil, deviceSecret: nil,
                          routes: HostRoutes(tailcatAddress: nil, tailscaleEndpoint: endpoint),
                          port: port, pairedAt: Date(), noTerminal: session.authOK.hostsTerminal == false ? true : nil,
                          device: session.authOK.device?.checked, hostKey: session.hostKey)
    }

    /// A Mac's answer to which other Macs you have on the tailnet.
    static func askForMacs(_ host: PairedHost) async throws -> [TailnetMac] {
        var tailnetOnly = host
        tailnetOnly.routes.tailcatAddress = nil
        tailnetOnly.preferredRoute = nil
        let session = try await connect(tailnetOnly, probeOnly: true, findMacs: true)
        session.channel.close()
        return session.authOK.macs ?? []
    }

    /// The Mac's key, if its signature over our nonce checks out.
    static func provenKey(_ ok: AuthOK, nonce: Data) -> Data? {
        guard let key = ok.hostKey, let signature = ok.hostProof,
              HostProof.verify(publicKey: key, signature: signature, nonce: nonce, hostID: ok.hostID) else { return nil }
        return key
    }

    /// `onWaiting`: the Mac is asking its person whether this device may use it.
    static func connect(_ host: PairedHost, kind: SessionKind = .screen, size: TerminalSize? = nil,
                        probeOnly: Bool = false, findMacs: Bool = false, timeout: Duration = .seconds(20),
                        onWaiting: (@MainActor @Sendable () -> Void)? = nil) async throws -> OpenedSession {
        let identity = try deviceIdentity()
        let (stream, client, route) = try await open(tailscaleEndpoint: host.activeRoutes.tailscaleEndpoint,
                                                     tailcatAddress: host.activeRoutes.tailcatAddress,
                                                     port: host.port, identity: identity)
        let channel = MessageChannel(stream)
        do {
            let name = await deviceName()
            let nonce = SessionAuth.randomBytes(HostProof.nonceLength)
            var hello = Hello(deviceID: host.deviceID, deviceName: name, probe: probeOnly ? true : nil,
                              kind: kind, terminalSize: size, findMacs: findMacs ? true : nil, device: .current,
                              hostNonce: nonce, installID: InstallID.from(publicKey: identity.publicKey.rawValue),
                              canWait: probeOnly ? nil : true)
            hello.acceptsFragments = probeOnly ? nil : true
            // Calls ride on screen and terminal sessions, never on a probe or an approve session.
            if !probeOnly, kind != .approve { hello.acceptsCalls = true }
            channel.send(.hello, json: hello)
            // Over Tailscale the host answers authOK right away (the ACL already
            // let us in). Over Tailcat it challenges for the paired secret.
            var frame = try await withTimeout(timeout) { try await channel.nextFrame() }
            if frame.type == .waiting {
                await onWaiting?()
                frame = try await withTimeout(.seconds(100)) { try await channel.nextFrame() }
            }
            if frame.type == .challenge {
                // The secret is only ever used over Tailcat, whose address is fixed at pairing.
                guard client != nil, let deviceID = host.deviceID, let secret = host.deviceSecret else { throw ConnectorError.notPaired }
                let challenge = try frame.decodeJSON(Challenge.self)
                channel.send(.auth, json: Auth(deviceID: deviceID, mac: SessionAuth.mac(secret: secret, nonce: challenge.nonce)))
                frame = try await withTimeout(.seconds(20)) { try await channel.nextFrame() }
            }
            if frame.type == .refused {
                let refused = try? frame.decodeJSON(Refused.self)
                let why = refused?.reason ?? String(localized: "The computer refused the connection.")
                switch refused?.code {
                case .removed:
                    let id = host.id
                    DispatchQueue.main.async { NotificationCenter.default.post(name: removedNotification, object: id) }
                    throw ConnectorError.removed(why)
                case .notAllowed: throw ConnectorError.notAllowed(why)
                case .notAsked: throw ConnectorError.notAsked(why)
                default: throw refused?.noTerminal == true ? ConnectorError.noTerminal(why) : ConnectorError.refused(why)
                }
            }
            guard frame.type == .authOK else { throw WireError.unexpected("unexpected \(frame.type)") }
            let ok = try frame.decodeJSON(AuthOK.self)
            if ok.acceptsFragments == true { channel.enableFragments() }
            let proven = provenKey(ok, nonce: nonce)
            // Nothing more is sent to a Mac that can't prove the pinned key: no input, no password.
            if let pinned = host.hostKey, !(proven.map { SessionAuth.constantTimeEqual($0, pinned) } ?? false) {
                throw ConnectorError.notThisMac
            }
            if kind == .approve, ok.kind != .approve {
                throw ConnectorError.notAsked(String(localized: "Update Open0 on the computer to answer its questions here."))
            }
            if kind == .terminal, !probeOnly, ok.kind != .terminal {
                throw ConnectorError.noRoute(String(localized: "Update Open0 on the computer to use the terminal."))
            }
            return OpenedSession(channel: channel, tailcatClient: client, route: route, authOK: ok, hostKey: proven)
        } catch {
            channel.close()
            if let client { await TailcatClients.shared.release(client) }
            throw error
        }
    }
}

#if DEBUG
extension HostsModel {
    /// `-sampleMacs YES`: made-up Macs with each status light, for screenshots. In memory only, never saved.
    static let samples = UserDefaults.standard.bool(forKey: "sampleMacs")

    func showSamples() {
        func mac(_ id: String, _ name: String, _ kind: DeviceInfo.Kind, _ model: String, used: TimeInterval?, terminal: Bool = true) -> PairedHost {
            var h = PairedHost(id: id, name: name, deviceID: "sample", deviceSecret: nil,
                               routes: HostRoutes(tailcatAddress: nil, tailscaleEndpoint: "\(id).example.ts.net:7300"), port: 7300, pairedAt: Date())
            h.device = DeviceInfo(kind: kind, model: model, os: "macOS 27.2")
            h.lastConnected = used.map { Date().addingTimeInterval(-$0) }
            h.noTerminal = terminal ? nil : true
            return h
        }
        hosts = [mac("studio", "Studio", .macstudio, "Mac Studio", used: 300),
                 mac("air", "MacBook Air", .macbook, "MacBook Air", used: 86_400),
                 mac("mini", "Mini", .macmini, "Mac mini", used: nil, terminal: false),
                 mac("office", "Office iMac", .imac, "iMac", used: 604_800)]
        status = ["studio": .ready, "air": .ready,
                  "mini": .noAccess(String(localized: "Not allowed yet: connect to ask")), "office": .off(String(localized: "Not reachable"))]
    }
}
#endif
