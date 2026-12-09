// SPDX-License-Identifier: Apache-2.0
// A Mac that isn't there: drawn on this device, so people can try Porthole without one.
// It goes through the same session code as a real Mac, but never touches the network.

import AVFoundation
import CoreVideo
import PortholeCore
import UIKit

enum DemoMac {
    static let id = "demo"
    @MainActor static var host: PairedHost {
        PairedHost(id: id, name: String(localized: "Demo Mac"), deviceID: nil, deviceSecret: nil,
                   routes: HostRoutes(tailcatAddress: nil, tailscaleEndpoint: nil), port: 7300, pairedAt: Date())
    }

    static func open(_ kind: SessionKind) -> OpenedSession {
        let (a, b) = PipeStream.pair()
        let channel = MessageChannel(b)
        let ok: AuthOK
        if kind == .screen {
            let desk = DemoDesktop(channel)
            ok = desk.authOK
            Task.detached { await desk.run() }
        } else {
            ok = AuthOK(hostID: id, hostName: "Demo Mac", via: .tailcat, peerDescription: nil, displays: [], kind: .terminal)
            Task.detached { await DemoShell(channel).run() }
        }
        return OpenedSession(channel: MessageChannel(a), tailcatClient: nil, route: String(localized: "On this device"), authOK: ok)
    }
}

// MARK: - Screen

private final class DemoDesktop: @unchecked Sendable {
    private let channel: MessageChannel
    private let encoder = FrameEncoder(fps: 30, bitrate: 6_000_000)
    private var files: FileTransfers!
    private lazy var caller = DemoCaller(channel)
    /// The demo's own queue, apart from the encoder's: building an encoder takes seconds on a slow
    /// device (the simulator on CI), and the clipboard, displays and input shouldn't wait for it.
    private let queue = DispatchQueue(label: "porthole.demo", qos: .userInteractive)
    /// Handing pictures to the encoder: only the newest waits, and none once the session is over.
    private let handLock = NSLock()
    private var waitingPicture: CVPixelBuffer?
    private var ended = false

    // Everything below belongs to `queue`.
    private var size = CGSize(width: 1280, height: 800)
    private let scale: CGFloat = 1.5
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var dirty = true
    private var timer: DispatchSourceTimer?

    private var pointer = CGPoint(x: 640, y: 400)
    private var display: UInt32 = 1
    private var fitted = false
    private var wallpaper = 0
    private var note = String(localized: "Welcome to Open0.\nThis Mac lives on your device, so nothing you do here goes anywhere.\n\nClick here and type.")
    private var clipboard = String(localized: "Copied from the demo Mac")
    private var modifiers: Set<UInt16> = []
    private var menu: CGPoint?
    private var dragging: (Int, CGSize)?
    private var scroll: CGFloat = 0
    private var focused = 0
    private var done: Set<Int> = []
    private var playing = false

    private struct Window { var title: String; var frame: CGRect; var open = true }
    private var windows = [
        Window(title: String(localized: "Notes"), frame: CGRect(x: 110, y: 96, width: 520, height: 360)),
        Window(title: String(localized: "Things to try"), frame: CGRect(x: 690, y: 150, width: 440, height: 380)),
        Window(title: String(localized: "Music"), frame: CGRect(x: 360, y: 490, width: 380, height: 170)),
    ]
    private let tasks = [
        String(localized: "Move the pointer"), String(localized: "Click a window"), String(localized: "Drag a window by its title"),
        String(localized: "Right-click the desktop"), String(localized: "Type in Notes"), String(localized: "Scroll this list"),
        String(localized: "Open the … menu for clipboard, sound and displays"), String(localized: "Pinch to zoom in"),
        String(localized: "Then add your own Mac"),
    ]
    private let menuItems = [String(localized: "Change the wallpaper"), String(localized: "Open all windows"), String(localized: "Clear the note")]

