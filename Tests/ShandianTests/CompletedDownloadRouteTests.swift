import Foundation
import Testing
@testable import Shandian

@MainActor
struct CompletedDownloadRouteTests {
    private func thunder(_ status: Item.Status, file: URL? = nil, gone: Bool = false) -> Item {
        var item = Item(id: "test", source: .thunder("test"), title: "Test", rawTitle: "Test",
                        origin: "迅雷", category: .movie, status: status, downloaded: 1, total: 2,
                        speed: 0, file: file, createdAt: Date(), thumbRemote: nil, linkKey: "test")
        item.fileGone = gone
        return item
    }

    @Test func completionPreventsTransfersEvenWhenFileIsMissing() {
        let stale = thunder(.running)
        let completed = thunder(.done, file: URL(fileURLWithPath: "/tmp/example.mp4"))
        let missing = thunder(.done, gone: true)
        for item in [completed, missing] {
            #expect(!item.isActive)
            #expect(DownloadStore.currentUnfinishedRouteItem(item, in: [item]) == nil)
            #expect(DownloadStore.currentUnfinishedRouteItem(stale, in: [item]) == nil)
        }
    }

    @Test func unfinishedItemsKeepRouteActionsButRemovedOrReplacedRowsDoNot() {
        let running = thunder(.running)
        let paused = thunder(.paused)
        let failed = thunder(.failed("test"))
        for item in [running, paused, failed] {
            #expect(item.isActive)
            #expect(DownloadStore.currentUnfinishedRouteItem(running, in: [item]) == item)
        }
        #expect(DownloadStore.currentUnfinishedRouteItem(running, in: []) == nil)
        var replaced = paused
        replaced.source = .cloud("test")
        #expect(DownloadStore.currentUnfinishedRouteItem(running, in: [replaced]) == nil)
    }
}
