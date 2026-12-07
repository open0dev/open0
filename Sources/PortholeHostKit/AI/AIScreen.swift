// SPDX-License-Identifier: Apache-2.0
// Screenshots for an AI app, and the limits on where its input may land.
// Open0's own windows and blocked apps are left out of every screenshot and never clicked or typed into,
// so an AI can't approve itself or reach a password manager (docs/AI-CONNECTOR.md §3).

import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One screenshot's geometry: AI coordinates are pixels of the last screenshot of a display.
struct AIShot: Sendable, Equatable {
    var display: CGDirectDisplayID
    /// The display in global points, as CGEvent uses them.
    var bounds: CGRect
    var width: Int
    var height: Int

    /// The global point under a pixel of this screenshot. Nil when it's outside the image.
    func point(x: Double, y: Double) -> CGPoint? {
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < Double(width), y < Double(height) else { return nil }
        return CGPoint(x: bounds.minX + (x + 0.5) * bounds.width / Double(width),
                       y: bounds.minY + (y + 0.5) * bounds.height / Double(height))
    }

    /// The pixel of this screenshot over a global point (the inverse of `point`), not clamped.
    func pixel(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - bounds.minX) * Double(width) / bounds.width - 0.5,
                y: (p.y - bounds.minY) * Double(height) / bounds.height - 0.5)
    }

    /// A rectangle in global points as pixels of this screenshot.
    func pixels(_ r: CGRect) -> CGRect {
        let sx = Double(width) / bounds.width, sy = Double(height) / bounds.height
        return CGRect(x: (r.minX - bounds.minX) * sx, y: (r.minY - bounds.minY) * sy, width: r.width * sx, height: r.height * sy)
    }

    /// A rectangle of this screenshot's pixels in global points.
    func points(_ r: CGRect) -> CGRect {
        let sx = bounds.width / Double(width), sy = bounds.height / Double(height)
        return CGRect(x: bounds.minX + r.minX * sx, y: bounds.minY + r.minY * sy, width: r.width * sx, height: r.height * sy)
    }

    /// The same point as InputInjector's 0…1 position on this display.
    func normalized(_ p: CGPoint) -> (x: Double, y: Double) {
        ((p.x - bounds.minX) / max(bounds.width - 1, 1), (p.y - bounds.minY) / max(bounds.height - 1, 1))
    }

    /// The pixel size for a display of `bounds` points and `pixels` real pixels, long edge at most `maxSize`.
    static func size(points: CGSize, pixels: CGSize, maxSize: Int) -> (width: Int, height: Int) {
        let long = max(points.width, points.height)
        guard long > 0 else { return (0, 0) }
        let target = min(Double(maxSize), max(pixels.width, pixels.height))
        let scale = target / long
        return (max(1, Int((points.width * scale).rounded())), max(1, Int((points.height * scale).rounded())))
    }
}

enum AIScreen {
    static let defaultMaxSize = 1280
    static let maxMaxSize = 1568

    enum Failure: Error { case noDisplay, capture(String), encode }

    /// The geometry a full screenshot of `display` has at `maxSize`, without taking one.
    static func geometry(_ display: CGDirectDisplayID, maxSize: Int = defaultMaxSize) -> AIShot {
        let bounds = CGDisplayBounds(display)
        let size = AIShot.size(points: bounds.size, pixels: pixelSize(display), maxSize: maxSize)
        return AIShot(display: display, bounds: bounds, width: size.width, height: size.height)
    }

    static func pixelSize(_ display: CGDirectDisplayID) -> CGSize {
        let bounds = CGDisplayBounds(display)
        let mode = CGDisplayCopyDisplayMode(display)
        return CGSize(width: mode?.pixelWidth ?? Int(bounds.width), height: mode?.pixelHeight ?? Int(bounds.height))
    }

    /// The display under a global point, if any.
    static func display(at p: CGPoint) -> CGDirectDisplayID? {
        var id = CGDirectDisplayID()
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(p, 1, &id, &count) == .success, count > 0 else { return nil }
        return id
    }

    /// A screenshot of one display, or of `region` (global points) at up to its real pixels, long edge at most
    /// `maxSize`. Open0 and blocked apps are left out.
    static func image(display id: CGDirectDisplayID?, maxSize: Int, region: CGRect? = nil,
                      blocked: Set<String>) async throws -> (image: CGImage, display: CGDirectDisplayID) {
        _ = await Display.ensureAwake()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let wanted = id ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == wanted }) else { throw Failure.noDisplay }
        let me = getpid()
        let excluded = content.applications.filter {
            $0.processID == me || AIGuard.isOpen0($0.bundleIdentifier) || blocked.contains($0.bundleIdentifier)
        }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

        let bounds = CGDisplayBounds(wanted)
        let pixels = pixelSize(wanted)
        let config = SCStreamConfiguration()
        if let region {
            let local = region.offsetBy(dx: -bounds.minX, dy: -bounds.minY).intersection(CGRect(origin: .zero, size: bounds.size))
            guard !local.isEmpty else { throw Failure.capture("The region is outside the display.") }
            let scale = pixels.width / max(bounds.width, 1)
            let size = AIShot.size(points: local.size, pixels: CGSize(width: local.width * scale, height: local.height * scale),
                                   maxSize: maxSize)
            config.sourceRect = local
            config.width = size.width
            config.height = size.height
        } else {
            let size = AIShot.size(points: bounds.size, pixels: pixels, maxSize: maxSize)
            config.width = size.width
            config.height = size.height
        }
        config.showsCursor = true
        config.capturesAudio = false
        do {
            return (try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config), wanted)
        } catch {
            throw Failure.capture(error.localizedDescription)
        }
    }

    static func encode(_ image: CGImage, jpeg: Bool) throws -> (data: Data, mimeType: String) {
        let type = jpeg ? UTType.jpeg : UTType.png
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { throw Failure.encode }
        CGImageDestinationAddImage(dest, image, jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary : nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure.encode }
        return (out as Data, type.preferredMIMEType ?? (jpeg ? "image/jpeg" : "image/png"))
    }
}

