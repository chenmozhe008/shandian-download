import Foundation
import Testing
@testable import Shandian

struct VerifiedYtDlpTests {
    @Test func tagAndChecksumAreBoundToTheAsset() {
        let sha = String(repeating: "a", count: 64)
        let artifact = VerifiedYtDlp.Artifact(tag: "2026.12.12", sha: sha, size: 20)
        #expect(artifact.valid)
        for invalid in ["2026.00.99", "2026.02.29", "2026.12.01/..", "latest", "2026.12.12-rc1"] {
            #expect(!VerifiedYtDlp.validTag(invalid))
        }
        let line = Data("\(sha)  yt-dlp_macos.zip\n".utf8)
        #expect(artifact.matches(line))
        #expect(!artifact.matches(line + line))
        #expect(!artifact.matches(Data("\(sha)  yt-dlp.exe\n".utf8)))
        #expect(VerifiedYtDlp.parse(Data("<html>403</html>".utf8)) == nil)
    }

    @Test func failedActivationDoesNotChangeIndexOrOldDirectory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let current = root.appendingPathComponent("current.json")
        let old = root.appendingPathComponent("old")
        try Data("working".utf8).write(to: current)
        try Data("busy".utf8).write(to: old)
        let handle = try FileHandle(forReadingFrom: old)
        defer { try? handle.close() }
        let sha = String(repeating: "a", count: 64)
        let artifact = VerifiedYtDlp.Artifact(tag: "2026.12.12", sha: sha, size: 4)
        let result = VerifiedYtDlp.stage(artifact, sums: Data("\(sha)  yt-dlp_macos.zip\n".utf8),
                                         zip: old, in: root, minimum: "2026.12.11")
        #expect(result == nil)
        let before = try Data(contentsOf: current)
        #expect(before == Data("working".utf8))
        try VerifiedYtDlp.publish(Data("new".utf8), to: current)
        let after = try Data(contentsOf: current)
        let busy = try handle.readToEnd()
        #expect(after == Data("new".utf8))
        #expect(busy == Data("busy".utf8))
    }
}
