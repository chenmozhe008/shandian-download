import Foundation
import Network
import XCTest
@testable import Shandian

// Test-only port and credential bridge. Subtitle dispatch, job state, eligibility,
// and the real translation implementation remain in the production Gateway/store.
private final class BlindLoopback: @unchecked Sendable {
    let gateway: Gateway
    let listener: NWListener
    let port: UInt16
    @MainActor init(gateway: Gateway, port: UInt16) throws {
        self.gateway = gateway
        self.port = port
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        self.listener = try NWListener(using: params)
        self.listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .global())
            self?.receive(c, bytes: Data())
        }
        self.listener.start(queue: .global())
    }

    private func receive(_ c: NWConnection, bytes: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self else { c.cancel(); return }
            var all = bytes
            if let data { all.append(data) }
            guard var req = Gateway.Request(all) else {
                if !complete && error == nil && all.count < 32768 { receive(c, bytes: all) } else { c.cancel() }
                return
            }
            guard req.headers["host"] == "127.0.0.1:\(port)", req.path == "/mcp/subtitles" else {
                c.cancel(); return
            }
            req.headers["host"] = "127.0.0.1:\(Gateway.port)"
            Task {
                let (code, body) = await self.gateway.handle(req)
                let result = Data("HTTP/1.1 \(code) Result\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
                c.send(content: result, completion: .contentProcessed { _ in c.cancel() })
            }
        }
    }
}

final class MCPBlindHoldoutQA: XCTestCase {
    @MainActor func testBlindLocalThroughStdioAndProductionGateway() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["SHANDIAN_BLIND_ROOT"], let binary = env["SHANDIAN_BLIND_STDIO"], let token = env["SHANDIAN_BLIND_TOKEN"],
              let model = env["SHANDIAN_BLIND_MODEL"], let portText = env["SHANDIAN_BLIND_PORT"], let port = UInt16(portText),
              let sampleSelection = env["SHANDIAN_BLIND_SAMPLE"], ["all", "X01", "X02", "X03", "X04"].contains(sampleSelection) else {
            throw XCTSkip("Run local opt-in blind QA only.")
        }
        let qaRoot = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath()
        let supportDir = EngineConfig.supportDir.resolvingSymlinksInPath().path
        guard supportDir.hasPrefix(qaRoot.path + "/isolated-home/") else {
            XCTFail("QA home isolation failed; refused before constructing store."); return
        }
        let oldArgs = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        var volatile = oldArgs
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.provider = .ollama
        config.model = model
        config.bilingual = false
        config.allowsDeepSeekSubtitleReview = false
        config.verifiesPublicSubtitleTerms = false
        volatile["subtitlePolishConfig"] = try JSONEncoder().encode(config)
        if let timingModel = env["SHANDIAN_BLIND_WHISPER"] { volatile[SubtitleTranscriber.modelPathKey] = timingModel }
        UserDefaults.standard.setVolatileDomain(volatile, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(oldArgs, forName: UserDefaults.argumentDomain) }
        guard config == SubtitlePolishConfig.current, config.usesLocalEndpoint,
              config.effectiveBaseURL == "http://127.0.0.1:11434/v1",
              config.effectiveAPIKey.isEmpty else { XCTFail("Local-only isolated model config failed."); return }
        let store = DownloadStore(startServices: false)
        let gateway = Gateway(store: store, token: token, handoffReady: { true }) { _,_,_,_,_ in }
        let bridge = try BlindLoopback(gateway: gateway, port: port)
        defer { bridge.listener.cancel() }
        try await Task.sleep(for: .seconds(1))
        let setup = try await Self.call(binary: binary, tool: "subtitle_setup", args: [:])
        XCTAssertEqual(setup.status, "configured", setup.message ?? "")
        guard setup.status == "configured" else { return }

