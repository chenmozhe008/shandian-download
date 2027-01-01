import Foundation
import AppKit
import SwiftUI
import Testing
@testable import Shandian

private actor UpdateFixture {
    private var count = 0
    private var replies: [UpdateChecker.Release?]
    init(_ replies: [UpdateChecker.Release?]) { self.replies = replies }
    func next() -> UpdateChecker.Release? { count += 1; return replies.isEmpty ? nil : replies.removeFirst() }
    func calls() -> Int { count }
}

struct MacInterfaceRegressionTests {
    private func temporaryDefaults() throws -> (String, UserDefaults) {
        let suite = "com.shandian.qa." + UUID().uuidString
        return (suite, try #require(UserDefaults(suiteName: suite)))
    }

    @MainActor @Test func updateIsCheckedAtLaunchAndFourHoursWithNoRepeatedNotification() async throws {
        let (suite, defaults) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let release = UpdateChecker.Release(version: "0.23.1",
            page: URL(string: "https://github.com/example/test/releases/tag/v0.23.1")!, asset: nil, digest: nil, notes: ["Example"])
        let fixture = UpdateFixture([release, release, nil, release])
        let checker = UpdateChecker(defaults: defaults, currentVersion: "0.23.0", mayCheckOnStartup: false,
                                    clock: { clock }, history: [], fetch: { await fixture.next() })
        await checker.checkIfDue(onLaunch: true)
        #expect(await fixture.calls() == 1)
        #expect(checker.available == release)
        #expect(checker.newVersionNotice == "0.23.1")
        #expect(checker.phase == .idle)
        checker.dismissNewVersionNotice()
        let firstSuccess = clock
        clock += 14_399
        await checker.checkIfDue()
        #expect(await fixture.calls() == 1)
        #expect(checker.lastSuccessfulCheck == firstSuccess)
        clock += 1
        await checker.checkIfDue()
        #expect(await fixture.calls() == 2)
        #expect(checker.newVersionNotice == nil)
        let secondSuccess = clock
        clock += 14_400
        await checker.checkIfDue()
        #expect(await fixture.calls() == 3)
        #expect(checker.lastCheckFailed)
        #expect(checker.lastSuccessfulCheck == secondSuccess)
        checker.automatic = false
        clock += 99_999
        await checker.checkIfDue()
        #expect(await fixture.calls() == 3)
        await checker.check()
        #expect(await fixture.calls() == 4)
        #expect(checker.lastSuccessfulCheck == clock)
        #expect(checker.newVersionNotice == nil)
    }

    @MainActor @Test func checksNeverAcceptAnOlderVersionOrInstallIt() async throws {
        let (suite, defaults) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = UpdateChecker.Release(version: "0.22.98", page: URL(string: "https://example.com/old")!,
            asset: URL(string: "https://example.com/never-download.zip")!, digest: nil, notes: [])
        let fixture = UpdateFixture([old])
        let checker = UpdateChecker(defaults: defaults, currentVersion: "0.23.0", mayCheckOnStartup: false,
                                    history: [], fetch: { await fixture.next() })
        let answer = await checker.check()
        #expect(answer == old)
        #expect(checker.available == nil)
        #expect(checker.newVersionNotice == nil)
        checker.install(old)
        #expect(checker.phase == .idle)
        #expect(!UpdateChecker.isNewer("0.23..1", than: "0.23.0"))
        #expect(!UpdateChecker.isNewer("win-v0.24.0", than: "0.23.0"))
        #expect(UpdateChecker.isNewer("1.1.0-dev.1", than: "1.0.12"))
        #expect(UpdateChecker.isNewer("1.1.0-dev.2", than: "1.1.0-dev.1"))
        #expect(UpdateChecker.isNewer("1.1.0", than: "1.1.0-dev.2"))
        #expect(!UpdateChecker.isNewer("1.1.0-dev.2", than: "1.1.0"))
    }

    @MainActor @Test func notesOnlyAfterUpgradeAndOnlyOncePerVersion() throws {
        let (suite, defaults) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let latest = HistoryEntry(version: "0.23.0", date: "2026-12-11", notes: ["Highlight"], page: nil, isDevelopment: false)
        func checker(_ version: String) -> UpdateChecker {
            UpdateChecker(defaults: defaults, currentVersion: version, mayCheckOnStartup: false, history: [latest], fetch: { nil })
        }
        #expect(checker("0.22.98").postUpdate == nil) // clean install
        #expect(checker("0.22.98").postUpdate == nil) // same version
        let upgraded = checker("0.23.0")
        #expect(upgraded.postUpdate == latest)
        #expect(checker("0.23.0").postUpdate == latest) // not yet presented
        upgraded.markPostUpdateShown()
        #expect(checker("0.23.0").postUpdate == nil)
        #expect(checker("0.22.98").postUpdate == nil) // downgrade
        #expect(checker("0.23.0").postUpdate == nil) // already seen
        let next = checker("0.23.1")
        #expect(next.postUpdate?.version == "0.23.1")
        next.dismissPostUpdate()
        #expect(next.postUpdate == nil)
        #expect(checker("0.23.1").postUpdate == nil)
    }

    @MainActor @Test func oldAmbiguousTrashRecordNeverRevealsExistingFolder() throws {
        let path = FileManager.default.temporaryDirectory.path
        var raw = DownloadStore.RemovedRecord(id: "x", title: "old", origin: "old", link: "",
                                            path: path, size: 0, removedAt: .now, filesTrashed: true)
        let data = try JSONEncoder().encode(raw)
        raw = try JSONDecoder().decode(DownloadStore.RemovedRecord.self, from: data)
        #expect(raw.moveResult == nil)
        #expect(raw.revealURL == nil)
        #expect(!raw.hasDownloadLink)
        #expect(raw.stateLabel == L("旧记录，文件位置未核实"))
    }

    @MainActor @Test func trashRecordRevealsOnlySameFileAndConfirmedMovesNeverReveal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.txt")
        try Data("original".utf8).write(to: file)
        let identity = try #require(DownloadStore.FileIdentity.at(file))
        var record = DownloadStore.RemovedRecord(id: "x", title: "title", origin: "origin", link: "https://example.com/sample",
            path: file.path, size: 8, removedAt: .now, filesTrashed: false, identity: identity, moveResult: .notRequested)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        record = try dec.decode(DownloadStore.RemovedRecord.self, from: enc.encode(record))
        #expect(record.revealURL == file)
        #expect(record.hasDownloadLink)
        record.moveResult = .pending
        #expect(record.revealURL == nil)
        record.moveResult = .failed
        #expect(record.revealURL == file)
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("kept-original.txt"))
        try Data("unrelated".utf8).write(to: file)
        #expect(record.revealURL == nil)
        record.moveResult = .confirmed
        record.filesTrashed = true
        #expect(record.revealURL == nil)
        #expect(record.stateLabel == L("文件已移到废纸篓"))
    }

    @MainActor @Test func updateSummaryStaysCompactInBothAppearances() throws {
        _ = NSApplication.shared
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content: UpdateSummaryPill(
                version: "0.22.111", open: {}, close: {}
            ).environment(\.colorScheme, scheme))
            let image = try #require(renderer.cgImage)
            #expect((200...400).contains(image.width))
            #expect(image.height == 36)
            if let directory = ProcessInfo.processInfo.environment["SHANDIAN_QA_SNAPSHOT_DIR"] {
                let label = scheme == .light ? "light" : "dark"
                let file = URL(fileURLWithPath: directory).appendingPathComponent("pill-\(label).png")
                if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                    try png.write(to: file)
                }
            }
        }
    }

    @MainActor @Test func updateActionRendersWithIconInBothAppearances() throws {
        _ = NSApplication.shared
        for (scheme, enabled) in [(ColorScheme.light, true), (.dark, true), (.light, false)] {
            let renderer = ImageRenderer(content: UpdateActionButton(title: "检查更新", symbol: "arrow.clockwise", action: {})
                .disabled(!enabled).environment(\.colorScheme, scheme))
            let cg = try #require(renderer.cgImage)
            #expect((70...140).contains(cg.width))
            #expect((24...44).contains(cg.height))
            if let directory = ProcessInfo.processInfo.environment["SHANDIAN_QA_SNAPSHOT_DIR"] {
                let label = scheme == .light ? "light" : "dark"
                let file = URL(fileURLWithPath: directory).appendingPathComponent("check-\(label)-\(enabled).png")
                if let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try png.write(to: file) }
            }
        }
    }

    @MainActor @Test func sidebarHintMatchesVisibleStateAndShortcutPreference() {
        #expect(SidebarToolbarHint.text(isCollapsed: false, showsShortcut: true) == L("隐藏边栏（Tab）"))
        #expect(SidebarToolbarHint.text(isCollapsed: true, showsShortcut: true) == L("显示边栏（Tab）"))
        #expect(SidebarToolbarHint.text(isCollapsed: false, showsShortcut: false) == L("隐藏边栏"))
        #expect(SidebarToolbarHint.text(isCollapsed: true, showsShortcut: false) == L("显示边栏"))
    }

    @MainActor @Test func sidebarTabPreservesTextEditingButAcceptsHostingResponder() {
        _ = NSApplication.shared
        #expect(AppDelegate.permitsSidebarTab(for: NSView()))
        #expect(AppDelegate.permitsSidebarTab(for: NSButton()))
        #expect(!AppDelegate.permitsSidebarTab(for: NSSearchField()))
        #expect(!AppDelegate.permitsSidebarTab(for: NSTextView()))
    }

    @MainActor @Test func sidebarOnlyOffersNewerVersions() async throws {
        _ = NSApplication.shared
        let (suite, defaults) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let release = UpdateChecker.Release(version: "0.23.1", page: URL(string: "https://example.com")!,
                                            asset: nil, digest: nil, notes: [])
        func make(_ version: String) -> UpdateChecker {
            UpdateChecker(defaults: defaults, currentVersion: version, mayCheckOnStartup: false,
                          history: [], fetch: { release })
        }
        let first = make("0.22.109")
        #expect(NSHostingView(rootView: UpdateCenter(checker: first)).fittingSize.height == 0)
        let upgraded = make("0.22.111")
        #expect(upgraded.postUpdate != nil)
        #expect(NSHostingView(rootView: UpdateCenter(checker: upgraded)).fittingSize.height == 0)
        _ = await upgraded.check()
        upgraded.startUpdate(confirmedVersion: "0.23.0")
        #expect(upgraded.newVersionNotice == "0.23.1")
        #expect(upgraded.phase == .idle)
        let size = NSHostingView(rootView: UpdateCenter(checker: upgraded)).fittingSize
        #expect(size.height == 32 && size.width <= 168)
    }

    @MainActor @Test func sidebarTabOutsideMainWindowIsNotConsumed() throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48))
        #expect(!AppDelegate.shouldHandleSidebarTab(event, in: nil))
    }

    @MainActor @Test func dockIconPolicyHidesOnlyWhenDisabledAndNoWindowIsOpen() {
        #expect(DockIconPolicy.activationPolicy(showInDock: true, hasVisibleAppWindow: true) == .regular)
        #expect(DockIconPolicy.activationPolicy(showInDock: true, hasVisibleAppWindow: false) == .regular)
        #expect(DockIconPolicy.activationPolicy(showInDock: false, hasVisibleAppWindow: true) == .regular)
        #expect(DockIconPolicy.activationPolicy(showInDock: false, hasVisibleAppWindow: false) == .accessory)
    }

    @MainActor @Test func dockIconVisibilityTracksNormalAppWindowsOnly() {
        _ = NSApplication.shared
        let appWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let floatingPanel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
                                    styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        let statusWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 22),
                                    styleMask: [.borderless], backing: .buffered, defer: false)
        statusWindow.level = .statusBar

        #expect(DockIconVisibility.isManagedAppWindow(appWindow))
        #expect(!DockIconVisibility.isManagedAppWindow(floatingPanel))
        #expect(!DockIconVisibility.isManagedAppWindow(statusWindow))
        #expect(!DockIconVisibility.hasVisibleAppWindow(in: [appWindow, floatingPanel, statusWindow]))

        appWindow.orderBack(nil)
        defer { appWindow.orderOut(nil) }
        #expect(DockIconVisibility.hasVisibleAppWindow(in: [appWindow, floatingPanel, statusWindow]))
        #expect(!DockIconVisibility.hasVisibleAppWindow(in: [appWindow, floatingPanel, statusWindow], excluding: appWindow))
    }

    @MainActor @Test func menuBarSpeedFormattingAndWidthStayStableAcrossRanges() {
        #expect(MenuBarSpeed.format(0) == "0 KB/s")
        #expect(MenuBarSpeed.format(512) == "0 KB/s")
        #expect(MenuBarSpeed.format(8_400) == "8 KB/s")
        #expect(MenuBarSpeed.format(850_000) == "850 KB/s")
        #expect(MenuBarSpeed.format(12_400_000) == "12.4 MB/s")
        #expect(MenuBarSpeed.format(125_400_000) == "125 MB/s")
        #expect(MenuBarSpeed.format(1_250_000_000) == "1.25 GB/s")

        let idleWidth = MenuBarSpeed.statusImage(speedText: nil).size.width
        let sameRangeSpeed = ["11.1 MB/s", "12.4 MB/s", "88.9 MB/s"]
        let speedWidths = Set(sameRangeSpeed.map { MenuBarSpeed.statusImage(speedText: $0).size.width })
        #expect(speedWidths.count == 1)
        let sameRangeProgress = [L("转写") + " 12%", L("转写") + " 45%", L("转写") + " 99%", L("翻译") + " 99%"]
        let progressWidths = Set(sameRangeProgress.map { MenuBarSpeed.statusImage(speedText: $0).size.width })
        #expect(progressWidths.count == 1)
        let shortWidth = MenuBarSpeed.statusImage(speedText: "0 KB/s").size.width
        let wideWidth = MenuBarSpeed.statusImage(speedText: "12.4 MB/s").size.width
        #expect(shortWidth > idleWidth && shortWidth < wideWidth)
        #expect(MenuBarSpeed.statusImage(speedText: "12.4 MB/s").isTemplate)
    }

    @Test func whisperHallucinationOnlyTranscriptIsDetectedAsNoSpeech() {
        let makeCue: (String) -> SubtitlePolisher.Cue = { SubtitlePolisher.Cue(startMs: 0, endMs: 2000, text: $0) }
        #expect(SubtitleTranscriber.isHallucinationOnly([makeCue("The End")]))
        #expect(SubtitleTranscriber.isHallucinationOnly([makeCue("[Music]"), makeCue("Thank you for watching.")]))
        #expect(SubtitleTranscriber.isHallucinationOnly([makeCue("♪ ♪")]))
        #expect(!SubtitleTranscriber.isHallucinationOnly([makeCue("Welcome back to our demo today.")]))
        #expect(!SubtitleTranscriber.isHallucinationOnly([makeCue("The End"), makeCue("Actually let me explain this part.")]))
    }

    @MainActor @Test func menuBarSpeedStaysVisibleDuringZeroSpeedDipsAndHidesWhenIdle() {
        func makeItem(_ status: Item.Status, source: Item.Source = .engine("e1"), downloaded: Int64 = 0, videoStage: VideoJob.Stage? = nil) -> Item {
            var item = Item(id: UUID().uuidString, source: source, title: "sample", rawTitle: "sample",
                            origin: "https://example.com", category: .other, status: status,
                            downloaded: downloaded, total: 100, speed: 0, createdAt: .now, linkKey: "sample")
            item.videoStage = videoStage
            return item
        }

        #expect(MenuBarSpeed.labelText(for: [], totalSpeed: 0) == nil)
        #expect(MenuBarSpeed.labelText(for: [makeItem(.paused), makeItem(.done)], totalSpeed: 0) == nil)
        #expect(MenuBarSpeed.labelText(for: [makeItem(.failed("err"))], totalSpeed: 0) == nil)
        #expect(MenuBarSpeed.labelText(for: [makeItem(.running, source: .thunder("t1"))], totalSpeed: 0) == nil)

        #expect(MenuBarSpeed.labelText(for: [makeItem(.running)], totalSpeed: 0) == L("解析中"))
        #expect(MenuBarSpeed.labelText(for: [makeItem(.resolving(.now))], totalSpeed: 0) == L("解析中"))
        #expect(MenuBarSpeed.labelText(for: [makeItem(.waiting)], totalSpeed: 0) == L("等待中"))
        #expect(MenuBarSpeed.labelText(for: [makeItem(.running, videoStage: .merging)], totalSpeed: 0) == L("合并中"))
        #expect(MenuBarSpeed.labelText(for: [makeItem(.running, videoStage: .converting)], totalSpeed: 0) == L("转换中"))
        #expect(MenuBarSpeed.labelText(for: [makeItem(.running, downloaded: 20)], totalSpeed: 0) == "0 KB/s")
        #expect(MenuBarSpeed.labelText(for: [makeItem(.running, downloaded: 20)], totalSpeed: 12_400_000) == "12.4 MB/s")
    }

    @MainActor @Test func menuBarTaskRowClampsLongTitlesAndProgress() {
        #expect(MenuBarMenu.taskRow(title: "短片.mp4", progress: 0.42) == "短片.mp4  42%")
        let longTitle = "Very.Long.Movie.Title.2026.2160p.WEB-DL.H265.mkv"
        let formatted = MenuBarMenu.taskRow(title: longTitle, progress: 0.875)
        #expect(formatted.hasSuffix("…  87%"))
        #expect(formatted.count <= MenuBarMenu.maxTitleLength + 6)
        #expect(MenuBarMenu.taskRow(title: "line1\n  line2", progress: 1.5) == "line1 line2  100%")
    }

    @Test func quitPolicyKeepsMenuBarAliveOnCommandQWhenIdle() {
        #expect(QuitPolicy.action(for: .commandQ, activeCount: 0) == .hideToMenuBar)
        #expect(QuitPolicy.action(for: .commandQ, activeCount: 2) == .confirmActive)
        #expect(QuitPolicy.action(for: .menuBar, activeCount: 0) == .terminate)
        #expect(QuitPolicy.action(for: .menuBar, activeCount: 1) == .confirmActive)
    }
}
