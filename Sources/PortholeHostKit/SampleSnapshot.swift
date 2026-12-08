// SPDX-License-Identifier: Apache-2.0
// Made-up host state for screenshots (`-sampleHost YES` in a debug Mac app). Never saved, never served.

#if DEBUG
import Foundation
import PortholeCore

extension HostSnapshot {
    /// A Mac named "Studio" with three paired devices. `inUse` adds a screen session from the iPhone.
    public static func sample(inUse: Bool = false) -> HostSnapshot {
        let now = Date()
        func device(_ id: String, _ name: String, _ kind: DeviceInfo.Kind, _ model: String, _ os: String, minutesAgo: Double) -> PairedDevice {
            PairedDevice(id: id, name: name, secret: Data(), tailcatPublicKey: nil,
                         pairedAt: now.addingTimeInterval(-20 * 86_400), lastUsed: now.addingTimeInterval(-minutesAgo * 60),
                         terminalAllowed: true, info: DeviceInfo(kind: kind, model: model, os: os), asks: nil)
        }
        let phone = device("sample-iphone", "Alex's iPhone", .iphone, "iPhone 18 Pro", "iOS 27.2", minutesAgo: 2)
        let devices = [
            phone,
            device("sample-ipad", "Alex's iPad", .ipad, "iPad Pro", "iPadOS 27.2", minutesAgo: 60 * 26),
            device("sample-air", "MacBook Air", .macbook, "MacBook Air", "macOS 27.2", minutesAgo: 60 * 24 * 4),
        ]
        var session: SessionInfo?
        if inUse {
            session = SessionInfo(peerName: phone.name, via: .tailcat, deviceID: phone.id, tailnetKey: nil, kind: .screen,
                                  startedAt: now.addingTimeInterval(-6 * 60), device: phone.info)
        }
        return HostSnapshot(hostName: "Studio", settings: HostSettings(), tailscale: .unknown, tailscaleActive: false,
                            tailscaleEndpoint: nil, tailcatActive: true, devices: devices, session: session,
                            pairing: nil, running: true)
    }
}
#endif
