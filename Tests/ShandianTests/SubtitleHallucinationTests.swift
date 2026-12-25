import Foundation
import Testing
@testable import Shandian

struct SubtitleHallucinationTests {
    @Test func fourWindowMusicHallucinationReturnsAllHallucinationsAndNoSpeech() throws {
        let json = Data("""
        {
          "result": { "language": "en" },
          "transcription": [
            {
              "offsets": { "from": 0, "to": 29980 },
              "text": " We'll be right back.",
              "tokens": [
                { "text": " We", "p": 0.0296, "t_dtw": 462 },
                { "text": "'ll", "p": 0.772, "t_dtw": 464 },
                { "text": " be", "p": 0.833, "t_dtw": 488 },
                { "text": " right", "p": 0.937, "t_dtw": 490 },
                { "text": " back", "p": 0.996, "t_dtw": 492 },
                { "text": ".", "p": 0.992, "t_dtw": 494 }
              ]
            },
            {
              "offsets": { "from": 30000, "to": 59980 },
              "text": " We'll be right back.",
              "tokens": [
                { "text": " We", "p": 0.0487, "t_dtw": 3720 },
                { "text": "'ll", "p": 0.726, "t_dtw": 3720 },
                { "text": " be", "p": 0.798, "t_dtw": 3750 },
                { "text": " right", "p": 0.880, "t_dtw": 3752 },
                { "text": " back", "p": 0.995, "t_dtw": 3754 },
                { "text": ".", "p": 0.988, "t_dtw": 3756 }
              ]
            },
            {
              "offsets": { "from": 60000, "to": 89980 },
              "text": " We'll be right back.",
              "tokens": [
                { "text": " We", "p": 0.0396, "t_dtw": 8984 },
                { "text": "'ll", "p": 0.610, "t_dtw": 8994 },
                { "text": " be", "p": 0.723, "t_dtw": 8996 },
                { "text": " right", "p": 0.848, "t_dtw": 8996 },
                { "text": " back", "p": 0.994, "t_dtw": 8996 },
                { "text": ".", "p": 0.980, "t_dtw": 8996 }
              ]
            },
            {
              "offsets": { "from": 90000, "to": 119980 },
              "text": " We'll be right back.",
              "tokens": [
                { "text": " We", "p": 0.0930, "t_dtw": 9956 },
                { "text": "'ll", "p": 0.922, "t_dtw": 11896 },
                { "text": " be", "p": 0.624, "t_dtw": 11916 },
                { "text": " right", "p": 0.907, "t_dtw": 11918 },
                { "text": " back", "p": 0.997, "t_dtw": 11920 },
                { "text": ".", "p": 0.992, "t_dtw": 11922 }
              ]
            }
          ]
        }
        """.utf8)
        #expect(SubtitleTranscriber.parseWhisperJSON(json) == .allHallucinations)

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let video = dir.appendingPathComponent("MusicDemo.mp4")
        try Data("video".utf8).write(to: video)
        let rawSRT = Data("""
        1
        00:00:00,000 --> 00:00:29,980
        We'll be right back.

        2
        00:00:30,000 --> 00:00:59,980
        We'll be right back.

        3
        00:01:00,000 --> 00:01:29,980
        We'll be right back.

        4
        00:01:30,000 --> 00:01:59,980
        We'll be right back.
        """.utf8)

        let outcome = try SubtitleTranscriber.transcribe(video, tools: .init(ffmpeg: "fixture", whisper: "whisper", model: "fixture")) { bin, args in
            if bin == "whisper", let name = args.last {
                try rawSRT.write(to: URL(fileURLWithPath: name + ".srt"))
                try json.write(to: URL(fileURLWithPath: name + ".json"))
            }
            return true
        }
        guard case .noSpeech = outcome else {
            Issue.record("Expected .noSpeech, got \(String(describing: outcome))")
            return
        }
    }

