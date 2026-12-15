import Foundation
import Testing
@testable import Shandian

@MainActor
struct SubtitleServiceAndYouTubePreviewTests {
    private final class Fixture { var config = SubtitlePolishConfig() }

    @Test func providerSwitchIsImmediatelyVisibleAndInvalidatesRenderedChoice() {
        let fixture = Fixture()
        fixture.config.provider = .deepseek
        fixture.config.model = "deepseek-flash"
        let hub = NotificationCenter()
        let menu = SubtitleMenuSettings(center: hub, read: { fixture.config })
        let formerlyCloud = menu.config
        fixture.config.provider = .ollama
        fixture.config.model = "qwen3:8b"
        hub.post(name: SubtitlePolishConfig.didChangeNotification, object: nil)
        #expect(menu.config.provider == .ollama)
        #expect(menu.liveConfig.newTaskServiceLabel.contains("qwen3:8b"))
        #expect(!formerlyCloud.matchesMenuService(menu.liveConfig))

        let formerlyLocal = menu.config
        fixture.config = formerlyCloud // Current settings are authoritative even before the UI receives the notice.
        #expect(menu.liveConfig.provider == .deepseek)
        #expect(!formerlyLocal.matchesMenuService(menu.liveConfig))
        hub.post(name: SubtitlePolishConfig.didChangeNotification, object: nil)
        #expect(menu.config.newTaskServiceLabel.contains("DeepSeek"))
    }

    @Test func youtubePreviewReadsRealTitleAndNotWatchOrSuggestedTitle() {
        let payload = #"<script>var ytInitialPlayerResponse = {"videoDetails":{"videoId":"abcdef12345","title":"A \"real\" title \u00b7 你好","lengthSeconds":"42"}}</script>"#
        #expect(VideoSiteRunner.youtubePageTitle(payload) == "A \"real\" title · 你好")
        #expect(VideoSiteRunner.youtubePageTitle(#"<title>watch</title><script>{"title":"Other recommendation"}</script>"#) == nil)
        #expect(VideoSiteRunner.meaningfulYouTubeTitle("watch") == nil)
        #expect(VideoSiteRunner.meaningfulYouTubeTitle("shorts") == nil)
        #expect(VideoSiteRunner.meaningfulYouTubeTitle("https://youtube.com/watch?v=abcdef12345") == nil)
        #expect(VideoSiteRunner.meaningfulYouTubeTitle("A title from the browser") == "A title from the browser")
    }

    @Test func publicMetadataProvidesOnlyTheVideoTitle() {
        #expect(VideoSiteRunner.youtubeEmbedTitle(Data(#"{"title":"A real title","author_name":"An author"}"#.utf8)) == "A real title")
        #expect(VideoSiteRunner.youtubeEmbedTitle(Data(#"{"author_name":"An author"}"#.utf8)) == nil)
        #expect(VideoSiteRunner.youtubeEmbedTitle(Data(#"{"title":"watch"}"#.utf8)) == nil)
    }

    @Test func youtubePreviewUsesCurrentSystemProxyOrExplicitHTTPEnvironment() {
        let system = LocalProxy.Route(["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 8080])
        let env = ["https_proxy": "http://127.0.0.1:9090"]
        #expect(LocalProxy.youtubePreviewRoute(system: system, env: env).endpoint?.port == 8080)
        #expect(LocalProxy.youtubePreviewRoute(system: LocalProxy.Route(), env: env).endpoint?.port == 9090)
        #expect(LocalProxy.youtubePreviewRoute(system: LocalProxy.Route(),
            env: ["https_proxy":"socks5://127.0.0.1:9090"]).endpoint == nil)
        #expect(LocalProxy.youtubePreviewRoute(system: LocalProxy.Route(),
            env: ["https_proxy":"http://user:pass@127.0.0.1:9090"]).endpoint == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_PUBLIC_YOUTUBE_TITLE_QA"] == "1"))
    func youtubeTitleReadsThePublicVideoWithoutDownloadingIt() async {
        #expect(await VideoSiteRunner.youtubeTitle(videoID: "jNQXAC9IVRw") == "Me at the zoo")
    }

    @Test func restoredSubtitleChoicesStayVisibleForSingleYouTubeVideo() {
        let store = DownloadStore(startServices: false)
        let model = NewTaskModel(links: ["https://www.youtube.com/watch?v=abcdef12345"], headers: [:], name: "watch", store: store)
        #expect(model.title == L("YouTube 视频"))
        #expect(model.offersSubtitleChoices)
        #expect(model.canRequestOriginalSubtitle)
        #expect(VideoOptions.SubtitleChoice.allCases.count == 3)
        #expect(VideoOptions().forSingleVideoSubtitles(.bilingual, allowed: true, downloadable: true).subtitleMode == .translate)
    }
}
