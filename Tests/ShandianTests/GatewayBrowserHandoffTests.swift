import Foundation
import XCTest
@testable import Shandian

final class GatewayBrowserHandoffTests: XCTestCase {
    private func request(_ path: String, origin: String = Gateway.extensionOrigin,
                         url: String? = nil, id: UUID? = nil) throws -> Gateway.Request {
        var fields: [String: String] = [:]
        if let url { fields["url"] = url }
        if let id { fields["browserHandoffId"] = id.uuidString }
        let payload = try JSONSerialization.data(withJSONObject: fields)
        return try XCTUnwrap(Gateway.Request(
            Data("POST \(path) HTTP/1.1\r\nOrigin: \(origin)\r\nContent-Length: \(payload.count)\r\n\r\n".utf8) + payload
        ))
    }

    @MainActor
    func testNativeHTTPRoutesAcceptAndDispatchAnIdOnlyOnce() async throws {
        var calls: [String] = []
        let gateway = Gateway(store: nil, token: "fixture", handoffReady: { true }) { url, _, _, _, _ in calls.append(url) }
        let url = "https://example.org/public-test.zip", other = "https://example.org/another-test.zip"
        let id = UUID(), second = UUID()
        let first = try request("/extension/add", url: url, id: id)
        let response = await gateway.handle(first)
        XCTAssertEqual(response.0, 200)
        let retry = await gateway.handle(first)
        XCTAssertEqual(retry.0, 200)
        let conflict = await gateway.handle(try request("/extension/add", url: other, id: id))
        XCTAssertEqual(conflict.0, 409)
        XCTAssertEqual(calls, [url])
        let separate = await gateway.handle(try request("/extension/add", url: url, id: second))
        XCTAssertEqual(separate.0, 409)
        XCTAssertEqual(calls, [url])
        let statusSameId = await gateway.handle(try request("/extension/status", url: url, id: id))
        let statusOtherId = await gateway.handle(try request("/extension/status", url: url, id: UUID()))
        let sameBody = try JSONSerialization.jsonObject(with: statusSameId.1) as? [String: Any]
        let otherBody = try JSONSerialization.jsonObject(with: statusOtherId.1) as? [String: Any]
        XCTAssertEqual(sameBody?["state"] as? String, "none")
        XCTAssertEqual(otherBody?["state"] as? String, "notAccepted")
    }

    @MainActor
    func testExistingRowsAreNeverUsedForANewReceiptButRetryStaysIdempotent() async throws {
        var calls: [String] = []
        let completed = "https://example.org/completed.zip"
        let failed = "https://example.org/failed.zip"
        let open = "https://example.org/open-panel.zip"
        let new = "https://example.org/new.zip"
        var existing = Set([completed, failed, open])
        let gateway = Gateway(store: nil, token: "fixture", handoffReady: { true },
                              handoffConflict: { existing.contains($0) }) { url, _, _, _, _ in calls.append(url) }
        for url in [completed, failed, open] {
            let id = UUID()
            let response = await gateway.handle(try request("/extension/add", url: url, id: id))
            XCTAssertEqual(response.0, 409)
            let status = await gateway.handle(try request("/extension/status", url: url, id: id))
            let body = try JSONSerialization.jsonObject(with: status.1) as? [String: Any]
            XCTAssertEqual(body?["state"] as? String, "notAccepted")
        }
        XCTAssertTrue(calls.isEmpty)
        let id = UUID()
        let first = await gateway.handle(try request("/extension/add", url: new, id: id))
        XCTAssertEqual(first.0, 200)
        existing.insert(new)
        let retry = await gateway.handle(try request("/extension/add", url: new, id: id))
        XCTAssertEqual(retry.0, 200)
        XCTAssertEqual(calls, [new])
    }

    @MainActor
    func testResolvedHTTPTaskKeepsTheReceiptsLinkIdentity() throws {
        let url = "https://release-assets.githubusercontent.com/download/test.pkg?signature=example"
        var task = EngineTask(id: "test", protocol: "http", status: "running",
                              meta: .init(req: .init(url: url)), progress: .init(speed: 0, downloaded: 0))
        let running = DownloadStore.item(from: task)
        task.status = "done"
        task.meta.res = .init(name: "test.pkg", size: 42, files: nil, hash: "")
        let done = DownloadStore.item(from: task)
        XCTAssertEqual(done.id, running.id)
        XCTAssertEqual(done.linkKey, running.linkKey)
        XCTAssertEqual(done.linkKey, DownloadStore.linkKey(url))
        XCTAssertEqual(done.status, .done)

        task.protocol = "bt"
        task.meta.res?.hash = String(repeating: "a", count: 40)
        XCTAssertEqual(DownloadStore.item(from: task).linkKey, "btih:" + String(repeating: "a", count: 40))
    }

    @MainActor
    func testNotReadyAndOriginCompatibility() async throws {
        var calls: [String] = []
        let gateway = Gateway(store: nil, token: "fixture", handoffReady: { false }) { url, _, _, _, _ in calls.append(url) }
        let url = "https://example.org/public-test.zip", id = UUID()
        let status = await gateway.handle(try request("/extension/add", url: url, id: id))
        XCTAssertEqual(status.0, 503)
        let wrongOrigin = await gateway.handle(try request("/extension/add", origin: "https://example.org", url: url, id: id))
        XCTAssertEqual(wrongOrigin.0, 403)
        let storeOrigin = await gateway.handle(try request("/extension/add", origin: Gateway.chromeStoreOrigin, url: url, id: id))
        XCTAssertEqual(storeOrigin.0, 400)
        XCTAssertTrue(calls.isEmpty)
        let legacy = await gateway.handle(try request("/extension/add", url: url))
        XCTAssertEqual(legacy.0, 200)
        XCTAssertEqual(calls, [url])
        let ping = await gateway.handle(try request("/extension/ping"))
        let pingBody = try JSONSerialization.jsonObject(with: ping.1) as? [String: Any]
        XCTAssertEqual(pingBody?["browserHandoffVersion"] as? Int, 1)
        XCTAssertEqual(pingBody?["ready"] as? Bool, false)
    }
}
