// SPDX-License-Identifier: Apache-2.0
// Get Help is free, and so is one computer's screen (see FreeTier). More computers, the terminal, clipboard and
// files, groups, widgets, the Live Activity, Apple Watch and iCloud sync need Premium in the App Store app, as a yearly
// subscription or a one-time purchase. Builds from source have everything (PORTHOLE_PREMIUM is empty).
// Purchases are between the user and Apple: nothing about them goes to any Porthole server.

import StoreKit
import SwiftUI

@MainActor
final class Premium: ObservableObject {
    static let shared = Premium(required: Bundle.main.object(forInfoDictionaryKey: "PortholePremium") as? String == "YES")
    static let yearlyID = "app.porthole.ios.premium.yearly"
    static let lifetimeID = "app.porthole.ios.premium.lifetime"

    enum Plan: Equatable { case none, yearly, lifetime }

    let required: Bool
    @Published private(set) var plan = Plan.none
    @Published private(set) var yearly: Product?
    @Published private(set) var lifetime: Product?
    @Published private(set) var trial: String?          // e.g. "7 days", if this Apple Account can have it
    @Published private(set) var loadFailed = false
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    /// StoreKit has been asked since launch.
    @Published private(set) var refreshed = false
    private var updates: Task<Void, Never>?

    init(required: Bool) {
        self.required = required
        #if DEBUG
        if required, let fake = Self.debugPlan { plan = fake; refreshed = true; return }
        #endif
        // Asking the App Store can show a sign-in box, so free Get Help never causes one.
        if required, UserDefaults.standard.bool(forKey: Self.boughtKey) { listen() }
    }

    private static let boughtKey = "premium.bought"

    #if DEBUG
    private static var debugPlan: Plan? {
        switch UserDefaults.standard.string(forKey: "premiumPlan") {
        case "lifetime": .lifetime
        case "yearly": .yearly
        default: nil
        }
    }
    #endif

    private func listen() {
        guard required, updates == nil else { return }
        updates = Task { [weak self] in
            await self?.refresh()
            for await result in Transaction.updates {       // renewals, refunds, Ask to Buy, offer codes
                if case .verified(let t) = result { await t.finish() }
                await self?.refresh()
            }
        }
    }

    deinit { updates?.cancel() }

    var unlocked: Bool { !required || plan != .none }

    /// For what the app shows on its own (widgets, Apple Watch): someone who bought keeps them while StoreKit is
    /// first asked after launch, so they don't flicker away.
    var keepsExtras: Bool { unlocked || (!refreshed && UserDefaults.standard.bool(forKey: Self.boughtKey)) }

    /// Asks StoreKit again before saying no, so a purchase made elsewhere counts at once. Works offline.
    func check() async -> Bool {
        if !unlocked { listen(); await refresh() }
        return unlocked
    }

    func refresh() async {
        guard required else { return }
        #if DEBUG
        // `-premiumPlan lifetime` (or yearly) in Debug builds: Premium without a purchase, for screenshots.
        if let fake = Self.debugPlan { plan = fake; refreshed = true; return }
        #endif
        var found = Plan.none
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result, t.revocationDate == nil else { continue }
            if t.productID == Self.lifetimeID { found = .lifetime }
            if t.productID == Self.yearlyID, found == .none { found = .yearly }
        }
        plan = found
        refreshed = true
        if found != .none { UserDefaults.standard.set(true, forKey: Self.boughtKey) }
    }

    func load() async {
        guard required else { return }
        listen()
        loadFailed = false
        do {
            let products = try await Product.products(for: [Self.yearlyID, Self.lifetimeID])
            yearly = products.first { $0.id == Self.yearlyID }
            lifetime = products.first { $0.id == Self.lifetimeID }
            loadFailed = yearly == nil && lifetime == nil
            if let s = yearly?.subscription, let offer = s.introductoryOffer, offer.paymentMode == .freeTrial,
               await s.isEligibleForIntroOffer {
                let p = offer.period
                let days = (p.unit == .week ? 7 : 1) * p.value * offer.periodCount
                trial = p.unit == .day || p.unit == .week ? "\(days) days" : nil
            } else {
                trial = nil
            }
        } catch {
            loadFailed = true
        }
    }

    func buy(_ product: Product) async {
        await run {
            switch try await product.purchase() {
            case .success(.verified(let t)): await t.finish()
            case .success(.unverified): self.message = String(localized: "Apple couldn't verify this purchase. You can try Restore Purchases.")
            case .pending: self.message = String(localized: "Waiting for approval. Open0 unlocks once it's approved.")
            case .userCancelled: break
            @unknown default: break
            }
        }
    }

    func restore() async {
        await run {
            try await AppStore.sync()
            await self.refresh()
            if self.plan == .none { self.message = String(localized: "No purchase was found for this Apple Account.") }
        }
    }

    private func run(_ work: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do { try await work() }
        catch StoreKitError.userCancelled {}
        catch { message = String(localized: "The App Store couldn't complete this. Try again in a moment.") }
        await refresh()
    }
}

/// Why the paywall opened: one line under the heading.
enum PaywallReason: Equatable {
    case moreComputers, locked(String), terminal, clipboard, groups, sync, widgets, lockScreen, watch, autoAnswer

