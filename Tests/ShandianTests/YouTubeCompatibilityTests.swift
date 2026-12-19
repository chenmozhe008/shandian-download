import Foundation
import AppKit
import Testing
@testable import Shandian

struct YouTubeCompatibilityTests {
    private func run(_ executable: URL, into directory: URL, subtitles: Bool, live: Bool = false, coldDeno: String? = nil, testLink: String? = nil) async throws -> VideoJob {
        let forcedDeno = coldDeno ?? ProcessInfo.processInfo.environment["SHANDIAN_CC_TEST_DENO"]
        let runner = VideoSiteRunner(downloader: { executable.path }, prepareRuntime: { needsJS in
            guard live else { return nil } // 模拟故障时不触发组件下载
            if let forcedDeno { return MediaRuntime.selectRuntime(deno: [forcedDeno], node: []) }
            return MediaRuntime.prepareForDownload(needsJS: needsJS)
        }, ffmpegPath: { coldDeno == nil ? MediaRuntime.ffmpegPath : nil })
        let link = live ? "https://www.youtube.com/watch?v=YE7VzlLtp-4" : (testLink ?? "https://www.youtube.com/watch?v=abcdefghijk")
        let options = VideoOptions(maxHeight: 360).forSingleVideoSubtitles(subtitles ? .original : .none, allowed: true, downloadable: true)
        let job = VideoJob(url: link, title: link, site: "YouTube", options: options)
        let (updates, continuation) = AsyncStream<VideoJob>.makeStream(bufferingPolicy: .bufferingNewest(3))
        let timer = Task {
            try? await Task.sleep(for: .seconds(live ? 130 : 12))
            if !Task.isCancelled { runner.cancel(job.id); continuation.finish() }
        }
        defer { timer.cancel(); runner.cancel(job.id) }
        var config = SubtitlePolishConfig()
        config.aiEnabled = false
        runner.start(job, into: directory, subtitleConfig: config) { continuation.yield($0) }
        for await result in updates where result.state != .running { return result }
        throw CocoaError(.fileReadUnknown)
    }

