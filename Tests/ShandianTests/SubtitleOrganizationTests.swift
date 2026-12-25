import Foundation
import Testing
@testable import Shandian

struct SubtitleOrganizationTests {
    typealias Engine = SubtitlePolisher
    private let original = Data("1\n00:00:00,100 --> 00:00:01,800\nWhere are you?\n".utf8)
    private let fm = FileManager.default

    private func fixture(_ body: (URL, URL, URL) async throws -> Void) async throws {
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let video = dir.appendingPathComponent("片名 A.01.mp4")
        try Data("video".utf8).write(to: video)
        try await body(dir, video, video.deletingPathExtension().appendingPathExtension("en.srt"))
    }

    private func translate(_ video: URL, _ created: Engine.GeneratedEnglish? = nil,
                           retranslate: Bool = false, fail: Bool = false) async -> Engine.ProcessingResult? {
        var config = SubtitlePolishConfig()
        config.bilingual = true
        return await Engine.process(videoURL: video, config: config, mode: .translate,
            preservePreviousTranslation: retranslate, generatedEnglish: created, aiTranslator: { batch, _, _ in
                (batch.map { (retranslate ? "你在哪里？" : "你在哪？") + "\n" + $0 }, !fail)
            })
    }

    @Test func generatedSpeechLeavesOneTrackAndSupportsExportRetranslateAndRestore() async throws {
        try await fixture { dir, video, source in
            let outcome = try SubtitleTranscriber.transcribe(video, tools: .init(ffmpeg: "fixture", whisper: "whisper", model: "fixture")) { bin, args in
                if bin == "whisper", let name = args.last {
                    try original.write(to: URL(fileURLWithPath: name + ".srt"))
                    try Data(#"{"result":{"language":"en"}}"#.utf8).write(to: URL(fileURLWithPath: name + ".json"))
                }
                return true
            }
            guard case .generated(let recognized) = outcome else { Issue.record("No transcription"); return }
            #expect(recognized == source)
            let created = try #require(Engine.GeneratedEnglish(video: video, created: recognized))
            let first = await translate(video, created)
            let output = try #require(first?.outputURL)
            #expect(first?.status == .success)
            #expect(try Set(fm.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }) ==
                    [video.lastPathComponent, "片名 A.01.zh-en.ass"])
            #expect(Engine.findSubtitle(for: video)?.lastPathComponent == output.lastPathComponent)
            #expect(Engine.preferredBurnSubtitle(for: video)?.lastPathComponent == output.lastPathComponent)
            #expect(Engine.editingSRTSource(for: video)?.lastPathComponent == output.lastPathComponent)
            #expect(Engine.originalEnglishName(for: video) == source.lastPathComponent)
            let copy = dir.appendingPathComponent("另存一份.srt")
            let before = try Data(contentsOf: output)
            try Engine.exportEnglishOriginal(for: video, to: copy)
            #expect(try Data(contentsOf: copy) == original)
            #expect(try Data(contentsOf: output) == before)
            try Data("external".utf8).write(to: copy)
            #expect(throws: (any Error).self) { try Engine.exportEnglishOriginal(for: video, to: copy) }
            #expect(try Data(contentsOf: copy) == Data("external".utf8))
            let next = await translate(video, retranslate: true)
            #expect(next?.status == .success)
            #expect(next?.outputURL == output)
            #expect(try String(contentsOf: output, encoding: .utf8).contains("Where are you?"))
            #expect(try String(contentsOf: output, encoding: .utf8).contains("你在哪里？"))
            #expect(!fm.fileExists(atPath: source.path))
            #expect(Engine.restoreOriginal(for: video))
            #expect(try Data(contentsOf: source) == original)
            #expect(!fm.fileExists(atPath: output.path))
        }
    }

    @Test func matchingVideoStemsNeverShareOriginalsOrOutput() async throws {
        try await fixture { dir, video, source in
            let other = video.deletingPathExtension().appendingPathExtension("mkv")
            try Data("different video".utf8).write(to: other)
            try original.write(to: source)
            let result = await translate(video)
            #expect(result?.status == .warning)
            #expect(Engine.findSubtitle(for: video) == nil)
            #expect(Engine.preferredBurnSubtitle(for: other) == nil)
            #expect(try fm.contentsOfDirectory(atPath: dir.path).count == 3)
            #expect(try Data(contentsOf: source) == original)
        }
    }

