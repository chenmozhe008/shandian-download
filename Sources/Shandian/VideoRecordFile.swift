import Foundation

/// 区分首次使用与既有记录不可读；后者只读保护，绝不拿空列表盖掉原件。
struct VideoRecordFile {
    let url: URL
    var iso8601 = false
    private(set) var snapshot: Data? = nil
    private(set) var canWrite = false

    mutating func load<Record: Decodable>(_ type: Record.Type) throws -> [Record] {
        canWrite = false
        snapshot = nil
        let bytes: Data
        do {
            bytes = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // 坏符号链接也是既有路径，不当成首次运行。
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else { throw error }
            canWrite = true
            return []
        }
        let decoder = JSONDecoder()
        if iso8601 { decoder.dateDecodingStrategy = .iso8601 }
        let records = try decoder.decode([Record].self, from: bytes)
        snapshot = bytes
        canWrite = true
        return records
    }

    @discardableResult
    mutating func save<Record: Encodable>(_ records: [Record]) throws -> Bool {
        guard canWrite else { return false }
        // Don't overwrite a newer writer, unreadable data, or a moved/deleted file.
        do {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else {
                canWrite = false
                return false
            }
            let current = try Data(contentsOf: url)
            guard snapshot == current else { canWrite = false; return false }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            guard snapshot == nil else { canWrite = false; return false }
        } catch { canWrite = false; throw error }
        let encoder = JSONEncoder()
        if iso8601 { encoder.dateEncodingStrategy = .iso8601 }
        let bytes = try encoder.encode(records)
        try PrivateFile.write(bytes, to: url)
        snapshot = bytes
        return true
    }
}
