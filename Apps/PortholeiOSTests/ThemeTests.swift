// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import Porthole

/// Every accent and style stays readable, and what people chose before still decodes.
final class ThemeTests: XCTestCase {
    override func tearDown() {
        for k in [HomeView.listKey, MacLayout.key, Theme.key, Theme.customKey] { UserDefaults.standard.removeObject(forKey: k) }
    }

    func testStoredValuesStillDecode() {
        for raw in ["green", "blue", "purple", "pink", "orange", "graphite"] { XCTAssertNotNil(Theme(rawValue: raw), raw) }
        for raw in ["system", "light", "dark"] { XCTAssertNotNil(Look(rawValue: raw), raw) }
        XCTAssertEqual(Theme.key, "appearance.theme")
        XCTAssertEqual(Look.key, "appearance.look")
        XCTAssertEqual(HomeView.listKey, "macs.list")
    }

    func testOldListSwitchBecomesLayout() {
        UserDefaults.standard.removeObject(forKey: HomeView.listKey)
        XCTAssertEqual(MacLayout.saved, .cards)
        UserDefaults.standard.set(true, forKey: HomeView.listKey)
        XCTAssertEqual(MacLayout.saved, .list)
    }

    /// White text on every accent meets WCAG AA (4.5:1), in light and dark.
    func testAccentsCarryWhiteText() {
        for t in Theme.presets {
            XCTAssertGreaterThanOrEqual(t.rgb.light.contrast(.white), 4.5, "\(t) light")
            XCTAssertGreaterThanOrEqual(t.rgb.dark.contrast(.white), 4.5, "\(t) dark")
        }
    }

    func testCustomColorIsMadeReadable() {
        for hex in [0xFFFF00, 0x00FFFF, 0xFFFFFF, 0x7FFF7F, 0x000000, 0x2F6FB0] {
            let c = RGB(hex).readableWithWhite
            XCTAssertGreaterThanOrEqual(c.contrast(.white), 4.5, RGB(hex).string)
        }
        XCTAssertEqual(RGB(0x123456).readableWithWhite, RGB(0x123456), "already dark enough: unchanged")
        XCTAssertEqual(RGB(string: "#0A5FC2"), RGB(0x0A5FC2))
        XCTAssertNil(RGB(string: "nope"))
        UserDefaults.standard.set("FFFF00", forKey: Theme.customKey)
        XCTAssertGreaterThanOrEqual(Theme.custom.rgb.light.contrast(.white), 4.5)
    }

    /// Status lights and outlines stand out from cards (WCAG non-text contrast, 3:1), and the accent does too.
    func testStylesKeepLightsReadable() throws {
        for s in AppStyle.allCases {
            guard let p = s.palettes else { continue }      // Standard: the system's colors
            let schemes = s.forcedScheme == .dark ? [p.dark] : [p.light, p.dark]
            for (i, x) in schemes.enumerated() {
                let label = "\(s) \(i == 0 && schemes.count == 2 ? "light" : "dark")"
                for (name, c) in [("ready", x.ready), ("noAccess", x.noAccess), ("off", x.off)] {
                    XCTAssertGreaterThanOrEqual(c.contrast(x.surface), 3, "\(label) \(name)")
                }
                // Red and green differ in lightness too, not only hue, besides their shapes.
                XCTAssertGreaterThanOrEqual(x.ready.contrast(x.noAccess), 1.15, "\(label) ready vs noAccess")
                for t in Theme.presets {
                    let a = schemes.count == 2 && i == 0 ? t.rgb.light : t.rgb.dark
                    XCTAssertGreaterThanOrEqual(a.contrast(x.surface), 3, "\(label) accent \(t)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(AppStyle.contrast.palettes?.light.border).contrast(.white), 7)
    }

    func testWatchGetsTheAccent() {
        UserDefaults.standard.set(Theme.blue.rawValue, forKey: Theme.key)
        XCTAssertEqual(Theme.current, .blue)
        XCTAssertEqual(Theme.blue.rgb.dark.string, "2975D6")
    }
}
