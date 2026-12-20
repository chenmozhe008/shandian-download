import Foundation
import Testing
@testable import Shandian

struct StableDiagnosticCodesTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let tools = Diagnostics.Components(downloader: true, ffmpeg: false, js: .node)

    @Test func supportCodesAreStableForErrorAndDisplayedCopy() {
        let cases: [(String, String)] = [
            ("Sign in to confirm", "VR-01"),
            ("Sign in to confirm you’re not a bot", "VR-02"),
            ("Sign in to watch", "VR-03"),
            ("Private video. Sign in to confirm", "VR-04"),
            ("Join this channel", "VR-05"),
            ("Video unavailable", "VR-06"),
            ("Sign in to confirm your age", "VR-07"),
            ("not available in your region", "VR-08"),
            ("需要登录或观看权限", "VR-09"),
            ("This video has DRM", "VR-10"),
            ("HTTP Error 429: Sign in to confirm you're not a bot", "NET-01"),
            ("HTTP Error 403", "NET-02"),
            ("HTTP Error 404", "NET-03"),
            ("Connection reset by peer", "NET-04"),
            ("no supported javascript runtime", "TOOL-01"),
            ("challenge solving failed", "TOOL-02"),
            ("FFmpeg not installed", "TOOL-03"),
            ("视频下载组件不可用", "TOOL-04"),
            ("no video formats found", "MEDIA-01"),
            ("No space left on device", "SYS-01"),
            ("上次未完成", "JOB-01"),
            ("other error", "UNCLASSIFIED"),
        ]
        #expect(Set(cases.map { $0.1 }) == Set(Diagnostics.Cause.allCases.map(\.code)))
        #expect(cases.count == Diagnostics.Cause.allCases.count)
        for (raw, expected) in cases {
            #expect(Diagnostics.Cause.classify(raw).code == expected)
            let shown = JobState.readableError(raw)
            #expect(Diagnostics.Cause.classify(shown).code == expected)
            #expect(Diagnostics.Cause.knownCode(expected)?.code == expected)
        }
    }

    @Test func reopeningReportsOnlySafePersistedCodeAndNeverTrustsUnknownContent() throws {
        let start = VideoJob(url: "https://example.invalid/?token=secret", title: "private", site: "YouTube", stage: .audio)
        var result = start
        result.state = .failed
        result.error = JobState.readableError("Sign in to confirm you're not a bot")
        let failed = Diagnostics.Context.recording(result, after: start, now: now)
        let encoded = try JSONEncoder().encode(failed)
        let decoded = try JSONDecoder().decode(VideoJob.self, from: encoded)
        #expect(decoded.failureContext?.code == "VR-02")
        let privacy = "https://private.invalid/ Cookie: alice 192.0.2.100 /Users/alice/file"
        var row = Item(id: "0", source: .video(start.id), title: "private", rawTitle: "private", origin: "YouTube",
                       category: .video, status: .failed(privacy), downloaded: 0, total: 0, speed: 0,
                       file: nil, createdAt: now, linkKey: "secret", failureContext: decoded.failureContext)
        let success = (1...5).map { index in
            var entry = row
            entry.id = String(index)
            entry.status = .done
            return entry
        }
        let recent = Diagnostics.Recent()
        let snapshot = recent.snapshot(success + [row], now: now)
        #expect(snapshot.count == 1)
        let text = Diagnostics.report(snapshot, components: tools, now: now)
        #expect(text.contains("诊断代码：VR-02") && text.contains("下载请求未通过人机验证") && text.contains("下载音频"))
        row.failureContext?.code = "VR-04\n" + privacy
        let masked = Diagnostics.report(recent.snapshot([row], now: now), components: tools, now: now)
        #expect(masked.contains("诊断代码：UNCLASSIFIED") && !masked.contains("VR-04"))
        for s in ["https:", "private", "Cookie", "alice", "192.0.", "/Users", "secret"] {
            #expect(!masked.contains(s) && !text.contains(s))
        }
        let legacy = try JSONDecoder().decode(Diagnostics.Context.self, from: Data(#"{"at":0,"stage":"audio"}"#.utf8))
        #expect(legacy.code == nil && legacy.stage == .audio)
        row.status = .failed("cancelled")
        #expect(recent.snapshot([row], now: now).isEmpty)
        #expect(Diagnostics.Context.recording(start, after: decoded, now: now).failureContext == nil)
        #expect(recent.snapshot(success, now: now).isEmpty)
    }

    @Test func classifiesNotAVideoAndExtractsOnlyAllowlistedTechnicalHints() {
        #expect(Diagnostics.Cause.classify("[twitter] 2134669276695220408: Media #1 is not a video") == .noMedia)
        #expect(Diagnostics.technicalHint(from: "[twitter] 2134669276695220408: Media #1 is not a video") == "所选媒体不是视频（可能是图片或文字帖）")
        #expect(Diagnostics.technicalHint(from: "ERROR: HTTP Error 403: Forbidden https://secret.example/video") == "HTTP 403")
        #expect(Diagnostics.technicalHint(from: "[SSL: UNEXPECTED_EOF_WHILE_READING]") == "TLS 连接意外中断")
        #expect(Diagnostics.technicalHint(from: "custom private error with /Users/alice/secret") == nil)
    }
}
