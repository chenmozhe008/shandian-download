import Foundation
import Testing
@testable import Shandian

struct VerifiedFFmpegTests {
    @Test func respectsPairsAndDoesNotAcceptOldVersions() {
        for token in ["6.1.1", "9.0.9", "9.1junk", "git-2025", "9.1.1.1"] {
            #expect(VerifiedFFmpeg.versionLine("ffmpeg version \(token)", name: "ffmpeg") == nil)
        }
        #expect(VerifiedFFmpeg.versionLine("ffprobe version 9.1-x", name: "ffmpeg") == nil)
        #expect(VerifiedFFmpeg.versionLine("ffmpeg version 10.1-x", name: "ffmpeg") == "10.1")
    }

    @Test func corruptArchiveAndLegacyFolderAreNotAccepted() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("bad.zip")
        try Data("not an archive".utf8).write(to: fake)
        for asset in VerifiedFFmpeg.assets {
            #expect(!VerifiedFFmpeg.extract(fake, asset: asset, into: dir))
            let file = dir.appendingPathComponent(asset.name)
            try fm.createSymbolicLink(at: file, withDestinationURL: URL(fileURLWithPath: "/usr/bin/false"))
        }
        #expect(VerifiedFFmpeg.discover(in: dir, prefixes: []) == nil)
    }

    @Test func activationFailureRollsBackWholePair() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stage = dir.appendingPathComponent("stage", isDirectory: true)
        let old = dir.appendingPathComponent("current", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        for root in [stage, old] {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            for asset in VerifiedFFmpeg.assets {
                try Data(root.lastPathComponent.utf8).write(to: root.appendingPathComponent(asset.name))
            }
        }
        let result = MediaToolIntegrity.activate(stage, at: old) { $0 == stage }
        #expect(!result)
        for asset in VerifiedFFmpeg.assets {
            let bytes = try Data(contentsOf: old.appendingPathComponent(asset.name))
            #expect(bytes == Data("current".utf8))
        }
    }
}
