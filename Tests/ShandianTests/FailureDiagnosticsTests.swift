import AppKit
import SwiftUI
import Testing
@testable import Shandian

struct FailureDiagnosticsTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let tools = Diagnostics.Components(downloader: true, ffmpeg: false, js: .node)

    private func item(_ id: String, _ status: Item.Status, age: Double = 60, site: String = "YouTube") -> Item {
        Item(id: id, source: .video(UUID()), title: "私人片名", rawTitle: "Private video title", origin: site,
             category: .video, status: status, downloaded: 0, total: 0, speed: 0,
             file: URL(fileURLWithPath: "/Users/alice/secret.mp4"), createdAt: now.addingTimeInterval(-age),
             thumbRemote: "https://thumbnail.invalid", linkKey: "hidden-link-key",
             link: "https://example.invalid/watch?v=abcdefghijk&token=hidden-secret", videoStage: .preparing)
    }

    @Test func failureOnlyAndUTF8() throws {
        let diagnostics = Diagnostics.Recent()
        let good = (0..<5).map { item(String($0), .done) }
        let empty = Diagnostics.report(diagnostics.snapshot(good, now: now), components: tools, now: now)
        #expect(empty.contains("没有近期失败任务"))
        #expect(!empty.contains("YouTube"))
        let privateError = """
        YouTube 需要验证身份，请检查代理节点或换一条线路后重试
        Cookie: account=alice; token=sensitive123  Authorization: Bearer oauth-secret
        https://alice:mypass@192.0.2.115:3408/file?auth=oauth-secret /Users/alice/secret.mp4
        Gopeed ASCII START
        devbox.local user@private.invalid
        """
        let rows = good + [
            item("redacted-task", .failed(privateError)),
            item("IP", .failed("192.0.2.115 /Users/alice/secret.mp4"), site: "devbox.local"),
        ]
        let report = Diagnostics.report(diagnostics.snapshot(rows, now: now), components: tools, now: now)
        #expect(report.contains("YouTube · 网站要求验证身份"))
        #expect(report.contains("添加时间（未记录失败时刻）"))
        #expect(report.contains("其他视频网站 · 未识别失败原因"))
        #expect(report.contains("yt-dlp：已找到") && report.contains("FFmpeg：未找到") && report.contains("Node 可用"))
        for secret in ["私人片名", "Private video title", "abcde", "token", "devbox", "192.0.", "alice", "mypass", "/Users/",
                       "Gopeed", "ASCII", "sensitive123", "Cookie", "Bearer", ".invalid", "https:", "hidden", "oauth", "redacted-task"] {
            #expect(!report.contains(secret))
        }
        guard let folder = ProcessInfo.processInfo.environment["SHANDIAN_DIAGNOSTICS_CAPTURE"] else { return }
        let url = URL(fileURLWithPath: folder).appendingPathComponent("无个人信息的失败样例.txt")
        try report.write(to: url, atomically: true, encoding: .utf8)
        #expect(try String(contentsOf: url, encoding: .utf8) == report)
    }

    @Test func boundedFailureTransitionsAndRetry() {
        var h = Diagnostics.Recent()
        let started = (0..<8).map { item("test-\($0)", .running, age: 90_000) }
        let failed = started.map { task in
            var result = task
            result.status = .failed("Sign in to confirm you're not a bot")
            result.videoStage = nil
            return result
        }
        h.update(previous: started, current: failed, now: now)
        #expect(h.count == 5)
        let selected = h.snapshot(failed, selectedID: "test-0", now: now)
        let report = Diagnostics.report(selected, components: tools, selected: true, now: now)
        #expect(selected.count == 1)
        #expect(report.contains("失败时间：") && report.contains("失败前阶段：解析视频信息"))
        #expect(report.contains("所选失败任务") && !report.contains("未记录失败时刻"))
        h.update(previous: failed, current: failed, now: now.addingTimeInterval(120))
        #expect(h.snapshot(failed, now: now.addingTimeInterval(120)).allSatisfy { $0.at == now })
        #expect(h.snapshot(failed, now: now.addingTimeInterval(86_400)).isEmpty)
        var retry = h
        retry.update(previous: failed, current: started, now: now)
        #expect(retry.count == 0)
        #expect(retry.snapshot(started, selectedID: "test-0", now: now).isEmpty)
        h.expire(now: now.addingTimeInterval(86_400))
        #expect(h.count == 0)
        #expect(h.snapshot(failed, now: now.addingTimeInterval(86_400)).isEmpty)
    }

    @Test func selectedFailureNeverIncludesAnotherTask() {
        var tracker = Diagnostics.Recent()
        let tasks = [item("1", .failed("HTTP Error 429")), item("2", .failed("缺少 FFmpeg"), site: "B 站")]
        tracker.update(previous: [], current: tasks, now: now)
        #expect(tracker.count == 0)
        let details = tracker.snapshot(tasks, selectedID: "2", now: now)
        let report = Diagnostics.report(details, components: tools, selected: true, now: now)
        #expect(report.contains("B 站 · 缺少音视频合并组件") && !report.contains("YouTube"))
        #expect(tracker.snapshot(tasks, selectedID: "missing", now: now).isEmpty)
    }

    @Test func canonicalLinkIsAnExplicitSeparateAction() {
        let canonical = "https://www.youtube.com/watch?v=abcdefghijk"
        let input = canonical + "&list=RDMM00000000000&index=6&authuser=3&si=secret#foo"
        #expect(YouTubeVideoLink(input)?.officialURL.absoluteString == canonical)
        #expect(YouTubeVideoLink("https://youtu.be/abcdefghijk?t=32")?.officialURL.absoluteString == canonical)
        #expect(YouTubeVideoLink("https://youtube.com.evil.invalid/watch?v=abcdefghijk") == nil)
        #expect(YouTubeVideoLink("https://youtube.com/playlist?list=private") == nil)
        #expect(YouTubeVideoLink("https://youtube.com/watch?v=abcdefghijk%0A") == nil)
        #expect(!AppInfo.issues.absoluteString.contains("watch") && !AppInfo.diagnostics().contains("https:"))
    }

    @Test func parserFailureFlowsIntoSafeReport() throws {
        // 模拟视频下载器的错误，不访问网页、不读取浏览器 Cookie。
        let state = JobState(VideoJob(url: "https://www.youtube.com/watch?v=abcdefghijk",
                                      title: "private-title", site: "YouTube", stage: .preparing))
        state.recordDiagnostic("ERROR: [youtube] abcdefghijk: Sign in to confirm you’re not a bot")
        let failed = state.finish(ok: false)
        let message = try #require(failed.error)
        let time = Date()
        var h = Diagnostics.Recent()
        let previous = item("video", .running)
        var current = previous
        current.videoStage = nil
        current.status = .failed(message)
        h.update(previous: [previous], current: [current], now: time)
        let snapshot = h.snapshot([current], selectedID: current.id, now: time)
        let report = Diagnostics.report(snapshot, components: tools, selected: true, now: time)
        #expect(report.contains("下载请求未通过人机验证") && report.contains("解析视频信息"))
        #expect(!report.contains("private-title") && !report.contains("abcdefghijk") && !report.contains("代理节点"))
        if let folder = ProcessInfo.processInfo.environment["SHANDIAN_DIAGNOSTICS_CAPTURE"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("单条失败诊断-模拟.txt")
            try report.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    @Test func categoriesDoNotMisrepresentVerification() {
        for (message, category) in [
            ("Sign in to confirm your age", Diagnostics.Cause.age),
            ("YouTube 要求验证身份，闪电无法直接下载", .verification),
            ("此视频在当前地区不可用", .region),
            ("Private video", .privateVideo),
            ("HTTP Error 429", .limited),
            ("HTTP Error 403", .rejected),
            ("Connection reset by peer", .connection),
            ("No supported JavaScript runtime", .missingJS),
            ("分享站点自定义报错", .unknown)
        ] {
            #expect(Diagnostics.Cause.classify(message) == category)
        }
    }

    @Test func onlyConfirmedMissingComponentsOfferRepair() {
        for error in ["No supported JavaScript runtime", "ffmpeg not installed", "ffmpeg not found"] {
            #expect(Diagnostics.canRepair(JobState.readableError(error)))
        }
        for error in ["Sign in to confirm you're not a bot", "Sign in to confirm your age", "HTTP Error 429",
                      "HTTP Error 403", "challenge solving failed", "Video unavailable", "Private video",
                      "YouTube 播放器校验失败，请检查 JavaScript 运行环境和视频下载组件版本", "视频下载组件不可用，请重新安装应用后重试",
                      "YouTube requires verification. Shandian cannot download this video directly."] {
            #expect(!Diagnostics.canRepair(JobState.readableError(error)))
        }
    }

    @Test func cancellationsAndResolvedTasksAreNeverFailures() {
        let tracker = Diagnostics.Recent()
        let cancelled = ["下载已取消", "用户取消了下载", "Download canceled", "Cancelled", "The operation was cancelled."].map {
            item($0, .failed($0))
        }
        var rescinded = item("thunder", .failed(""))
        rescinded.thunderGone = .cancelled
        let items = cancelled + [rescinded, item("completed", .done), item("retrying", .running)]
        #expect(tracker.snapshot(items, now: now).isEmpty)
        for entry in items {
            #expect(tracker.snapshot(items, selectedID: entry.id, now: now).isEmpty)
        }
    }

    @Test func keepsOnlyRecentStampsOnActualFailedVideos() throws {
        var records = (0..<8).map { index in
            let start = VideoJob(url: "https://example.invalid/\(index)", title: "private", site: "YouTube", stage: .audio)
            var result = start
            result.state = .failed
            result.error = "HTTP Error 429"
            return Diagnostics.Context.recording(result, after: start, now: now.addingTimeInterval(-Double(index)))
        }
        Diagnostics.Context.prune(&records, now: now)
        #expect(records.compactMap(\.failureContext).count == 5)
        #expect(records[0].failureContext?.stage == .audio && records[7].failureContext == nil)
        var retry = records[0]
        retry.state = .running
        records[0] = Diagnostics.Context.recording(retry, after: records[0], now: now)
        #expect(records[0].failureContext == nil)
        records[1].state = .done
        records[2].error = "下载已取消"
        Diagnostics.Context.prune(&records, now: now)
        #expect(records.compactMap(\.failureContext).count == 2)
        Diagnostics.Context.prune(&records, now: now.addingTimeInterval(86400))
        #expect(records.compactMap(\.failureContext).isEmpty)
        let legacyBytes = try JSONEncoder().encode(records)
        #expect(!String(decoding: legacyBytes, as: UTF8.self).contains("failureContext"))
        #expect(try JSONDecoder().decode([VideoJob].self, from: legacyBytes).count == 8)
    }

    @MainActor @Test func reportAfterWritingAndReopeningRealVideoRecordFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("videos.json")
        var before = VideoRecordFile(url: file)
        _ = try before.load(VideoJob.self)
        let clock = Date()
        let running = VideoJob(url: "https://www.youtube.com/watch?v=abcdefghijk&token=redacted", title: "不输出片名",
                               site: "YouTube", createdAt: clock.addingTimeInterval(-90000), stage: .preparing)
        let state = JobState(running)
        state.recordDiagnostic("ERROR: [youtube] abcdefghijk: Sign in to confirm you’re not a bot")
        let failed = Diagnostics.Context.recording(state.finish(ok: false), after: running, now: clock)
        var records = [failed]
        for i in 0..<5 {
            records.append(VideoJob(url: "https://example.invalid/\(i)", title: "不输出完成记录", site: "Vimeo", state: .done))
        }
        #expect(try before.save(records))
        var after = VideoRecordFile(url: file)
        var restored = try after.load(VideoJob.self)
        Diagnostics.Context.prune(&restored, now: clock)
        #expect(restored.count == 6 && restored.compactMap(\.failureContext).count == 1)
        let rows = restored.map { DownloadStore.item(from: $0) }
        let tracker = Diagnostics.Recent()
        let failures = tracker.snapshot(rows, now: clock)
        #expect(failures.count == 1 && failures.first?.observed == true)
        #expect(failures.first?.stage == "解析视频信息" && failures.first?.cause == .bot)
        #expect(failures.first?.at == failed.failureContext?.at)
        restored[0].state = .done
        Diagnostics.Context.prune(&restored, now: clock)
        #expect(try after.save(restored))
        var next = VideoRecordFile(url: file)
        let resolved = try next.load(VideoJob.self).map { DownloadStore.item(from: $0) }
        #expect(tracker.snapshot(resolved, selectedID: failed.id.uuidString, now: clock).isEmpty)
        #expect(tracker.snapshot(resolved, now: clock).isEmpty)

        guard let path = ProcessInfo.processInfo.environment["SHANDIAN_DIAGNOSTICS_APP"] else { return }
        let candidate = try #require(Bundle(url: URL(fileURLWithPath: path)))
        let version = try #require(candidate.infoDictionary?["CFBundleShortVersionString"] as? String)
        let build = try #require(candidate.infoDictionary?["CFBundleVersion"] as? String)
        #expect(version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil)
        #expect(Int(build) != nil)
        let report = Diagnostics.report(failures, components: Diagnostics.Components.current(), now: clock, bundle: candidate)
        #expect(report.contains(version + "（" + build + "）") && report.contains("macOS"))
        #expect(report.contains("YouTube · 下载请求未通过人机验证") && report.contains("失败前阶段：解析视频信息"))
        for forbidden in ["Vimeo", "已完成", "Gopeed", "https:", "不输出", "abcdefghijk", "redacted", "/Users/", "Cookie"] {
            #expect(!report.contains(forbidden))
        }
        if let output = ProcessInfo.processInfo.environment["SHANDIAN_DIAGNOSTICS_CAPTURE"] {
            let url = URL(fileURLWithPath: output).appendingPathComponent("失败诊断-重开后模拟.txt")
            try report.write(to: url, atomically: true, encoding: .utf8)
            #expect(try String(contentsOf: url, encoding: .utf8) == report)
        }
    }

    @MainActor @Test func exportOnlyCopiesInstructionsOnExplicitRequest() throws {
        #expect(AppInfo.issues.absoluteString == "https://github.com/chenmozhe008/shandian-download/issues/new?template=macos-bug.yml")
        for present in [false, true] {
            var copied: [String] = []
            var shown = 0
            func choose(_ action: NSApplication.ModalResponse) {
                Diagnostics.finishExport(action, hasFailures: present, copy: { copied.append($0) }, reveal: { shown += 1 })
            }
            choose(.alertThirdButtonReturn)
            choose(.cancel)
            #expect(copied.isEmpty && shown == 0)
            choose(.alertFirstButtonReturn)
            #expect(copied.isEmpty && shown == 1)
            choose(.alertSecondButtonReturn)
            #expect(copied.count == 1 && shown == 2)
            let draft = copied[0]
            #expect(draft.contains("chenmozhe008/shandian-download"))
            #expect(draft.contains("只给我草稿确认") || draft.contains("draft only"))
            #expect(draft.contains("不要登录、上传或提交") || draft.contains("Do not sign in"))
            if !present { #expect(draft.contains("没有失败记录") || draft.contains("no failures")) }
            for privateField in ["https:", "file:", "/Users/", "Cookie", "token", "Bearer", "Gopeed", "私人片名"] {
                #expect(!draft.contains(privateField))
            }
        }
    }

    @MainActor static func check<V: View>(_ view: V, width: CGFloat, maxHeight: CGFloat, name: String) throws {
        let host = NSHostingView(rootView: view.frame(width: width).background(Theme.window).tint(Theme.tint))
        let size = host.fittingSize
        #expect(size.width == width && size.height > 20 && size.height < maxHeight)
        guard let folder = ProcessInfo.processInfo.environment["SHANDIAN_DIAGNOSTICS_CAPTURE"] else { return }
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: pixels)
        let data = try #require(pixels.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        window.contentView = nil
    }

    @MainActor @Test func feedbackViewsFitAndRender() throws {
        _ = NSApplication.shared
        for width in [278.0, 620.0] {
            for dark in [false,true] {
                let routes = FeedbackRoutes(hasRecentFailures: dark, export: {})
                try Self.check(routes.padding(12).environment(\.colorScheme, dark ? .dark : .light),
                               width: width, maxHeight: 420, name: "反馈入口-\(Int(width))-\(dark)")
            }
        }
        let video = try #require(YouTubeVideoLink("https://youtu.be/abcdeFGhijk"))
        let actions = VStack(alignment: .leading, spacing: 14) {
            ForEach([VideoRestriction.bot, .age, .privateVideo, .members, .login], id: \.self) { kind in
                YouTubeFailureHelp(restriction: kind, video: video, export: {})
            }
            ForEach(["No supported JavaScript runtime", "HTTP Error 429", "HTTP Error 403", "Connection timed out"], id: \.self) { error in
                let message = JobState.readableError(error)
                HStack(spacing: 8) {
                    Text(message).font(.system(size: 12.5)).foregroundStyle(Color(red: 0.72, green: 0.34, blue: 0.22))
                    VideoFailureAction(message: message, retry: {}, export: {})
                }
            }
        }.padding(12)
        try Self.check(actions, width: 530, maxHeight: 510, name: "失败操作对照")
        try Self.check(YouTubeFailureHelp(restriction: .bot, video: video, export: {}).padding(10),
                  width: 268, maxHeight: 120, name: "窄窗口验证提示")
    }
}
