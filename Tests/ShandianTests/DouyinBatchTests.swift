import XCTest
@testable import Shandian

final class DouyinBatchTests: XCTestCase {
    private func links(_ range: ClosedRange<Int>) -> [String] {
        range.map { "https://www.douyin.com/video/\($0)" }
    }

    func testKeepsFirstURLCollapsesTrackingVariantsAndSkipsNonDouyin() {
        let first = "https://v.douyin.com/AbC1/?share=first"
        let canonical = "https://www.douyin.com/video/123456"
        let batch = DouyinBrowserBatch([
            first, "http://v.douyin.com/AbC1?share=second",
            canonical, "https://www.douyin.com/?modal_id=123456",
            "https://www.douyin.com/share/video/123456/", "https://notdouyin.com/video/1"
        ])
        XCTAssertEqual(batch.remaining.map(\.url.absoluteString), [first, canonical])
        XCTAssertEqual(batch.remaining.map(\.ordinal), [1, 2])
    }

    func testCapsEachSelectionAtFiveAndKeepsRemainingForNextBatch() {
        var batch = DouyinBrowserBatch(links(1...8))
        let entries = batch.remaining
        for item in entries { batch.setSelected(item, true) }
        XCTAssertEqual(batch.selectedEntries.map(\.ordinal), [1, 2, 3, 4, 5])
        XCTAssertFalse(batch.canSelect(entries[5]))
        batch.recordOpened(Set(batch.selectedEntries.prefix(4).map(\.id)))
        XCTAssertEqual(batch.remaining.map(\.ordinal), [5, 6, 7, 8])
        XCTAssertEqual(batch.selectedEntries.map(\.ordinal), [5])
        batch.selectFirstBatch()
        XCTAssertEqual(batch.selectedEntries.map(\.ordinal), [5, 6, 7, 8])
        batch.recordOpened(Set(batch.selectedEntries.map(\.id)))
        batch.append(links(1...9))
        XCTAssertEqual(batch.remaining.map(\.ordinal), [9])
        XCTAssertTrue(batch.selected.isEmpty)
    }

    func testHundredLinksStayInQueueAfterOpeningFirstFive() {
        var batch = DouyinBrowserBatch(links(1...100))
        batch.selectFirstBatch()
        XCTAssertEqual(batch.selectedEntries.map(\.ordinal), [1, 2, 3, 4, 5])
        batch.recordOpened(Set(batch.selectedEntries.map(\.id)))
        XCTAssertEqual(batch.remaining.count, 95)
        XCTAssertEqual(batch.remaining.first?.ordinal, 6)
        XCTAssertTrue(batch.selected.isEmpty)
    }

    func testPicksInOriginalOrderAndPathWinsOverModal() {
        let direct = "https://www.douyin.com/video/1?modal_id=2"
        var batch = DouyinBrowserBatch([direct] + links(1...3))
        XCTAssertEqual(batch.remaining.count, 3)
        let entries = batch.remaining
        batch.setSelected(entries[2], true)
        batch.setSelected(entries[0], true)
        XCTAssertEqual(batch.selectedEntries.map(\.url.absoluteString), [direct, links(3...3)[0]])
    }
}
