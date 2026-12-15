import Foundation
import Testing
@testable import Shandian

struct Patch107ReleaseTests {
    @Test func multiPostProgressDoesNotResetAndTracksEveryOutput() throws {
        let state = JobState(VideoJob(url: "https://x.com/example/status/12345", title: "Example", site: "X"))
        _ = state.apply("SDITEM 1 2")
        _ = state.apply("SDFMT 123")
        let a = try #require(state.apply("SDPROG 500 1000 0 0 downloading"))
        #expect(a.mediaItemIndex == 1 && a.mediaItemCount == 2)
        _ = state.apply("SDFILE /tmp/a.mp4")
        _ = state.apply("SDITEM 2 2")
        _ = state.apply("SDFMT 123")
        let b = try #require(state.apply("SDPROG 100 1000 0 0 downloading"))
        _ = state.apply("SDFILE /tmp/b.mp4")
        #expect(b.mediaItemIndex == 2 && (b.progress ?? 0) > (a.progress ?? 0))
        #expect(state.allCompletedFilePaths == ["/tmp/a.mp4", "/tmp/b.mp4"])
    }

    @Test func groupsOnlyOwnedOutputsAndPreservesExistingFolder() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = temp.appendingPathComponent("downloads")
        defer { try? fm.removeItem(at: temp) }
        try fm.createDirectory(at: root.appendingPathComponent("Post"), withIntermediateDirectories: true)
        let a = root.appendingPathComponent("first.mp4")
        let b = root.appendingPathComponent("second.mp4")
        let foreign = temp.appendingPathComponent("keep.mp4")
        for p in [a, b, foreign] { try Data([42]).write(to: p) }
        #expect(VideoSiteRunner.bundlePostFiles([a.path, foreign.path], title: "Post", root: root) == nil)
        let result = try #require(VideoSiteRunner.bundlePostFiles([a.path, b.path], title: "Post", root: root))
        #expect(result.folder.lastPathComponent == "Post (2)" && result.size == 2)
        #expect(Set(try fm.contentsOfDirectory(atPath: result.folder.path)) == ["first.mp4", "second.mp4"])
        #expect(fm.fileExists(atPath: foreign.path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent("Post").path))
    }

    @Test func brandListsAndPartialCoverageAreDistinguished() {
        #expect(SubtitlePolisher.isProperNounList("TikTok, Twitter, LinkedIn, Substack?"))
        #expect(!SubtitlePolisher.isProperNounList("You know, We need to go"))
        #expect(SubtitlePolisher.partialCompletionNotice(accepted: 19, total: 20, translate: true,
            bilingual: true, chineseEnglish: false, serviceError: nil).status == .success)
        #expect(SubtitlePolisher.partialCompletionNotice(accepted: 19, total: 20, translate: true,
            bilingual: true, chineseEnglish: false, serviceError: "network").status == .warning)
    }
}
