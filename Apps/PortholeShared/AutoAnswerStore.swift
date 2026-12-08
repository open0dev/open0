// SPDX-License-Identifier: Apache-2.0
// "Answer calls from this computer automatically", per computer, on this device only (docs/VIDEO-CALL.md). Never
// synced through iCloud: an auto-answer that turned on by itself on a new device would be a surprise. Off by default,
// even with Premium; when Premium lapses the switch stays saved but is ignored.

import AVFoundation
import Foundation

enum AutoAnswerStore {
    static let key = "autoAnswerHosts"

    static func isOn(_ hostID: String, defaults: UserDefaults = .standard) -> Bool {
        (defaults.stringArray(forKey: key) ?? []).contains(hostID)
    }

    static func set(_ on: Bool, hostID: String, defaults: UserDefaults = .standard) {
        var ids = Set(defaults.stringArray(forKey: key) ?? [])
        if on { ids.insert(hostID) } else { ids.remove(hostID) }
        defaults.set(ids.sorted(), forKey: key)
    }

    /// Removing a computer drops its switch with everything else.
    static func forget(_ hostID: String, defaults: UserDefaults = .standard) { set(false, hostID: hostID, defaults: defaults) }

    /// An automatic answer never asks for a permission: without the microphone already allowed, the call rings.
    static var canAnswerWithoutAsking: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
}
