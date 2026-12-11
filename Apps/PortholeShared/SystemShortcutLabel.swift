// SPDX-License-Identifier: Apache-2.0
// Names and icons for the system shortcuts a session offers, so each computer gets its own.

import PortholeCore
import SwiftUI

extension SystemShortcut {
    var title: String {
        switch self {
        case .missionControl: String(localized: "Mission Control")
        case .appWindows: String(localized: "App Windows")
        case .start: String(localized: "Start Menu")
        case .switchWindows: String(localized: "Switch Windows")
        case .taskManager: String(localized: "Task Manager")
        case .activities: String(localized: "Activities")
        case .runCommand: String(localized: "Run a Command")
        }
    }

    var symbol: String {
        switch self {
        case .missionControl: "rectangle.3.group"
        case .appWindows: "macwindow.on.rectangle"
        case .start: "square.grid.2x2"
        case .switchWindows: "rectangle.stack"
        case .taskManager: "chart.bar.xaxis"
        case .activities: "square.grid.3x3"
        case .runCommand: "terminal"
        }
    }

    /// For the Mac app's toolbar: what it does there.
    func help(on name: String) -> String {
        switch self {
        case .missionControl: String(localized: "Show Mission Control on \(name)")
        case .appWindows: String(localized: "Show the front app's windows on \(name)")
        case .start: String(localized: "Open the Start menu on \(name)")
        case .switchWindows: String(localized: "Choose a window on \(name)")
        case .taskManager: String(localized: "Open Task Manager on \(name)")
        case .activities: String(localized: "Show the overview or app launcher on \(name)")
        case .runCommand: String(localized: "Run a command on \(name)")
        }
    }
}

extension DeviceInfo.Platform {
    /// The key labels for Control and Option/Alt on this computer.
    var controlLabel: String { self == .mac ? "⌃" : "ctrl" }
    var optionLabel: String { self == .mac ? "⌥" : "alt" }
}