    @Test func verifyRequests() async throws {
        for (error, expected) in [
            ("Sign in to confirm you're not a bot", 1),
            ("Sign in to confirm your age", 1),
            ("HTTP Error 429: Too Many Requests", 1),
            ("HTTP Error 429: Sign in to confirm you're not a bot", 1),
            ("Unable to download video data: HTTP Error 403: members-only", 1),
            ("Login required. Connection reset by peer", 1),
            ("Sign in to watch this video", 1),
            ("This video is unavailable", 1),
            ("Private video. Sign in if you have been granted access.", 1),
            ("HTTP Error 403: Forbidden", 1),
            ("Unable to download video data: HTTP Error 403: Forbidden", 2),
            ("Video unavailable. This video is not available in your country", 1),
            ("Connection reset by peer", 2),
            ("Unable to download subtitles: service unavailable", 2)
        ] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("视频 测试 " + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let binary = dir.appendingPathComponent("模拟 yt-dlp")
            let stub = """
            #!/bin/sh
            echo 1 >> "$0.count"
            echo "ERROR: [youtube] \(error)" >&2
            exit 1
            """
            try Data(stub.utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            let result = try await run(binary, into: dir, subtitles: true)
            #expect(result.state == .failed)
            let calls = try String(contentsOfFile: binary.path + ".count", encoding: .utf8).split(separator: "\n").count
            #expect(calls == expected, "错误：\(error)")
        }
    }

    @Test func runtimeCompatibility() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("组件 测试 " + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func stub(_ version: String, status: Int = 0) throws -> String {
            let file = dir.appendingPathComponent(UUID().uuidString)
            let data = Data("#!/bin/sh\necho '\(version)'\nexit \(status)\n".utf8)
            try data.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file.path
        }
        let oldNode = try stub("v20.19.0"), oldDeno = try stub("deno 2.2.9")
        let node = try stub("v22.0.0"), deno = try stub("deno 2.3.0 (stable, release, aarch64-apple-darwin)")
        let broken = try stub("deno 3.0.0", status: 1), unknown = try stub("unexpected")
        #expect(MediaRuntime.selectRuntime(deno: [broken, oldDeno], node: [unknown, oldNode]) == nil)
        #expect(MediaRuntime.selectRuntime(deno: [oldDeno], node: [oldNode, node]) == "node:" + node)
        #expect(MediaRuntime.selectRuntime(deno: [oldDeno, deno], node: [node]) == "deno:" + deno)
        #expect(!MediaRuntime.installDenoArchive(URL(fileURLWithPath: oldNode), into: dir))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("deno").path))
    }

    @Test func errorsRemainDistinct() {
        let age = JobState.readableError("Sign in to confirm your age")
        let verify = JobState.readableError("Sign in to confirm you're not a bot")
        let geo = JobState.readableError("Video unavailable. This video is not available in your country")
        #expect(age == L("此视频有年龄限制，请在 YouTube 确认年龄"))
        #expect(geo == L("此视频在当前地区不可用"))
        #expect(verify == L("YouTube 拒绝了这次下载验证"))
        #expect(VideoSiteRunner.temporaryCookieFile(["Cookie": "test=mock"], for: "https://www.youtube.com/watch?v=abcdefghijk") == nil)
    }

    @MainActor @Test func verifiedSingleVideoLinksKeepCaseAndRejectAmbiguity() throws {
        let id = "aBcDeF_-123"
        let canonical = "https://www.youtube.com/watch?v=" + id
        for url in [canonical + "&list=RDMMexample&index=6&authuser=3&si=secret#t=17",
                    "http://m.youtube.com/watch?index=2&v=" + id,
                    "https://youtu.be/" + id + "?si=secret", "https://youtube.com/watch/?v=" + id] {
            let link = try #require(YouTubeVideoLink(url))
            #expect(link.officialURL.absoluteString == canonical && link.downloadInput == canonical)
            #expect(VideoSiteRunner.youtubeVideoID(url) == id)
            #expect(DownloadStore.linkKey(url) == DownloadStore.linkKey(canonical))
            #expect(DownloadStore.linkKey(url) != DownloadStore.linkKey(canonical.lowercased()))
            #expect(DownloadStore.displayName(url) == L("YouTube 视频"))
        }
        for url in ["https://youtube.com/live/" + id, "https://youtube.com/shorts/" + id + "?si=secret",
                    "https://youtube.com/embed/" + id, "https://music.youtube.com/watch?v=" + id] {
            let link = try #require(YouTubeVideoLink(url))
            #expect(link.officialURL.absoluteString == canonical)
            #expect(link.downloadInput == url)
            #expect(VideoSiteRunner.isSingleVideoSubtitleTarget(url))
        }
        for url in ["https://youtube.com/playlist?list=example&v=" + id, "https://youtube.com/channel/C?v=" + id,
                    "https://youtube.com/redirect?v=" + id, "https://evil.invalid@youtube.com/watch?v=" + id,
                    "https://youtube.com@evil.invalid/watch?v=" + id, "https://youtube.com.evil.invalid/watch?v=" + id,
                    "https://youtube.com:555/watch?v=" + id, "https://youtu.be/" + id + "/another",
                    "ftp://youtube.com/watch?v=" + id, canonical + "&v=abcdefghijk", canonical + "%0A",
                    "https://youtube.com/shorts/" + id + "?v=abcdefghijk"] {
            #expect(YouTubeVideoLink(url) == nil, "\(url)")
        }
        #expect(VideoSiteRunner.siteName("https://notyoutube.com/watch?v=" + id) != "YouTube")
    }

    @Test func downloaderReceivesJustTheCanonicalVideo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("视频编号 " + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("模拟组件")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" >> "$0.args"
        echo "ERROR: [youtube] Sign in to confirm you’re not a bot" >&2
        echo "ERROR: unable to download video data: HTTP Error 403" >&2
        exit 1
        """
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let canonical = "https://www.youtube.com/watch?v=aBcDeF_-123"
        for subtitles in [true, false] {
            let result = try await run(binary, into: dir, subtitles: subtitles,
                                       testLink: canonical + "&index=6&list=RDMMexample&authuser=1&si=secret")
            #expect(result.error == L("YouTube 拒绝了这次下载验证"))
        }
        let args = try String(contentsOfFile: binary.path + ".args", encoding: .utf8)
        let lines = args.split(separator: "\n")
        #expect(lines.filter { $0 == canonical }.count == 2)
        #expect(lines.filter { $0 == "--no-playlist" }.count == 2)
        for forbidden in ["index=", "list=", "authuser", "secret", "--cookies"] { #expect(!args.contains(forbidden)) }
    }

    @Test func concreteRestrictionsWinAndNeverTriggerAnAutomaticRetry() throws {
        let bot = "Sign in to confirm you’re not a bot"
        for (raw, category, offersOpen) in [
            ("\(bot). Sign in to confirm your age", Diagnostics.Cause.age, true),
            ("\(bot). Private video. HTTP Error 403", .privateVideo, true),
            ("Join this channel. HTTP Error 403: Forbidden", .members, true),
            ("HTTP Error 429: Too Many Requests. \(bot)", .limited, false),
            ("\(bot). HTTP Error 403: Forbidden", .bot, true),
            ("[youtube] ddDrMvzzFOo: \(bot)", .bot, true),
            ("Sign in to watch this video", .login, true),
            ("Sign in to confirm", .verification, true),
            ("Video unavailable. This video is not available in your country", .region, false),
            ("This video is DRM protected", .protected, false)
        ] {
            let state = JobState(VideoJob(url: "https://youtu.be/abcdefghijk", title: "", site: "YouTube"))
            state.recordDiagnostic("ERROR: [youtube] " + raw)
            state.recordDiagnostic("ERROR: unable to download video data: HTTP Error 403")
            let message = try #require(state.finish(ok: false).error)
            #expect(Diagnostics.Cause.classify(raw) == category && Diagnostics.Cause.classify(message) == category)
            #expect(VideoRestriction.match(message)?.offersOriginal == offersOpen)
            #expect(!state.shouldRetryYouTube && !state.canFallBackAfterMetadataFailure)
            #expect(!message.contains("代理") && !Diagnostics.canRepair(message))
            state.beginRetry()
            state.recordDiagnostic("ERROR: Connection reset by peer")
            #expect(state.shouldRetryYouTube)
        }
        for (raw, category) in [("HTTP Error 403", Diagnostics.Cause.rejected), ("HTTP Error 401", .rejected),
                                ("Connection reset by peer", .connection), ("Video unavailable", .unavailable)] {
            let message = JobState.readableError(raw)
            #expect(Diagnostics.Cause.classify(message) == category)
            #expect(VideoRestriction.match(message) == nil && !message.contains("登录") && !message.contains("代理"))
        }
        #expect(!JobState.readableError("Private video", youtube: false).contains("YouTube"))
    }

    @Test func localizedMessagesKeepTheSameDiagnosticAndButtons() throws {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/en.lproj/Localizable.strings")
        let bytes = try Data(contentsOf: resources)
        let table = try #require(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: String])
        for issue in [VideoRestriction.age, .privateVideo, .members, .region, .protected, .limited, .bot, .login, .verification] {
            let translated = try #require(table[issue.message])
            #expect(VideoRestriction.match(translated) == issue)
            #expect(Diagnostics.Cause.classify(translated) == Diagnostics.Cause.classify(issue.message))
            #expect(!Diagnostics.canRepair(translated))
        }
        for raw in ["HTTP Error 403", "Connection reset by peer", "Video unavailable"] {
            let localized = try #require(table[JobState.readableError(raw)])
            #expect(VideoRestriction.match(localized) == nil)
            #expect(Diagnostics.Cause.classify(localized) == Diagnostics.Cause.classify(JobState.readableError(raw)))
        }
    }

    @MainActor @Test func oldBroadErrorDoesNotBlameProxyOrInventANewCause() throws {
        let raw = "https://youtube.com/watch?v=abcdefghijk"
        var old = VideoJob(url: raw, title: raw, site: "YouTube", state: .failed)
        old.error = "YouTube 需要验证身份，请检查代理节点或换一条线路后重试"
        let row = DownloadStore.item(from: old)
        let error = try #require(Diagnostics.failureMessage(for: row))
        #expect(!error.contains("代理") && Diagnostics.Cause.classify(error) == .verification)
        #expect(old.error?.contains("代理") == true && row.title != "watch")
    }

    // 仅显式指定测试二进制与独立输出目录时，用 Blender Foundation 开放电影实测。失败不能当跳过。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_CC_TEST_DIR"] != nil))
    func ccVideo() async throws {
        let env = ProcessInfo.processInfo.environment
        let dest = try #require(env["SHANDIAN_CC_TEST_DIR"])
        let bin = try #require(env["SHANDIAN_CC_TEST_BIN"])
        if let deno = env["SHANDIAN_CC_TEST_DENO"] {
            try #require(MediaRuntime.selectRuntime(deno: [deno], node: []) != nil)
            try #require(MediaRuntime.validDenoArchive(URL(fileURLWithPath: deno + ".zip")))
        }
        let dir = URL(fileURLWithPath: dest)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let result = try await run(URL(fileURLWithPath: bin), into: dir, subtitles: false, live: true)
        #expect(result.state == .done, "视频未下载：\(result.error ?? "未知")")
        #expect(result.downloaded > 0)
        #expect(result.title.contains("Big Buck Bunny"))
        #expect(result.error == nil)
        try await checkPublicVideoUI(result)
    }

    @MainActor private func checkPublicVideoUI(_ result: VideoJob) throws {
        _ = NSApplication.shared
        let store = DownloadStore(startServices: false)
        let model = NewTaskModel(links: [result.url], headers: [:], name: result.title, store: store)
        model.dir = URL(fileURLWithPath: "/Users/Shared")
        #expect(model.kind == .videoSite && model.downloadButtonTitle == L("立即下载"))
        let completed = DownloadStore.item(from: result)
        #expect(completed.status == .done && Diagnostics.failureMessage(for: completed) == nil)
        try FailureDiagnosticsTests.check(NewTaskView(model: model), width: 560, maxHeight: 620, name: "普通视频-新建")
        try FailureDiagnosticsTests.check(TaskRow(store: store, item: completed), width: 880, maxHeight: 200, name: "普通视频-完成")
    }

    // 显式指定隔离目录才运行。默认走真实安装；设置 ARCHIVE 时只替换网络下载步骤。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_CC_COLD_DIR"] != nil))
    func coldStartWithoutFFmpeg() async throws {
        let env = ProcessInfo.processInfo.environment
        let command = try #require(env["SHANDIAN_CC_TEST_BIN"])
        let root = try #require(env["SHANDIAN_CC_COLD_DIR"])
        let dir = URL(fileURLWithPath: root).appendingPathComponent("冷启动 " + UUID().uuidString)
        let tools = dir.appendingPathComponent("bin")
        let deno = tools.appendingPathComponent("deno").path
        let fm = FileManager.default
        try fm.createDirectory(at: tools, withIntermediateDirectories: true)
        try #require(MediaRuntime.selectRuntime(deno: [deno], node: []) == nil)
        if let archive = env["SHANDIAN_CC_DENO_ARCHIVE"] {
            try #require(MediaRuntime.installDenoArchive(URL(fileURLWithPath: archive), into: tools))
        } else {
            let installed = await MediaRuntime.installDeno(into: tools)
            try #require(installed)
        }
        try #require(MediaRuntime.selectRuntime(deno: [deno], node: []) == "deno:" + deno)
        #expect(try fm.contentsOfDirectory(atPath: tools.path) == ["deno"])

        // 下载器仅看到系统 PATH；如果实际参数要求 FFmpeg、没有选中合并流或组件泄漏，测试直接失败。
        let launcher = dir.appendingPathComponent("视频组件")
        let script = """
        #!/bin/sh
        export PATH=/usr/bin:/bin
        export HOME="$(dirname "$0")"
        export XDG_CACHE_HOME="$HOME/cache"
        if command -v ffmpeg || command -v ffprobe || command -v node || command -v deno; then exit 90; fi
        for arg do
          case "$arg" in
            --ffmpeg-location|--merge-output-format|--embed-subs|--cookies|--cookies-from-browser) exit 91 ;;
          esac
        done
        exec "$SHANDIAN_CC_TEST_BIN" --no-cache-dir --print-to-file 'before_dl:%(format_id)s' "$HOME/format.txt" "$@"
        """
        try #require(fm.isExecutableFile(atPath: command))
        try Data(script.utf8).write(to: launcher)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let result = try await run(launcher, into: dir, subtitles: false, live: true, coldDeno: deno)
        try #require(result.state == .done, "单文件下载失败：\(result.error ?? "未知")")
        let path = try #require(result.filePath)
        let bytes = try URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]).fileSize
        let format = try String(contentsOf: dir.appendingPathComponent("format.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!format.isEmpty && !format.contains("+"))
        #expect(result.downloaded > 0 && result.downloaded == Int64(bytes ?? 0))
        #expect(result.title.contains("Big Buck Bunny"))
        print("Deno 安装后复检通过；无 FFmpeg 下载格式 \(format)，实存 \(bytes ?? 0) 字节")
    }

    @Test func sslUnexpectedEOFRetriesWithIPv4AndClassifiesAsConnection() async throws {
        let raw = "[youtube] E8gmARGvPlI: Unable to download API page: [SSL: UNEXPECTED_EOF_WHILE_READING] EOF occurred in violation of protocol"
        #expect(YtDlp.isConnectionError(raw))
        #expect(JobState.readableError(raw) == L("连接 YouTube 失败，请稍后重试"))
        #expect(Diagnostics.Cause.classify(raw) == .connection)
        #expect(Diagnostics.Cause.classify(raw).code == "NET-04")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ssl-retry-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("模拟 yt-dlp")
        let stub = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "$0.args"
        echo "ERROR: \(raw)" >&2
        exit 1
        """
        try Data(stub.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let result = try await run(binary, into: dir, subtitles: false)
        #expect(result.state == .failed)
        #expect(result.error == L("连接 YouTube 失败，请稍后重试"))
        let lines = try String(contentsOfFile: binary.path + ".args", encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(!lines[0].contains("--force-ipv4"))
        #expect(lines[1].contains("--force-ipv4"))
    }
}
