import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing
@testable import Shandian

struct GlobalHotKeyTests {
    @Test func rejectsBareKeyAndShiftOnlyCombos() {
        #expect(HotKeyCombo.from(keyCode: UInt16(kVK_ANSI_D), modifierFlags: []) == nil)
        #expect(HotKeyCombo.from(keyCode: UInt16(kVK_ANSI_D), modifierFlags: [.shift]) == nil)
        #expect(HotKeyCombo.from(keyCode: UInt16(kVK_Escape), modifierFlags: [.command]) == nil)
    }

    @Test func formatsModifierCombosAndRoundTripsCodable() throws {
        let combo = try #require(HotKeyCombo.from(keyCode: UInt16(kVK_ANSI_D), modifierFlags: [.option, .command]))
        #expect(combo.displayString == "⌥⌘D")

        let spaceCombo = try #require(HotKeyCombo.from(keyCode: UInt16(kVK_Space), modifierFlags: [.control, .option]))
        #expect(spaceCombo.displayString == "⌃⌥Space")

        let encoded = try JSONEncoder().encode(combo)
        let decoded = try JSONDecoder().decode(HotKeyCombo.self, from: encoded)
        #expect(decoded == combo)
        #expect(combo.keyEquivalent == KeyEquivalent("d"))
        #expect(combo.eventModifiers == [.option, .command])
        #expect(spaceCombo.keyEquivalent == .space)
        #expect(spaceCombo.eventModifiers == [.control, .option])
    }
}
