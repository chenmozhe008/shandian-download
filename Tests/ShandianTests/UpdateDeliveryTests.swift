import Foundation
import Testing
@testable import Shandian

struct UpdateDeliveryTests {
    private func release(_ digest: String?, asset: URL? = nil) -> UpdateChecker.Release {
        let page = URL(string: "https://github.com/chenmozhe008/shandian-download/releases/tag/v0.22.75")!
        return .init(version: "0.22.75", page: page, asset: asset ?? UpdateChecker.releaseFromPage(page)?.asset,
                     digest: digest, notes: [])
    }

    @Test func onlyVerifiedPublicAssetsUseMirrors() {
        let hash = "sha256:" + String(repeating: "a", count: 64)
        let item = release(hash)
        let urls = UpdateChecker.sources(for: item)
        #expect(urls.first == item.asset)
        #expect(urls.count == 3)
        #expect(urls.allSatisfy { $0.scheme == "https" })
        #expect(UpdateChecker.sources(for: release(nil)).count == 1)
        #expect(UpdateChecker.sources(for: release("sha256:bad")).count == 1)
        let other = URL(string: "https://example.org/file.zip?private=1")!
        #expect(UpdateChecker.sources(for: release(hash, asset: other)) == [other])
    }

    @MainActor @Test func cancelAllowsRetryWithoutDroppingOffer() async throws {
        let key = "UpdateDeliveryTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let item = release(nil)
        let checker = UpdateChecker(defaults: defaults, currentVersion: "0.22.74", mayCheckOnStartup: false,
                                    history: [], fetch: { item })
        _ = await checker.check()
        for _ in 0..<2 {
            checker.startUpdate(confirmedVersion: item.version)
            #expect(checker.phase == .downloading(0))
            checker.cancelDownload()
            await Task.yield()
            #expect(checker.phase == .idle)
            #expect(checker.available == item)
        }
    }

    @Test func copyPromptDoesNotIncludeUserPaths() {
        let text = UpdateChecker.assistantPrompt(current: "0.22.74", target: "0.22.75")
        #expect(text.contains("0.22.74") && text.contains("0.22.75"))
        #expect(text.contains("SHA-256") && text.contains("github.com/chenmozhe008/shandian-download/releases"))
        #expect(!text.contains("/Users/"))
    }

    @Test func rejectIncorrectDigestBeforeOpeningArchive() throws {
        let zip = URL(fileURLWithPath: #filePath)
        #expect(throws: UpdateChecker.UpdateError.self) {
            _ = try UpdateChecker.prepare(zip, release: release("sha256:" + String(repeating: "0", count: 64)))
        }
    }

    // 无真实归档时标为跳过；仅提供一个参数则判定测试配置有误，不得静默通过。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_SIGNED_TEST_ZIP"] != nil
                       || ProcessInfo.processInfo.environment["SHANDIAN_SIGNED_TEST_SHA256"] != nil))
    func verifySignedReleaseFixtureWhenProvided() throws {
        let path = try #require(ProcessInfo.processInfo.environment["SHANDIAN_SIGNED_TEST_ZIP"])
        let hash = try #require(ProcessInfo.processInfo.environment["SHANDIAN_SIGNED_TEST_SHA256"])
        let zip = URL(fileURLWithPath: path)
        let app = try UpdateChecker.prepare(zip, release: release("sha256:" + hash))
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        #expect(Bundle(url: app)?.bundleIdentifier == "io.github.chenmozhe008.shandian")
    }

    @Test func validFolderMustReachSignatureValidationEvenWithoutSignedFixture() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appending(path: "闪电验收 \(UUID().uuidString)", directoryHint: .isDirectory)
        let app = sandbox.appending(path: "Fixture.app", directoryHint: .isDirectory)
        let macOS = app.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        let zip = sandbox.appending(path: "fixture.zip")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }
        let info = ["CFBundleIdentifier": "io.github.chenmozhe008.shandian", "CFBundleExecutable": "Fixture",
                    "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "0.22.75"]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: app.appending(path: "Contents/Info.plist"))
        try Data("inert fixture".utf8).write(to: macOS.appending(path: "Fixture"))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", app.path, zip.path]
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        do {
            let unexpected = try UpdateChecker.prepare(zip, release: release(nil))
            defer { try? fm.removeItem(at: unexpected.deletingLastPathComponent()) }
            Issue.record("不应接受不可执行的模拟包")
        } catch let error as UpdateChecker.UpdateError {
            // 证明它通过了路径与版本检查，但仍被后续的架构/签名检查拒绝。
            #expect(error.errorDescription == L("新版本的签名校验未通过。"))
        }
    }
}
