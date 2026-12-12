import AppKit
import Testing
@testable import Shandian

struct TrashSelectionTests {
    @Test func shiftSelectsRangeFromStableAnchorAndShrinksItAgain() {
        let ordered = ["a", "b", "c", "d", "e"]
        var selection = TrashSelection()
        selection.click("b", ordered: ordered, shift: false, command: false)
        selection.click("e", ordered: ordered, shift: true, command: false)
        #expect(selection.ids == ["b", "c", "d", "e"])
        selection.click("c", ordered: ordered, shift: true, command: false)
        #expect(selection.ids == ["b", "c"])
        selection.click("a", ordered: ordered, shift: true, command: false)
        #expect(selection.ids == ["a", "b"])
        #expect(selection.cursor == "a")
    }

    @Test func commandTogglesAndDeletedSelectionIsPruned() {
        let ordered = ["a", "b", "c", "d"]
        var selection = TrashSelection()
        selection.click("a", ordered: ordered, shift: false, command: false)
        selection.click("d", ordered: ordered, shift: false, command: true)
        #expect(selection.ids == ["a", "d"])
        selection.click("a", ordered: ordered, shift: false, command: true)
        #expect(selection.ids == ["d"])
        selection.retain(in: ["a", "b", "c"])
        #expect(selection.ids.isEmpty)
        #expect(selection.cursor == nil)
    }

    @Test func bareNativeVerticalArrowsIncludeKeypadAndFunctionFlags() {
        #expect(MainTaskKey.verticalArrow(keyCode: 125, flags: [.function, .numericPad]) == true)
        #expect(MainTaskKey.verticalArrow(keyCode: 126, flags: [.function, .numericPad, .capsLock]) == false)
        #expect(MainTaskKey.verticalArrow(keyCode: 125, flags: [.command, .function]) == nil)
        #expect(MainTaskKey.verticalArrow(keyCode: 126, flags: [.shift, .function]) == nil)
        #expect(MainTaskKey.verticalArrow(keyCode: 51, flags: .command) == nil)
    }
}
