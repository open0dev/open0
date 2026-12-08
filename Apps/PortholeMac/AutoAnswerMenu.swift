// SPDX-License-Identifier: Apache-2.0
// Settings › Devices: whether calls from a device are answered automatically (docs/VIDEO-CALL.md). Off by default.
// Honored only when the calling device has Premium, someone used this Mac in the last 2 minutes, and its screen is
// unlocked. The camera starts off unless the second choice is picked.

import PortholeHostKit
import SwiftUI

struct AutoAnswerMenu: View {
    let name: String
    let on: Bool
    let camera: Bool
    let set: (_ on: Bool, _ camera: Bool) -> Void

    var body: some View {
        Menu {
            Picker("Calls from \(name)", selection: Binding(get: { on ? (camera ? 2 : 1) : 0 }, set: { set($0 > 0, $0 == 2) })) {
                Text("Ask Every Time").tag(0)
                Text("Answer Automatically, Camera Off").tag(1)
                Text("Answer Automatically, Camera On").tag(2)
            }
            .pickerStyle(.inline)
            Divider()
            Text("Only while someone is using this Mac and it's unlocked, and only when \(name) has Open0 Premium.")
        } label: {
            Image(systemName: on ? (camera ? "video.badge.checkmark" : "phone.badge.checkmark") : "phone")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .fixedSize()
        .help(on ? (camera ? String(localized: "Calls from \(name) are answered automatically, with the camera on")
                           : String(localized: "Calls from \(name) are answered automatically, with the camera off"))
                 : String(localized: "Calls from \(name) ring and wait for you"))
        .accessibilityLabel("Calls from \(name)")
        .accessibilityValue(on ? (camera ? "Answered automatically, camera on" : "Answered automatically, camera off") : "Ask every time")
    }
}
