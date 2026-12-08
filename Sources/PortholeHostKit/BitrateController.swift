// SPDX-License-Identifier: Apache-2.0
// Fits the encoder's bitrate to what the connection carries.
//
// The signal is the streamer's own back-pressure: a captured frame is skipped when the last
// ones are still waiting to be sent. Many skips → the link carries less than we encode, so
// cut the bitrate quickly. A calm while → creep back up, never above the quality level's
// bitrate, which stays the ceiling.

import Foundation

struct BitrateController: Sendable {
    static let behind = 0.2             // share of frames skipped in a second
    static let calmSeconds = 3
    static let quietFrames = 5          // fewer frames than this in a second says nothing

    let ceiling: Int
    let floor: Int
    private(set) var current: Int
    private var calm = 0
    /// During a call the camera's bitrate comes off the top, so the two don't fight there.
    private(set) var callBudget = 0
    /// The last second skipped more than `behind`: the camera yields while this is true.
    private(set) var cutting = false

    var effectiveCeiling: Int { max(floor, ceiling - callBudget) }

    init(ceiling: Int) {
        self.ceiling = ceiling
        floor = min(ceiling, max(ceiling / 8, 500_000))
        current = ceiling
    }

    /// One second of capture. Returns the new bitrate when it changes.
    mutating func second(encoded: Int, skipped: Int) -> Int? {
        let total = encoded + skipped
        guard total >= Self.quietFrames else { cutting = false; return nil }     // a still screen proves nothing
        if Double(skipped) > Double(total) * Self.behind {
            calm = 0
            cutting = true
            return set(max(floor, current * 7 / 10))
        }
        cutting = false
        calm = skipped == 0 ? calm + 1 : 0
        guard calm >= Self.calmSeconds, current < effectiveCeiling else { return nil }
        calm = 0
        return set(min(effectiveCeiling, current * 23 / 20))
    }

    /// A call starts (the camera's bitrate) or ends (0). Returns the new bitrate when it changes.
    mutating func setCallBudget(_ bits: Int) -> Int? {
        callBudget = max(0, bits)
        return current > effectiveCeiling ? set(effectiveCeiling) : nil
    }

    private mutating func set(_ value: Int) -> Int? {
        guard value != current else { return nil }
        current = value
        return value
    }
}
