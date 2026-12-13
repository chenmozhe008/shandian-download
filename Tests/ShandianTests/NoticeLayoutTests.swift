import AppKit
import SwiftUI
import Testing
@testable import Shandian

struct NoticeLayoutTests {
    @Test func extensionReloadUsesOnlyConfiguredDefaultBrowser() {
        let edge = "com.microsoft.edgemac", chrome = "com.google.Chrome", safari = "com.apple.Safari"
        let seen: Set<String> = ["Edge", "Chrome"]
        func target(_ browser: String?, _ versions: [String: String], _ full: Set<String> = ["Edge", "Chrome"], dismissed: [String: String] = [:]) -> String? {
            BrowserExtension.reloadBrowser(defaultBundleID: browser, bundledVersion: "1.12.30",
                                           seenFull: full, versions: versions, dismissed: dismissed)
        }
        let behind = ["Edge": "1.12.29", "Chrome": "1.12.29"]
        #expect(target(edge, behind, seen) == "Edge")
        #expect(target(chrome, behind, seen) == "Chrome")
        #expect(target(safari, behind, seen) == nil)
        #expect(target(nil, behind, seen) == nil)
        #expect(target(edge, behind, ["Chrome"]) == nil)
        #expect(target(edge, ["Edge": "1.12.30", "Chrome": "1.12.29"], seen) == nil)
        #expect(target(edge, ["Edge": "1.12.31"], seen) == nil)
        #expect(target(edge, ["Chrome": "1.12.30"], seen) == "Edge")
        #expect(target(edge, behind, seen, dismissed: ["Edge": "1.12.30"]) == nil)
        #expect(target(edge, behind, seen, dismissed: ["Chrome": "1.12.30"]) == "Edge")
    }

    @Test func secondaryNoticeFollowsSuccessfulUseOnly() {
        let origin = Gateway.extensionOrigin
        #expect(Gateway.isCompletedExtensionUse(origin: origin, method: "POST", path: "/extension/add", status: 200))
        #expect(!Gateway.isCompletedExtensionUse(origin: origin, method: "POST", path: "/extension/ping", status: 200))
        #expect(!Gateway.isCompletedExtensionUse(origin: origin, method: "POST", path: "/extension/status", status: 200))
        #expect(!Gateway.isCompletedExtensionUse(origin: origin, method: "POST", path: "/extension/add", status: 409))
        #expect(!Gateway.isCompletedExtensionUse(origin: Gateway.edgeStoreOrigin, method: "POST", path: "/extension/add", status: 200))
        func show(_ browser: String = "Chrome", version: String? = "1.12.29",
                  prompted: String? = nil, dismissed: String? = nil) -> Bool {
            BrowserExtension.shouldSuggestSecondaryReload(browser: browser, defaultBundleID: "com.microsoft.edgemac",
                installed: version, bundled: "1.12.30", prompted: prompted, dismissed: dismissed)
        }
        #expect(show())
        #expect(!show("Edge"))
        #expect(!show(version: "1.12.30"))
        #expect(!show(version: nil))
        #expect(!show(prompted: "1.12.30"))
        #expect(!show(dismissed: "1.12.30"))
        #expect(show(prompted: "1.12.29"))
    }

    @MainActor @Test func extensionReloadNoticeFitsWithActionsAndKeepsInstructionsInHelp() {
        for browser in ["Chrome", "Edge"] {
            let copy = BrowserExtension.reloadNotice(for: browser)
            #expect(copy.text == L("扩展已更新，刷新后生效。"))
            #expect(copy.action == L("去默认浏览器刷新"))
            #expect(copy.help.contains(browser))
            #expect(copy.help != copy.text)
            let view = NSHostingView(rootView:
                noticeCapsule(icon: "info.circle.fill", text: copy.text, tint: .gray, help: copy.help, compact: true) {
                    Button(copy.action) {}.buttonStyle(.borderedProminent).controlSize(.small)
                    Image(systemName: "xmark").frame(width: 26, height: 26)
                }
            )
            #expect(view.fittingSize.width <= 380)
            #expect(view.fittingSize.height <= 46)
        }
    }

    @MainActor @Test func longNoticeStaysCompact() {
        for width: CGFloat in [480, 668, 928] {
            let view = NSHostingView(rootView:
                noticeCapsule(icon: "doc.on.clipboard", text: String(repeating: "测试 long filename ", count: 20), tint: .orange) {
                    Button("Download") {}
                    Button("Open in Baidu Netdisk") {}
                    Image(systemName: "xmark").frame(width: 24, height: 24)
                }.frame(width: width)
            )
            let size = view.fittingSize
            #expect(size.height >= 40 && size.height <= 46)
            #expect(size.width == width)
        }
    }
}
