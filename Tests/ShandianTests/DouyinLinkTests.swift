import XCTest
@testable import Shandian

final class DouyinLinkTests: XCTestCase {
    func testSharesAndVideoPagesNeedBrowser() {
        for url in [
            "https://v.douyin.com/Test123/",
            "https://www.douyin.com/video/1234567",
            "https://www.douyin.com/share/video/1234567/",
            "https://www.douyin.com/note/1234567",
            "https://www.douyin.com/?modal_id=1234567"
        ] {
            XCTAssertNotNil(LinkKind.douyinBrowserURL(url), url)
        }
    }

    func testDoesNotRerouteMediaOrOtherSites() {
        for url in [
            "https://www.douyin.com/media/whatever.mp4",
            "https://www.douyin.com/",
            "https://v11-weba.douyinvod.com/media/whatever.mp4",
            "https://www.douyin.com.attacker.invalid/video/1234567",
            "https://www.notdouyin.com/video/1234567",
            "https://www.douyin.com/?modal_id=not-a-video",
            "file://www.douyin.com/video/1234567"
        ] {
            XCTAssertNil(LinkKind.douyinBrowserURL(url), url)
        }
    }
}
