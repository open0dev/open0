// SPDX-License-Identifier: Apache-2.0
// Where this copy came from, and newer versions of it. Contacts GitHub or Apple only when
// asked to check, or once a day if automatic updates are on.

import AppKit
import PortholeCore
import PortholeHostKit
import Security

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    enum Source { case appStore, testFlight, direct, built
        var label: String {
            switch self {
            case .appStore: return "App Store"
            case .testFlight: return "TestFlight"
            case .direct: return String(localized: "Open0 download (GitHub)")
            case .built: return String(localized: "Built from source")
            }
        }
    }
    enum State: Equatable {
        case idle, checking, upToDate, available(String), working(String), failed(String)
    }

    @Published private(set) var state = State.idle
    @Published private(set) var lastCheck = UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date
    @Published var automatic = UserDefaults.standard.bool(forKey: "autoUpdate") {
        didSet { UserDefaults.standard.set(automatic, forKey: "autoUpdate"); if automatic { Task { await runAutomatic() } } }
    }
    /// Also offer release candidates (tags like v0.5.0-rc1) from GitHub.
    @Published var betas = UserDefaults.standard.bool(forKey: "betaUpdates") {
        didSet {
            UserDefaults.standard.set(betas, forKey: "betaUpdates")
            if case .working = state { return }
            state = .idle
            Task { await check() }
        }
    }
    let source: Source
    /// Set by the app: true while someone is connected or has a shell open here.
    var busy: () -> Bool = { false }

    static let version = fullVersion(Bundle.main.infoDictionary) ?? "?"
    static let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

    private var download: URL?
    private var storePage: URL?
    private var timer: Timer?

    private init() {
        if Sandbox.active {
            source = Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" ? .testFlight : .appStore
        } else {
            source = Self.signedForDownload ? .direct : .built
        }
    }

    func start(busy: @escaping () -> Bool) {
        self.busy = busy
        guard source == .direct, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { Task { await self.runAutomatic() } } }
        }
        Task { try? await Task.sleep(for: .seconds(60)); await runAutomatic() }
    }

    private func runAutomatic() async {
        guard automatic, source == .direct else { return }
        if case .available = state {} else {
            guard lastCheck.map({ Date().timeIntervalSince($0) > 86_400 || $0 > Date() }) ?? true else { return }
            await check()
        }
        if case .available = state, !busy() { await install() }
    }

    // MARK: Checking

    func check() async {
        switch state { case .checking, .working: return; default: break }
        state = .checking
        do {
            guard let mine = AppVersion(Self.version) else { throw Problem(String(localized: "This copy has no version number.")) }
            var newest: AppVersion?
            switch source {
            case .direct, .built:
                let data = try await Self.fetch(GitHubRelease.list)
                let found = GitHubRelease.newest(in: try JSONDecoder().decode([GitHubRelease].self, from: data),
                                                 candidates: betas && source == .direct)
                download = found?.download
                newest = found?.version
            case .appStore:
                let id = Bundle.main.bundleIdentifier ?? ""
                let data = try await Self.fetch(URL(string: "https://itunes.apple.com/lookup?entity=macSoftware&bundleId=\(id)")!)
                let found = try JSONDecoder().decode(Lookup.self, from: data).results.first
                newest = found.flatMap { AppVersion($0.version) }
                storePage = found.flatMap { URL(string: $0.trackViewUrl) }.flatMap { $0.scheme == "https" && $0.host == "apps.apple.com" ? $0 : nil }
            case .testFlight:
                break
            }
            lastCheck = Date()
            UserDefaults.standard.set(lastCheck, forKey: "lastUpdateCheck")
            state = newest.map { $0 > mine } == true ? .available("\(newest!)") : .upToDate
        } catch let p as Problem {
            state = .failed(p.text)
        } catch {
            state = .failed(String(localized: "Couldn't check for updates. Try again later."))
        }
    }

    private struct Lookup: Decodable {
        struct App: Decodable { var version: String; var trackViewUrl: String }
        var results: [App]
    }

    private struct Problem: Error { let text: String; init(_ t: String) { text = t } }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpAdditionalHeaders = ["User-Agent": "Open0"]
        return URLSession(configuration: c)
    }()

    private static func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 4_000_000 else { throw Problem(String(localized: "Couldn't check for updates. Try again later.")) }
        return data
    }

    // MARK: Updating

    func updateNow() {
        switch source {
        case .direct: Task { await install() }
        case .built: NSWorkspace.shared.open(GitHubRelease.page)
        case .appStore: NSWorkspace.shared.open(storePage ?? URL(string: "macappstore://showUpdatesPage")!)
        case .testFlight: NSWorkspace.shared.open(URL(string: "itms-beta://")!)
        }
    }

    private func install() async {
        guard case .available(let version) = state, let download, source == .direct else { return }
        state = .working(String(localized: "Downloading \(version)…"))
        do {
            let current = Bundle.main.bundleURL
            guard !current.path.contains("/AppTranslocation/"),
                  FileManager.default.isWritableFile(atPath: current.deletingLastPathComponent().path) else {
                throw Problem(String(localized: "Move Open0 to the Applications folder first."))
            }
            let (file, response) = try await Self.session.download(from: download)
            defer { try? FileManager.default.removeItem(at: file) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Problem(String(localized: "The download failed.")) }
            state = .working(String(localized: "Checking \(version)…"))
            let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: current, create: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let new = try await Task.detached { () -> URL in
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", file.path, folder.path]
                try unzip.run()
                unzip.waitUntilExit()
                let app = folder.appendingPathComponent("Open0.app")
                guard unzip.terminationStatus == 0 else { throw Problem(String(localized: "The download is damaged.")) }
                try Self.verify(app, version: version)
                return app
            }.value
            if automatic, busy() { state = .available(version); return }     // someone connected meanwhile
            var installed = try FileManager.default.replaceItemAt(current, withItemAt: new) ?? current
            // Copies from before the rename live at Porthole.app: move them to Open0.app when free.
            let renamed = installed.deletingLastPathComponent().appendingPathComponent("Open0.app")
            if installed.lastPathComponent != renamed.lastPathComponent, !FileManager.default.fileExists(atPath: renamed.path),
               (try? FileManager.default.moveItem(at: installed, to: renamed)) != nil {
                installed = renamed
            }
            state = .working(String(localized: "Restarting…"))
            // Opens the new version once this one is gone.
            let wait = Process()
            wait.executableURL = URL(fileURLWithPath: "/bin/sh")
            wait.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"", "sh",
                              String(ProcessInfo.processInfo.processIdentifier), installed.path]
            try wait.run()
            NSApp.terminate(nil)
        } catch let p as Problem {
            state = .failed(p.text)
        } catch {
            state = .failed(String(localized: "Couldn't install the update. You can download it from GitHub."))
        }
    }

    // MARK: Signatures

    /// Signed by the same developer as this copy, notarized, the same app, and newer.
    private nonisolated static func verify(_ app: URL, version: String) throws {
        var code: SecStaticCode?
        guard let mine = designatedRequirement, SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              let notarized = requirement("notarized") else { throw Problem(String(localized: "The update couldn't be checked.")) }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, mine) == errSecSuccess,
              SecStaticCodeCheckValidity(code, flags, notarized) == errSecSuccess else {
            throw Problem(String(localized: "The update isn't signed by Open0's developer, so it wasn't installed."))
        }
        let info = Bundle(url: app)?.infoDictionary
        guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              fullVersion(info) == version,
              let new = AppVersion(version), let old = AppVersion(fullVersion(Bundle.main.infoDictionary) ?? ""),
              new > old else { throw Problem(String(localized: "The update isn't the expected version, so it wasn't installed.")) }
    }

    /// "0.5.0", or "0.5.0-rc1" for a release candidate (Open0Prerelease in Info.plist, set by OPEN0_PRERELEASE).
    nonisolated static func fullVersion(_ info: [String: Any]?) -> String? {
        guard let short = info?["CFBundleShortVersionString"] as? String else { return nil }
        let pre = (info?["Open0Prerelease"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        return pre.isEmpty ? short : "\(short)-\(pre)"
    }

    private nonisolated static func requirement(_ text: String) -> SecRequirement? {
        var r: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &r) == errSecSuccess ? r : nil
    }

    private nonisolated static var ownCode: SecStaticCode? {
        var me: SecCode?
        var still: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &still) == errSecSuccess else { return nil }
        return still
    }

    private nonisolated static var designatedRequirement: SecRequirement? {
        var r: SecRequirement?
        guard let code = ownCode, SecCodeCopyDesignatedRequirement(code, [], &r) == errSecSuccess else { return nil }
        return r
    }

    /// Developer ID. Anything else was built by whoever runs it.
    private nonisolated static var signedForDownload: Bool {
        guard let code = ownCode,
              let r = requirement("anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists") else { return false }
        return SecStaticCodeCheckValidity(code, [], r) == errSecSuccess
    }
}