/// Where AI input may not go. Checked before every click and keystroke, not left to the model.
enum AIGuard {
    /// System dialogs that approve things: passwords, Touch ID, "Open this downloaded app?".
    static let systemApprovers: Set<String> = ["com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent",
                                               "com.apple.CoreServicesUIAgent", "com.apple.coreauthd"]

    /// Nil when input may go to `point`; otherwise why not.
    static func refusal(at point: CGPoint, blocked: Set<String>) -> String? {
        guard let pid = windowOwner(at: point) else { return nil }
        return refusal(pid: pid, blocked: blocked)
    }

    /// For keys: the app that has keyboard focus, and a password field.
    static func typingRefusal(blocked: Set<String>) -> String? {
        if IsSecureEventInputEnabled() { return "A password field or other secure input has focus. Open0 never types into it." }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return refusal(pid: pid, blocked: blocked)
    }

    /// Open0's apps keep their old bundle ids (CLAUDE.md), so the Mac app counts as Open0 when `open0-host` is the host.
    static func isOpen0(_ bundle: String) -> Bool { bundle.hasPrefix("app.porthole.") }

    static func refusal(pid: pid_t, blocked: Set<String>) -> String? {
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        if pid == getpid() || isOpen0(bundle) { return "That's Open0's own window. Only the person at the Mac can use it." }
        if systemApprovers.contains(bundle) { return "That's a system approval dialog. Only the person at the Mac can answer it." }
        if blocked.contains(bundle) {
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? bundle
            return "\(name) is on Open0's blocked list. The person at the Mac can change that in Open0 › Settings › AI."
        }
        return nil
    }

    /// For acting on an element at `point`: what a click there would reach must be that element's app, not a window
    /// on top of it. `top` is the owner of the frontmost window there.
    static func coverRefusal(top: pid_t?, element pid: pid_t, blocked: Set<String>) -> String? {
        guard let top else { return nil }
        if let why = refusal(pid: top, blocked: blocked) { return why }
        return top == pid ? nil : "Something covers that element. Bring its window to the front, then call elements again."
    }

    /// The process a click at a global point would reach. Asks Accessibility first, which hit-tests like a click does:
    /// it passes through the clear parts of overlays such as the Dock's, whose window spans the whole screen.
    /// Falls back to the frontmost window there, which is stricter.
    static func windowOwner(at point: CGPoint) -> pid_t? {
        var hit: AXUIElement?
        var pid: pid_t = 0
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
           let hit, AXUIElementGetPid(hit, &pid) == .success, pid > 0 {
            return pid
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        for w in list {
            guard let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary), rect.contains(point),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
            return pid
        }
        return nil
    }
}

/// Notices the person using the mouse, so AI input pauses: the person wins.
/// A listen-only tap; injected events carry `marker` and are ignored.
final class AIWatch: @unchecked Sendable {
    static let marker: Int64 = 0x4F70_656E_3041   // "Open0A"
    static let quiet: TimeInterval = 5

    private let lock = NSLock()
    private var lastHuman = Date.distantPast
    private var runLoop: CFRunLoop?
    private var tap: CFMachPort?

    /// When the person last moved, clicked or scrolled.
    var lastHumanInput: Date { lock.withLock { lastHuman } }

    private var started = false

    func start() {
        guard lock.withLock({ () -> Bool in defer { started = true }; return !started }) else { return }
        let ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                        .leftMouseDragged, .scrollWheel]
            let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                         eventsOfInterest: mask, callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let watch = Unmanaged<AIWatch>.fromOpaque(refcon).takeUnretainedValue()
                watch.saw(type, event)
                return Unmanaged.passUnretained(event)
            }, userInfo: refcon)
            let loop = CFRunLoopGetCurrent()
            lock.withLock { runLoop = loop; tap = port }
            ready.signal()
            guard let port else { return }   // no Accessibility: no pause, but nothing else changes
            let source = CFMachPortCreateRunLoopSource(nil, port, 0)
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()
        }
        ready.wait()
    }

    func stop() {
        let (loop, port) = lock.withLock { () -> (CFRunLoop?, CFMachPort?) in
            defer { runLoop = nil; tap = nil; started = false }
            return (runLoop, tap)
        }
        if let port { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
        if let loop { CFRunLoopStop(loop) }
    }

    private func saw(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ tap }) { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != Self.marker else { return }
        lock.withLock { lastHuman = Date() }
    }
}
