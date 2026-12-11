// SPDX-License-Identifier: Apache-2.0
// The light next to each Mac: grey when it can't be reached, red when it answers but this device can't use it, green when it can.
// Each also has its own shape (ring, diamond, dot), so the lights stay apart without color.

import PortholeCore
import SwiftUI

enum MacStatus: Equatable {
    case checking
    /// Grey: off, asleep, or no way to reach it from here.
    case off(String)
    /// Red: it answers, but this device isn't allowed, or Open0 on the Mac lacks a permission.
    case noAccess(String)
    /// Green: on, and this device may use it.
    case ready

    var color: Color {
        switch self {
        case .checking, .off: return .gray
        case .noAccess: return .red
        case .ready: return .green
        }
    }

    var label: String {
        switch self {
        case .checking: return String(localized: "Checking…")
        case .off(let why), .noAccess(let why): return why
        case .ready: return String(localized: "Ready")
        }
    }
}

/// A small mark in the status color, with a shape of its own so color isn't the only cue:
/// a dot when ready (a check with Differentiate Without Color), a ring when off, a diamond when it answers but can't be used.
/// VoiceOver reads the status instead.
struct StatusLight: View {
    let status: MacStatus?
    @Environment(\.appStyle) private var style
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var noColor
    /// Grows with the text next to it.
    @ScaledMetric(relativeTo: .caption) private var side: CGFloat = 9

    /// Increase Contrast: a thicker ring, and an outline round the dot.
    private var strong: Bool { contrast == .increased }

    var body: some View {
        let s = status ?? .checking
        Group {
            switch s {
            case .ready where noColor:
                // A check says "ready" without the green.
                Image(systemName: "checkmark.circle.fill").font(.system(size: side * 1.2, weight: .semibold)).foregroundStyle(style.ready)
            case .ready:
                Circle().fill(style.ready).frame(width: side, height: side)
                    .overlay(Circle().strokeBorder(strong ? AnyShapeStyle(.primary) : AnyShapeStyle(.background.opacity(0.6)), lineWidth: strong ? 1.5 : 1))
            case .noAccess:
                RoundedRectangle(cornerRadius: side / 6).fill(style.noAccess).frame(width: side * 0.83, height: side * 0.83)
                    .rotationEffect(.degrees(45))
                    .frame(width: side * 1.1, height: side * 1.1)
            case .off, .checking:
                Circle().strokeBorder(style.off, lineWidth: side * (strong ? 0.33 : 0.22)).frame(width: side, height: side)
                    .opacity(s == .checking ? (strong ? 0.7 : 0.5) : 1)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(s.label)
    }
}

extension HostsModel {
    /// Asks every Mac, at once, whether it's on and whether this device may use it.
    /// A Mac with both ways in and no choice made is asked both ways, so the light and the route shown are the
    /// best of the two: Tailscale can still be waiting for the Mac to allow this device while Direct already works.
    func refreshStatus() {
        #if DEBUG
        if Self.samples { return }
        #endif
        statusTask?.cancel()
        let list = hosts.filter { $0.oneTime != true }
        for h in list where status[h.id] == nil { status[h.id] = .checking }
        let onTailnet = TailscaleInterface.tailnetIPv4() != nil
        statusTask = Task { [weak self] in
            await withTaskGroup(of: (PairedHost, Probe?).self) { group in
                for h in list {
                    group.addTask {
                        if h.needsPairing { return (h, nil) }
                        guard h.hasBothRoutes, h.preferredRoute == nil, onTailnet else { return (h, await Self.probe(h)) }
                        var direct = h, tailnet = h
                        (direct.preferredRoute, tailnet.preferredRoute) = (.tailcat, .tailscale)
                        async let a = Self.probe(direct)
                        async let b = Self.probe(tailnet)
                        return (h, Self.better(await a, await b, last: h.lastRoute))
                    }
                }
                for await (h, probe) in group {
                    guard !Task.isCancelled else { return }
                    self?.apply(h, probe)
                }
            }
        }
    }

    /// One check, and the way it went.
    struct Probe {
        var result: Result<AuthOK, Error>
        var via: ConnectionMode?
        /// 3 ready, 2 answered but can't be used yet, 1 refused, 0 not reached.
        var rank: Int {
            switch result {
            case .success(let ok):
                return ok.needsApproval == true || !(ok.missingPermissions ?? []).isEmpty ? 2 : 3
            case .failure(ConnectorError.notAllowed), .failure(ConnectorError.refused), .failure(ConnectorError.notAsked),
                 .failure(ConnectorError.removed), .failure(ConnectorError.notThisMac), .failure(ConnectorError.notPaired):
                return 1
            case .failure:
                return 0
            }
        }
    }

    nonisolated static func probe(_ h: PairedHost) async -> Probe {
        do {
            let s = try await withTimeout(.seconds(12)) { try await Connector.connect(h, probeOnly: true, timeout: .seconds(8)) }
            s.channel.close()
            if let c = s.tailcatClient { await TailcatClients.shared.release(c) }
            return Probe(result: .success(s.authOK), via: s.mode)
        } catch {
            return Probe(result: .failure(error), via: nil)
        }
    }

    /// The better answer; on a tie, the way last used, else Tailscale (tried first when both work).
    nonisolated static func better(_ direct: Probe, _ tailnet: Probe, last: ConnectionMode?) -> Probe {
        if direct.rank != tailnet.rank { return direct.rank > tailnet.rank ? direct : tailnet }
        return last == .tailcat ? direct : tailnet
    }

    private func apply(_ h: PairedHost, _ probe: Probe?) {
        guard hosts.contains(where: { $0.id == h.id }) else { return }
        if let via = probe?.via { setLastRoute(via, for: h) }
        switch probe?.result {
        case nil:
            status[h.id] = .off(String(localized: "Pair this device to use it"))
        case .success(let ok)?:
            if ok.hostID != h.id {
                status[h.id] = .noAccess(String(localized: "Another computer answered at this address"))
            } else if ok.needsApproval == true {
                status[h.id] = .noAccess(String(localized: "Not allowed yet: connect to ask"))
                setAllowed(false, for: h)
            } else {
                let missing = ok.missingPermissions ?? []
                if missing.contains("screenRecording") {
                    status[h.id] = .noAccess(String(localized: "The Mac needs Screen Recording for Open0"))
                } else if missing.contains("accessibility") {
                    status[h.id] = .noAccess(String(localized: "The Mac needs Accessibility for Open0"))
                } else {
                    status[h.id] = .ready
                }
                setAllowed(true, for: h)
            }
        case .failure(let error)?:
            switch error {
            case ConnectorError.removed:
                // The Mac's person removed this device: forget the Mac, here and, through iCloud, on devices it doesn't allow.
                status[h.id] = nil
                remove(h)
            case ConnectorError.notAllowed(let why), ConnectorError.refused(let why):
                status[h.id] = .noAccess(why)
            case ConnectorError.notThisMac, ConnectorError.notPaired:
                status[h.id] = .noAccess(error.localizedDescription)
            case ConnectorError.noRoute(let why):
                status[h.id] = .off(why)
            default:
                status[h.id] = .off(String(localized: "Not reachable"))
            }
        }
    }

    /// A session or check was told this device was removed.
    func removedByMac(_ host: PairedHost) { removedByMac(hostID: host.id) }

    func removedByMac(hostID: String) {
        guard let h = hosts.first(where: { $0.id == hostID }) else { return }
        status[h.id] = nil
        remove(h)
    }
}