    @Test func mixedSpeechDropsRepeatedNonSpeechHallucinationsButPreservesRealDialogue() {
        let json = Data("""
        {
          "result": { "language": "en" },
          "transcription": [
            {
              "offsets": { "from": 1000, "to": 5200 },
              "text": " Welcome to our collaborative film demo today.",
              "tokens": [
                { "text": " Welcome", "p": 0.96, "t_dtw": 120 },
                { "text": " to", "p": 0.99, "t_dtw": 160 },
                { "text": " our", "p": 0.98, "t_dtw": 190 },
                { "text": " collaborative", "p": 0.95, "t_dtw": 250 },
                { "text": " film", "p": 0.99, "t_dtw": 310 },
                { "text": " demo", "p": 0.97, "t_dtw": 360 },
                { "text": " today", "p": 0.98, "t_dtw": 410 },
                { "text": ".", "p": 0.99, "t_dtw": 440 }
              ]
            },
            {
              "offsets": { "from": 10000, "to": 28000 },
              "text": " Keep watching this channel.",
              "tokens": [
                { "text": " Keep", "p": 0.14, "t_dtw": 1520 },
                { "text": " watching", "p": 0.72, "t_dtw": 1550 },
                { "text": " this", "p": 0.80, "t_dtw": 1580 },
                { "text": " channel", "p": 0.85, "t_dtw": 1610 },
                { "text": ".", "p": 0.91, "t_dtw": 1630 }
              ]
            },
            {
              "offsets": { "from": 31000, "to": 32400 },
              "text": " Thank you.",
              "tokens": [
                { "text": " Thank", "p": 0.97, "t_dtw": 3120 },
                { "text": " you", "p": 0.99, "t_dtw": 3160 },
                { "text": ".", "p": 0.99, "t_dtw": 3190 }
              ]
            },
            {
              "offsets": { "from": 32800, "to": 36500 },
              "text": " Now let's look at the second scene.",
              "tokens": [
                { "text": " Now", "p": 0.95, "t_dtw": 3300 },
                { "text": " let's", "p": 0.98, "t_dtw": 3340 },
                { "text": " look", "p": 0.99, "t_dtw": 3390 },
                { "text": " at", "p": 0.99, "t_dtw": 3430 },
                { "text": " the", "p": 0.99, "t_dtw": 3470 },
                { "text": " second", "p": 0.98, "t_dtw": 3520 },
                { "text": " scene", "p": 0.99, "t_dtw": 3590 },
                { "text": ".", "p": 0.99, "t_dtw": 3620 }
              ]
            },
            {
              "offsets": { "from": 42000, "to": 61000 },
              "text": " Keep watching this channel.",
              "tokens": [
                { "text": " Keep", "p": 0.11, "t_dtw": 5120 },
                { "text": " watching", "p": 0.70, "t_dtw": 5150 },
                { "text": " this", "p": 0.78, "t_dtw": 5180 },
                { "text": " channel", "p": 0.84, "t_dtw": 5210 },
                { "text": ".", "p": 0.90, "t_dtw": 5230 }
              ]
            }
          ]
        }
        """.utf8)
        let cues = SubtitleTranscriber.cuesFromWhisperJSON(json) ?? []
        #expect(cues.map(\.text) == [
            "Welcome to our collaborative film demo today.",
            "Thank you.",
            "Now let's look at the second scene."
        ])
    }

    @Test func hallucinationOnlyHandlesMoreThanThreeCuesAndRepeatingNonBlacklistPhrase() {
        let makeCue: (Int, Int, String) -> SubtitlePolisher.Cue = {
            SubtitlePolisher.Cue(startMs: $0, endMs: $1, text: $2)
        }
        let fourKnown = [
            makeCue(4420, 5270, "We'll be right back."),
            makeCue(37000, 37860, "We'll be right back."),
            makeCue(89640, 90490, "We'll be right back."),
            makeCue(99360, 119520, "We'll be right back."),
        ]
        #expect(SubtitleTranscriber.isHallucinationOnly(fourKnown))

        let fourUnknownLoop = [
            makeCue(2000, 3000, "Stay with us after this break."),
            makeCue(32000, 33000, "Stay with us after this break."),
            makeCue(62000, 63000, "Stay with us after this break."),
            makeCue(92000, 93000, "Stay with us after this break."),
        ]
        #expect(SubtitleTranscriber.isHallucinationOnly(fourUnknownLoop))

        let realDialogue = [
            makeCue(0, 2500, "Oggi è la vigilia di Natale,"),
            makeCue(2600, 5200, "tra poche ore celebreremo uno dei momenti più importanti"),
            makeCue(5300, 8100, "della nostra fede, della nostra tradizione."),
            makeCue(8200, 9600, "Sono ore di attesa."),
        ]
        #expect(!SubtitleTranscriber.isHallucinationOnly(realDialogue))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_REAL_HARNESS"] == "1"))
    func realWhisperHarnessBlocksOpenAIMusicHallucinationAndArchivesMeloniItalian() async throws {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        let ffmpeg = try #require(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: fm.isExecutableFile(atPath:)))
        let whisper = try #require(SubtitleTranscriber.whisperPath)
        let model = try #require(env["SHANDIAN_HARNESS_MODEL"] ?? SubtitleTranscriber.PresetModel.presets.last.flatMap(SubtitleTranscriber.localURL)?.path)
        let tools = SubtitleTranscriber.Tools(ffmpeg: ffmpeg, whisper: whisper, model: model)

        func runTool(_ executable: String, _ args: [String]) throws -> Bool {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        }

        if let openAIPath = env["SHANDIAN_HARNESS_OPENAI_VIDEO"] {
            let dir = fm.temporaryDirectory.appendingPathComponent("harness-openai-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let video = dir.appendingPathComponent("OpenAI-Harness.mp4")
            try fm.createSymbolicLink(at: video, withDestinationURL: URL(fileURLWithPath: openAIPath))
            let outcome = try SubtitleTranscriber.transcribe(video, tools: tools, allowChinese: false, run: runTool)
            guard case .noSpeech = outcome else {
                Issue.record("Expected OpenAI pure-music video to return .noSpeech, got \(String(describing: outcome))")
                return
            }
            let visible = try fm.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }
            #expect(visible == [video.lastPathComponent])
        }

        if let meloniPath = env["SHANDIAN_HARNESS_MELONI_VIDEO"] {
            let dir = fm.temporaryDirectory.appendingPathComponent("harness-meloni-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let video = dir.appendingPathComponent("Meloni-Harness.mp4")
            try fm.createSymbolicLink(at: video, withDestinationURL: URL(fileURLWithPath: meloniPath))
            let outcome = try SubtitleTranscriber.transcribe(video, tools: tools, allowChinese: false, run: runTool)
            guard case .generated(let srt) = outcome else {
                Issue.record("Expected Meloni Italian speech to transcribe, got \(String(describing: outcome))")
                return
            }
            #expect(srt.lastPathComponent == "Meloni-Harness.it.srt")
            let cues = SubtitlePolisher.parse(try String(contentsOf: srt, encoding: .utf8))
            #expect(cues.count >= 15)

            let receipt = try #require(SubtitlePolisher.GeneratedEnglish(video: video, created: srt))
            var config = SubtitlePolishConfig()
            config.aiEnabled = true
            config.bilingual = true
            let result = await SubtitlePolisher.process(
                videoURL: video,
                config: config,
                mode: .translate,
                generatedEnglish: receipt,
                movieSubtitleLookup: MovieSubtitleLookup(fetch: { _, _ in nil }),
                aiTranslator: { batch, _, _ in (batch.map { "圣诞祝福译文\n" + $0 }, true) }
            )
            let output = try #require(result?.outputURL)
            #expect(output.lastPathComponent == "Meloni-Harness.zh-it.ass")
            let visible = try Set(fm.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") })
            #expect(visible == [video.lastPathComponent, "Meloni-Harness.zh-it.ass"])
            #expect(SubtitlePolisher.originalSourceName(for: video) == "Meloni-Harness.it.srt")
        }
    }
}
