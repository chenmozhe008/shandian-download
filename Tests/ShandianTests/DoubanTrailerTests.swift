import XCTest
@testable import Shandian

final class DoubanTrailerTests: XCTestCase {
    func testTrailerLinksRouteToVideoDownloader() {
        let url = "https://movie.douban.com/trailer/326598/#content"
        XCTAssertEqual(LinkKind.of(url), .videoSite)
        XCTAssertTrue(LinkKind.worthPopup(url))
        XCTAssertEqual(VideoSiteRunner.siteName(url), "豆瓣")
        XCTAssertEqual(LinkKind.of("https://movie.douban.com/trailer/12345?x=1"), .videoSite)
    }

    func testOtherPagesAndLookalikeHostsAreNotVideo() {
        for url in ["https://movie.douban.com/subject/1292052/", "https://movie.douban.com/trailer/", "https://movie.douban.com/trailer/abc/", "https://movie.douban.com/trailer/123/other", "https://movie.douban.com.example.org/trailer/123/"] {
            XCTAssertEqual(LinkKind.of(url), .http)
        }
        XCTAssertFalse(LinkKind.worthPopup("https://movie.douban.com/subject/1292052/"))
    }

    @MainActor
    func testTrailerThumbnailExtractionAndDisplayName() {
        let html = #"<script type="application/ld+json">{"thumbnailUrl": "https://img3.doubanio.com/img/trailer/small/2937801370.jpg"}</script>"#
        XCTAssertEqual(
            VideoSiteRunner.doubanThumbnailURL(in: html),
            "https://img3.doubanio.com/img/trailer/small/2937801370.jpg"
        )
        XCTAssertEqual(DownloadStore.displayName("https://movie.douban.com/trailer/326959/#content"), L("豆瓣预告片"))
    }

    @MainActor
    func testTrailerDuplicateKeyIgnoresFragmentQueryAndSlash() {
        let key = DownloadStore.linkKey("https://movie.douban.com/trailer/326959/#content")
        XCTAssertEqual(key, "douban-trailer:326959")
        for url in ["https://movie.douban.com/trailer/326959", "https://movie.douban.com/trailer/326959/?from=subject",
                    "http://MOVIE.douban.com/trailer/326959/"] {
            XCTAssertEqual(DownloadStore.linkKey(url), key)
        }
        XCTAssertNotEqual(DownloadStore.linkKey("https://movie.douban.com/trailer/326960/"), key)
        XCTAssertNotEqual(DownloadStore.linkKey("https://movie.douban.com.example.org/trailer/326959/"), key)
    }
}
