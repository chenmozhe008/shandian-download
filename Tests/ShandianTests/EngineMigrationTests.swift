import Foundation
import Testing
@testable import Shandian

/// 只用临时空目录和模拟记录；不读真实下载库，也不启动内核。
struct EngineMigrationTests {
    private func sandbox(_ test: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("旧位置/Applications/MacDownloader")
        let installed = root.appendingPathComponent("本机/engine")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("data"), withIntermediateDirectories: true)
        for name in ["gopeed", "data/gopeed.db", "data/server.json"] {
            try Data(("mock " + name).utf8).write(to: source.appendingPathComponent(name))
        }
        try test(source, installed)
    }

    @Test func freshInstallDoesNotSearchForLegacyDrives() throws {
        try sandbox { old, installed in
            EngineHost.migrateFromDisk(from: nil, into: installed)
            #expect(!FileManager.default.fileExists(atPath: installed.path))
            EngineHost.migrateFromDisk(from: old.appendingPathComponent("not-found"), into: installed)
            #expect(!FileManager.default.fileExists(atPath: installed.path))
        }
    }

    @Test func existingInstallWinsOverLegacyData() throws {
        try sandbox { old, installed in
            try FileManager.default.createDirectory(at: installed.appendingPathComponent("data"), withIntermediateDirectories: true)
            let files = ["gopeed", "data/gopeed.db", "data/server.json"]
            for name in files { try Data(name.utf8).write(to: installed.appendingPathComponent(name)) }
            EngineHost.migrateFromDisk(from: nil, into: installed)
            EngineHost.migrateFromDisk(from: old, into: installed)
            for name in files {
                let contents = try Data(contentsOf: installed.appendingPathComponent(name))
                #expect(contents == Data(name.utf8))
            }
        }
    }

    @Test func explicitLegacySourceOnlyCopiesMissingData() throws {
        try sandbox { old, installed in
            let oldDB = installed.appendingPathComponent("data/gopeed.db")
            try FileManager.default.createDirectory(at: oldDB.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("existing".utf8).write(to: oldDB)
            EngineHost.migrateFromDisk(from: old, into: installed)
            #expect(try Data(contentsOf: oldDB) == Data("existing".utf8))
            for name in ["gopeed", "data/server.json"] {
                let source = try Data(contentsOf: old.appendingPathComponent(name))
                let copy = try Data(contentsOf: installed.appendingPathComponent(name))
                #expect(copy == source && source == Data(("mock " + name).utf8))
            }
        }
    }
}
