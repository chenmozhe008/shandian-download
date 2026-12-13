import Foundation
import Testing
@testable import Shandian

struct FacebookDownloadFlowTests {
    @Test func cleansFacebookCountersAndKeepsRealPublisher() {
        let url = "https://www.facebook.com/reel/2230526657870458/"
        let raw = "14K views · 320 reactions | Even the God of Thunder can benefit from a little human science. Another sentence | National Geographic"
        let title = VideoSmartNamer.facebookTitle(raw: raw, url: url)
        #expect(title == "Even the God of Thunder can benefit from a little human science - National Geographic")
        #expect(VideoSmartNamer.facebookTitle(raw: title, url: url) == title)
        #expect(VideoSmartNamer.facebookTitle(raw: "Year in Search: Alex Honnold", url: url, uploader: "Google") == "Year in Search Alex Honnold - Google")
    }

    @Test func hidesGenericAndCDNNamesWithoutExposingIdentity() {
        let first = "https://www.facebook.com/reel/2230526657870458/"
        let second = "https://www.facebook.com/reel/1704427201193547/"
        #expect(VideoSmartNamer.facebookTitle(raw: "Facebook [fb-2230526657870458]", url: first)
              == VideoSmartNamer.facebookTitle(raw: "AQOaROb_B3QNp8OByyyjMP4", url: first))
        #expect(VideoSmartNamer.facebookTitle(raw: "Facebook", url: first) == VideoSmartNamer.facebookTitle(raw: "Facebook", url: second))
        #expect(VideoSmartNamer.facebookFileMatches("正常标题 [fb-2230526657870458] (2)", id: "2230526657870458"))
        #expect(!VideoSmartNamer.facebookFileMatches("正常标题 [fb-2230526657870458]", id: "1704427201193547"))
    }

    @Test func rejectsNotificationTitleAndRequiresMatchingPublicMetadata() throws {
        let url = "https://www.facebook.com/reel/1878224163183353/"
        #expect(VideoSmartNamer.facebookTitle(raw: "(17) Facebook", url: url) == VideoSmartNamer.facebookTitle(raw: "", url: url))
        let authorOnly = VideoSmartNamer.facebookTitle(raw: "(17) Facebook", url: url, uploader: "Google")
        #expect(authorOnly == "Google的视频" || authorOnly == "Google’s video")
        #expect(VideoSmartNamer.facebookTitleNeedsLookup(authorOnly, url: url))
        #expect(!VideoSmartNamer.facebookTitleNeedsLookup("Wedding Planning with Gemini - Google", url: url))

        let data = try JSONSerialization.data(withJSONObject: ["id": "1878224163183353", "title": "Wedding Planning with Gemini", "uploader": "Google"])
        #expect(VideoSmartNamer.facebookPublicTitle(from: data, matching: url) == "Wedding Planning with Gemini - Google")
        #expect(VideoSmartNamer.facebookPublicTitle(from: data, matching: "https://www.facebook.com/reel/1878224163183354/") == nil)
    }

    @Test func updatesOnlyVerifiedHistoricalPlaceholdersForTheExactPost() {
        let id = "1878224163183353"
        let otherID = "1234567183353"
        let url = "https://www.facebook.com/reel/\(id)/"
        let otherURL = "https://www.facebook.com/reel/\(otherID)/"
        let known = "Wedding Planning with Gemini - Google"
        let clean = VideoJob(url: url, title: known, site: "Facebook", filePath: "/tmp/Good [fb-\(id)].mp4", state: .done)
        let old = VideoJob(url: url, title: "Google · Facebook 视频 · 183353", site: "Facebook", filePath: "/tmp/Old [fb-\(id)].mp4", state: .done)
        let other = VideoJob(url: otherURL, title: "Facebook 视频 · 183353", site: "Facebook", filePath: "/tmp/Other [fb-\(otherID)].mp4", state: .done)
        let unverified = VideoJob(url: url, title: "(17) Facebook", site: "Facebook", filePath: "/tmp/Facebook.mp4", state: .done)
        let nameMap = VideoSmartNamer.facebookVerifiedTitles([clean, old, other, unverified])
        #expect(VideoSmartNamer.facebookListTitle(old, verifiedTitles: nameMap) == known)
        #expect(VideoSmartNamer.facebookListTitle(other, verifiedTitles: nameMap) != known)
        #expect(VideoSmartNamer.facebookListTitle(unverified, verifiedTitles: nameMap) != known)
        #expect(VideoSmartNamer.facebookListTitle(clean, verifiedTitles: nameMap) == known)
        var userTitle = old
        userTitle.title = "关于雪山的视频"
        #expect(VideoSmartNamer.facebookListTitle(userTitle, verifiedTitles: nameMap) == userTitle.title)
        var conflicting = clean
        conflicting.title = "Another genuine title"
        #expect(VideoSmartNamer.facebookVerifiedTitles([clean, conflicting])[id] == nil)
        #expect(!VideoSmartNamer.facebookTitle(raw: old.title, url: url).contains("183353"))
        #expect(VideoSmartNamer.facebookTitle(raw: "reel-1878224163183353-combined", url: url) == VideoSmartNamer.facebookTitle(raw: "", url: url))
        #expect(VideoSmartNamer.facebookTitle(raw: "A recipe for 123456", url: url) == "A recipe for 123456")
    }

    @Test func stableVideoIdentityDoesNotConfuseFeedOrPeers() {
        #expect(LinkKind.isFacebookFeed("https://www.facebook.com/?filter=all&sk=h_chr"))
        #expect(LinkKind.facebookVideoID("https://www.facebook.com/?filter=all&sk=h_chr") == nil)
        #expect(LinkKind.facebookVideoID("https://www.facebook.com/reel/1234?notice=17") == "1234")
        #expect(LinkKind.facebookVideoID("https://m.facebook.com/watch/?v=1234") == "1234")
        #expect(LinkKind.facebookVideoID("https://www.facebook.com/watch/?v=1234&v=5555") == nil)
        #expect(LinkKind.facebookVideoID("https://facebook.com.example.org/reel/1234") == nil)
        #expect(LinkKind.facebookVideoID("https://www.facebook.com/group/photos/1234") == nil)
    }

    @Test func quickDownloadEmitsRealFirstAndLastProgress() throws {
        let job = VideoJob(url: "https://www.facebook.com/reel/1234/", title: "Facebook", site: "Facebook")
        let state = JobState(job)
        _ = state.apply("SDFMT 720p")
        _ = state.apply("SDSIZE 100 NA NA")
        let first = try #require(state.apply("SDPROG 20 100 NA NA downloading"))
        let last = try #require(state.apply("SDPROG 100 100 NA NA finished"))
        #expect(first.progress == 0.2)
        #expect(last.progress == 0.99)
        #expect(!DownloadStore.completedFacebookTransfer(previous: first, current: last))
        var completed = last
        completed.state = .done
        completed.filePath = "/tmp/example.mp4"
        #expect(DownloadStore.completedFacebookTransfer(previous: first, current: completed))
        #expect(!DownloadStore.completedFacebookTransfer(previous: completed, current: completed))
    }

    @Test func unknownTotalsUseAnActivityIndicatorNotAFakePercent() {
        var item = Item(id: "test", source: .video(UUID()), title: "Test", rawTitle: "Test",
                        origin: "Facebook", category: .video, status: .running, downloaded: 0, total: 0,
                        speed: 0, file: nil, createdAt: Date(), thumbRemote: nil, linkKey: "test")
        item.videoStage = .preparing
        #expect(item.facebookRowIsWorking)
        #expect(item.rowProgressFraction == 0)
        item.videoStage = .video
        #expect(item.facebookRowIsWorking)
        item.total = 200
        item.downloaded = 50
        #expect(!item.facebookRowIsWorking)
        #expect(item.rowProgressFraction == 0.25)
        item.videoStage = .merging
        #expect(item.facebookRowIsWorking)
        item.status = .done
        #expect(!item.facebookRowIsWorking)
    }
}

extension FacebookDownloadFlowTests {
    @Test func genericNameCannotSatisfyADifferentFacebookVideo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let generic = folder.appendingPathComponent("Facebook.mp4")
        let specific = folder.appendingPathComponent("Facebook [fb-1234].mp4")
        let other = folder.appendingPathComponent("Facebook [fb-9876].mp4")
        for url in [generic, specific, other] { try Data([0,1,2]).write(to: url) }
        let url = "https://www.facebook.com/reel/1234/"
        let job = VideoJob(url: url, title: "Facebook", site: "Facebook")
        func result(_ path: URL, _ id: String) -> VideoJob {
            let state = JobState(job)
            _ = state.apply("SDMEDIAID " + id)
            state.setFilePath(path.path)
            return state.finish(ok: true)
        }
        #expect(result(generic, "1234").state == .failed)
        #expect(result(other, "9876").state == .failed)
        #expect(result(specific, "9876").state == .failed)
        #expect(result(specific, "1234").state == .done)
        #expect(VideoOptions().outputTemplate(for: url).contains("[fb-%(id)s]"))
        #expect(!VideoOptions().outputTemplate(for: "https://www.vimeo.com/1234").contains("[fb-"))
    }
}
