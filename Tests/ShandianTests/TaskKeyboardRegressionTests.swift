import AppKit
import SwiftUI
import Testing
@testable import Shandian

struct TaskKeyboardRegressionTests {
    @Test func removeRequiresExactCommandDeleteNotAnEditingKey() {
        #expect(MainTaskKey.resolve(.delete, modifiers: .command) == .remove)
        #expect(MainTaskKey.resolve(.delete, modifiers: []) == nil)
        #expect(MainTaskKey.resolve(.deleteForward, modifiers: .command) == nil)
        #expect(MainTaskKey.resolve(.delete, modifiers: [.command, .option]) == nil)
    }

    @Test func nativeRemovalMatchesCommandBackspaceOnly() {
        #expect(MainTaskKey.nativeCommand(keyCode: 51, flags: [.command]) == .remove)
        #expect(MainTaskKey.nativeCommand(keyCode: 51, flags: [.command, .capsLock]) == .remove)
        #expect(MainTaskKey.nativeCommand(keyCode: 51, flags: []) == nil)
        #expect(MainTaskKey.nativeCommand(keyCode: 51, flags: [.command, .shift]) == nil)
        #expect(MainTaskKey.nativeCommand(keyCode: 117, flags: [.command]) == nil)
        #expect(MainTaskKey.nativeCommand(keyCode: 125, flags: [.numericPad, .function]) == .next)
    }

    @Test func navigationDoesNotStealModifiedKeysOrTab() {
        #expect(MainTaskKey.resolve(.tab, modifiers: []) == nil)
        #expect(MainTaskKey.resolve(.leftArrow, modifiers: []) == .sidebar)
        #expect(MainTaskKey.resolve(.leftArrow, modifiers: .option) == nil)
        #expect(MainTaskKey.resolve(.upArrow, modifiers: .shift) == nil)
        #expect(MainTaskKey.resolve(.downArrow, modifiers: []) == .next)
        #expect(MainTaskKey.resolve(.escape, modifiers: []) == .cancel)
    }

    @Test func selectionStartsAtCorrectEndAndNeverWraps() {
        let ids = ["a", "b", "c"]
        #expect(MainTaskKey.adjacent(in: ids, selected: nil, forward: true) == "a")
        #expect(MainTaskKey.adjacent(in: ids, selected: "filtered", forward: false) == "c")
        #expect(MainTaskKey.adjacent(in: ids, selected: "a", forward: false) == "a")
        #expect(MainTaskKey.adjacent(in: ids, selected: "b", forward: true) == "c")
        #expect(MainTaskKey.adjacent(in: ids, selected: "b", forward: false) == "a")
        #expect(MainTaskKey.adjacent(in: ids, selected: "c", forward: true) == "c")
        #expect(MainTaskKey.adjacent(in: [], selected: "c", forward: true) == nil)
    }
}