    init(_ channel: MessageChannel) {
        self.channel = channel
        files = FileTransfers(channel: channel)
        files.destination = { _ in throw WireError.unexpected(String(localized: "The demo Mac doesn't keep files. A real Mac saves them in Downloads.")) }
    }

    private var displays: [DisplayInfo] {
        [DisplayInfo(id: 1, name: String(localized: "Built-in display"), pixelWidth: 1920, pixelHeight: 1200),
         DisplayInfo(id: 2, name: String(localized: "Second display"), pixelWidth: 1920, pixelHeight: 1080)]
    }

    var authOK: AuthOK {
        var ok = AuthOK(hostID: DemoMac.id, hostName: "Demo Mac", via: .tailcat, peerDescription: nil, displays: displays, kind: .screen)
        ok.acceptsClipboard = true
        ok.acceptsAudio = true
        ok.acceptsDisplays = true
        ok.acceptsFit = true
        ok.acceptsCalls = true
        ok.display = 1
        return ok
    }

    func run() async {
        let channel = self.channel
        encoder.shouldEncode = { channel.pendingDroppable < 2 }
        encoder.onFormat = { channel.send(.videoFormat, $0.encoded()) }
        encoder.onFrame = { channel.send(.videoFrame, $0.encoded(), droppable: true, maxPending: .max) }
        encoder.start()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(33))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        queue.async { self.timer = t }
        let caller = self.caller
        while let frame = try? await channel.nextFrame() {
            if caller.link.handle(frame) { continue }
            switch frame.type {
            case .ping: channel.pong(frame)
            case .requestKeyframe: encoder.requestKeyframe()
            case .fileOffer, .fileAnswer, .fileAck, .fileData: files.handle(frame)
            default: queue.async { self.take(frame) }
            }
        }
        t.cancel()
        caller.close()
        handLock.withLock { ended = true; waitingPicture = nil }
        files.close()
        encoder.stop()
        queue.async { self.tone = nil }
        channel.close()
    }

    private func take(_ frame: Frame) {
        dirty = true
        switch frame.type {
        case .input: if let e = try? frame.decodeJSON(InputEvent.self) { input(e) }
        case .clipboardRequest: if let d = ClipboardContent.text(clipboard).encoded() { channel.send(.clipboard, d) }
        case .clipboard:
            if case .text(let s)? = try? ClipboardContent(decoding: frame.payload) { clipboard = s }
        case .audio: if let on = try? frame.decodeJSON(AudioRequest.self).on { setAudio(on) }
        case .selectDisplay:
            guard let r = try? frame.decodeJSON(DisplayRequest.self) else { return }
            if let id = r.id, displays.contains(where: { $0.id == id }) { display = id }
            if let w = r.fitWidth, let h = r.fitHeight {
                fitted = w > 100 && h > 100
                let long = max(w, h), k = fitted ? min(1280 / long, 2) : 1
                size = fitted ? CGSize(width: max(900, w * k), height: max(560, h * k)) : CGSize(width: 1280, height: 800)
                pointer = CGPoint(x: min(pointer.x, size.width), y: min(pointer.y, size.height))
                for i in windows.indices { keepInside(i) }
            }
            tryExtras()
            channel.send(.displays, json: DisplayList(displays: displays, current: display, fitted: fitted))
        default: break
        }
    }

    private func tryExtras() { done.insert(6) }

    // MARK: Input

    private func input(_ e: InputEvent) {
        switch e {
        case let .pointerMove(x, y): move(CGPoint(x: x * size.width, y: y * size.height))
        case let .pointerDelta(dx, dy): move(CGPoint(x: pointer.x + dx, y: pointer.y + dy))
        case let .button(.left, down, _): down ? press() : release()
        case let .button(.right, down, _): if !down { menu = pointer; done.insert(3) }
        case let .scroll(_, dy, _):
            if inWindow(1) { scroll = min(max(scroll - dy, 0), 120); if scroll > 0 { done.insert(5) } }
        case let .key(usage, down): key(usage, down)
        case let .text(s): type(s)
        case .releaseAll: modifiers = []; dragging = nil
        default: break
        }
    }

    private func move(_ p: CGPoint) {
        pointer = CGPoint(x: min(max(p.x, 0), size.width - 1), y: min(max(p.y, 0), size.height - 1))
        done.insert(0)
        if let (i, offset) = dragging {
            windows[i].frame.origin = CGPoint(x: pointer.x - offset.width, y: pointer.y - offset.height)
            keepInside(i)
            done.insert(2)
        }
    }

    private func keepInside(_ i: Int) {
        windows[i].frame.origin.x = min(max(windows[i].frame.minX, 8 - windows[i].frame.width / 2), size.width - windows[i].frame.width / 2)
        windows[i].frame.origin.y = min(max(windows[i].frame.minY, 34), size.height - 60)
    }

    private var order: [Int] { [0, 1, 2].filter { $0 != focused } + [focused] }
    private func inWindow(_ i: Int) -> Bool {
        order.reversed().first { windows[$0].open && windows[$0].frame.contains(pointer) } == i
    }

    private func press() {
        if let m = menu {
            menu = nil
            let i = Int((pointer.y - m.y - 6) / 34)
            if pointer.x > m.x, pointer.x < m.x + 260, pointer.y > m.y + 6, menuItems.indices.contains(i) {
                if i == 0 { wallpaper = (wallpaper + 1) % 3 }
                if i == 1 { for w in windows.indices { windows[w].open = true } }
                if i == 2 { note = "" }
            }
            return
        }
        for (i, r) in dock.enumerated() where r.contains(pointer) {
            windows[i].open = true
            focused = i
            return
        }
        guard let i = order.reversed().first(where: { windows[$0].open && windows[$0].frame.contains(pointer) }) else {
            channel.send(.textFocus, json: TextFocusState(typing: false))
            return
        }
        focused = i
        done.insert(1)
        let f = windows[i].frame
        if CGRect(x: f.minX + 8, y: f.minY + 6, width: 24, height: 24).contains(pointer) { windows[i].open = false; return }
        if pointer.y < f.minY + 36 { dragging = (i, CGSize(width: pointer.x - f.minX, height: pointer.y - f.minY)) }
        else if i == 2 { playing.toggle() }
        channel.send(.textFocus, json: TextFocusState(typing: i == 0 && pointer.y > f.minY + 36))
    }

    private func release() { dragging = nil }

    private func key(_ usage: UInt16, _ down: Bool) {
        if (0xE0...0xE7).contains(usage) { if down { modifiers.insert(usage) } else { modifiers.remove(usage) }; return }
        guard down else { return }
        let command = modifiers.contains(0xE3) || modifiers.contains(0xE7)
        let shift = modifiers.contains(0xE1) || modifiers.contains(0xE5)
        if command {
            if usage == 0x19 { type(clipboard) }
            if usage == 0x06 { clipboard = note }
            return
        }
        switch usage {
        case 0x28: type("\n")
        case 0x2A: if focused == 0, windows[0].open, !note.isEmpty { note.removeLast() }
        case 0x2C: type(" ")
        case 0x04...0x1D:
            let c = String(UnicodeScalar(UInt8(97 + usage - 4)))
            type(shift ? c.uppercased() : c)
        case 0x1E...0x27: type(shift ? String(Array("!@#$%^&*()")[Int(usage - 0x1E)]) : String((usage - 0x1E + 1) % 10))
        default:
            let plain: [UInt16: (String, String)] = [0x2D: ("-", "_"), 0x2E: ("=", "+"), 0x2F: ("[", "{"), 0x30: ("]", "}"), 0x33: (";", ":"),
                                                     0x34: ("'", "\""), 0x36: (",", "<"), 0x37: (".", ">"), 0x38: ("/", "?")]
            if let p = plain[usage] { type(shift ? p.1 : p.0) }
        }
    }

    private func type(_ s: String) {
        guard focused == 0, windows[0].open else { return }
        note = String((note + s).suffix(600))
        done.insert(4)
    }

    // MARK: Sound

    private var audioOn = false
    private var audio: AudioEncoder?
    private var tone: DispatchSourceTimer?
    private var phase = 0.0
    private var sample = 0

    private func setAudio(_ on: Bool) {
        tryExtras()
        audioOn = on
        tone?.cancel()
        tone = nil
        guard on, let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false),
              let e = AudioEncoder(input: pcm) else { return }
        audio = e
        sample = 0
        channel.send(.audioFormat, e.format.encoded())
        playing = true
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in
            guard let self, self.playing, let b = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960) else { return }
            b.frameLength = 960
            let notes = [261.63, 329.63, 392.0, 523.25, 392.0, 329.63]
            for i in 0..<960 {
                let t = Double(self.sample) / 48_000, n = Int(t / 0.4) % notes.count, local = t.truncatingRemainder(dividingBy: 0.4)
                let env = min(local / 0.02, 1) * exp(-local * 4)
                self.phase += 2 * .pi * notes[n] / 48_000
                let v = Float(sin(self.phase) * env * 0.2)
                b.floatChannelData![0][i] = v
                b.floatChannelData![1][i] = v
                self.sample += 1
            }
            e.encode(b).forEach { self.channel.send(.audioPacket, $0) }
        }
        t.resume()
        tone = t
    }

    // MARK: Drawing

    private var dock: [CGRect] {
        (0..<3).map { CGRect(x: size.width / 2 - 108 + CGFloat($0) * 76, y: size.height - 74, width: 62, height: 62) }
    }

    private var lastMinute = -1
    private var early = 15
    private func tick() {
        let minute = Calendar.current.component(.minute, from: Date())
        if minute != lastMinute { lastMinute = minute; dirty = true }
        // A few frames at the start: a lone one can stay in the decoder.
        if early > 0 { early -= 1; dirty = true }
        guard dirty, let b = buffer() else { return }
        dirty = false
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []); hand(b) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        guard let c = CGContext(data: CVPixelBufferGetBaseAddress(b), width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        c.translateBy(x: 0, y: CGFloat(h))
        c.scaleBy(x: CGFloat(w) / size.width, y: -CGFloat(h) / size.height)
        UIGraphicsPushContext(c)
        draw(c)
        UIGraphicsPopContext()
    }

    private func hand(_ b: CVPixelBuffer) {
        let first = handLock.withLock { () -> Bool in
            guard !ended else { return false }
            defer { waitingPicture = b }
            return waitingPicture == nil
        }
        guard first else { return }
        let encoder = self.encoder
        encoder.queue.async { [self] in
            let b = handLock.withLock { () -> CVPixelBuffer? in defer { waitingPicture = nil }; return waitingPicture }
            if let b { encoder.submit(b) }
        }
    }

    private func buffer() -> CVPixelBuffer? {
        if pool == nil || poolSize != size {
            let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: Int(size.width * scale) & ~1, kCVPixelBufferHeightKey: Int(size.height * scale) & ~1,
                                          kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = size
            early = 15
        }
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess else { return nil }
        return out
    }

    private func text(_ s: String, _ r: CGRect, _ size: CGFloat, _ color: UIColor, weight: UIFont.Weight = .regular, align: NSTextAlignment = .natural) {
        let p = NSMutableParagraphStyle()
        p.alignment = align
        p.lineSpacing = 3
        (s as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                             attributes: [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: p], context: nil)
    }

    private func fill(_ r: CGRect, _ radius: CGFloat, _ color: UIColor) {
        color.setFill()
        UIBezierPath(roundedRect: r, cornerRadius: radius).fill()
    }

    private func draw(_ c: CGContext) {
        let palettes: [[UIColor]] = [[UIColor(red: 0.05, green: 0.25, blue: 0.38, alpha: 1), UIColor(red: 0.33, green: 0.20, blue: 0.55, alpha: 1)],
                                     [UIColor(red: 0.02, green: 0.35, blue: 0.33, alpha: 1), UIColor(red: 0.85, green: 0.45, blue: 0.30, alpha: 1)],
                                     [UIColor(red: 0.10, green: 0.12, blue: 0.28, alpha: 1), UIColor(red: 0.25, green: 0.50, blue: 0.80, alpha: 1)]]
        let colors = palettes[(wallpaper + Int(display) - 1) % palettes.count].map(\.cgColor) as CFArray
        if let g = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 1]) {
            c.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
        }
        for (r, a) in [(330.0, 0.05), (250.0, 0.06), (160.0, 0.08)] {
            fill(CGRect(x: size.width / 2 - r, y: size.height / 2 - r, width: r * 2, height: r * 2), r, .white.withAlphaComponent(a))
        }
        // Menu bar
        fill(CGRect(x: 0, y: 0, width: size.width, height: 30), 0, .black.withAlphaComponent(0.35))
        text(String(localized: "Demo Mac") + "    " + String(localized: "File    Edit    View"), CGRect(x: 18, y: 6, width: 400, height: 22), 14, .white, weight: .medium)
        text(Date().formatted(date: .abbreviated, time: .shortened), CGRect(x: size.width - 268, y: 6, width: 250, height: 22), 14, .white, weight: .medium, align: .right)
        if display == 2 {
            text(displays[1].name, CGRect(x: 0, y: 44, width: size.width, height: 30), 18, .white.withAlphaComponent(0.8), weight: .semibold, align: .center)
        }
        for i in order where windows[i].open { window(i) }
        // Dock
        let bar = CGRect(x: size.width / 2 - 124, y: size.height - 84, width: 248, height: 80)
        fill(bar, 22, .white.withAlphaComponent(0.22))
        for (i, r) in dock.enumerated() {
            fill(r, 15, [UIColor.systemYellow, .systemTeal, .systemPink][i])
            let image = UIImage(systemName: ["note.text", "checklist", "music.note"][i],
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold))?.withTintColor(.white, renderingMode: .alwaysOriginal)
            if let image { image.draw(at: CGPoint(x: r.midX - image.size.width / 2, y: r.midY - image.size.height / 2)) }
        }
        if let m = menu {
            fill(CGRect(x: m.x, y: m.y, width: 260, height: CGFloat(menuItems.count) * 34 + 12), 10, UIColor(white: 0.97, alpha: 0.97))
            for (i, s) in menuItems.enumerated() {
                let r = CGRect(x: m.x + 6, y: m.y + 6 + CGFloat(i) * 34, width: 248, height: 34)
                let on = r.contains(pointer)
                if on { fill(r, 7, .systemBlue) }
                text(s, r.insetBy(dx: 10, dy: 7), 15, on ? .white : .black)
            }
        }
        // Pointer
        let p = UIBezierPath()
        for (i, q) in [(0.0, 0.0), (0, 21), (5, 16.5), (8.5, 24), (12, 22.5), (8.5, 15), (15, 15)].enumerated() {
            let at = CGPoint(x: pointer.x + q.0 * 1.1, y: pointer.y + q.1 * 1.1)
            if i == 0 { p.move(to: at) } else { p.addLine(to: at) }
        }
        p.close()
        UIColor.black.setFill()
        p.fill()
        UIColor.white.setStroke()
        p.lineWidth = 1.5
        p.stroke()
    }

    private func window(_ i: Int) {
        let f = windows[i].frame
        fill(f.offsetBy(dx: 0, dy: 6).insetBy(dx: -3, dy: -2), 15, .black.withAlphaComponent(0.18))
        fill(f, 13, UIColor(white: 0.99, alpha: 1))
        fill(CGRect(x: f.minX, y: f.minY, width: f.width, height: 36), 13, UIColor(white: i == focused ? 0.90 : 0.95, alpha: 1))
        fill(CGRect(x: f.minX + 12, y: f.minY + 11, width: 14, height: 14), 7, i == focused ? .systemRed : .lightGray)
        text(windows[i].title, CGRect(x: f.minX + 40, y: f.minY + 8, width: f.width - 80, height: 24), 15, .darkGray, weight: .semibold, align: .center)
        let body = CGRect(x: f.minX + 18, y: f.minY + 48, width: f.width - 36, height: f.height - 60)
        guard let c = UIGraphicsGetCurrentContext() else { return }
        c.saveGState()
        c.clip(to: CGRect(x: f.minX, y: f.minY + 37, width: f.width, height: f.height - 40))
        switch i {
        case 0: text(note + (focused == 0 ? "|" : ""), body, 19, .black)
        case 1:
            for (n, s) in tasks.enumerated() {
                let y = body.minY + CGFloat(n) * 50 - scroll
                let on = done.contains(n)
                fill(CGRect(x: body.minX, y: y, width: 24, height: 24), 12, on ? .systemGreen : UIColor(white: 0.85, alpha: 1))
                if on { text("✓", CGRect(x: body.minX, y: y + 2, width: 24, height: 22), 15, .white, weight: .bold, align: .center) }
                text(s, CGRect(x: body.minX + 36, y: y + 1, width: body.width - 36, height: 46), 17, on ? .gray : .black)
            }
        default:
            text(playing ? "❚❚" : "▶", CGRect(x: body.minX, y: body.minY + 6, width: 60, height: 50), 34, .systemPink)
            text(String(localized: "Open0 Waltz"), CGRect(x: body.minX + 70, y: body.minY + 2, width: body.width - 70, height: 26), 19, .black, weight: .semibold)
            text(audioOn ? String(localized: "Playing on your device") : String(localized: "Turn on sound in the … menu to hear it"),
                 CGRect(x: body.minX + 70, y: body.minY + 32, width: body.width - 70, height: 50), 15, .gray)
        }
        c.restoreGState()
    }
}

