// SPDX-License-Identifier: Apache-2.0
// The terminal, drawn by SwiftTerm on both platforms. The Mac on the other end is
// not trusted with this device: it can't touch the clipboard or open links by itself.

import PortholeCore
import SwiftTerm
import SwiftUI

#if os(iOS)
typealias TerminalRepresentable = UIViewRepresentable
#else
typealias TerminalRepresentable = NSViewRepresentable
#endif

struct TerminalScreen: TerminalRepresentable {
    let model: SessionModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    private func make(_ c: Coordinator) -> TerminalView {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        TerminalFont.apply(to: view)
        view.nativeForegroundColor = .white
        view.nativeBackgroundColor = .black
        #if os(iOS)
        view.backgroundColor = .black
        #endif
        view.terminalDelegate = c
        c.attach(view)
        DispatchQueue.main.async {
            #if os(iOS)
            _ = view.becomeFirstResponder()
            #else
            view.window?.makeFirstResponder(view)
            #endif
        }
        return view
    }

    #if os(iOS)
    func makeUIView(context: Context) -> TerminalView { make(context.coordinator) }
    func updateUIView(_ view: TerminalView, context: Context) {}
    #else
    func makeNSView(context: Context) -> TerminalView { make(context.coordinator) }
    func updateNSView(_ view: TerminalView, context: Context) {}
    #endif

    final class Coordinator: NSObject, TerminalViewDelegate {
        private let model: SessionModel
        private var replaying = false

        init(model: SessionModel) { self.model = model }

        @MainActor
        func attach(_ view: TerminalView) {
            model.onTerminal = { [weak self, weak view] event in
                guard let self, let view else { return }
                switch event {
                case .reset:
                    view.getTerminal().resetToInitialState()
                case .output(let data):
                    view.feed(byteArray: [UInt8](data)[...])
                case .replay(let data):
                    // Old output can hold queries; answering them would type into the shell.
                    self.replaying = true
                    view.feed(byteArray: [UInt8](data)[...])
                    self.replaying = false
                }
            }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            guard !replaying else { return }
            let d = Data(data)
            MainActor.assumeIsolated { model.type(d) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated { model.resize(cols: newCols, rows: newRows) }
        }

        /// Only after a tap or click on the link, and only web addresses.
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) else { return }
            #if os(iOS)
            UIApplication.shared.open(url)
            #else
            NSWorkspace.shared.open(url)
            #endif
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// How the session is connected, in a few words.
extension SessionModel {
    var summary: String {
        var parts = [route.isEmpty ? "" : ConnectionMode.label(stored: route)]
        if !path.isEmpty { parts.append(path) }
        if let ms = latencyMs { parts.append("\(ms) ms") }
        if kind == .screen { parts.append("\(fps) fps") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
