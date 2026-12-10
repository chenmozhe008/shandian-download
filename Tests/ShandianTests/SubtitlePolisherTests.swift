import Foundation
import Testing
@testable import Shandian

struct SubtitlePolisherTests {
    @Test func stripsSpeakerMarkersWithoutRemovingOperatorsFromSubtitleText() {
        let source = """
        WEBVTT

        00:00:01.000 --> 00:00:03.000
        &gt;&gt; Welcome to the video.

        00:00:04.000 --> 00:00:07.000
        >> Shift with x >> 1 and compare x > 1.

        00:00:08.000 --> 00:00:10.000
        ＞＞ 这一句切换说话人。
        """
        let cues = SubtitlePolisher.parse(source)
        #expect(cues.map(\.text) == ["Welcome to the video.", "Shift with x >> 1 and compare x > 1.", "这一句切换说话人。"])
        #expect(cues.map(\.startMs) == [1000, 4000, 8000])
    }

    @Test func rejectsMalformedAndOverflowTimestampsWithoutCrashing() {
        #expect(SubtitlePolisher.parseTimestamp("") == nil)
        #expect(SubtitlePolisher.parseTimestamp("00:00:") == nil)
        #expect(SubtitlePolisher.parseTimestamp("00:00:.") == nil)
        #expect(SubtitlePolisher.parseTimestamp("999999999999999999:00:00.000") == nil)
        #expect(SubtitlePolisher.parseTimestamp("00:61:00.000") == nil)
        #expect(SubtitlePolisher.parseTimestamp("01:02:03.456") == 3_723_456)
    }