// MARK: - Terminal

private final class DemoShell: @unchecked Sendable {
    private let channel: MessageChannel
    private var line = ""
    private let started = Date()
    init(_ channel: MessageChannel) { self.channel = channel }

    private func out(_ s: String) { channel.send(.terminalData, Data(s.replacingOccurrences(of: "\n", with: "\r\n").utf8)) }
    private func prompt() { out("\u{1B}[32mdemo@mac\u{1B}[0m ~ % ") }

    func run() async {
        out(String(localized: "This is a demo. Nothing runs, and nothing leaves your device.\nType help to see what you can try.") + "\n\n")
        prompt()
        while let frame = try? await channel.nextFrame() {
            switch frame.type {
            case .ping: channel.pong(frame)
            case .terminalData:
                for ch in String(decoding: frame.payload, as: UTF8.self) where key(ch) { channel.close(); return }
            default: break
            }
        }
        channel.close()
    }

    /// True when the shell ends.
    private func key(_ c: Character) -> Bool {
        switch c {
        case "\r", "\n", "\r\n":
            out("\n")
            let words = line.split(separator: " ").map(String.init)
            line = ""
            if words.first == "exit" { channel.send(.terminalExit, json: TerminalExit(code: 0)); return true }
            answer(words)
            prompt()
        case "\u{7F}", "\u{8}": if !line.isEmpty { line.removeLast(); out("\u{8} \u{8}") }
        case "\u{3}": line = ""; out("^C\n"); prompt()
        case "\u{C}": out("\u{1B}[H\u{1B}[2J"); prompt(); out(line)
        default:
            if c.unicodeScalars.allSatisfy({ $0.value >= 32 }), line.count < 200 { line.append(c); out(String(c)) }
        }
        return false
    }