    @Test func existingOrChangedSourceAndLegacyArchiveStayUntouched() async throws {
        try await fixture { dir, video, source in
            let legacy = dir.appendingPathComponent("原文字幕", isDirectory: true)
            try fm.createDirectory(at: legacy, withIntermediateDirectories: false)
            let retained = legacy.appendingPathComponent(source.lastPathComponent)
            try Data("keep".utf8).write(to: retained)
            try original.write(to: source)
            let result = await translate(video)
            #expect(result?.status == .success)
            #expect(try Data(contentsOf: source) == original)
            let edited = Data("my edits".utf8)
            try edited.write(to: source)
            #expect(!Engine.restoreOriginal(for: video))
            #expect(try Data(contentsOf: source) == edited)
            #expect(try Data(contentsOf: retained) == Data("keep".utf8))
            #expect(Engine.hasBackup(for: video))
        }
    }

    @Test func archiveDoesNotFollowLinksOrTouchOtherVideos() async throws {
        try await fixture { dir, video, source in
            let other = dir.appendingPathComponent("其他", isDirectory: true)
            try fm.createDirectory(at: other, withIntermediateDirectories: false)
            try fm.createSymbolicLink(at: dir.appendingPathComponent("原文字幕"), withDestinationURL: other)
            let similar = dir.appendingPathComponent("片名 A.01.extra.en.srt")
            try original.write(to: similar)
            try original.write(to: Engine.backupURL(for: similar))
            #expect(!Engine.hasBackup(for: video))
            #expect(Engine.findSubtitle(for: video) == nil)
            try fm.createSymbolicLink(at: source, withDestinationURL: similar)
            #expect(Engine.GeneratedEnglish(video: video, created: source) == nil)
            try fm.removeItem(at: source)
            try original.write(to: source)
            let receipt = try #require(Engine.GeneratedEnglish(video: video, created: source))
            let result = await translate(video, receipt)
            #expect(result?.status == .success)
            #expect(!fm.fileExists(atPath: source.path))
            #expect(try fm.contentsOfDirectory(atPath: other.path).isEmpty)
            #expect(try Data(contentsOf: similar) == original)
            #expect(try Data(contentsOf: Engine.backupURL(for: similar)) == original)
        }
    }

    @Test func failedTranslationAndIdenticalReplacementDoNotArchive() async throws {
        for fail in [true, false] {
            try await fixture { _, video, source in
                try original.write(to: source)
                let receipt = try #require(Engine.GeneratedEnglish(video: video, created: source))
                if !fail { try original.write(to: source, options: .atomic) }
                let result = await translate(video, receipt, fail: fail)
                #expect(result?.status == (fail ? .warning : .success))
                #expect(try Data(contentsOf: source) == original)
            }
        }
    }

    @Test func partialWithOutputKeepsSource() async throws {
        try await fixture { _, video, source in
            let data = Data(Engine.renderSRT((0..<19).map { i in
                Engine.Cue(startMs: i * 4500, endMs: i * 4500 + 2800, text: "This is a test line number \(i + 1).")
            }).utf8)
            try data.write(to: source)
            let receipt = try #require(Engine.GeneratedEnglish(video: video, created: source))
            var config = SubtitlePolishConfig()
            config.bilingual = true
            let result = await Engine.process(videoURL: video, config: config, mode: .translate,
                generatedEnglish: receipt, aiTranslator: { batch, _, _ in
                    (batch.map { "这一句要译。\n" + $0 }, !batch.contains { $0.contains("number 19.") })
                })
            #expect(result?.outputURL != nil)
            #expect(try Data(contentsOf: source) == data)
        }
    }

    @Test func existingTranslationIsNotReplacedAndPlaybackPrefersOwnedCopy() async throws {
        try await fixture { dir, video, source in
            let existing = dir.appendingPathComponent("片名 A.01.zh-en.ass")
            try Data("user track".utf8).write(to: existing)
            try original.write(to: source)
            let receipt = try #require(Engine.GeneratedEnglish(video: video, created: source))
            let result = await translate(video, receipt)
            let active = try #require(result?.outputURL)
            #expect(active.lastPathComponent == "片名 A.01.zh-en.processed.ass")
            #expect(try Data(contentsOf: existing) == Data("user track".utf8))
            #expect(try Data(contentsOf: source) == original)
            #expect(Engine.preferredBurnSubtitle(for: video)?.lastPathComponent == active.lastPathComponent)
            #expect(Engine.editingSRTSource(for: video)?.lastPathComponent == active.lastPathComponent)
        }
    }