    var text: String {
        switch self {
        case .moreComputers: String(localized: "One computer is free. Premium adds as many as you like.")
        case .locked(let name): String(localized: "Without Premium, only the first computer you added opens. \(name) stays saved for when you have it.")
        case .terminal: String(localized: "The terminal is part of Premium. Sharing your first computer's screen stays free.")
        case .clipboard: String(localized: "Copy, paste and sending files are part of Premium.")
        case .groups: String(localized: "Groups are part of Premium.")
        case .sync: String(localized: "iCloud sync is part of Premium.")
        case .widgets: String(localized: "Siri, Spotlight, widgets and controls are part of Premium.")
        case .lockScreen: String(localized: "Sessions on the Lock Screen are part of Premium.")
        case .watch: String(localized: "Apple Watch is part of Premium.")
        case .autoAnswer: String(localized: "Answering calls automatically is part of Premium. Calls with a tap stay free.")
        }
    }
}

struct PaywallView: View {
    var reason: PaywallReason? = nil
    @ObservedObject var premium = Premium.shared
    @Environment(\.dismiss) private var dismiss
    @State private var redeeming = false
    @State private var managing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    AppGlyph(size: 76)
                    Text(heading).font(.title.bold()).multilineTextAlignment(.center)
                    if premium.plan == .none, let reason {
                        Text(reason.text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        row("plus.circle", String(localized: "Add as many computers as you like"))
                        row("terminal", String(localized: "Use a terminal on computers that allow it"))
                        row("doc.on.doc", String(localized: "Copy, paste and send files"))
                        row("square.grid.2x2", String(localized: "Groups, widgets, the Lock Screen and Apple Watch"))
                        row("icloud", String(localized: "Sync your computers with iCloud"))
                        row("gift", String(localized: "Free: Get Help, and your first computer's screen"))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    if premium.plan == .none { plans } else { owned }
                    if let m = premium.message { Text(m).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                    footer
                }
                .padding()
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Open0 Premium")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .task { await premium.load(); await premium.refresh() }
        .offerCodeRedemption(isPresented: $redeeming) { _ in Task { await premium.refresh() } }
        .manageSubscriptionsSheet(isPresented: $managing)
        .onChange(of: premium.plan) { old, now in if old == .none, now != .none, !redeeming { dismiss() } }
    }

    private var heading: String {
        switch premium.plan {
        case .none: String(localized: "Your computers, from anywhere")
        case .yearly: String(localized: "You have Premium")
        case .lifetime: String(localized: "You have Premium for life")
        }
    }

    @ViewBuilder private var plans: some View {
        if let p = premium.yearly {
            option(p, title: premium.trial.map { String(localized: "Free for \($0), then \(p.displayPrice) a year") } ?? String(localized: "\(p.displayPrice) a year"),
                   detail: String(localized: "Renews yearly until you cancel."), prominent: true)
        }
        if let p = premium.lifetime {
            option(p, title: String(localized: "Buy once for \(p.displayPrice)"), detail: String(localized: "Yours for life. No subscription."), prominent: false)
        }
        if premium.yearly == nil, premium.lifetime == nil {
            if premium.loadFailed {
                Text("Prices couldn't be loaded.").foregroundStyle(.secondary)
                Button("Try Again") { Task { await premium.load() } }
            } else {
                ProgressView()
            }
        }
    }

    @ViewBuilder private var owned: some View {
        if premium.plan == .yearly {
            Button("Manage Subscription") { managing = true }.buttonStyle(.borderedProminent).controlSize(.large)
            if let p = premium.lifetime {
                option(p, title: String(localized: "Switch to lifetime for \(p.displayPrice)"), detail: String(localized: "Then cancel the subscription in Manage Subscription. It isn't cancelled for you."), prominent: false)
            }
        } else {
            Button("Manage Subscriptions") { managing = true }
        }
    }

    private func option(_ product: Product, title: String, detail: String, prominent: Bool) -> some View {
        VStack(spacing: 6) {
            Group {
                let label = Text(title).font(.headline).multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 30)
                if prominent {
                    Button { Task { await premium.buy(product) } } label: { label }.buttonStyle(.borderedProminent)
                } else {
                    Button { Task { await premium.buy(product) } } label: { label }.buttonStyle(.bordered)
                }
            }
            .controlSize(.large)
            .disabled(premium.busy)
            Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private func row(_ symbol: String, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: symbol).foregroundStyle(.tint).frame(width: 28) }
    }

    private var footer: some View {
        VStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { actions }
                VStack(spacing: 10) { actions }
            }
            HStack(spacing: 20) {
                Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                Link("Privacy Policy", destination: URL(string: "https://github.com/open0dev/open0/blob/main/PRIVACY.md")!)
            }
            if premium.plan == .none {
                Text("Payment is charged to your Apple Account. A subscription renews unless cancelled at least 24 hours before the period ends; a free trial not cancelled by then becomes a paid year. Manage or cancel in your App Store account settings.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .font(.footnote)
        .padding(.top, 4)
    }

    @ViewBuilder private var actions: some View {
        Button("Restore Purchases") { Task { await premium.restore() } }.disabled(premium.busy)
        Button("Redeem a Code") { redeeming = true }.disabled(premium.busy)
    }
}
