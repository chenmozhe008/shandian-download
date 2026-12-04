import XCTest
@testable import Shandian

final class WeChatShareTests: XCTestCase {
    func testOnlyWeChatChannelShareLinksAreRecognized() {
        XCTAssertTrue(LinkKind.isWeChatChannelShare("https://weixin.qq.com/sph/AWgwLbQM41"))
        XCTAssertTrue(LinkKind.worthPopup("https://weixin.qq.com/sph/AWgwLbQM41"))
        XCTAssertFalse(LinkKind.worthPopup("https://weixin.qq.com/"))
        XCTAssertFalse(LinkKind.worthPopup("https://example.com/article"))
        XCTAssertTrue(LinkKind.isWeChatChannelShare("https://weixin.qq.com/sph/example?x=1"))
        XCTAssertFalse(LinkKind.isWeChatChannelShare("https://weixin.qq.com/other/example"))
        XCTAssertFalse(LinkKind.isWeChatChannelShare("https://example.com/sph/example"))
        XCTAssertFalse(LinkKind.isWeChatChannelShare("https://weixin.qq.com.example.com/sph/example"))
    }

    @MainActor
    func testHandoffClaimsOnceAndCanContinueAfterLogin() throws {
        let handoff = WeChatHandoff()
        let now = Date(timeIntervalSince1970: 100)
        let share = try XCTUnwrap(WeChatHandoff.canonicalShare("http://weixin.qq.com/sph/AWgwLbQM41/?x=1"))
        XCTAssertEqual(share, "https://weixin.qq.com/sph/AWgwLbQM41")
        XCTAssertNil(WeChatHandoff.canonicalShare("https://user@weixin.qq.com/sph/AWgwLbQM41"))
        let ticket = try XCTUnwrap(handoff.prepare(share: share, now: now))
        XCTAssertNil(handoff.prepare(share: share, now: now))
        XCTAssertFalse(handoff.complete(ticket, share: share, now: now))
        XCTAssertEqual(handoff.claim(ticket, now: now), share)
        XCTAssertNil(handoff.claim(ticket, now: now))
        XCTAssertNil(handoff.abandonWaiting(ticket))
        XCTAssertEqual(handoff.allowRetry(ticket, now: now), share)
        let afterLogin = now.addingTimeInterval(300)
        XCTAssertEqual(handoff.claim(ticket, now: afterLogin), share)
        XCTAssertFalse(handoff.complete(ticket, share: share + "other", now: afterLogin))
        XCTAssertTrue(handoff.complete(ticket, share: share, now: afterLogin))
        XCTAssertNil(handoff.claim(ticket, now: afterLogin))
    }

    @MainActor
    func testUnclaimedAndStalledHandoffsExpire() throws {
        let handoff = WeChatHandoff()
        let now = Date(timeIntervalSince1970: 100)
        let share = "https://weixin.qq.com/sph/AWgwLbQM41"
        let stale = try XCTUnwrap(handoff.prepare(share: share, now: now))
        let later = now.addingTimeInterval(20)
        XCTAssertNil(handoff.claim(stale, now: later))
        XCTAssertEqual(handoff.abandonWaiting(stale), share)
        let next = try XCTUnwrap(handoff.prepare(share: share, now: later))
        XCTAssertEqual(handoff.claim(next, now: later), share)
        XCTAssertEqual(handoff.expiredParsing(next, now: later.addingTimeInterval(36)), share)
        XCTAssertNil(handoff.claim(next, now: later))
    }
}