    private func answer(_ w: [String]) {
        switch w.first {
        case nil: break
        case "help": out("help  ls  cat welcome.txt  date  whoami  echo  uptime  clear  exit\n")
        case "ls": out("\u{1B}[34mDesktop\u{1B}[0m  \u{1B}[34mDocuments\u{1B}[0m  \u{1B}[34mDownloads\u{1B}[0m  welcome.txt\n")
        case "cat": out(w.dropFirst().first == "welcome.txt" ? String(localized: "Your real Mac's terminal works the same way, over an encrypted connection.") + "\n" : "cat: no such file\n")
        case "date": out(Date().formatted(date: .complete, time: .standard) + "\n")
        case "whoami": out("demo\n")
        case "echo": out(w.dropFirst().joined(separator: " ") + "\n")
        case "uptime": out("up \(Int(Date().timeIntervalSince(started))) seconds\n")
        case "clear": out("\u{1B}[H\u{1B}[2J")
        default: out("demo: command not found: \(w[0])\n")
        }
    }
}

// MARK: - Calls

/// The demo Mac's side of a call: it answers after a moment and sends a drawn picture in place of a camera, and no
/// sound. With `-demoCall YES` it calls you a few seconds after the session opens (for screenshots).
final class DemoCaller: @unchecked Sendable {
    let link: CallLink
    private let encoder = FrameEncoder(fps: 15, bitrate: 400_000, codec: .h264)
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var n = 0

