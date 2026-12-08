// SPDX-License-Identifier: Apache-2.0
// "Add a Device" window: Tailcat pairing QR (5 min, single use), or the
// secret-free Tailscale quick-add link.

import PortholeHostKit
import SwiftUI

struct PairingView: View {
    @EnvironmentObject var model: HostModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var copied = false
    @ScaledMetric(relativeTo: .largeTitle) private var hero: CGFloat = 30
    @ScaledMetric(relativeTo: .largeTitle) private var digitSize: CGFloat = 34

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 12) {
                AppGlyph(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add a Device").font(.title2.weight(.semibold))
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let request = model.pairingRequest {
                approval(request)
            } else if let info = model.pairing {
                content(info)
            } else if let result = model.pairingResult {
                VStack(spacing: 16) {
                    Text(result).font(.title3.weight(.semibold))
                    HStack {
                        Button("New Code") { Task { await model.openPairing() } }
                        Button("Done") { dismissWindow(id: "pairing") }.keyboardShortcut(.defaultAction)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 300)
            } else if let error = model.startError {
                Text(error).foregroundStyle(.secondary).frame(height: 300)
            } else {
                ProgressView("Creating a pairing code…").frame(height: 300)
            }
        }
        .padding(24)
        .frame(width: 460)
        .task { if model.pairing == nil { await model.openPairing() } }
        .onDisappear { Task { await model.closePairing() } }
    }

    private func approval(_ request: HostServer.PairingRequest) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield").font(.system(size: hero)).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            Text("\(request.name) wants to control this Mac").font(.headline).multilineTextAlignment(.center)
            HStack(spacing: 8) {
                ForEach(Array(request.code.enumerated()), id: \.offset) { _, digit in
                    Text(String(digit))
                        .font(.system(size: digitSize, weight: .bold, design: .rounded).monospacedDigit())
                        .frame(width: digitSize * 1.4, height: digitSize * 1.7)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(request.code.map(String.init).joined(separator: " "))
            Text("Allow only if your device shows the same code.").font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Don't Allow", role: .cancel) { model.answerPairing(request, allow: false) }
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity)
                Button("Codes Match, Allow") { model.answerPairing(request, allow: true) }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(maxWidth: 340)
        .panelGlass(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    private var subtitle: String {
        switch model.pairing?.kind {
        case .tailscale: return String(localized: "Your tailnet ACL decides who can connect. No pairing needed.")
        default: return String(localized: "Scan once. The device stays trusted while you use it.")
        }
    }

    @ViewBuilder
    private func content(_ info: PairingInfo) -> some View {
        HStack(alignment: .top, spacing: 20) {
            qr(info.url)
            VStack(alignment: .leading, spacing: 12) {
                step(1, "Open **Open0** on your iPhone, iPad or other Mac.")
                step(2, info.kind == .tailcat ? "Tap **+**, then **Scan Code**." : "Tap **+** and scan, or type this Mac's name: **\(model.snapshot?.tailscale.shortName ?? "this Mac")**")
                step(3, info.kind == .tailcat ? "Point the camera here. On a Mac, paste the copied link instead." : "Make sure Tailscale is on, on that device.")
                Spacer(minLength: 0)
                if let expires = info.expires {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let left = max(0, Int(expires.timeIntervalSinceNow))
                        HStack(spacing: 10) {
                            CountdownRing(left: left, total: 300)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(left > 0 ? "Works once, for 5 minutes" : "Expired").font(.callout)
                                Text(left > 0 ? "Or send the link: AirDrop, Messages…" : "Make a new code to pair.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if info.kind == .tailcat, model.snapshot?.tailscaleActive == true {
            Label("On your tailnet? No code needed. The device finds this Mac under Found on your tailnet.", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }

        if info.kind == .tailcat {
            footnote(String(localized: "Single use. Devices you don't use for \(daysText) are removed automatically. You can remove one any time in Settings › Devices."))
            footnote(String(localized: "Treat this link like a password: scan the code in person, or send it only in an end-to-end encrypted chat such as Messages."))
        } else {
            footnote(String(localized: "This link holds no secret, so it can't grant access. Only your tailnet policy can."))
        }

        HStack {
            Button {
                model.copy(info.url)
                copied = true
            } label: {
                Label(copied ? String(localized: "Copied") : String(localized: "Copy Link"), systemImage: copied ? "checkmark" : "link")
            }
            if let url = URL(string: info.url) {
                ShareLink(item: url) { Label("Share Link…", systemImage: "square.and.arrow.up") }
            }
            if info.kind == .tailcat {
                Button {
                    Task { await model.openPairing(); copied = false }
                } label: {
                    Label("New Code", systemImage: "arrow.clockwise")
                }
            }
            Spacer()
            Button("Done") { dismissWindow(id: "pairing") }
                .keyboardShortcut(.defaultAction)
        }
    }

    private var daysText: String {
        let d = model.settings.autoRevokeDays
        return d > 0 ? Duration.seconds(d * 86400).formatted(.units(allowed: [.days], width: .wide)) : String(localized: "a long time (never, per your settings)")
    }

    private func qr(_ url: String) -> some View {
        Group {
            if let cg = QRCode.cgImage(url, scale: 8) {
                Image(decorative: cg, scale: 2)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "qrcode").font(.largeTitle)
            }
        }
        .padding(12)
        .frame(width: 210, height: 210)
        .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
    }

    private func step(_ n: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.caption.weight(.bold)).foregroundStyle(.white)
                .frame(width: 18, height: 18).background(Color.accentColor, in: Circle())
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How much of the pairing code's life is left.
private struct CountdownRing: View {
    let left: Int
    let total: Int
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorSchemeContrast) private var contrast
    /// Increase Contrast: a thicker ring on a darker track.
    private var width: CGFloat { contrast == .increased ? 6 : 4 }
    var body: some View {
        ZStack {
            Circle().stroke(contrast == .increased ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quaternary), lineWidth: width)
            Circle()
                .trim(from: 0, to: CGFloat(left) / CGFloat(max(total, left, 1)))
                .stroke(left < 60 ? Color.orange : Color.accentColor, style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(still ? nil : .linear(duration: 1), value: left)
            Text(Duration.seconds(left).formatted(.time(pattern: .minuteSecond)))
                .font(.caption2.weight(.semibold).monospacedDigit())
        }
        .frame(width: 44, height: 44)
    }
}
