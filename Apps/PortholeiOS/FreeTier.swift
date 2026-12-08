// SPDX-License-Identifier: Apache-2.0
// What works without Premium: Get Help, the demo, and one computer's screen (video, keyboard, pointer),
// with no time limit. Premium adds more computers, the terminal, clipboard and files, groups, widgets,
// the Live Activity, Apple Watch and iCloud sync. Pure rules, so they can be tested; `Premium` says who has it.
// Nothing here deletes a saved computer: one that isn't free only waits for Premium.

import Foundation
import PortholeCore

enum FreeTier {
    /// The computers that count: saved ones. Not the demo, and not a one-time host (Get Help on a PC).
    static func counted(_ hosts: [PairedHost]) -> [PairedHost] {
        hosts.filter { $0.oneTime != true && $0.id != DemoMac.id }
    }

    /// The free computer: the first one added (earliest `pairedAt`, then the ID), so it never moves
    /// from launch to launch, whatever order the list is in. Nil when there is none.
    static func freeID(_ hosts: [PairedHost]) -> String? {
        counted(hosts).min { ($0.pairedAt, $0.id) < ($1.pairedAt, $1.id) }?.id
    }

    /// Adding is free while no computer is saved. Pairing the free one again (it came from iCloud and
    /// needs pairing here) is free too.
    static func canAdd(_ hosts: [PairedHost], pairing existing: PairedHost? = nil, premium: Bool) -> Bool {
        if premium || counted(hosts).isEmpty { return true }
        guard let existing else { return false }
        return existing.id == freeID(hosts)
    }

    /// Whether this computer is locked until Premium: every saved one but the free one.
    static func isLocked(_ host: PairedHost, among hosts: [PairedHost], premium: Bool) -> Bool {
        guard !premium, host.oneTime != true, host.id != DemoMac.id else { return false }
        return host.id != freeID(hosts)
    }

    /// Screen sharing to the free computer (and Get Help, and the demo) always works. The terminal needs Premium,
    /// except on the demo.
    static func canOpen(_ host: PairedHost, kind: SessionKind, among hosts: [PairedHost], premium: Bool) -> Bool {
        if premium || host.id == DemoMac.id { return true }
        if kind == .terminal { return false }
        return !isLocked(host, among: hosts, premium: premium)
    }

    /// Answering calls automatically is the one Premium-only call feature (docs/VIDEO-CALL.md). Never for the demo or
    /// a one-time host (Get Help on a PC). Calls themselves need no rule: if `canOpen` let the session open, a call is
    /// allowed in it.
    static func canAutoAnswer(_ host: PairedHost, premium: Bool) -> Bool {
        premium && host.oneTime != true && host.id != DemoMac.id
    }
}