    @Test func downloadMustHaveRequestedTrackAndFreshDedicatedFolder() async throws {
        try await fixture { root, _, _ in
            let args = ["--sub-langs", "en-orig"]
            let fresh = try #require(VideoSiteRunner.SubtitleDownloadScope(root: root, arguments: args))
            let mismatch = try #require(VideoSiteRunner.SubtitleDownloadScope(root: root, arguments: ["--sub-langs", "fr"]))
            let dir = root.appendingPathComponent("新片", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let video = dir.appendingPathComponent("新片.mp4")
            try Data("new".utf8).write(to: video)
            let source = dir.appendingPathComponent("新片.en-orig.srt")
            try original.write(to: source)
            let old = try #require(VideoSiteRunner.SubtitleDownloadScope(root: root, arguments: args))
            #expect(old.original(video: video, subtitle: source) == nil)
            #expect(mismatch.original(video: video, subtitle: source) == nil)
            let receipt = try #require(fresh.original(video: video, subtitle: source))
            let result = await translate(video, receipt)
            #expect(result?.status == .success)
            #expect(try Set(fm.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }) == ["新片.mp4", "新片.zh-en.ass"])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_REAL_SUBTITLE_EXPORT_QA"] == "1"))
    func realBurnUsesArchivedSourceTranslationAndDecodes() async throws {
        try await fixture { _, video, source in
            let pair = await Task.detached { VerifiedFFmpeg.cache.current(in: MediaRuntime.binDir, refresh: true) }.value
            let ffmpeg = try #require(pair?.ffmpeg)
            func run(_ args: [String]) throws -> Data {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ffmpeg)
                p.arguments = ["-hide_banner", "-loglevel", "error"] + args
                let out = Pipe()
                p.standardOutput = out
                try p.run()
                let bytes = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                try #require(p.terminationStatus == 0)
                return bytes
            }
            let input = video.deletingLastPathComponent().appendingPathComponent("fixture.srt")
            try original.write(to: input)
            _ = try run(["-y", "-f", "lavfi", "-i", "color=c=black:s=640x360:d=2:r=24",
                         "-i", input.path, "-c:s", "mov_text", "-metadata:s:s:0", "language=eng",
                         "-c:v", "libx264", "-pix_fmt", "yuv420p", video.path])
            let bytes = try Data(contentsOf: video)
            let extracted = try #require(Engine.extractEmbeddedSubtitle(for: video, preferForeign: true, requireNewFile: true))
            #expect(Engine.extractEmbeddedSubtitle(for: video, preferForeign: true, requireNewFile: true) == nil)
            let raw = try Data(contentsOf: extracted)
            let receipt = try #require(Engine.GeneratedEnglish(video: video, created: extracted))
            let result = await translate(video, receipt)
            let active = try #require(result?.outputURL)
            #expect(!fm.fileExists(atPath: source.path))
            #expect(Engine.preferredBurnSubtitle(for: video)?.lastPathComponent == active.lastPathComponent)
            let rendered = try #require(Engine.burnHardSubtitles(videoURL: video))
            _ = try run(["-xerror", "-i", rendered.path, "-f", "null", "-"])
            let pixels = try run(["-ss", "0.8", "-i", rendered.path, "-frames:v", "1", "-pix_fmt", "gray", "-f", "rawvideo", "-"])
            #expect(pixels.count == 640 * 360)
            #expect(pixels.contains { $0 > 100 })
            #expect(try Data(contentsOf: video) == bytes)
            #expect(!fm.fileExists(atPath: extracted.path))
            #expect(try Data(contentsOf: Engine.backupURL(for: extracted)) == raw)
        }
    }

    @Test func editedWhileTranslatingNeverMovesOrOverwritesUserText() async throws {
        try await fixture { _, video, source in
            try original.write(to: source)
            let receipt = try #require(Engine.GeneratedEnglish(video: video, created: source))
            let edited = Data("My revision made during translation.".utf8)
            var config = SubtitlePolishConfig()
            config.bilingual = true
            let result = await Engine.process(videoURL: video, config: config, mode: .translate,
                generatedEnglish: receipt, aiTranslator: { batch, _, _ in
                    do { try edited.write(to: source) } catch { Issue.record("Could not edit the fixture") }
                    return (batch.map { "你在哪？\n" + $0 }, true)
                })
            #expect(result?.status == .success)
            #expect(try Data(contentsOf: source) == edited)
            #expect(!Engine.restoreOriginal(for: video))
            #expect(try Data(contentsOf: source) == edited)
            #expect(try Data(contentsOf: Engine.backupURL(for: source)) == original)
        }
    }

    @Test func webVTTExportPreservesLanguageExtensionAndBytes() async throws {
        try await fixture { dir, video, _ in
            let source = video.deletingPathExtension().appendingPathExtension("en-US.vtt")
            let vtt = Data("WEBVTT\n\n00:00:00.100 --> 00:00:01.800\nWhere are you?\n".utf8)
            try vtt.write(to: source)
            let receipt = try #require(Engine.GeneratedEnglish(video: video, created: source))
            let result = await translate(video, receipt)
            #expect(result?.status == .success)
            #expect(!fm.fileExists(atPath: source.path))
            #expect(Engine.originalEnglishName(for: video) == source.lastPathComponent)
            let export = dir.appendingPathComponent("英文.vtt")
            try Engine.exportEnglishOriginal(for: video, to: export)
            #expect(try Data(contentsOf: export) == vtt)
            #expect(throws: (any Error).self) { try Engine.exportEnglishOriginal(for: video, to: dir.appendingPathComponent("英文.srt")) }
        }
    }

    @Test func smartRenameDoesNotMoveUnrelatedDocumentsOrOtherEpisodeTracks() async throws {
        try await fixture { dir, video, source in
            try original.write(to: source)
            let other = dir.appendingPathComponent("片名 A.01.extra.en.srt")
            let text = dir.appendingPathComponent("片名 A.01.notes.txt")
            try original.write(to: other)
            try Data("notes".utf8).write(to: text)
            let renamed = VideoSmartNamer.renameIfNeeded(video: video, newStem: "新片名", rootDir: dir)
            #expect(renamed.lastPathComponent == "新片名.mp4")
            #expect(try Data(contentsOf: dir.appendingPathComponent("新片名.en.srt")) == original)
            #expect(try Data(contentsOf: other) == original)
            #expect(try Data(contentsOf: text) == Data("notes".utf8))
        }
    }

    @Test func nonEnglishGeneratedSpeechArchivesSourceAndSupportsExportAndRestore() async throws {
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let video = dir.appendingPathComponent("Auguri - Giorgia Meloni.mp4")
        try Data("video".utf8).write(to: video)
        let italian = Data("1\n00:00:00,280 --> 00:00:01,620\nOggi è la vigilia di Natale,\n".utf8)
        let outcome = try SubtitleTranscriber.transcribe(video, tools: .init(ffmpeg: "fixture", whisper: "whisper", model: "fixture")) { bin, args in
            if bin == "whisper", let name = args.last {
                try italian.write(to: URL(fileURLWithPath: name + ".srt"))
                try Data(#"{"result":{"language":"it"}}"#.utf8).write(to: URL(fileURLWithPath: name + ".json"))
            }
            return true
        }
        guard case .generated(let recognized) = outcome else { Issue.record("No transcription"); return }
        #expect(recognized.lastPathComponent == "Auguri - Giorgia Meloni.it.srt")
        let created = try #require(Engine.GeneratedEnglish(video: video, created: recognized))
        var config = SubtitlePolishConfig()
        config.bilingual = true
        let result = await Engine.process(videoURL: video, config: config, mode: .translate, generatedEnglish: created,
            aiTranslator: { batch, _, _ in (batch.map { "今天是圣诞节前夜\n" + $0 }, true) })
        let output = try #require(result?.outputURL)
        #expect(output.lastPathComponent == "Auguri - Giorgia Meloni.zh-it.ass")
        #expect(try Set(fm.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }) ==
                [video.lastPathComponent, "Auguri - Giorgia Meloni.zh-it.ass"])
        #expect(Engine.preferredPlaybackSubtitle(for: video) == nil)
        #expect(Engine.originalSourceName(for: video) == recognized.lastPathComponent)
        let exported = dir.appendingPathComponent("原文.srt")
        try Engine.exportOriginalSource(for: video, to: exported)
        #expect(try Data(contentsOf: exported) == italian)
        #expect(Engine.restoreOriginal(for: video))
        #expect(try Data(contentsOf: recognized) == italian)
        #expect(!fm.fileExists(atPath: output.path))
    }

    @Test func restoreThenRetranslateArchivesUneditedOriginalAgainButKeepsEditedOriginal() async throws {
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let video = dir.appendingPathComponent("Auguri - Giorgia Meloni.mp4")
        let source = dir.appendingPathComponent("Auguri - Giorgia Meloni.it.srt")
        let italian = Data("1\n00:00:00,280 --> 00:00:01,620\nOggi è la vigilia di Natale,\n".utf8)
        try Data("video".utf8).write(to: video)
        try italian.write(to: source)

        var config = SubtitlePolishConfig()
        config.bilingual = true
        let initialReceipt = try #require(Engine.GeneratedEnglish(video: video, created: source))
        _ = await Engine.process(videoURL: video, config: config, mode: .translate, generatedEnglish: initialReceipt,
            aiTranslator: { batch, _, _ in (batch.map { "今天是圣诞节前夜\n" + $0 }, true) })
        #expect(!fm.fileExists(atPath: source.path))

        // 1. 恢复原字幕后再翻译且未修改原轨：重新自动收起 `.it.srt`
        let restored = Engine.restoreOriginalWithReceipt(for: video)
        #expect(restored.restored)
        let restoredReceipt = try #require(restored.receipt)
        #expect(try Data(contentsOf: source) == italian)
        let second = await Engine.process(videoURL: video, config: config, mode: .translate, generatedEnglish: restoredReceipt,
            aiTranslator: { batch, _, _ in (batch.map { "今天是圣诞节前夕\n" + $0 }, true) })
        #expect(second?.outputURL?.lastPathComponent == "Auguri - Giorgia Meloni.zh-it.ass")
        #expect(try Set(fm.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }) ==
                [video.lastPathComponent, "Auguri - Giorgia Meloni.zh-it.ass"])

        // 2. 恢复原字幕后如果用户手工修改了 `.it.srt`，再次翻译绝不误删用户修改
        let restored2 = Engine.restoreOriginalWithReceipt(for: video)
        #expect(restored2.restored)
        let editedReceipt = try #require(restored2.receipt)
        let edited = Data("1\n00:00:00,280 --> 00:00:01,620\nOggi è davvero la vigilia di Natale,\n".utf8)
        try edited.write(to: source)
        _ = await Engine.process(videoURL: video, config: config, mode: .translate, generatedEnglish: editedReceipt,
            aiTranslator: { batch, _, _ in (batch.map { "今天真的是圣诞节前夕\n" + $0 }, true) })
        #expect(try Data(contentsOf: source) == edited)
    }

    @Test func competingSidecarTriggersPreferredIINALaunchForBilingualTrack() throws {
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let video = dir.appendingPathComponent("A tutti gli italiani, auguri.mp4")
        let italian = dir.appendingPathComponent("A tutti gli italiani, auguri.it.srt")
        let bilingual = dir.appendingPathComponent("A tutti gli italiani, auguri.zh-it.ass")
        try Data("video".utf8).write(to: video)
        try Data("1\n00:00:00,280 --> 00:00:01,620\nOggi è la vigilia di Natale,\n".utf8).write(to: italian)
        try Data("[Events]\nDialogue: 0,0:00:00.28,0:00:01.62,Default,,0,0,0,,今天是圣诞节前夜\\N{\\rSecondary}Oggi è la vigilia di Natale,\n".utf8).write(to: bilingual)

        let preferred = try #require(Engine.preferredPlaybackSubtitle(for: video))
        #expect(preferred.standardizedFileURL == bilingual.standardizedFileURL)

        let iinaApp = URL(fileURLWithPath: "/Applications/IINA.app")
        let plan = try #require(CompletedFileAction.preferredIINALaunch(
            for: video,
            defaultApp: iinaApp,
            preferredSubtitle: preferred,
            isExecutable: { $0.hasSuffix("/IINA.app/Contents/MacOS/iina-cli") }
        ))
        #expect(plan.cli.path == "/Applications/IINA.app/Contents/MacOS/iina-cli")
        #expect(plan.arguments.contains("--no-stdin"))
        #expect(plan.arguments.contains("--mpv-sub-file=\(preferred.path)"))
        #expect(plan.arguments.contains("--mpv-slang=zh-it,zh,zh-hans,chi,zho"))
        #expect(plan.arguments.last == video.path)

        let quickTime = URL(fileURLWithPath: "/System/Applications/QuickTime Player.app")
        #expect(CompletedFileAction.preferredIINALaunch(for: video, defaultApp: quickTime, preferredSubtitle: preferred, isExecutable: { _ in true }) == nil)
    }
}