    @Test func cleansRollingYouTubeVTTAndMergesFragments() {
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:02.000
        <c>Hello</c> world

        00:00:02.000 --> 00:00:03.500
        Hello world this is a test

        00:00:03.500 --> 00:00:05.000
        , and it works.
        """
        let parsed = SubtitlePolisher.parse(vtt)
        #expect(parsed.count == 3)
        let cleaned = SubtitlePolisher.cleanRollingSubtitles(parsed)
        #expect(cleaned.count == 1)
        #expect(cleaned[0].text == "Hello world this is a test, and it works.")
        #expect(cleaned[0].startMs == 1000)
        #expect(cleaned[0].endMs == 5000)
    }

    @Test func mergesAIResponseSafelyWithFallback() {
        let originals = ["First line", "Second line", "Third line"]
        let aiOut = """
        [1] 第一句
        [3] 第三句
        """
        let bilingual = SubtitlePolisher.mergeAIResponse(aiOut, originals: originals, bilingual: true).texts
        #expect(bilingual[0] == "第一句\nFirst line")
        #expect(bilingual[1] == "Second line")
        #expect(bilingual[2] == "第三句\nThird line")

        let mono = SubtitlePolisher.mergeAIResponse(aiOut, originals: originals, bilingual: false).texts
        #expect(mono[0] == "第一句")
        #expect(mono[1] == "Second line")
        #expect(mono[2] == "第三句")
    }

    @Test func duplicateAndMissingTranslationNumbersPreserveOriginalCue() {
        let result = SubtitlePolisher.mergeAIResponse(
            "[3] 第三句。\n[1] 第一句。\n[1] 重复编号。\n[4] 无效编号。",
            originals: ["First.", "Second.", "Third."], bilingual: true
        )
        #expect(result.accepted == 1)
        #expect(result.texts == ["First.", "Second.", "第三句。\nThird."])
    }

    @Test func normalizesAndDetectsLanguages() {
        #expect(SubtitlePolisher.normalizeLanguageTag("en-US") == "en")
        #expect(SubtitlePolisher.normalizeLanguageTag("en-orig") == "en")
        #expect(SubtitlePolisher.normalizeLanguageTag("zh-Hans") == "zh")
        #expect(SubtitlePolisher.normalizeLanguageTag("zh-CN") == "zh")
        #expect(SubtitlePolisher.normalizeLanguageTag("ai-zh") == "zh")
        #expect(SubtitlePolisher.normalizeLanguageTag("ja-JP") == "ja")
        #expect(SubtitlePolisher.normalizeLanguageTag("ko") == "ko")
        #expect(SubtitlePolisher.normalizeLanguageTag("fr-FR") == "fr")
        #expect(SubtitlePolisher.normalizeLanguageTag("zh-en") == nil)

        let dir = URL(fileURLWithPath: "/tmp")
        let video = dir.appendingPathComponent("demo [abc].mp4")
        #expect(SubtitlePolisher.extractLanguageTag(subtitleURL: dir.appendingPathComponent("demo [abc].en-US.vtt"), videoURL: video) == "en")
        #expect(SubtitlePolisher.extractLanguageTag(subtitleURL: dir.appendingPathComponent("demo [abc].zh-Hans.vtt"), videoURL: video) == "zh")
        #expect(SubtitlePolisher.extractLanguageTag(subtitleURL: dir.appendingPathComponent("demo [abc].ja.vtt"), videoURL: video) == "ja")
        #expect(SubtitlePolisher.extractLanguageTag(subtitleURL: dir.appendingPathComponent("demo [abc].srt"), videoURL: video) == nil)

        // Content fallback: CJK ratio >= 30% -> zh; English -> nil; Japanese with kana -> not zh
        let zhCues = [SubtitlePolisher.Cue(startMs: 0, endMs: 1000, text: "这是一段测试中文字幕")]
        let enCues = [SubtitlePolisher.Cue(startMs: 0, endMs: 1000, text: "This is an English subtitle")]
        let jaCues = [SubtitlePolisher.Cue(startMs: 0, endMs: 1000, text: "これは日本語の字幕テストです")]
        #expect(SubtitlePolisher.detectLanguage(subtitleURL: dir.appendingPathComponent("demo [abc].srt"), videoURL: video, cues: zhCues) == "zh")
        #expect(SubtitlePolisher.detectLanguage(subtitleURL: dir.appendingPathComponent("demo [abc].srt"), videoURL: video, cues: enCues) == nil)
        #expect(SubtitlePolisher.detectLanguage(subtitleURL: dir.appendingPathComponent("demo [abc].srt"), videoURL: video, cues: jaCues) == nil)
    }

    @Test func backsUpAsHiddenDotfileAndRestoresOriginalSubtitle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shandian-sub-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let video = dir.appendingPathComponent("demo [abc].mp4")
        let rawVTT = dir.appendingPathComponent("demo [abc].en-US.vtt")
        let originalVTT = """
        WEBVTT

        00:00:01.000 --> 00:00:02.000
        Hello world

        00:00:02.000 --> 00:00:03.000
        Hello world again.
        """
        try Data().write(to: video)
        try Data(originalVTT.utf8).write(to: rawVTT)

        var cfg = SubtitlePolishConfig()
        cfg.aiEnabled = false
        let summary = await SubtitlePolisher.process(videoURL: video, config: cfg, mode: .original)
        #expect(summary != nil)
        #expect(SubtitlePolisher.hasBackup(for: video))

        // Hidden backup exists as .<original>.original.bak and is invisible to findSubtitle
        let hiddenBak = dir.appendingPathComponent(".demo [abc].en-US.vtt.original.bak")
        #expect(FileManager.default.fileExists(atPath: hiddenBak.path))
        // Clean standard BCP-47 .en.srt produced; raw .vtt removed once backed up
        let cleanSRT = dir.appendingPathComponent("demo [abc].en.srt")
        #expect(FileManager.default.fileExists(atPath: cleanSRT.path))
        #expect(!FileManager.default.fileExists(atPath: rawVTT.path))
        #expect(SubtitlePolisher.findSubtitle(for: video)?.lastPathComponent == "demo [abc].en.srt")

        let processed = try String(contentsOf: cleanSRT, encoding: .utf8)
        #expect(processed.contains("Hello world again."))

        // Restore restores original .vtt and cleans up generated .en.srt + hidden backup
        #expect(SubtitlePolisher.restoreOriginal(for: video))
        #expect(!SubtitlePolisher.hasBackup(for: video))
        #expect(FileManager.default.fileExists(atPath: rawVTT.path))
        #expect(!FileManager.default.fileExists(atPath: cleanSRT.path))
        #expect(!FileManager.default.fileExists(atPath: hiddenBak.path))
        #expect(try String(contentsOf: rawVTT, encoding: .utf8) == originalVTT)
    }

    @Test func foreignBilingualOutputsStandardNamesWithChineseTopOriginalBottom() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shandian-sub-bi-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // English source -> keeps .en.srt + writes .zh-en.srt
        let enVideo = dir.appendingPathComponent("talk [en1].mp4")
        let enSub = dir.appendingPathComponent("talk [en1].en.vtt")
        try Data().write(to: enVideo)
        try Data("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nWelcome everyone.\n".utf8).write(to: enSub)

        var cfg = SubtitlePolishConfig()
        cfg.aiEnabled = true
        cfg.bilingual = true

        let summaryEN = await SubtitlePolisher.process(videoURL: enVideo, config: cfg, mode: .translate) { batch, isZh, bilingual in
            #expect(!isZh)
            #expect(bilingual)
            let merged = SubtitlePolisher.mergeAIResponse("[1] 欢迎大家。", originals: batch, bilingual: bilingual).texts
            return (merged, true)
        }
        #expect(summaryEN != nil)
        let enClean = dir.appendingPathComponent("talk [en1].en.srt")
        let enBi = dir.appendingPathComponent("talk [en1].zh-en.ass")
        let enBiDuplicateSRT = dir.appendingPathComponent("talk [en1].zh-en.srt")
        // 翻译成功后只保留这一份双语 ASS，避免与原英文字幕冲突导致播放器默认挂载英文
        #expect(!FileManager.default.fileExists(atPath: enClean.path))
        #expect(!FileManager.default.fileExists(atPath: enSub.path))
        #expect(FileManager.default.fileExists(atPath: enBi.path))
        #expect(!FileManager.default.fileExists(atPath: enBiDuplicateSRT.path))
        let biText = try String(contentsOf: enBi, encoding: .utf8)
        #expect(biText.contains(#"欢迎大家。\N{\rSecondary}Welcome everyone."#))
        #expect(SubtitlePolisher.findSubtitle(for: enVideo)?.lastPathComponent == "talk [en1].zh-en.ass")

        // Restore cleans up .zh-en.ass and restores original .en.vtt
        #expect(SubtitlePolisher.restoreOriginal(for: enVideo))
        #expect(!FileManager.default.fileExists(atPath: enBi.path))
        #expect(FileManager.default.fileExists(atPath: enSub.path))

        // Japanese source -> only keeps .zh-ja.ass
        let jaVideo = dir.appendingPathComponent("anime [jp1].mp4")
        let jaSub = dir.appendingPathComponent("anime [jp1].ja.vtt")
        try Data().write(to: jaVideo)
        try Data("WEBVTT\n\n00:00:02.000 --> 00:00:04.000\nおはようございます。\n".utf8).write(to: jaSub)

        _ = await SubtitlePolisher.process(videoURL: jaVideo, config: cfg, mode: .translate) { batch, isZh, bilingual in
            #expect(!isZh)
            #expect(bilingual)
            let merged = SubtitlePolisher.mergeAIResponse("[1] 早上好。", originals: batch, bilingual: bilingual).texts
            return (merged, true)
        }
        let jaClean = dir.appendingPathComponent("anime [jp1].ja.srt")
        let jaBi = dir.appendingPathComponent("anime [jp1].zh-ja.ass")
        #expect(!FileManager.default.fileExists(atPath: jaClean.path))
        #expect(FileManager.default.fileExists(atPath: jaBi.path))
        let jaBiText = try String(contentsOf: jaBi, encoding: .utf8)
        #expect(jaBiText.contains(#"早上好。\N{\rSecondary}おはようございます。"#))
    }

    @Test func chineseSourceProofreadsToSingleZhSRTWithoutDuplicatingLines() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shandian-sub-zh-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let video = dir.appendingPathComponent("vlog [zh1].mp4")
        let rawSub = dir.appendingPathComponent("vlog [zh1].zh-Hans.vtt")
        try Data().write(to: video)
        try Data("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\n今天天气真好\n".utf8).write(to: rawSub)

        var cfg = SubtitlePolishConfig()
        cfg.aiEnabled = true
        cfg.bilingual = true   // Even with bilingual enabled, Chinese source must NOT duplicate lines

        let summary = await SubtitlePolisher.process(videoURL: video, config: cfg, mode: .translate) { batch, isZh, bilingual in
            #expect(isZh)
            #expect(!bilingual)
            let merged = SubtitlePolisher.mergeAIResponse("[1] 今天天气真好。", originals: batch, bilingual: bilingual).texts
            return (merged, true)
        }
        #expect(summary != nil)
        let zhOut = dir.appendingPathComponent("vlog [zh1].zh.srt")
        #expect(FileManager.default.fileExists(atPath: zhOut.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("vlog [zh1].zh-zh.srt").path))
        let content = try String(contentsOf: zhOut, encoding: .utf8)
        #expect(content.contains("00:00:01,000 --> 00:00:03,000\n今天天气真好。\n"))
        #expect(!content.contains("今天天气真好。\n今天天气真好"))
    }

    @Test func originalAndProofreadingDoNotCreateTranslation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("sample.mp4")
        let english = folder.appendingPathComponent("sample.en.srt")
        try Data("1\n00:00:01,000 --> 00:00:03,000\nhello wrld.\n".utf8).write(to: english)

        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        _ = await SubtitlePolisher.process(videoURL: video, config: config, mode: .original) { batch, _, _ in
            Issue.record("Original subtitles should use no AI")
            return (batch, false)
        }
        let result = await SubtitlePolisher.process(videoURL: video, config: config, mode: .proofread) { batch, isChinese, bilingual in
            #expect(!isChinese)
            #expect(!bilingual)
            #expect(batch == ["hello wrld."])
            return (["Hello world."], true)
        }
        #expect(result == L("AI 字幕校对完成"))
        #expect(try String(contentsOf: english, encoding: .utf8).contains("00:00:01,000 --> 00:00:03,000\nHello world."))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("sample.zh-en.srt").path))
        #expect(SubtitlePolisher.restoreOriginal(for: video))
        #expect(try String(contentsOf: english, encoding: .utf8).contains("hello wrld."))
    }

    @Test func videoOptionsOutputTemplateAndTrashTarget() {
        let withSubs = VideoOptions(maxHeight: 0, subtitles: true, audioOnly: false)
        #expect(withSubs.outputTemplate == "%(title).80s/%(title).80s.%(ext)s")

        let noSubs = VideoOptions(maxHeight: 0, subtitles: false, audioOnly: false)
        #expect(noSubs.outputTemplate == "%(title).80s.%(ext)s")

        let root = URL(fileURLWithPath: "/Users/test/Downloads/Shandian")
        let dedicatedVideo = root
            .appendingPathComponent("Demo [abc]")
            .appendingPathComponent("Demo [abc].mp4")
        #expect(DownloadStore.videoTrashTarget(for: dedicatedVideo, rootDownloadDir: root).path == root.appendingPathComponent("Demo [abc]").path)

        let flatVideo = root.appendingPathComponent("Demo [abc].mp4")
        #expect(DownloadStore.videoTrashTarget(for: flatVideo, rootDownloadDir: root).path == flatVideo.path)

        // Even if a flat video happens to share the root download folder's name, never trash the root folder
        let sameAsRootVideo = root.appendingPathComponent("Shandian.mp4")
        #expect(DownloadStore.videoTrashTarget(for: sameAsRootVideo, rootDownloadDir: root).path == sameAsRootVideo.path)
    }

    @Test func resegmentsFragmentsSanitizesChineseAndRendersStyledASS() {
        let fragmented: [SubtitlePolisher.Cue] = [
            .init(startMs: 0, endMs: 1640, text: "So, I've teamed up with Anthropic, who"),
            .init(startMs: 1640, endMs: 3480, text: "is sponsoring this video."),
            .init(startMs: 3480, endMs: 5200, text: "Now let's build your first agent!"),
        ]
        let merged = SubtitlePolisher.resegmentSentences(fragmented)
        #expect(merged.count == 2)
        #expect(merged[0].text == "So, I've teamed up with Anthropic, who is sponsoring this video.")
        #expect(merged[0].endMs <= merged[1].startMs)

        let sanitized = SubtitlePolisher.sanitizeChineseSubtitleLine("所以，我与 Anthropic 合作。版本 2.5 很棒，对吗？")
        #expect(sanitized == "所以 我与 Anthropic 合作 版本 2.5 很棒 对吗？")

        let ass = SubtitlePolisher.renderASS([
            .init(startMs: 0, endMs: 3480, text: "我这次和 Anthropic 合作\nSo, I've teamed up with Anthropic")
        ], bilingual: true)
        #expect(ass.contains("PlayResX: 1920"))
        #expect(ass.contains("Style: Default,PingFang SC,58"))
        #expect(ass.contains("Style: Secondary,Helvetica Neue,38"))
        #expect(ass.contains(#"我这次和 Anthropic 合作\N{\rSecondary}So, I've teamed up with Anthropic"#))
    }

    @Test func suppressesWhisperHallucinationLoopsAndClampsLongTails() {
        let cues: [SubtitlePolisher.Cue] = [
            .init(startMs: 0, endMs: 11_780, text: "How do you hear me?"),
            .init(startMs: 43_380, endMs: 56_380, text: "This is your control."),
            .init(startMs: 56_380, endMs: 83_360, text: "This is your control."),
            .init(startMs: 83_360, endMs: 113_360, text: "This is your control."),
            .init(startMs: 113_360, endMs: 206_360, text: "This is your control."),
        ]
        let cleaned = SubtitlePolisher.cleanRollingSubtitles(cues)
        #expect(cleaned.count == 2)
        // 短句不再停留 11.78 秒
        #expect(cleaned[0].endMs - cleaned[0].startMs <= 3500)
        // 连续幻觉复读不再合并成 2 分 43 秒的超长字幕
        #expect(cleaned[1].endMs - cleaned[1].startMs <= 4000)
    }

    @Test func flagsSuspiciousCuesAndParsesNumberedFixes() {
        let sources = [
            "Welcome to our tutorial on building workflows.",
            "Chat",
            "Let's test this prompt carefully.",
            "Open the terminal now."
        ]
        let translations = [
            "欢迎来到我们的工作流教程",
            "聊天",
            "Let's test this prompt carefully.",
            "现在打开终端"
        ]
        let flagged = SubtitlePolisher.suspiciousIndices(sources: sources, translations: translations)
        // Index 1 ("Chat" <= 2 words) and index 2 (untranslated / identical to source) are flagged; normal cues 0 & 3 are skipped
        #expect(flagged == [1, 2])

        let parsed = SubtitlePolisher.parseNumberedLines("[1] 嘿 ChatGPT\n[2] 我们仔细测一下这个提示词\n忽略杂项")
        #expect(parsed[1] == "嘿 ChatGPT")
        #expect(parsed[2] == "我们仔细测一下这个提示词")
        #expect(parsed.count == 2)
    }

    @Test func stripsEmbeddedBilingualChineseTopLineAndParsesPlainASS() {
        let embeddedBilingual = """
        1
        00:00:00,000 --> 00:00:04,070
        <font face="PingFang SC" size="52">本期视频教你三步完整教程
        <font size="34"><font face="SF Pro Text">In this video I will show you a full 3 step tutorial</font></font></font>

        2
        00:00:04,070 --> 00:00:08,310
        <font face="PingFang SC" size="52">无露脸 YouTube 视频教程
        <font size="34">faceless youtube videos from scratch</font></font>
        """
        let cues = SubtitlePolisher.parse(embeddedBilingual)
        #expect(cues.count == 2)
        #expect(cues[0].text == "In this video I will show you a full 3 step tutorial")
        #expect(cues[1].text == "faceless youtube videos from scratch")

        let ass = SubtitlePolisher.renderASS([
            .init(startMs: 1000, endMs: 3500, text: "欢迎大家\nWelcome everyone.")
        ], bilingual: true)
        let plain = SubtitlePolisher.parseASSPlainText(ass)
        #expect(plain.count == 1)
        #expect(plain[0].text == "欢迎大家\nWelcome everyone.")
        #expect(!plain[0].text.contains("Secondary"))
    }

    @Test func splitsLongEnglishSentenceEvenlyWithoutOrphanTailAndParsesJSONAlignment() {
        // 81 chars sentence should split evenly around midpoint/clause word, never leaving 1-word orphan "channel."
        let cues: [SubtitlePolisher.Cue] = [
            .init(startMs: 0, endMs: 3600, text: "Two months ago I showed you one of the possible ways to build a faceless"),
            .init(startMs: 3600, endMs: 4000, text: "channel.")
        ]
        let balanced = SubtitlePolisher.resegmentSentences(cues)
        #expect(balanced.count == 2)
        #expect(balanced[1].text.count >= 14)
        #expect(balanced[1].text != "channel.")

        let jsonResp = """
        ```json
        {"1": "让我们开始吧", "2": "第一步是快速设置"}
        ```
        """
        let merged = SubtitlePolisher.mergeAIResponse(jsonResp, originals: ["Let's get into it.", "So step 1 is a quick setup."], bilingual: true)
        #expect(merged.accepted == 2)
        #expect(merged.texts[0] == "让我们开始吧\nLet's get into it.")
        #expect(merged.texts[1] == "第一步是快速设置\nSo step 1 is a quick setup.")
    }

    @Test func respectsUnpunctuatedPausesProtectsProperNounsAndEliminatesDanglingTails() {
        // Real unpunctuated X/Twitter VTT excerpts from OpenAI Codex Cloud demo
        let vtt = """
        WEBVTT

        00:00:38.648 --> 00:00:39.648
        around

        00:00:40.288 --> 00:00:43.269
        Codex Cloud has native computer and browser use

        00:00:55.232 --> 00:00:56.552
        rematch gets stuck on my phone

        00:00:57.332 --> 00:00:59.534
        I can give Codex the customer's reported build

        00:01:03.416 --> 00:01:04.416
        browser use

        00:01:05.237 --> 00:01:06.398
        I'm having a lot of fun with this

        00:01:07.118 --> 00:01:09.480
        Codex Cloud now supports GitLab in addition to

        00:01:09.520 --> 00:01:11.101
        GitHub so I can save my work and

        00:01:11.121 --> 00:01:12.382
        even publish a new environment
        """
        let cleaned = SubtitlePolisher.cleanRollingSubtitles(SubtitlePolisher.parse(vtt))
        let result = SubtitlePolisher.resegmentSentences(cleaned)

        // 1) Never glue across 640ms / 780ms / 821ms / 720ms pauses
        #expect(!result.contains { $0.text.contains("around Codex Cloud") })
        #expect(!result.contains { $0.text.contains("phone I") })
        #expect(!result.contains { $0.text.contains("browser use I'm") })
        #expect(!result.contains { $0.text.contains("this Codex") })

        // 2) Never split "Codex Cloud" across lines
        #expect(!result.contains { $0.text.hasSuffix("Codex") })

        // 3) Boundary gatekeeper repairs dangling trailing pronouns/interjections & split proper nouns
        let repaired = SubtitlePolisher.repairSubtitleBoundaries([
            .init(startMs: 0, endMs: 2000, text: "rematch gets stuck on my phone I"),
            .init(startMs: 2050, endMs: 4000, text: "can give Codex the build"),
            .init(startMs: 4100, endMs: 6000, text: "I'm having fun with this Codex"),
            .init(startMs: 6100, endMs: 8000, text: "Cloud now supports GitLab")
        ])
        #expect(repaired[0].text == "rematch gets stuck on my phone")
        #expect(repaired[1].text == "I can give Codex the build")
        #expect(repaired[2].text == "I'm having fun with this")
        #expect(repaired[3].text == "Codex Cloud now supports GitLab")
    }

    @MainActor @Test func appliesLowThinkingOptionsAndRecognizesFacebookInstagramVideos() {
        var ds: [String: Any] = ["model": "deepseek-flash"]
        SubtitlePolisher.applyLowThinkingOptions(to: &ds, provider: .deepseek, model: "deepseek-flash")
        #expect((ds["thinking"] as? [String: String])?["type"] == "disabled")

        var qw: [String: Any] = ["model": "qwen3.8-flash"]
        SubtitlePolisher.applyLowThinkingOptions(to: &qw, provider: .qwen, model: "qwen3.8-flash")
        #expect(qw["enable_thinking"] as? Bool == false)

        var gm: [String: Any] = ["model": "gemini-3-flash"]
        SubtitlePolisher.applyLowThinkingOptions(to: &gm, provider: .gemini, model: "gemini-3-flash")
        #expect(gm["reasoning_effort"] as? String == "minimal")

        #expect(LinkKind.of("https://www.facebook.com/facebook/videos/10153231379946729/") == .videoSite)
        #expect(LinkKind.of("https://fb.watch/abc123XYZ/") == .videoSite)
        #expect(LinkKind.of("https://www.facebook.com/share/r/123456/") == .videoSite)
        #expect(LinkKind.of("https://www.instagram.com/reel/C0-p_4Lru3G/") == .videoSite)
        #expect(LinkKind.of("https://www.instagram.com/p/aye83DjauH/") == .videoSite)
        #expect(LinkKind.of("https://www.facebook.com/NASA") == .http)
        #expect(VideoSiteRunner.siteName("https://fb.watch/abc123/") == "Facebook")
        #expect(VideoSiteRunner.siteName("https://www.instagram.com/reel/abc/") == "Instagram")

        // X 链接仅识别具体帖子，并准确分辨纯文字帖与含视频帖
        #expect(LinkKind.of("https://x.com/GoogleDeepMind") == .http)
        #expect(LinkKind.of("https://x.com/GoogleDeepMind/status/2128537845342130452") == .videoSite)
        #expect(LinkKind.xStatusID("https://x.com/GoogleDeepMind/status/2128537845342130452") == "2128537845342130452")
        let textOnlyJSON = Data(#"{"__typename":"Tweet","id_str":"2128537845342130452","text":"Hello","entities":{}}"#.utf8)
        let videoJSON = Data(#"{"__typename":"Tweet","id_str":"123","mediaDetails":[{"type":"video"}]}"#.utf8)
        #expect(VideoSiteRunner.xTweetJSONHasVideo(textOnlyJSON) == false)
        #expect(VideoSiteRunner.xTweetJSONHasVideo(videoJSON) == true)
        #expect(JobState.readableError("[twitter] 2128537845342130452: No video could be found in this tweet") == L("这条帖子没有可下载的视频"))

        // 视频号交接优先使用系统默认浏览器和正在运行的浏览器，而非冷启动另一个浏览器
        let now = Date()
        let order = WeChatHandoff.preferredBrowserOrder(
            frontBundleID: "com.tencent.xinWeChat",
            defaultBundleID: "com.microsoft.edgemac",
            runningBundleIDs: ["com.microsoft.edgemac"],
            seen: ["Chrome.full": now, "Edge.full": now.addingTimeInterval(-3600)]
        )
        #expect(order.first?.bundleID == "com.microsoft.edgemac")

        // X 链接可读标题与无字幕站点即时跳过、YouTube 快速字幕检测
        #expect(LinkKind.xHandle("https://x.com/egebese/status/2128501624524157120") == "egebese")
        #expect(LinkKind.xHandle("https://x.com/i/status/2128501624524157120") == nil)
        let richXJSON = Data(#"{"__typename":"Tweet","user":{"name":"Ege Beşe","screen_name":"egebese"},"text":"relight a video\nhttps://t.co/abc123","mediaDetails":[{"type":"video"}]}"#.utf8)
        let probe = VideoSiteRunner.xTweetProbe(from: richXJSON)
        #expect(probe?.hasVideo == true)
        #expect(probe?.displayTitle == "Ege Beşe：relight a video")
        #expect(DownloadStore.displayName("https://x.com/egebese/status/999999999999999999") == "X 视频 · @egebese")

        #expect(VideoSiteRunner.mayHaveDownloadableSubtitles("https://x.com/egebese/status/2128501624524157120") == false)
        #expect(VideoSiteRunner.mayHaveDownloadableSubtitles("https://www.douyin.com/video/123456") == false)
        #expect(VideoSiteRunner.mayHaveDownloadableSubtitles("https://www.xiaohongshu.com/explore/123") == false)
        #expect(VideoSiteRunner.mayHaveDownloadableSubtitles("https://example.com/stream.m3u8") == false)
        #expect(VideoSiteRunner.mayHaveDownloadableSubtitles("https://www.youtube.com/watch?v=dQw4w9WgXcQ") == true)
        #expect(VideoSiteRunner.mayHaveDownloadableSubtitles("https://www.bilibili.com/video/BV1xx411c7mD") == true)

        #expect(VideoSiteRunner.youtubeVideoID("https://www.youtube.com/watch?v=dQw4w9WgXcQ") == "dQw4w9WgXcQ")
        #expect(VideoSiteRunner.youtubeVideoID("https://youtu.be/dQw4w9WgXcQ?t=10") == "dQw4w9WgXcQ")
        #expect(VideoSiteRunner.youtubeVideoID("https://www.youtube.com/shorts/dQw4w9WgXcQ") == "dQw4w9WgXcQ")
        #expect(VideoSiteRunner.youtubeHTMLHasCaptionTracks(#"var ytInitialPlayerResponse = {"playabilityStatus":{"status":"OK"},"captions":{"playerCaptionsTracklistRenderer":{"captionTracks":[{"languageCode":"en"}]}}};"#) == true)
        #expect(VideoSiteRunner.youtubeHTMLHasCaptionTracks(#"var ytInitialPlayerResponse = {"playabilityStatus":{"status":"OK"}};"#) == false)
        #expect(VideoSiteRunner.youtubeHTMLHasCaptionTracks(#"<html>consent wall</html>"#) == nil)

        // 腾讯元宝直连会话：Cookie 过滤、持久化与解析结果判断
        #expect(YuanbaoSession.isYuanbaoCookieDomain(".yuanbao.tencent.com") == true)
        #expect(YuanbaoSession.isYuanbaoCookieDomain(".tencent.com") == true)
        #expect(YuanbaoSession.isYuanbaoCookieDomain("evil-tencent.com") == false)
        let okData = Data(#"{"code":0,"data":{"playable_url":"https://channels.weixin.qq.com/test?token=a&eid=b","desc":"测试视频号"}}"#.utf8)
        #expect(YuanbaoSession.parseResponse(statusCode: 200, data: okData, redirected: false) == .parsed(playable: "https://channels.weixin.qq.com/test?token=a&eid=b", title: "测试视频号"))
        let authData = Data(#"{"code":401}"#.utf8)
        #expect(YuanbaoSession.parseResponse(statusCode: 200, data: authData, redirected: false) == .needsLogin)
        #expect(YuanbaoSession.parseResponse(statusCode: 401, data: Data(), redirected: false) == .needsLogin)
        #expect(YuanbaoSession.parseResponse(statusCode: 200, data: okData, redirected: true) == .needsLogin)

        let tmpSessionFile = FileManager.default.temporaryDirectory.appendingPathComponent("yuanbao-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpSessionFile) }
        let session = YuanbaoSession(fileURL: tmpSessionFile)
        session.save([
            YuanbaoSession.StoredCookie(name: "hy_token", value: "abc", domain: ".yuanbao.tencent.com", path: "/", expires: Date().addingTimeInterval(3600)),
            YuanbaoSession.StoredCookie(name: "old", value: "expired", domain: ".yuanbao.tencent.com", path: "/", expires: Date().addingTimeInterval(-60))
        ])
        #expect(session.cookieHeader() == "hy_token=abc")
        session.clear()
        #expect(session.hasSession == false)

        // 视频号封面地址提取
        #expect(WeChatChannels.resolveCoverURL(feed: ["coverUrl": "https://finder.video.qq.com/cover.jpg"], payload: [:]) == "https://finder.video.qq.com/cover.jpg")
        #expect(WeChatChannels.resolveCoverURL(feed: ["media": [["thumbUrl": "https://finder.video.qq.com/thumb.jpg"]]], payload: [:]) == "https://finder.video.qq.com/thumb.jpg")
        #expect(WeChatChannels.resolveCoverURL(feed: ["coverUrl": "not-a-url"], payload: [:]) == nil)

        // Whisper 实时进度解析与后处理阶段判断
        #expect(SubtitleTranscriber.parseWhisperProgress(line: "whisper_print_progress_callback: progress =  42%") == 0.42)
        #expect(SubtitleTranscriber.parseWhisperProgress(line: "progress = 100%") == 1.0)
        #expect(SubtitleTranscriber.parseWhisperProgress(line: "normal log line") == nil)
        #expect(VideoJob.Stage.transcribing.isPostProcessing == true)
        #expect(VideoJob.Stage.translating.isPostProcessing == true)
        #expect(VideoJob.Stage.merging.isPostProcessing == true)
        #expect(VideoJob.Stage.video.isPostProcessing == false)

        // 压制硬字幕优先选精排双语 ASS 而非原文 SRT
        let subDir = FileManager.default.temporaryDirectory.appendingPathComponent("burn-pick-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: subDir) }
        let vid = subDir.appendingPathComponent("demo.mp4")
        let enSrt = subDir.appendingPathComponent("demo.en.srt")
        let biAss = subDir.appendingPathComponent("demo.zh-en.ass")
        FileManager.default.createFile(atPath: vid.path, contents: Data())
        FileManager.default.createFile(atPath: enSrt.path, contents: Data("1\n00:00:00,000 --> 00:00:01,000\nHi\n".utf8))
        FileManager.default.createFile(atPath: biAss.path, contents: Data("[Events]\nDialogue: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,你好\n".utf8))
        #expect(SubtitlePolisher.preferredBurnSubtitle(for: vid)?.lastPathComponent == "demo.zh-en.ass")
        #expect(SubtitlePolisher.hasTranslatedSubtitle(for: vid) == true)
        #expect(SubtitlePolisher.parseFFmpegTimeSeconds(in: "  Duration: 00:02:15.50, start: 0.000000", prefix: "Duration: ") == 135.5)
        #expect(SubtitlePolisher.parseFFmpegTimeSeconds(in: "frame= 120 fps=60 time=00:01:07.75 bitrate=2000kbits/s", prefix: "time=") == 67.75)

        // Whisper 标题热词提取与稀疏反思 JSON 补丁解析
        let interviewURL = URL(fileURLWithPath: "/tmp/SasoEquity - OpenAI CFO Sarah Friar [2128863401484947456].mp4")
        #expect(SubtitleTranscriber.whisperPrompt(for: interviewURL) == "SasoEquity - OpenAI CFO Sarah Friar")
        #expect(SubtitleTranscriber.dtwModelName(for: "/tmp/ggml-large-v3-turbo-q5_0.bin") == "large.v3.turbo")
        #expect(SubtitleTranscriber.dtwModelName(for: "/tmp/ggml-small.bin") == "small")
        #expect(SubtitleTranscriber.dtwModelName(for: "/tmp/ggml-base.bin") == "base")
        let dtwJSON = Data("""
        {
          "result": { "language": "en" },
          "transcription": [
            {
              "offsets": { "from": 0, "to": 6000 },
              "text": " You rode here.",
              "tokens": [
                { "text": "[_BEG_]", "t_dtw": -1 },
                { "text": " You", "t_dtw": 190 },
                { "text": " rode", "t_dtw": 230 },
                { "text": " here", "t_dtw": 280 },
                { "text": ".", "t_dtw": 310 }
              ]
            },
            {
              "offsets": { "from": 33680, "to": 42140 },
              "text": " tell you well this",
              "tokens": [
                { "text": " tell", "t_dtw": 3686 },
                { "text": " you", "t_dtw": 3718 },
                { "text": " well", "t_dtw": 4062 },
                { "text": " this", "t_dtw": 4186 }
              ]
            },
            {
              "offsets": { "from": 44900, "to": 54280 },
              "text": " Eleanor",
              "tokens": [
                { "text": " Ele", "t_dtw": 5206 },
                { "text": "anor", "t_dtw": 5232 }
              ]
            },
            {
              "offsets": { "from": 89000, "to": 91060 },
              "text": " you",
              "tokens": [
                { "text": " you", "t_dtw": 8928 }
              ]
            }
          ]
        }
        """.utf8)
        let dtwCues = SubtitleTranscriber.cuesFromWhisperJSON(dtwJSON) ?? []
        #expect(dtwCues.count == 4)
        #expect(dtwCues[0].startMs == 1700)
        #expect(dtwCues[0].endMs == 3400)
        #expect(dtwCues[1].text == "tell you")
        #expect(dtwCues[2].text == "well this")
        #expect(dtwCues[2].startMs == 40420)
        #expect(dtwCues[3].text == "Eleanor")
        #expect(dtwCues[3].startMs == 51860)
        #expect(dtwCues[3].endMs - dtwCues[3].startMs <= 1000)
        let boundaryFixed = SubtitlePolisher.repairSubtitleBoundaries([
            SubtitlePolisher.Cue(startMs: 0, endMs: 2000, text: "You want me to tell"),
            SubtitlePolisher.Cue(startMs: 2000, endMs: 5000, text: "you? Well, this is what I think."),
            SubtitlePolisher.Cue(startMs: 5100, endMs: 7000, text: "I am miserable without you!"),
            SubtitlePolisher.Cue(startMs: 7100, endMs: 9000, text: "You are a terribly stubborn man!"),
        ])
        #expect(boundaryFixed[0].text == "You want me to tell you?")
        #expect(boundaryFixed[1].text == "Well, this is what I think.")
        #expect(boundaryFixed[2].text == "I am miserable without you!")
        #expect(boundaryFixed[3].text == "You are a terribly stubborn man!")
        let sparse = SubtitlePolisher.parseSparseJSONFixes("```json\n{\"2\": \"这起到了关键作用\", \"99\": \"越界忽略\"}\n```", count: 10)
        #expect(sparse == [2: "这起到了关键作用"])
        #expect(SubtitlePolisher.parseSparseJSONFixes("{}", count: 10).isEmpty)

        // 夸克网盘 & 阿里云盘分享链接与提取码自动识别
        let quarkText = "我用夸克网盘分享了资料，链接：https://pan.quark.cn/s/ab12cd34ef56\n提取码：9x8y"
        let quarkExtracted = LinkKind.pastedLinks(from: quarkText)
        #expect(quarkExtracted.count == 1)
        #expect(LinkKind.quarkShareURL(quarkExtracted[0]) != nil)
        #expect(LinkKind.worthPopup(quarkExtracted[0]) == true)
        #expect(URL(string: quarkExtracted[0]).flatMap(LinkKind.sharePasscode) == "9x8y")
        #expect(URL(string: quarkExtracted[0]).flatMap(QuarkShareAPI.shareID) == "ab12cd34ef56")

        let aliText = "分享文件给你 https://www.alipan.com/s/XyZ123456 密码: k9m2 点击即可保存"
        let aliExtracted = LinkKind.pastedLinks(from: aliText)
        #expect(aliExtracted.count == 1)
        #expect(LinkKind.alipanShareURL(aliExtracted[0]) != nil)
        #expect(LinkKind.worthPopup(aliExtracted[0]) == true)
        #expect(URL(string: aliExtracted[0]).flatMap(LinkKind.sharePasscode) == "k9m2")
        #expect(URL(string: aliExtracted[0]).flatMap(AlipanShareAPI.shareID) == "XyZ123456")
    }

    @Test func candidateEntitiesScanCapturesLongTailModelsAndProperNouns() {
        let cues = [
            SubtitlePolisher.Cue(startMs: 0, endMs: 2000, text: "Today we are testing Qwen3-Omni and GPT-4o."),
            SubtitlePolisher.Cue(startMs: 2000, endMs: 4000, text: "Many people compare Qwen3-Omni with Sam Altman demos."),
            SubtitlePolisher.Cue(startMs: 4000, endMs: 6000, text: "In the benchmarks, GPT-4o and Sam Altman were mentioned again."),
        ]
        let candidates = SubtitlePolisher.extractCandidateEntities(from: cues)
        #expect(candidates.contains("Qwen3-Omni"))
        #expect(candidates.contains("GPT-4o"))
        #expect(candidates.contains("Sam Altman"))
    }
}
