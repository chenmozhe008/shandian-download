import XCTest
@testable import Shandian

final class LocalProxyRouteTests: XCTestCase {
    func testUnconfiguredOrDisabledDoesNotInjectProxy() {
        let disabled: [String: Any] = ["HTTPEnable": 0, "HTTPProxy": "localhost", "HTTPPort": 32144]
        for settings in [[:], disabled, ["HTTPEnable": 1, "HTTPProxy": "localhost", "HTTPPort": 70000],
                            ["HTTPEnable": 1, "HTTPProxy": "alice@localhost", "HTTPPort": 3128]] {
            let route = LocalProxy.Route(settings)
            XCTAssertNil(route.endpoint)
            XCTAssertTrue(route.arguments.isEmpty)
            XCTAssertTrue(route.sessionDictionary.isEmpty)
            XCTAssertEqual(route.engineRequest(for: "https://example.org")["mode"] as? String, "none")
        }
    }

    func testConfiguredEndpointIsUsedOnlyWhereApplicable() async {
        let route = LocalProxy.Route(["HTTPEnable": 1, "HTTPProxy": "localhost", "HTTPPort": 32144,
                                      "HTTPSEnable": 1, "HTTPSProxy": "proxy.test", "HTTPSPort": 18080])
        let valid = await route.checked { $0.absoluteString == "http://proxy.test:18080" }
        XCTAssertEqual(valid.arguments(for: "https://example.org"), ["--proxy", "http://proxy.test:18080"])
        XCTAssertEqual(valid.sessionDictionary["HTTPSPort"] as? Int, 18080)
        XCTAssertEqual(valid.engineRequest(for: "https://example.org")["host"] as? String, "proxy.test:18080")
        for link in ["https://www.bilibili.com/video/1", "http://127.0.0.1:8080/subs", "magnet:?xt=abc"] {
            XCTAssertTrue(valid.arguments(for: link).isEmpty)
            XCTAssertEqual(valid.engineRequest(for: link)["mode"] as? String, "none")
        }
        let failed = await route.checked { _ in false }
        XCTAssertNil(failed.endpoint)
        XCTAssertTrue(failed.sessionDictionary.isEmpty)
        XCTAssertTrue(failed.arguments.isEmpty)
        XCTAssertEqual(route.arguments, ["--proxy", "http://proxy.test:18080"])
        let updated = LocalProxy.Route(["HTTPEnable": 1, "HTTPProxy": "localhost", "HTTPPort": 32144])
        XCTAssertEqual(updated.arguments, ["--proxy", "http://localhost:32144"])
    }
}
