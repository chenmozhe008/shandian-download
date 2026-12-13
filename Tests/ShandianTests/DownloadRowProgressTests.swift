import Foundation
import Testing
@testable import Shandian

struct DownloadRowProgressTests {
    private func item(source: Item.Source, downloaded: Int64 = 10, total: Int64 = 0) -> Item {
        Item(id: "test", source: source, title: "Test", rawTitle: "Test", origin: "Test",
             category: .other, status: .running, downloaded: downloaded, total: total, speed: 100,
             file: nil, createdAt: Date(), thumbRemote: nil, linkKey: "test")
    }

    @Test func unknownTotalsAcrossSourcesDoNotCreateAPercentage() {
        for src: Item.Source in [.engine("direct"), .video(UUID()), .archive(UUID()), .baidu(UUID()), .thunder("test")] {
            #expect(item(source: src).rowProgressFraction == 0)
            #expect(!item(source: src).rowShowsFinishingProgress)
        }
        #expect(item(source: .engine("direct"), total: 40).rowProgressFraction == 0.25)
    }

    @Test func fragmentProgressIsShownWithoutEstimatedBytes() throws {
        let parser = JobState(VideoJob(url: "https://x.com/example/status/1", title: "Test", site: "X"))
        _ = parser.apply("SDFMT 720p")
        _ = parser.apply("SDSIZE NA NA NA")
        let job = try #require(parser.apply("SDPROG 10500000 NA 5 10 downloading"))
        #expect(job.total == 0)
        var row = item(source: .video(job.id), downloaded: job.downloaded, total: job.total)
        row.videoStage = job.stage
        row.progressOverride = job.progress
        #expect(row.rowProgressFraction == 0.5)
        row.isLive = true
        #expect(row.rowProgressFraction == 0)
    }

    @Test func cloudArchiveAndFinishingAreNotMaskedByAnUnknownByteTotal() {
        var cloud = item(source: .cloud("test"))
        cloud.cloudProgress = 63
        #expect(cloud.rowProgressFraction == 0.63)
        var archive = item(source: .archive(UUID()))
        archive.archiveProgress = .init(saved: 2, total: 4, packing: false)
        #expect(archive.rowProgressFraction == 0.5)
        archive.archiveProgress = .init(saved: 4, total: 4, packing: true)
        #expect(archive.rowShowsFinishingProgress)
        archive.status = .paused
        #expect(!archive.rowShowsFinishingProgress)
    }
}
