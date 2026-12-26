// SPDX-License-Identifier: Apache-2.0
// Full-screen session: the Mac's screen edge to edge, with a floating pill
// that expands into controls and collapses out of the way.

import GameController
import PortholeCore
import SwiftUI
import TipKit

struct SessionView: View {
    @StateObject var model: SessionModel
    @EnvironmentObject private var clipboard: ClipboardHistory
    /// Clipboard and files need Premium; the screen, keyboard and pointer don't.
    @ObservedObject private var premium = Premium.shared
    @State private var showPaywall = false
    @State private var pickingFile = false
    @State private var pickingPhoto = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var surface: InputSurfaceView?
    @State private var expanded = true
    @State private var keyboardShown = false
    /// How tall the on-screen keyboard is. A hardware keyboard leaves only a short bar, or nothing.
    @State private var softKeyboardHeight: CGFloat = 0
    @State private var held: Set<UInt16> = []
    @State private var showTutorial = false
    @State private var zoom: CGFloat = 1
    @State private var halfFolded = false
    @State private var upright = true
    @State private var spaceSize = CGSize.zero
    @State private var spaceInsets = EdgeInsets()
    /// Opened by a click on the Mac, so a click elsewhere closes it again.
    @State private var keyboardWasAutomatic = false
    static let autoKeyboardKey = "autoKeyboard", laptopKey = "laptopLayout", hingeKey = "hasHinge", pinKey = "pinSessionControls"
    /// "Trackpad", "Touch", or empty for touch where there is room and trackpad otherwise.
    static let defaultPointerKey = "defaultPointer"
    @AppStorage(autoKeyboardKey) private var autoKeyboard = true
    @AppStorage(laptopKey) private var laptopAllowed = true
    @AppStorage(TrackpadLayout.key) private var showTrackpad = false
    /// Where the person put the trackpad and how large. Empty = the usual place.
    @AppStorage(TrackpadLayout.tallKey) private var placeTall = ""
    @AppStorage(TrackpadLayout.wideKey) private var placeWide = ""
    @GestureState private var panelDrag: PanelDrag?
    @AppStorage(hingeKey) private var hasHinge = false
    /// Keep the controls open instead of tucking them away after connecting.
    @AppStorage(pinKey) private var pinControls = false
    @AppStorage(defaultPointerKey) private var defaultPointer = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var noColor
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .largeTitle) private var endedIcon: CGFloat = 44
    @ScaledMetric(relativeTo: .caption) private var dot: CGFloat = 7
    private let tip = ExtrasTip()

    /// The demo shows everything.
    private var extrasOpen: Bool {
        #if DEBUG
        // `-lockedDemo YES`: the demo as it looks without Premium, for screenshots of the locked extras.
        if UserDefaults.standard.bool(forKey: "lockedDemo") { return premium.unlocked }
        #endif
        return premium.unlocked || model.host.id == DemoMac.id
    }

    /// Folded like a small laptop: the hinge runs across the screen.
    private var laptop: Bool { halfFolded && upright && laptopAllowed }

    /// Touch where there is room (iPad, open iPhone Duo), trackpad otherwise.
    /// Follows folding and resizing until the user picks a mode.
    private var pointerMode: PointerMode {
        if laptop { return .trackpad }
        if let chosen = model.chosenPointerMode { return chosen }
        if let start = PointerMode(rawValue: defaultPointer) { return start }       // Settings › Sessions
        return horizontalSizeClass == .regular && verticalSizeClass == .regular ? .direct : .trackpad
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            SurfaceRepresentable(model: model, mode: pointerMode, laptop: laptop, trackpad: panelRect, onZoom: { zoom = $0 }, onKeyboardHeight: { softKeyboardHeight = $0 }) {
                surface = $0
                $0.sessionActions = sessionActions
            }
                .ignoresSafeArea()
                .onDrop(of: [.item], isTargeted: nil) { providers in
                    guard model.state == .connected, model.extras.hasClipboard else { return false }
                    guard extrasOpen else { showPaywall = true; return false }
                    Incoming.take(providers, for: model.extras, paste: false)
                    return true
                }

            overlayState
            if laptop {
                laptopDeck
            } else {
                controls.padding(.top, 8).zIndex(1)        // never under a trackpad moved up there
                if keyboardShown {
                    VStack { Spacer(); keyRow.padding(6).sessionGlass(RoundedRectangle(cornerRadius: 14, style: .continuous)) }
                } else if trackpadOpen {
                    AnyView(trackpadPanel)       // type-erased for the reason in `controlBar`
                    if expanded, barAtBottom {
                        VStack { Spacer(); controlBar.padding(.bottom, 12) }
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                } else if expanded {
                    VStack { Spacer(); controlBar.padding(.bottom, 12) }
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                } else if pointerMode == .trackpad, model.state == .connected {
                    VStack { Spacer(); clickBar.padding(.bottom, 12) }
                }
            }
            if let call = model.call {
                CallOverlay(call: call, bottomInset: callInset)
            }
            if showTutorial {
                TutorialView(mode: pointerMode) {
                    showTutorial = false
                    _ = surface?.becomeFirstResponder()
                }
                .id(pointerMode)
            }
        }
        .onChange(of: model.state) { _, state in
            if state == .connected, !TutorialStep.seen(pointerMode) { showTutorial = true }
            if state == .connected { Task { await ExtrasTip.connected.donate() } }
        }
        .spokenStatus(model)
        .onGeometryChange(for: Bool.self) { $0.size.height > $0.size.width } action: { upright = $0 }
        .background {
            GeometryReader { g in
                Color.clear
                    .onChange(of: g.size, initial: true) { measure(g) }
                    .onChange(of: g.safeAreaInsets) { measure(g) }
            }
        }
        .modifier(ExtrasHooks(extras: model.extras, pickingFile: $pickingFile, pickingPhoto: $pickingPhoto) { _ = surface?.becomeFirstResponder() })
        .sheet(isPresented: $showPaywall, onDismiss: { _ = surface?.becomeFirstResponder() }) { PaywallView(reason: .clipboard) }
        .onHalfFold { half in
            halfFolded = half == true
            if half != nil { hasHinge = true }
        }
        .onChange(of: model.typing.count) { typingChanged(model.typing.on) }
        .onChange(of: laptop) { _, on in if on, keyboardShown { setKeyboard(false) } }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .liveActivity(model)
        .onAppear {
            model.extras.history = clipboard
            model.premium = { Premium.shared.unlocked ? true : nil }
            let host = model.host
            model.autoAnswer = {
                FreeTier.canAutoAnswer(host, premium: Premium.shared.unlocked) && AutoAnswerStore.isOn(host.id)
                    && UIApplication.shared.applicationState == .active
            }
            model.start()
        }
        .onDisappear { model.stop() }
        .task {
            // Collapse the controls a few seconds after connecting.
            try? await Task.sleep(for: .seconds(4))
            guard !pinControls else { return }
            // Controls that vanish are hard to use with these.
            guard !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
            expanded = false
        }
    }

    /// For Switch Control, Voice Control and the VoiceOver rotor, after the surface's own clicks and scrolling.
    private var sessionActions: [UIAccessibilityCustomAction] {
        [
            UIAccessibilityCustomAction(name: String(localized: "Keyboard")) { _ in toggleKeyboard(); return true },
            UIAccessibilityCustomAction(name: String(localized: "Trackpad")) { _ in
                guard !laptop else { return false }
                toggleTrackpad()
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Close Session")) { _ in close(); return true },
        ]
    }

    /// Increase Contrast: thicker, brighter outlines.
    private var strongEdges: Bool { contrast == .increased }

    private var trackpadOpen: Bool {
        showTrackpad && !laptop && !keyboardShown && !showTutorial && model.state == .connected
    }

    /// Where the panel rests. While it is dragged only the panel moves; the picture follows when it is let go.
    private var panelRect: CGRect? {
        guard trackpadOpen, spaceSize.width > 0 else { return nil }
        return placement?.panel(in: panelSpace)
            ?? TrackpadLayout.panel(in: spaceSize, bottomInset: spaceInsets.bottom, trailingInset: spaceInsets.trailing)
    }

    /// Everywhere the panel can go: clear of the notch and of the status buttons on top.
    private var panelSpace: CGRect {
        let m = TrackpadLayout.margin, top = spaceInsets.top + 52
        return CGRect(x: spaceInsets.leading + m, y: top,
                      width: max(spaceSize.width - spaceInsets.leading - spaceInsets.trailing - 2 * m, 1),
                      height: max(spaceSize.height - top - spaceInsets.bottom - m, 1))
    }

    private var placement: TrackpadLayout.Placement? {
        .init(stored: TrackpadLayout.docked(in: spaceSize) ? placeTall : placeWide)
    }

    private func setPlacement(_ panel: CGRect?) {
        let stored = panel.map { TrackpadLayout.Placement($0, in: panelSpace).stored } ?? ""
        if TrackpadLayout.docked(in: spaceSize) { placeTall = stored } else { placeWide = stored }
    }

    /// Keeps a call's picture clear of a trackpad in the lower half.
    private var callInset: CGFloat {
        guard let panel = panelRect else { return expanded ? 150 : 80 }
        guard panel.midY > spaceSize.height / 2 else { return 80 }
        return max(80, min(spaceSize.height - spaceInsets.bottom - panel.minY - 36, spaceSize.height * 0.6))
    }

    fileprivate struct PanelDrag: Equatable {
        enum Part { case all, leftCorner, rightCorner }
        var part: Part
        var by: CGSize
    }

    private func apply(_ drag: PanelDrag, to panel: CGRect) -> CGRect {
        switch drag.part {
        case .all: TrackpadLayout.moved(panel, by: drag.by, in: panelSpace)
        case .leftCorner, .rightCorner:
            TrackpadLayout.resized(panel, by: drag.by, leftCorner: drag.part == .leftCorner, in: panelSpace)
        }
    }

    private func panelGesture(_ part: PanelDrag.Part) -> some Gesture {
        // Global, because the panel itself moves under the finger.
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($panelDrag) { v, drag, _ in drag = PanelDrag(part: part, by: v.translation) }
            .onEnded { v in
                guard let panel = panelRect else { return }
                setPlacement(apply(PanelDrag(part: part, by: v.translation), to: panel))
            }
    }

    /// Drag the strip to move the panel, or an arrow at either end to resize it. Double-tap: back to the usual place.
    private var panelHandle: some View {
        HStack(spacing: 0) {
            panelCorner(.leftCorner)
            Capsule().fill(Color.white.opacity(strongEdges ? 0.9 : 0.5))
                .frame(width: 40, height: 5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { setPlacement(nil) }
                .gesture(panelGesture(.all))
                .accessibilityElement()
                .accessibilityLabel("Move trackpad")
                .accessibilityAdjustableAction { step(.all, $0 == .increment ? CGSize(width: 0, height: -80) : CGSize(width: 0, height: 80)) }
                .accessibilityAction(named: "Reset Trackpad") { setPlacement(nil) }
            panelCorner(.rightCorner)
        }
        .frame(height: TrackpadLayout.handle)
        .environment(\.layoutDirection, .leftToRight)
    }

    private func panelCorner(_ part: PanelDrag.Part) -> some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.footnote.weight(.semibold))
            .rotationEffect(.degrees(part == .leftCorner ? 0 : 90))
            .foregroundStyle(.white.opacity(strongEdges ? 1 : 0.7))
            .frame(width: 48, height: TrackpadLayout.handle)
            .contentShape(Rectangle())
            .gesture(panelGesture(part))
            .accessibilityElement()
            .accessibilityLabel("Resize trackpad")
            .accessibilityAdjustableAction { direction in
                let by: CGFloat = direction == .increment ? 40 : -40
                step(part, CGSize(width: part == .leftCorner ? -by : by, height: -by))
            }
            .accessibilityHidden(part == .rightCorner)      // one is enough
    }

    private func step(_ part: PanelDrag.Part, _ by: CGSize) {
        guard let panel = panelRect else { return }
        setPlacement(apply(PanelDrag(part: part, by: by), to: panel))
    }

    @ViewBuilder private var trackpadPanel: some View {
        if let rest = panelRect {
            let panel = panelDrag.map { apply($0, to: rest) } ?? rest
            VStack(spacing: 0) {
                panelHandle
                // Only drawn: touches pass through to the session surface.
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.1))
                    .strokeBorder(Color.white.opacity(strongEdges ? 0.7 : 0.3), lineWidth: strongEdges ? 2 : 1)
                    .frame(height: TrackpadLayout.pad(panel).height)
                    .allowsHitTesting(false)
                HStack(spacing: 6) {
                    PadButton(name: "Click") { surface?.holdButton(.left, down: $0) } tap: { surface?.buttonClick(.left) }
                    PadButton(name: "Right-click") { surface?.holdButton(.right, down: $0) } tap: { surface?.buttonClick(.right) }
                }
                .frame(height: TrackpadLayout.buttons - 6)
                .padding(.top, 6)
            }
            .frame(width: panel.width, height: panel.height)
            .background {
                // Over the picture it must stay visible on light windows.
                if !TrackpadLayout.docked(in: spaceSize) || placement != nil || panelDrag != nil {
                    Color.clear.sessionGlass(RoundedRectangle(cornerRadius: 20, style: .continuous)).padding(-6).allowsHitTesting(false)
                }
            }
            .position(x: panel.midX, y: panel.midY)
            .ignoresSafeArea()
            .foregroundStyle(.white)
        }
    }

    private var laptopDeck: some View {
        GeometryReader { g in
            VStack(spacing: 6) {
                controls
                if keyboardShown {
                    keyRow.padding(6)
                } else if model.state == .connected {
                    LaptopDeck(held: held, platform: model.platform, tap: { key in
                        surface?.tapKey(key)
                        surface?.releaseModifiers()     // for one key, as on the iPhone's own keyboard
                        held.removeAll()
                    }, toggle: toggleHeld)
                    // Only drawn: touches pass through to the session surface.
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                        .strokeBorder(Color.white.opacity(strongEdges ? 0.6 : 0.14), lineWidth: strongEdges ? 2 : 1)
                        .frame(maxWidth: 360)
                        .padding(.vertical, 8)
                        .padding(.bottom, g.safeAreaInsets.bottom)
                        .allowsHitTesting(false)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity)
            .frame(height: (g.size.height + g.safeAreaInsets.top + g.safeAreaInsets.bottom) / 2, alignment: .top)
            .offset(y: (g.size.height + g.safeAreaInsets.top + g.safeAreaInsets.bottom) / 2 - g.safeAreaInsets.top)
        }
        .ignoresSafeArea(.keyboard)
        .foregroundStyle(.white)
    }

    private var clickBar: some View {
        HStack(spacing: 8) { clickButtons }
        .padding(6)
        .sessionGlass(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .foregroundStyle(.white)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder private var clickButtons: some View {
        clickButton("Click", "Click") { surface?.buttonClick(.left) }
        clickButton("Double", "Double-click") { surface?.buttonClick(.left, count: 2) }
        clickButton("Right", "Right-click") { surface?.buttonClick(.right) }
    }

    private func clickButton(_ label: LocalizedStringKey, _ name: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.callout.weight(.semibold))
                .frame(minWidth: 84, minHeight: 44)
                .chromeFill(in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }

    // MARK: Connecting / ended

    @ViewBuilder
    private var overlayState: some View {
        switch model.state {
        case .connecting:
            VStack(spacing: 14) {
                ProgressView().controlSize(.large).tint(.white)
                Text(model.waitingForApproval ? "Waiting for \(model.host.name) to allow this device…"
                     : model.reconnecting ? "Reconnecting to \(model.host.name)…" : "Connecting to \(model.host.name)…")
                    .foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center).frame(maxWidth: 320)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ended(let reason):
            VStack(spacing: 14) {
                Image(systemName: "bolt.horizontal.circle").font(.system(size: endedIcon)).accessibilityHidden(true).foregroundStyle(.white.opacity(0.7))
                Text(reason).foregroundStyle(.white).multilineTextAlignment(.center).frame(maxWidth: 320)
                HStack(spacing: 12) {
                    if model.canRetry { Button("Reconnect") { model.start() }.buttonStyle(.borderedProminent) }
                    Button("Close") { close() }.buttonStyle(.bordered).tint(.white)
                }
            }
            .padding(24)
            .sessionGlass(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .connected:
            EmptyView()
        }
    }

    // MARK: Floating controls

    /// The bar sits at the bottom, where thumbs are, unless the keyboard or the trackpad is there.
    private var barAtBottom: Bool { !laptop && !keyboardShown && (!trackpadOpen || panelAtTop) }

    /// The trackpad was moved to where the open control bar would be on top.
    private var panelAtTop: Bool {
        guard placement != nil, let panel = panelRect else { return false }     // its usual place is clear of the bar
        // One row of controls, or two on a small upright phone.
        return panel.minY < spaceInsets.top + 52 + (TrackpadLayout.docked(in: spaceSize) ? 130 : 84)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            statusBar
            if expanded, !barAtBottom {
                controlBar
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            UnlockBanner(model: model) { _ = surface?.becomeFirstResponder() }
            QualitySuggestion(model: model)
            ExtrasBanner(extras: model.extras)
            if model.state == .connected, !showTutorial, !keyboardShown {
                TipView(tip).frame(maxWidth: 420).padding(.horizontal, 12)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .calmAnimation(model.suggestion)
        .calmAnimation(expanded)
    }

    /// Status on top: a small capsule that shows or hides the controls, zoom, and Close.
    private var statusBar: some View {
        HStack(spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    statusMark
                    Text(model.host.name).lineLimit(1).layoutPriority(1)
                    if expanded {
                        Text(hudText).foregroundStyle(.secondary).lineLimit(1)
                    } else if let ms = model.latencyMs {
                        Text("\(ms) ms").monospacedDigit().lineLimit(1).layoutPriority(1)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2.weight(.bold))
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .sessionGlass(Capsule(), interactive: true)
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel(expanded ? "Hide controls" : "Show controls")
            .accessibilityValue(statusName)
            if zoom > 1 || expanded { zoomButton }
            Spacer(minLength: 0)
            Button { close() } label: {
                Image(systemName: "xmark")
                    .font(.callout.weight(.bold))
                    .frame(width: 34, height: 34)
                    .sessionGlass(Circle(), interactive: true)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel("Disconnect")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
    }

    /// Zooms in, or back out to the whole screen.
    private var zoomButton: some View {
        Button { surface?.setZoom(zoom > 1 ? 1 : 2.5) } label: {
            HStack(spacing: 5) {
                Image(systemName: zoom > 1 ? "minus.magnifyingglass" : "plus.magnifyingglass")
                Text(zoom > 1 ? "\(Double(zoom).formatted(.number.precision(.fractionLength(1))))×" : String(localized: "Zoom")).monospacedDigit().lineLimit(1).fixedSize()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .sessionGlass(Capsule(), interactive: true)
            .padding(.vertical, 6).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .foregroundStyle(.white)
        .disabled(model.state != .connected)
        .accessibilityLabel(zoom > 1 ? String(localized: "Show whole screen") : String(localized: "Zoom in"))
    }

    /// One bar for everything: clicks and held keys on top, then the controls. Rare ones are under ⋯.
    private var controlBar: some View {
        // Type-erased on purpose. The three layouts below repeat these groups, and their full generic type grew so
        // large with the call button that building its metadata overflowed the main thread's stack: the app crashed
        // the moment a session's bar first showed (0.6.7). AnyView keeps the type small; the bar is cheap to redraw.
        let pointer = AnyView(pointerButtons), clip = AnyView(clipboardButtons), more = AnyView(moreMenu)
        return VStack(spacing: 8) {
            if barAtBottom, !trackpadOpen, pointerMode == .trackpad, model.state == .connected {
                HStack(spacing: 8) { clickButtons }
            }
            if !keyboardShown, !laptop, !held.isEmpty {
                keyRow.transition(.opacity)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { pointer; clip; Spacer(minLength: 0); more }
                HStack(spacing: 6) { pointer; clip; Spacer(minLength: 0); more }
                VStack(spacing: 4) {        // small phones
                    HStack(spacing: 10) { pointer; Spacer(minLength: 0) }
                    HStack(spacing: 10) { clip; Spacer(minLength: 0); more }
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xLarge)         // the large content viewer has their names
        }
        .padding(10)
        .sessionGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .frame(maxWidth: 560)
        .padding(.horizontal, 12)
        .foregroundStyle(.white)
    }

    @ViewBuilder private var pointerButtons: some View {
        if model.canChangeQuality {
            Menu { QualityMenuItems(model: model) } label: {
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .font(.callout.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .chromeFill(in: Circle())
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .hoverEffect()
            .accessibilityLabel("Quality")
        }
        if !laptop {
            Picker("Pointer", selection: Binding(get: { pointerMode }, set: { model.chosenPointerMode = $0 })) {
                Image(systemName: "rectangle.and.hand.point.up.left").accessibilityLabel("Trackpad").tag(PointerMode.trackpad)
                Image(systemName: "hand.tap").accessibilityLabel("Touch").tag(PointerMode.direct)
            }
            .pickerStyle(.segmented)
            .frame(width: 84)
        }
        if let call = model.call { CallButton(call: call) }
        round("keyboard", keyboardShown ? "Hide keyboard" : "Show keyboard", active: keyboardShown) { toggleKeyboard() }
        if !laptop {
            round("computermouse", showTrackpad ? "Hide trackpad" : "Show trackpad", active: showTrackpad) { toggleTrackpad() }
        }
    }

    @ViewBuilder private var clipboardButtons: some View {
        if clipboard.enabled, model.extras.hasClipboard, extrasOpen {
            HistoryControlButton(history: clipboard, extras: model.extras)
        }
        ExtrasButton(extras: model.extras, pickingFile: $pickingFile, pickingPhoto: $pickingPhoto,
                     showPremium: extrasOpen ? nil : { showPaywall = true }) { _ = surface?.becomeFirstResponder() }
    }

    /// Shortcuts that are hard to press from here (Control-Up on a Mac, Control-Alt-Tab on a PC), only the ones
    /// for the system it runs, and the rarely used.
    private var moreMenu: some View {
        Menu {
            let shortcuts = SystemShortcut.available(on: model.platform)
            ForEach(shortcuts, id: \.self) { shortcut in
                Button { sendShortcut(shortcut) } label: { Label(shortcut.title, systemImage: shortcut.symbol) }
                    .disabled(model.state != .connected)
            }
            if !shortcuts.isEmpty { Divider() }
            Button { surface?.releaseModifiers(); held.removeAll(); showTutorial = true } label: {
                Label("Practice Gestures", systemImage: "questionmark.circle")
            }
            if trackpadOpen, placement != nil {
                Button { setPlacement(nil) } label: { Label("Reset Trackpad", systemImage: "arrow.counterclockwise") }
            }
            Toggle(isOn: $pinControls) { Label("Keep Controls Open", systemImage: "pin") }
            Button { expanded = false } label: { Label("Hide Controls", systemImage: "eye.slash") }
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.callout.weight(.semibold))
                .frame(width: 34, height: 34)
                .chromeFill(in: Circle())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .hoverEffect()
        .accessibilityLabel("More")
    }

    private var keyRow: some View {
        HStack(spacing: 6) {
            keyRowKeys
            // There is no other way to put the keyboard away once the controls tuck themselves in.
            if keyboardShown, softKeyboardOnScreen {
                hideKeyboardButton
            }
        }
    }

    /// The software keyboard is up (not only the short bar iOS shows over a hardware keyboard).
    private var softKeyboardOnScreen: Bool { softKeyboardHeight > 120 }

    private var hideKeyboardButton: some View {
        Button {
            keyboardWasAutomatic = false
            setKeyboard(false)
        } label: {
            Image(systemName: "keyboard.chevron.compact.down")
                .font(.callout.weight(.semibold))
                .frame(minWidth: 44, minHeight: 32)
                .chromeFill(in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .accessibilityLabel("Hide keyboard")
        .accessibilityShowsLargeContentViewer { Label("Hide keyboard", systemImage: "keyboard.chevron.compact.down") }
    }

    private var keyRowKeys: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                modifier(model.platform.controlLabel, KeyMap.HID.leftControl)
                modifier(model.platform.optionLabel, KeyMap.HID.leftOption)
                modifier("⇧", KeyMap.HID.leftShift)
                modifier("⌘", KeyMap.HID.leftCommand)
                key("esc") { surface?.tapKey(KeyMap.HID.escape) }
                key("tab") { surface?.tapKey(KeyMap.HID.tab) }
                key("←") { surface?.tapKey(KeyMap.HID.left) }
                key("↓") { surface?.tapKey(KeyMap.HID.down) }
                key("↑") { surface?.tapKey(KeyMap.HID.up) }
                key("→") { surface?.tapKey(KeyMap.HID.right) }
            }
        }
    }

    @ViewBuilder private var statusMark: some View {
        if noColor {
            Image(systemName: model.state == .connected ? "checkmark" : model.state == .connecting ? "ellipsis" : "xmark")
                .font(.caption2.weight(.bold)).foregroundStyle(statusColor).accessibilityLabel(statusName)
        } else {
            Circle().fill(statusColor).frame(width: dot, height: dot).accessibilityElement().accessibilityLabel(statusName)
        }
    }

    private var statusName: Text {
        switch model.state {
        case .connected: return model.latencyMs.map { Text("Connected, \($0) ms") } ?? Text("Connected")
        case .connecting: return Text("Connecting")
        case .ended: return Text("Disconnected")
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .connected:
            if let ms = model.latencyMs, ms > 120 { return .orange }
            return .green
        case .connecting: return .yellow
        case .ended: return .red
        }
    }

    private var hudText: String {
        model.summary
    }

    // MARK: Buttons

    private func round(_ symbol: String, _ name: LocalizedStringKey, active: Bool = false, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.callout.weight(.semibold))
                .frame(width: 34, height: 34)
                .chromeFill(active, in: Circle())
                .foregroundStyle(active ? .white : tint)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .accessibilityLabel(name)
        .accessibilityShowsLargeContentViewer { Label(name, systemImage: symbol) }
    }

    private func modifier(_ label: String, _ usage: UInt16) -> some View {
        Button {
            toggleHeld(usage)
        } label: {
            Text(label).font(.callout.weight(.bold))
                .frame(minWidth: 40, minHeight: 32)
                .chromeFill(held.contains(usage), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(DeckKey.name(of: label))
        .accessibilityAddTraits(held.contains(usage) ? .isSelected : [])
    }

    private func key(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.callout.weight(.medium))
                .frame(minWidth: 40, minHeight: 32)
                .chromeFill(in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(DeckKey.name(of: label))
    }

    private func measure(_ g: GeometryProxy) {
        let s = g.safeAreaInsets
        spaceInsets = s
        spaceSize = CGSize(width: g.size.width + s.leading + s.trailing, height: g.size.height + s.top + s.bottom)
        model.extras.area = laptop ? CGSize(width: spaceSize.width, height: spaceSize.height / 2) : spaceSize
    }

    private func toggleHeld(_ usage: UInt16) {
        if surface?.toggleModifier(usage) == true { held.insert(usage) } else { held.remove(usage) }
    }

    private func sendShortcut(_ shortcut: SystemShortcut) {
        // Held toolbar modifiers would turn Control-Up into another shortcut.
        surface?.releaseModifiers()
        held.removeAll()
        model.send(shortcut)
    }

    private func toggleTrackpad() {
        if keyboardShown { keyboardWasAutomatic = false; setKeyboard(false); showTrackpad = true } else { showTrackpad.toggle() }
    }

    private func toggleKeyboard() {
        keyboardWasAutomatic = false
        setKeyboard(!keyboardShown)
    }

    private func setKeyboard(_ shown: Bool) {
        guard let surface else { return }
        keyboardShown = shown
        surface.softKeyboardVisible = shown
        if !surface.isFirstResponder { _ = surface.becomeFirstResponder() }
    }

    private func typingChanged(_ typing: Bool) {
        guard autoKeyboard, !laptop, !showTutorial, GCKeyboard.coalesced == nil else { return }
        if typing, !keyboardShown {
            setKeyboard(true)
            keyboardWasAutomatic = true
        } else if !typing, keyboardShown, keyboardWasAutomatic {
            setKeyboard(false)
        }
    }

    private func close() {
        surface?.releaseModifiers()
        held.removeAll()
        model.stop()
        dismiss()
    }
}

/// Held down while touched, so another finger can drag with it.
private struct PadButton: View {
    let name: LocalizedStringKey
    let press: (Bool) -> Void
    let tap: () -> Void
    @GestureState private var touching = false
    @State private var down = false

    var body: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.white.opacity(down ? 0.4 : 0.16))
            .overlay { Text(name).font(.callout.weight(.semibold)) }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($touching) { _, on, _ in on = true })
            .onChange(of: touching) { _, on in set(on) }
            .onDisappear { set(false) }
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
    }

    private func set(_ on: Bool) {
        guard on != down else { return }
        down = on
        press(on)
    }
}

struct SurfaceRepresentable: UIViewRepresentable {
    @ObservedObject var model: SessionModel
    let mode: PointerMode
    var laptop = false
    var trackpad: CGRect?
    let onZoom: (CGFloat) -> Void
    var onKeyboardHeight: (CGFloat) -> Void = { _ in }
    let onCreate: (InputSurfaceView) -> Void

    func makeUIView(context: Context) -> InputSurfaceView {
        let view = InputSurfaceView(renderer: model.renderer)
        let m = model
        view.onEvent = { event in m.send(event) }
        view.lag = { [weak m] in m?.lagNow }
        view.canHidePointer = { [weak m] in m?.canHidePointer == true }
        view.onPointerInPicture = { [weak m] in m?.showPointerInPicture($0) }
        view.mode = mode
        view.onZoom = onZoom
        view.onKeyboardHeight = onKeyboardHeight
        view.accessibilityLabel = String(localized: "Screen of \(model.host.name)")
        DispatchQueue.main.async {
            onCreate(view)
            // Stay first responder for hardware keys; the soft keyboard stays
            // hidden until the keyboard button is tapped.
            _ = view.becomeFirstResponder()
        }
        return view
    }

    func updateUIView(_ view: InputSurfaceView, context: Context) {
        view.laptop = laptop
        view.trackpad = trackpad
        view.mode = mode
    }
}
