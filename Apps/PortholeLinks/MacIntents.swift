// SPDX-License-Identifier: Apache-2.0
// Opening a Mac from Siri, Shortcuts, Spotlight, the Action button, widgets and Control Center.

import AppIntents

struct MacEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Computer")
    static let defaultQuery = MacQuery()
    let id: String
    @Property(title: "Name") var name: String

    private let icon: String

    init(_ m: ListedMac) {
        icon = m.icon
        id = m.id
        name = m.name
    }
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", image: .init(systemName: icon)) }
}

struct MacQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [MacEntity] {
        MacList.read().filter { identifiers.contains($0.id) }.map(MacEntity.init)
    }
    func entities(matching string: String) async throws -> [MacEntity] {
        MacList.recent.filter { $0.name.localizedStandardContains(string) }.map(MacEntity.init)
    }
    func suggestedEntities() async throws -> [MacEntity] { MacList.recent.map(MacEntity.init) }
    func defaultResult() async -> MacEntity? { MacList.recent.first.map(MacEntity.init) }
}

struct OpenMacIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Computer"
    static let description = IntentDescription("Opens one of your computers in Open0.")

    @Parameter(title: "Computer") var target: MacEntity
    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") }

    func perform() async throws -> some IntentResult {
        let link = OpenLink(mac: target.id, terminal: false)
        await MainActor.run { OpenRouter.shared.wanted = link }
        return .result()
    }
}

/// Not an OpenIntent: there may be only one for each kind of thing.
struct OpenTerminalIntent: AppIntent {
    static let openAppWhenRun = true
    static let title: LocalizedStringResource = "Open Terminal"
    static let description = IntentDescription("Opens a terminal on one of your computers in Open0.")

    @Parameter(title: "Computer") var target: MacEntity
    static var parameterSummary: some ParameterSummary { Summary("Open a terminal on \(\.$target)") }

    func perform() async throws -> some IntentResult {
        let link = OpenLink(mac: target.id, terminal: true)
        await MainActor.run { OpenRouter.shared.wanted = link }
        return .result()
    }
}

/// For the control: opens the Mac, or just Porthole when there is none yet.
struct OpenFromControl: AppIntent {
    static let title: LocalizedStringResource = "Open in Open0"
    static let isDiscoverable = false
    static let openAppWhenRun = true

    @Parameter(title: "Computer") var mac: MacEntity?

    init() {}
    init(_ m: ListedMac?) { mac = m.map(MacEntity.init) }

    func perform() async throws -> some IntentResult {
        if let id = mac?.id { await MainActor.run { OpenRouter.shared.wanted = OpenLink(mac: id, terminal: false) } }
        return .result()
    }
}
