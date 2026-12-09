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

/// The same place in a tailnet device's row when this Mac can't know for sure which device is calling: shown grayed,
/// with the reason, so the setting isn't simply missing.
struct AutoAnswerUnavailable: View {
    let name: String
    /// The device sent no install ID (an old version), as opposed to this Mac being unable to run `tailscale whois`.
    let unidentified: Bool

    var body: some View {
        Image(systemName: "phone")
            .foregroundStyle(.tertiary)
            .frame(width: 22)
            .help(unidentified
                  ? String(localized: "Calls from \(name) always ring: update Open0 on it so this Mac can tell which device is calling.")
                  : String(localized: "Calls from \(name) always ring: this version of Open0 can't confirm which tailnet device is calling. To answer automatically, pair it with a code instead, or use the version from open0.dev."))
            .accessibilityLabel("Calls from \(name)")
            .accessibilityValue("Ask every time")
    }
}
