// SPDX-License-Identifier: Apache-2.0
// Debug builds only: draws the main screens with made-up data and saves them as PNGs, for the App Store screenshots.
//   Open0.app/Contents/MacOS/Open0 -sampleHost YES -sampleMacs YES -renderScreens /path/to/dir
// Nothing real is shown: no server starts, and the Macs and devices are the sample ones.

#if DEBUG
import AppKit
import PortholeHostKit
import SwiftUI

@MainActor
enum SampleScreens {
    private static var windows: [NSWindow] = []

    static func renderIfAsked() {
        guard let dir = UserDefaults.standard.string(forKey: "renderScreens"), HostModel.sample else { return }
        print("SampleScreens: rendering to \(dir)")
        DispatchQueue.main.async { render(to: URL(fileURLWithPath: dir)) }
    }

    private static func render(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        print("SampleScreens: start")
        let clipboard = ClipboardHistory()
        let hosts = HostsModel()
        print("SampleScreens: models ready")
        let screens: [(String, AnyView, CGSize)] = [
            ("panel", AnyView(MenuPanel().environmentObject(HostModel(sample: .sample())).environmentObject(clipboard).environmentObject(hosts)), CGSize(width: 340, height: 0)),
            ("panel-in-use", AnyView(MenuPanel().environmentObject(HostModel(sample: .sample(inUse: true))).environmentObject(clipboard).environmentObject(hosts)), CGSize(width: 340, height: 0)),
            ("macs", AnyView(MacsView().environmentObject(hosts)), CGSize(width: 560, height: 380)),
            ("add-linux", AnyView(AddMacSheet(showLinux: true).environmentObject(hosts)), CGSize(width: 420, height: 0)),
            ("help", AnyView(HelpSomeoneView()), CGSize(width: 440, height: 420)),
        ]
        for (i, (name, view, size)) in screens.enumerated() {
            let host = NSHostingView(rootView: view.themed().background(Color(nsColor: .windowBackgroundColor)))
            var frame = CGRect(origin: .zero, size: size)
            if size.height == 0 { frame.size.height = host.fittingSize.height }
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = host
            window.setFrameOrigin(CGPoint(x: 40 + CGFloat(i) * 30, y: 80 + CGFloat(i) * 30))
            window.orderFrontRegardless()
            windows.append(window)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { save(host, to: dir.appendingPathComponent("\(name).png")) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { NSApp.terminate(nil) }
    }

    private static func save(_ view: NSView, to url: URL) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print("SampleScreens: wrote \(url.lastPathComponent) \(view.bounds.size)")
    }
}
#endif
