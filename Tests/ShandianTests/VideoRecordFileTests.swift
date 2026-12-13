import Foundation
import Testing
@testable import Shandian

struct VideoRecordFileTests {
    private struct Fixture: Codable, Equatable {
        var id: Int
    }

    @Test func corruptExistingFileCannotBeOverwritten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("videos.json")
        let original = Data("[{\"id\":1}, broken]".utf8)
        try original.write(to: f)
        var storage = VideoRecordFile(url: f)
        #expect(throws: (any Error).self) { try storage.load(Fixture.self) }
        #expect(!storage.canWrite)
        #expect(try !storage.save([Fixture(id: 2)]))
        #expect(try Data(contentsOf: f) == original)
    }

    @Test func absentAndReadableFilesRetainWriteAccess() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("videos.json")
        var storage = VideoRecordFile(url: f)
        #expect(try storage.load(Fixture.self).isEmpty)
        #expect(storage.canWrite)
        #expect(try storage.save([Fixture(id: 1)]))
        #expect(try storage.load(Fixture.self) == [Fixture(id: 1)])
    }
}
