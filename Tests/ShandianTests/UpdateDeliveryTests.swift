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

    @Test func verifySignedReleaseFixtureWhenProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["SHANDIAN_SIGNED_TEST_ZIP"],
              let hash = ProcessInfo.processInfo.environment["SHANDIAN_SIGNED_TEST_SHA256"] else { return }
        let zip = URL(fileURLWithPath: path)
        let app = try UpdateChecker.prepare(zip, release: release("sha256:" + hash))
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        #expect(Bundle(url: app)?.bundleIdentifier == "io.github.chenmozhe008.shandian")
    }
}
