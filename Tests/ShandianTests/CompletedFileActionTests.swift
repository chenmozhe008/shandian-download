import Foundation
import Testing
@testable import Shandian

struct CompletedFileActionTests {
    @Test func mediaAndDocumentsOpenDirectly() {
        let samples = [
            "/tmp/movie.mp4",
            "/tmp/song.FLAC",
            "/tmp/photo.png",
            "/tmp/manual.pdf",
            "/tmp/notes.md",
            "/tmp/report.docx"
        ]
        for path in samples {
            #expect(CompletedFileAction.mode(for: URL(fileURLWithPath: path), isDirectory: false) == .openDefault)
        }
    }

    @Test func installersAndDiskImagesUseInstallerMode() {
        let samples = [
            ("/tmp/App-1.0.dmg", false),
            ("/tmp/Tool.DMG", false),
            ("/tmp/Installer.pkg", true),
            ("/tmp/Suite.mpkg", true),
            ("/tmp/System.iso", false)
        ]
        for (path, isDir) in samples {
            #expect(CompletedFileAction.mode(for: URL(fileURLWithPath: path), isDirectory: isDir) == .openInstaller)
        }
    }

    @Test func archivesRevealInFinder() {
        let samples = [
            "/tmp/release.zip",
            "/tmp/pack.RAR",
            "/tmp/backup.7z",
            "/tmp/source.tar.gz",
            "/tmp/bundle.tgz"
        ]
        for path in samples {
            #expect(CompletedFileAction.mode(for: URL(fileURLWithPath: path), isDirectory: false) == .revealInFinder)
        }
    }

    @Test func scriptsAndExecutablesRevealInFinderInsteadOfRunning() {
        let samples = [
            "/tmp/install.sh",
            "/tmp/run.command",
            "/tmp/script.py",
            "/tmp/tool.jar",
            "/tmp/profile.mobileconfig"
        ]
        for path in samples {
            #expect(CompletedFileAction.mode(for: URL(fileURLWithPath: path), isDirectory: false) == .revealInFinder)
        }
    }

    @Test func foldersOpenDirectlyWhileAppBundlesOpenAsDefault() {
        #expect(CompletedFileAction.mode(for: URL(fileURLWithPath: "/tmp/MyFolder"), isDirectory: true) == .openFolder)
        #expect(CompletedFileAction.mode(for: URL(fileURLWithPath: "/tmp/Demo.app"), isDirectory: true) == .openDefault)
        #expect(CompletedFileAction.mode(for: nil) == .revealInFinder)
    }

    @Test func autoSwitchToDoneOnlyWhenActiveListBecomesEmpty() {
        #expect(DownloadStore.shouldAutoSwitchToDone(currentSection: .active, remainingActiveCount: 0))
        #expect(!DownloadStore.shouldAutoSwitchToDone(currentSection: .active, remainingActiveCount: 1))
        #expect(!DownloadStore.shouldAutoSwitchToDone(currentSection: .active, remainingActiveCount: 3))
        #expect(!DownloadStore.shouldAutoSwitchToDone(currentSection: .done, remainingActiveCount: 0))
        #expect(!DownloadStore.shouldAutoSwitchToDone(currentSection: .category(.video), remainingActiveCount: 0))
    }

    @Test func multiVideoJobStateTracksItemsWithoutProgressReset() {
        let job = VideoJob(url: "https://x.com/alexmichael/status/2132217026706022505", title: "X 视频", site: "X")
        let state = JobState(job)

        let firstItem = state.apply("SDITEM 1 2")
        #expect(firstItem?.mediaItemIndex == 1)
        #expect(firstItem?.mediaItemCount == 2)

        _ = state.apply("SDFMT 137")
        _ = state.apply("SDSIZE 1000")
        let midFirst = state.apply("SDPROG 500 1000 0 0 downloading")
        #expect((midFirst?.progress ?? 0) > 0.2 && (midFirst?.progress ?? 0) < 0.3)
        _ = state.apply("SDFILE /tmp/video1.mp4")

        let secondItem = state.apply("SDITEM 2 2")
        #expect(secondItem?.mediaItemIndex == 2)
        #expect(secondItem?.mediaItemCount == 2)

        _ = state.apply("SDFMT 137")
        _ = state.apply("SDSIZE 2000")
        let startSecond = state.apply("SDPROG 200 2000 0 0 downloading")
        #expect((startSecond?.progress ?? 0) >= 0.5)
        _ = state.apply("SDFILE /tmp/video2.mp4")

        #expect(state.allCompletedFilePaths == ["/tmp/video1.mp4", "/tmp/video2.mp4"])
    }

    @Test func bundleMultipleOutputsMovesAllFilesIntoOneFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("shandian-multivideo-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let file1 = root.appendingPathComponent("clip1.mp4")
        let file2 = root.appendingPathComponent("clip2.mp4")
        try Data(repeating: 1, count: 120).write(to: file1)
        try Data(repeating: 2, count: 280).write(to: file2)

        let bundled = VideoSiteRunner.bundlePostFiles([file1.path, file2.path], title: "X 视频 · Alex", root: root)
        #expect(bundled != nil)
        #expect(bundled?.size == 400)
        if let folder = bundled?.folder {
            #expect(fm.fileExists(atPath: folder.appendingPathComponent("clip1.mp4").path))
            #expect(fm.fileExists(atPath: folder.appendingPathComponent("clip2.mp4").path))
            #expect(!fm.fileExists(atPath: file1.path))
            #expect(!fm.fileExists(atPath: file2.path))
        }
    }

    @Test func properNounListsAreAcceptedWithoutForcingTranslation() {
        #expect(SubtitlePolisher.isProperNounList("TikTok, Twitter, LinkedIn, Substack?"))
        #expect(SubtitlePolisher.isProperNounList("OpenAI, Anthropic, Google DeepMind"))
        #expect(!SubtitlePolisher.isProperNounList("Wait, Stop, Look!"))
        #expect(!SubtitlePolisher.isProperNounList("This is a full sentence, not a list."))
        #expect(!SubtitlePolisher.isProperNounList("Twitter"))
    }

    @Test func partialCompletionNoticeUsesTieredStatusAndExactCounts() {
        let almostAll = SubtitlePolisher.partialCompletionNotice(
            accepted: 83, total: 84, translate: true, bilingual: true, chineseEnglish: false, serviceError: nil
        )
        #expect(almostAll.status == .success)
        #expect(almostAll.clearCheckpoint == true)
        #expect(almostAll.message.contains("1 句保留原文"))

        let half = SubtitlePolisher.partialCompletionNotice(
            accepted: 42, total: 84, translate: true, bilingual: true, chineseEnglish: false, serviceError: nil
        )
        #expect(half.status == .warning)
        #expect(half.clearCheckpoint == false)
        #expect(half.message.contains("42/84"))

        let errored = SubtitlePolisher.partialCompletionNotice(
            accepted: 83, total: 84, translate: true, bilingual: true, chineseEnglish: false, serviceError: "AI 字幕服务响应超时"
        )
        #expect(errored.status == .warning)
        #expect(errored.message.contains("83/84"))
        #expect(errored.message.contains("响应超时"))
    }
}
