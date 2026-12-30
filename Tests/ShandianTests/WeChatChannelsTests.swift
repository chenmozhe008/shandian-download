import XCTest
@testable import Shandian

final class WeChatChannelsTests: XCTestCase {
    func testOnlyHTTPSOnTencentHostsIsAccepted() {
        XCTAssertTrue(WeChatChannels.trusted(URL(string: "https://channels.weixin.qq.com/finder-preview")!, exact: "channels.weixin.qq.com"))
        XCTAssertTrue(WeChatChannels.trusted(URL(string: "https://video.qq.com/file")!))
        XCTAssertFalse(WeChatChannels.trusted(URL(string: "https://qq.com.evil.example/file")!))
        XCTAssertFalse(WeChatChannels.trusted(URL(string: "http://video.qq.com/file")!))
        XCTAssertFalse(WeChatChannels.trusted(URL(string: "https://user@channels.weixin.qq.com/file")!))
    }
    func testInvalidPlayableFailsWithoutNetworkRequest() async {
        do {
            _ = try await WeChatChannels.download(playable: "https://evil.example/", title: "test", directory: FileManager.default.temporaryDirectory)
            XCTFail("should reject an unexpected host")
        } catch { XCTAssertTrue(error is WeChatChannels.Failure) }
    }
    func testResolveTitleExtractsFeedDescriptionAuthorOrTimestamp() {
        let fromFeed = WeChatChannels.resolveTitle(
            provided: "微信视频号",
            feed: ["description": "三分钟学会调色 #剪辑 #教程"],
            payload: [:]
        )
        XCTAssertEqual(fromFeed, "三分钟学会调色")

        let fromAuthor = WeChatChannels.resolveTitle(
            provided: "",
            feed: ["nickname": "摄影师老王"],
            payload: [:]
        )
        XCTAssertEqual(fromAuthor, "摄影师老王 - \(L("微信视频号"))")

        let fallback = WeChatChannels.resolveTitle(
            provided: "微信视频号",
            feed: [:],
            payload: [:],
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertTrue(fallback.hasPrefix("\(L("微信视频号"))_20"))
    }

    func testYuanbaoParseResponseTreats403AndLoginMessagesAsNeedsLogin() {
        XCTAssertEqual(YuanbaoSession.parseResponse(statusCode: 403, data: Data(), redirected: false), .needsLogin)
        let code403 = Data(#"{"code":403,"msg":"forbidden"}"#.utf8)
        XCTAssertEqual(YuanbaoSession.parseResponse(statusCode: 200, data: code403, redirected: false), .needsLogin)
        let loginMsg = Data(#"{"code":10001,"msg":"请先登录后重试"}"#.utf8)
        XCTAssertEqual(YuanbaoSession.parseResponse(statusCode: 200, data: loginMsg, redirected: false), .needsLogin)
    }
}
