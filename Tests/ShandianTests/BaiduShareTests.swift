import XCTest
@testable import Shandian

final class BaiduShareTests: XCTestCase {
    func testSharePagesKeepTheirAccessCodeAndShowGuidance() {
        let shares = [
            "https://pan.baidu.com/s/1testshare?pwd=abcd",
            "https://pan.baidu.com/share/init?surl=testshare",
            "https://pan.baidu.com/share/link?shareid=123&uk=456",
            "https://yun.baidu.com/s/1testshare"
        ]
        for share in shares {
            XCTAssertEqual(LinkKind.baiduShareURL(share)?.absoluteString, share)
            XCTAssertTrue(LinkKind.worthPopup(share))
        }
    }

    func testBaiduDirectLinksKeepTheirDownloadRoute() {
        let directLinks = [
            "https://d.pcs.baidu.com/rest/2.0/pcs/file?method=download&path=%2Ffile.zip",
            "https://example.baidupcs.com/file/test",
            "https://pan.baidu.com/files/test.zip"
        ]
        for link in directLinks {
            XCTAssertNil(LinkKind.baiduShareURL(link))
            XCTAssertEqual(LinkKind.of(link), .http)
            XCTAssertTrue(LinkKind.worthPopup(link))
        }
    }

    func testBaiduHomePageAndLookalikeHostsDoNotTriggerShareGuidance() {
        for link in [
            "https://pan.baidu.com/disk/main",
            "https://www.baidu.com/s?wd=test",
            "https://pan.baidu.com.example.org/s/1testshare",
            "https://pan.baidu.com@example.org/s/1testshare"
        ] {
            XCTAssertNil(LinkKind.baiduShareURL(link))
            XCTAssertFalse(LinkKind.worthPopup(link))
        }
    }

    func testPastingShareTextAndAnotherFileExtractsBothURLs() {
        let share = "https://pan.baidu.com/s/1testshare?pwd=abcd"
        let file = "https://example.org/file.zip"
        XCTAssertEqual(LinkKind.pastedLinks(from: "\(share) 提取码：abcd\n\(file)"), [share, file])
        XCTAssertEqual(LinkKind.pastedLinks(from: "链接：\(share)\n提取码：abcd"), [share])
    }

    func testPastedBaiduSharesCarryTheirOwnAccessCodes() {
        let first = "https://pan.baidu.com/s/1test"
        let second = "https://pan.baidu.com/s/2test?pwd=5678"
        let direct = "https://example.org/test.zip"
        let pasted = "链接：\(first) 提取码：aB12\n\(second) 提取码：old1\n\(direct) 提取码：zZ89"
        XCTAssertEqual(LinkKind.pastedLinks(from: pasted), [first + "?pwd=aB12", second, direct])
    }

    @MainActor
    func testOfficialDownloaderArgumentsKeepShareCodeAndSeparateDestination() {
        let share = URL(string: "https://pan.baidu.com/s/test?pwd=aB12")!
        let destination = URL(fileURLWithPath: "/tmp/百度网盘 测试", isDirectory: true)
        let id = UUID()
        XCTAssertEqual(BaiduDownloads.arguments(share: share, local: destination, id: id), [
            "download", share.absoluteString, destination.path + "/", "-t", "Shandian/\(id.uuidString)", "--no-check-update", "--json"
        ])
    }

    func testFinishedFileKeepsItsNameWithoutReplacingExistingDownload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let stage = root.appendingPathComponent(".stage")
        let content = Data([0x01, 0x02, 0x03])
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = root.appendingPathComponent("sample.zip")
        try Data([0x04]).write(to: existing)
        try content.write(to: stage.appendingPathComponent("sample.zip"))

        let result = try BaiduDownloads.commit(staging: stage, to: root)