    init(_ channel: MessageChannel) {
        link = CallLink(channel: channel, peerAccepts: true)
        let link = self.link, encoder = self.encoder
        encoder.shouldEncode = { link.canSendVideo }
        encoder.onFormat = { link.sendVideoFormat($0) }
        encoder.onFrame = { link.sendVideoFrame($0) }
        link.onMedia = { if case .keyframeRequest = $0 { encoder.requestKeyframe() } }
        link.onEvent = { [weak self] e in
            switch e {
            case .ringing:
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { link.answer(accept: true, video: true) }
            case .started: self?.startCamera()
            case .ended, .declined: self?.stopCamera()
            default: break
            }
        }
        if UserDefaults.standard.bool(forKey: "demoCall") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { link.invite(video: true) }
        }
    }

    private func startCamera() {
        let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: 480, kCVPixelBufferHeightKey: 640,
                                      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        encoder.start()
        let t = DispatchSource.makeTimerSource(queue: encoder.queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(66))
        t.setEventHandler { [weak self] in
            guard let self, let b = self.picture() else { return }
            self.encoder.submit(b)
        }
        t.resume()
        timer = t
    }

    private func stopCamera() {
        timer?.cancel()
        timer = nil
        encoder.stop()
    }

    func close() {
        stopCamera()
        link.close()
    }

    /// A calm drawn stand-in for a face: a figure in front of a soft background that slowly breathes.
    private func picture() -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let b = out else { return nil }
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        guard let c = CGContext(data: CVPixelBufferGetBaseAddress(b), width: 480, height: 640, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        n += 1
        let space = CGColorSpaceCreateDeviceRGB()
        let colors = [UIColor(red: 0.38, green: 0.52, blue: 0.72, alpha: 1).cgColor, UIColor(red: 0.85, green: 0.72, blue: 0.6, alpha: 1).cgColor] as CFArray
        if let g = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: 640), end: CGPoint(x: 480, y: 0), options: [])
        }
        let breath = CGFloat(sin(Double(n) / 10)) * 4
        c.setFillColor(UIColor(white: 0.18, alpha: 0.85).cgColor)
        c.fillEllipse(in: CGRect(x: 80, y: -120 + breath, width: 320, height: 330))         // shoulders
        c.setFillColor(UIColor(red: 0.93, green: 0.8, blue: 0.7, alpha: 1).cgColor)
        c.fillEllipse(in: CGRect(x: 160, y: 220 + breath, width: 160, height: 190))         // head
        c.setFillColor(UIColor(white: 0.15, alpha: 1).cgColor)
        c.fillEllipse(in: CGRect(x: 150, y: 330 + breath, width: 180, height: 100))         // hair
        return b
    }
}