        let tags = ["X01", "X02", "X03", "X04"].filter {
            (sampleSelection == "all" || sampleSelection == $0)
                && FileManager.default.isReadableFile(atPath: qaRoot.appendingPathComponent("candidate/\($0)/\($0).mp4").path)
        }
        XCTAssertFalse(tags.isEmpty)
        for tag in tags {
            let media = qaRoot.appendingPathComponent("candidate/\(tag)/\(tag).mp4")
            let suffix = tag == "X02" ? "en-orig.srt" : "en.srt"
            let reference = qaRoot.appendingPathComponent("candidate/\(tag)/\(tag).\(suffix)")
            let before = try Data(contentsOf: reference)
            let start = ContinuousClock.now
            let id = UUID().uuidString
            let receipt = try await Self.call(binary: binary, tool: "translate_video", args: ["file": media.path, "id": id])
            XCTAssertEqual(receipt.status, "running", receipt.message ?? "")
            guard receipt.status == "running" else { continue }
            XCTAssertEqual(receipt.id?.uuidString, id)
            let duplicate = try await Self.call(binary: binary, tool: "translate_video", args: ["file": media.path, "id": id])
            XCTAssertEqual(duplicate.id?.uuidString, id)
            var last: String? = nil
            for i in 0..<(tag == "X04" ? 420 : 180) {
                try await Task.sleep(for: .seconds(2))
                let state = try await Self.call(binary: binary, tool: "subtitle_task_status", args: ["id": id])
                if i % 6 == 0 || state.status != "running" {
                    print("BLIND_MCP_STATUS \(tag) \(state.status) \(state.subtitleStatus ?? "-") \(state.progress ?? -1)")
                }
                last = state.status
                try JSONEncoder().encode(state).write(to: qaRoot.appendingPathComponent("status-\(tag).json"), options: .atomic)
                let sample = ["elapsed": String(describing: start.duration(to: .now)), "status": state.status,
                              "stage": state.stage ?? "", "progress": state.progress.map { String($0) } ?? ""]
                let progressLog = qaRoot.appendingPathComponent("progress-\(tag).jsonl")
                if !FileManager.default.fileExists(atPath: progressLog.path) {
                    _ = FileManager.default.createFile(atPath: progressLog.path, contents: nil)
                }
                let trace = try FileHandle(forWritingTo: progressLog)
                try trace.seekToEnd()
                try trace.write(contentsOf: JSONEncoder().encode(sample) + Data([10]))
                try trace.close()
                guard state.status == "finished" else { continue }
                let output = try XCTUnwrap(state.subtitlePath)
                XCTAssertTrue(output.hasPrefix(qaRoot.appendingPathComponent("candidate/\(tag)/").path))
                XCTAssertEqual(try Data(contentsOf: reference), before)
                print("BLIND_MCP_ARTIFACT \(tag) \(state.subtitleStatus ?? "-") \(start.duration(to: .now)) \(output)")
                // Preserve partial files for the independent reviewer, but do not
                // count any partial run as a translation pass.
                XCTAssertEqual(state.subtitleStatus, "done", state.message ?? "")
                break
            }
            XCTAssertEqual(last, "finished", "No terminal MCP status for \(tag).")
        }
    }

    private static func call(binary: String, tool: String, args: [String:String]) async throws -> MCPSubtitleReply {
        try await Task.detached {
            let cli = Process()
            cli.executableURL = URL(fileURLWithPath: binary)
            let input = Pipe(), output = Pipe()
            cli.standardInput = input
            cli.standardOutput = output
            cli.standardError = FileHandle.standardError
            try cli.run()
            let messages: [[String:Any]] = [
                ["jsonrpc":"2.0","id":1,"method":"initialize","params":["protocolVersion":"2024-11-05","capabilities":[:],"clientInfo":["name":"blind-qa","version":"1"]]],
                ["jsonrpc":"2.0","method":"notifications/initialized"],
                ["jsonrpc":"2.0","id":2,"method":"tools/call","params":["name":tool,"arguments":args]]
            ]
            for m in messages {
                input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: m))
                input.fileHandleForWriting.write(Data([10]))
            }
            try input.fileHandleForWriting.close()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            cli.waitUntilExit()
            guard cli.terminationStatus == 0 else { throw NSError(domain: "blind-cli-exit", code: Int(cli.terminationStatus)) }
            for line in stdout.split(separator: 10) {
                guard let data = try JSONSerialization.jsonObject(with: Data(line)) as? [String:Any], data["id"] as? Int == 2,
                      let envelope = data["result"] as? [String:Any], let content = envelope["content"] as? [[String:Any]],
                      let body = content.first?["text"] as? String else { continue }
                if (envelope["isError"] as? Bool) == true { throw NSError(domain: "blind-cli", code: 1, userInfo: [NSLocalizedDescriptionKey:body]) }
                return try JSONDecoder().decode(MCPSubtitleReply.self, from: Data(body.utf8))
            }
            throw NSError(domain: "blind-cli-empty", code: 1)
        }.value
    }
}