        XCTAssertEqual(result.file.lastPathComponent, "sample (2).zip")
        XCTAssertEqual(result.bytes, 3)
        XCTAssertEqual(try Data(contentsOf: result.file), content)
        XCTAssertEqual(try Data(contentsOf: existing), Data([0x04]))
    }

    @MainActor
    func testCLIDownloadBecomesCompletedAndKeepsCodeOutOfHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("bdpan")
        let fixture = """
        #!/bin/sh
        if [ "$1" = rm ]; then
            cmp "$(dirname "$0")/transfer-path" - <<EOF || exit 1
        $2
        EOF
            [ "$3" = --force ] && [ -f "$(dirname "$0")/sample.txt" ] || exit 1
            touch "$(dirname "$0")/cleaned"
            printf '%s' '{"status":"ok"}'
            exit 0
        fi
        if [ "$1" = transfer ] && [ "$2" = list ]; then
            printf '%s' '{"has_more":false,"items":[{"name":"sample.txt","size":20,"is_dir":false}]}'
            exit 0
        fi
        [ "$1" = download ] && [ "$2" = "https://pan.baidu.com/s/test?pwd=aB12" ] || exit 1
        printf '%s\n' "$5" > "$(dirname "$0")/transfer-path"
        printf 'downloaded' > "${3}sample.txt.part"
        while [ ! -f "${3}../finish" ]; do sleep 0.05; done
        printf 'downloaded' >> "${3}sample.txt.part"
        mv "${3}sample.txt.part" "${3}sample.txt"
        printf '%s' '{"code":0}'
        """
        try Data(fixture.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let storage = root.appendingPathComponent("history.json")
        let store = BaiduDownloads(storage: storage)
        defer { store.shutdown() }

        store.start(share: URL(string: "https://pan.baidu.com/s/test?pwd=aB12")!, directory: root, executable: helper, cleanCloudCopy: true)
        let id = try XCTUnwrap(store.items.first?.id)
        let partial = root.appendingPathComponent(".shandian-baidu-\(id)/sample.txt.part")
        for _ in 0..<400 where store.items.first?.total != 20 || !FileManager.default.fileExists(atPath: partial.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        let sampledAt = ProcessInfo.processInfo.systemUptime + 1
        store.refreshProgress(now: sampledAt)
        XCTAssertEqual(store.items.first?.status, .running)
        XCTAssertEqual(store.items.first?.title, "sample.txt")
        XCTAssertEqual(store.items.first?.downloaded, 10)
        XCTAssertEqual(store.items.first?.total, 20)
        XCTAssertEqual(store.items.first?.progress, 0.5)
        XCTAssertGreaterThan(store.items.first?.avgSpeed ?? 0, 0)
        store.refreshProgress(now: sampledAt + 1)
        XCTAssertGreaterThan(store.items.first?.avgSpeed ?? 0, 0)
        store.refreshProgress(now: sampledAt + 5)
        XCTAssertEqual(store.items.first?.avgSpeed, 0)

        try Data().write(to: root.appendingPathComponent("finish"))
        let cleaned = root.appendingPathComponent("cleaned")
        for _ in 0..<400 where store.items.first?.cleanupNotice != L("网盘转存已清理") {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: cleaned.path))
        XCTAssertEqual(store.items.first?.status, .done)
        XCTAssertEqual(store.items.first?.file, root.appendingPathComponent("sample.txt"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("sample.txt"), encoding: .utf8), "downloadeddownloaded")
        XCTAssertFalse(try String(contentsOf: storage, encoding: .utf8).contains("aB12"))
        XCTAssertEqual(BaiduDownloads(storage: storage).items.first?.status, .done)
        XCTAssertEqual(BaiduDownloads(storage: storage).items.first?.cleanupNotice, L("网盘转存已清理"))
    }

    @MainActor
    func testRetryAfterRestartReusesVerifiedFilesAndTracksCleanupFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("bdpan")
        let fixture = #"""
        #!/bin/sh
        root="$(dirname "$0")"
        if [ "$1" = transfer ] && [ "$2" = list ]; then
            printf '%s' '{"has_more":false,"items":[{"name":"first.txt","size":5,"is_dir":false},{"name":"second.txt","size":5,"is_dir":false}]}'
        elif [ "$1" = ls ]; then
            [ "$2" = "$(cat "$root/transfer-path")" ] || exit 1
            second_md5=7d793037a0760186574b0282f2f435e7
            [ ! -f "$root/missing-proof" ] || second_md5=""
            printf '[{"path":"/apps/bdpan/%s/first.txt","size":5,"md5":"5d41402abc4b2a76b9719d911017c592","isdir":false},{"path":"/apps/bdpan/%s/second.txt","size":5,"md5":"%s","isdir":false}]' "$2" "$2" "$second_md5"
        elif [ "$1" = download ] && [ "$2" = "https://pan.baidu.com/s/test?pwd=aB12" ]; then
            [ ! -f "$root/transfer-path" ] || exit 1
            printf '%s' "$5" > "$root/transfer-path"
            printf 'hello' > "${3}first.txt"
            printf 'wrong' > "${3}second.txt"
            printf 'wo' > "${3}second.txt.part"
            while [ ! -f "$root/release-first-download" ]; do sleep 0.05; done
            printf '%s' '{"code":1,"error":"interrupted"}'
        elif [ "$1" = download ]; then
            [ "$2" = "$(cat "$root/transfer-path")/second.txt" ] || exit 1
            printf 'world' > "$3"
            printf '%s' '{"code":0}'
        elif [ "$1" = rm ]; then
            exit 1
        else
            exit 1
        fi
        """#
        try Data(fixture.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let storage = root.appendingPathComponent("history.json")
        let share = URL(string: "https://pan.baidu.com/s/test?pwd=aB12")!
        let original = BaiduDownloads(storage: storage)
        defer { original.shutdown() }
        original.start(share: share, directory: root, executable: helper, cleanCloudCopy: true)
        let id = try XCTUnwrap(original.items.first?.id)
        let staging = root.appendingPathComponent(".shandian-baidu-\(id)")
        for _ in 0..<80 where original.items.first?.total != 10 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(original.items.first?.total, 10)
        try Data().write(to: root.appendingPathComponent("release-first-download"))
        for _ in 0..<120 where original.items.first?.status == .running {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(try String(contentsOf: staging.appendingPathComponent("second.txt.part"), encoding: .utf8), "wo")

        let reopened = BaiduDownloads(storage: storage)
        defer { reopened.shutdown() }
        let taskID = try XCTUnwrap(UUID(uuidString: id))
        let missingProof = root.appendingPathComponent("missing-proof")
        try Data().write(to: missingProof)
        reopened.retry(taskID, executable: helper)
        for _ in 0..<120 where reopened.items.first?.status == .running {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(try String(contentsOf: staging.appendingPathComponent("second.txt.part"), encoding: .utf8), "wo")
        try FileManager.default.removeItem(at: missingProof)
        let cloudPath = try String(contentsOf: root.appendingPathComponent("transfer-path"), encoding: .utf8)
        let notice = String(format: L("网盘转存目录可在「我的应用数据 → bdpan → %@」手动清理。"), cloudPath)
        reopened.retry(taskID, executable: helper)
        for _ in 0..<120 where reopened.items.first?.cleanupNotice != notice {
            try await Task.sleep(for: .milliseconds(25))
        }
        let completed = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(completed.id, id)
        XCTAssertEqual(completed.status, .done)
        let folder = try XCTUnwrap(completed.file)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)), ["first.txt", "second.txt"])
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("first.txt"), encoding: .utf8), "hello")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("second.txt"), encoding: .utf8), "world")
        XCTAssertEqual(BaiduDownloads(storage: storage).items.first?.cleanupNotice, notice)
    }

    @MainActor
    func testCLIFailureWithZeroExitAndPartialFileStaysFailed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("bdpan")
        let fixture = """
        #!/bin/sh
        if [ "$1" = rm ]; then touch "$(dirname "$0")/unexpected-cleanup"; exit 1; fi
        [ "$1" = download ] || exit 1
        printf 'partial' > "${3}sample.txt"
        printf '%s' '{"code":1,"error":"errno=13002, msg=share link is expired"}'
        """
        try Data(fixture.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let storage = root.appendingPathComponent("history.json")
        let store = BaiduDownloads(storage: storage)

        store.start(share: URL(string: "https://pan.baidu.com/s/test?pwd=aB12")!, directory: root, executable: helper, cleanCloudCopy: true)
        for _ in 0..<40 where store.items.first?.status == .running {
            try await Task.sleep(for: .milliseconds(25))
        }

        let expected = Item.Status.failed(L("百度网盘分享已过期，请向分享者索取新链接。"))
        XCTAssertEqual(store.items.first?.status, expected)
        XCTAssertEqual(BaiduDownloads(storage: storage).items.first?.status, expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("sample.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected-cleanup").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".shandian-baidu-") })
    }

    @MainActor
    func testBaiduShareURLAndArgumentsStripBrowserListFragment() {
        let raw = "https://pan.baidu.com/s/11sYM1cri4rjEHfW9SwKVKg?pwd=hpyr#list/path=%2F&vmode=list"
        let cleaned = LinkKind.baiduShareURL(raw)
        XCTAssertEqual(cleaned?.absoluteString, "https://pan.baidu.com/s/11sYM1cri4rjEHfW9SwKVKg?pwd=hpyr")

        let direct = URL(string: raw)!
        let args = BaiduDownloads.arguments(share: direct, local: URL(fileURLWithPath: "/tmp/out"), id: UUID())
        XCTAssertEqual(args[1], "https://pan.baidu.com/s/11sYM1cri4rjEHfW9SwKVKg?pwd=hpyr")
    }

    @MainActor
    func testRetrySucceedsWhenCloudListingReturnsObfuscatedOrMismatchedMD5ForFreshCandidate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("bdpan")
        let fixture = #"""
        #!/bin/sh
        root="$(dirname "$0")"
        if [ "$1" = transfer ] && [ "$2" = list ]; then
            sleep 0.25
            printf '%s' '{"has_more":false,"items":[{"name":"clip.mp4","size":9,"is_dir":false}]}'
        elif [ "$1" = ls ]; then
            [ "$2" = "$(cat "$root/transfer-path")" ] || exit 1
            # Use a valid-length 32-char obfuscated server md5 that decodes to a different hex than "video1234"
            printf '[{"path":"/apps/bdpan/%s/clip.mp4","size":9,"md5":"189abf57dpf457acaced2382abc3c7a9","isdir":false}]' "$2"
        elif [ "$1" = download ] && [ "$2" = "https://pan.baidu.com/s/test?pwd=aB12" ]; then
            printf '%s' "$5" > "$root/transfer-path"
            printf 'part' > "${3}clip.mp4"
            printf '%s' '{"code":1,"error":"interrupted"}'
        elif [ "$1" = download ]; then
            [ "$2" = "$(cat "$root/transfer-path")/clip.mp4" ] || exit 1
            printf 'video1234' > "$3"
            printf '%s' '{"code":0}'
        elif [ "$1" = rm ]; then
            printf '%s' '{"status":"ok"}'
        else
            exit 1
        fi
        """#
        try Data(fixture.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let storage = root.appendingPathComponent("history.json")
        let share = URL(string: "https://pan.baidu.com/s/test?pwd=aB12")!
        let store = BaiduDownloads(storage: storage)
        defer { store.shutdown() }

        store.start(share: share, directory: root, executable: helper, cleanCloudCopy: true)
        for _ in 0..<120 where store.items.first?.status == .running {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard case .failed = store.items.first?.status else {
            return XCTFail("Expected initial share download failure before retry")
        }

        let taskID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(store.items.first?.id)))
        let transferPathFile = root.appendingPathComponent("transfer-path")
        let originalTransfer = try String(contentsOf: transferPathFile, encoding: .utf8)
        XCTAssertEqual(store.items.first?.downloaded, 4)
        store.retry(taskID, executable: helper)
        for _ in 0..<120 where store.items.first?.status == .running || store.items.first?.cleanupNotice == L("正在清理网盘转存") {
            try await Task.sleep(for: .milliseconds(25))
        }

        let completed = try XCTUnwrap(store.items.first)
        XCTAssertEqual(completed.status, .done)
        XCTAssertEqual(completed.file, root.appendingPathComponent("clip.mp4"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("clip.mp4"), encoding: .utf8), "video1234")
        XCTAssertEqual(try String(contentsOf: transferPathFile, encoding: .utf8), originalTransfer)
    }

    @MainActor
    func testSelectiveDownloadTransfersAndDownloadsOnlyChosenFSIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("bdpan")
        let fixture = #"""
        #!/bin/sh
        root="$(dirname "$0")"
        if [ "$1" = transfer ] && [ "$2" = select ]; then
            echo "$*" > "$root/select-args"
            transfer_dir=""
            fsid=""
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -d) transfer_dir="$2"; shift 2 ;;
                    --fsid) fsid="$2"; shift 2 ;;
                    *) shift ;;
                esac
            done
            [ "$fsid" = "2002" ] || { printf '{"code":1,"error":"wrong fsid"}' ; exit 1; }
            printf '%s' "$transfer_dir" > "$root/transfer-path"
            printf '{"status":"submitted","selected_count":1}'
        elif [ "$1" = ls ]; then
            [ "$2" = "$(cat "$root/transfer-path")" ] || exit 1
            printf '[{"path":"/apps/bdpan/%s/part2.mp4","size":9,"md5":"189abf57dpf457acaced2382abc3c7a9","isdir":false}]' "$2"
        elif [ "$1" = download ]; then
            [ "$2" = "$(cat "$root/transfer-path")/part2.mp4" ] || exit 1
            printf 'video5678' > "$3"
            printf '{"code":0}'
        elif [ "$1" = rm ]; then
            [ "$2" = "$(cat "$root/transfer-path")" ] || exit 1
            touch "$root/cleaned"
            printf '{"status":"ok"}'
        else
            exit 1
        fi
        """#
        try Data(fixture.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let storage = root.appendingPathComponent("history.json")
        let share = URL(string: "https://pan.baidu.com/s/1selective?pwd=aB12")!
        let store = BaiduDownloads(storage: storage)
        defer { store.shutdown() }

        store.start(share: share, directory: root, executable: helper, cleanCloudCopy: true,
                    knownTitle: "part2.mp4", knownTotalBytes: 9, selectedFSIDs: ["2002"])
        for _ in 0..<120 where store.items.first?.status == .running || store.items.first?.cleanupNotice == L("正在清理网盘转存") {
            try await Task.sleep(for: .milliseconds(25))
        }

        let completed = try XCTUnwrap(store.items.first)
        XCTAssertEqual(completed.status, .done)
        XCTAssertEqual(completed.file, root.appendingPathComponent("part2.mp4"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("part2.mp4"), encoding: .utf8), "video5678")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("cleaned").path))
    }

    func testXunleiShareIsRecognizedAndHomePageDoesNotPopupAsDirectLink() {
        let share = "https://pan.xunlei.com/s/VOx5JWDWdgTCPIXSqUEPOlmkA1?pwd=wt54"
        XCTAssertEqual(LinkKind.xunleiShareURL(share)?.absoluteString, share)
        XCTAssertEqual(URL(string: share).flatMap(LinkKind.sharePasscode), "wt54")
        XCTAssertFalse(LinkKind.worthPopup(share))
        XCTAssertFalse(LinkKind.worthPopup("https://pan.xunlei.com/home"))
    }
}
