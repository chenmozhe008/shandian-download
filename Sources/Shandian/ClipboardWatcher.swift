import AppKit
import SwiftUI

/// 复制即弹（参考迅雷）：后台每 0.7 秒看一次剪贴板计数，发现可下载的新链接就在屏幕右上角弹一个不抢焦点的小浮窗。
/// App 在前台时不弹浮窗，由窗口里的剪贴板提示条处理。
@MainActor
final class ClipboardWatcher {
    static let enabledKey = "watchClipboard"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    private weak var store: DownloadStore?
    private var lastCount = NSPasteboard.general.changeCount
    private var timer: Timer?
    private var panel: NSPanel?
    private var closeTask: Task<Void, Never>?

    init(store: DownloadStore) {
        self.store = store
        timer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        let count = NSPasteboard.general.changeCount
        guard count != lastCount else { return }
        lastCount = count
        guard Self.enabled, !NSApp.isActive, let store,
              let text = NSPasteboard.general.string(forType: .string) else { return }
        let links = store.newClipboardLinks(in: text, freshCopy: true).filter(LinkKind.worthPopup)
        guard !links.isEmpty else { return }
        store.markSeen(links)
        if links.contains(where: { LinkKind.xStatusID($0) != nil }) {
            Task { [weak self] in
                var verified: [String] = []
                for link in links {
                    if let tweetID = LinkKind.xStatusID(link),
                       await VideoSiteRunner.probeXTweet(id: tweetID)?.hasVideo == false {
                        continue
                    }
                    verified.append(link)
                }
                guard !verified.isEmpty, !NSApp.isActive else { return }
                self?.show(verified)
            }
        } else {
            show(links)
        }
    }

    private func show(_ links: [String]) {
        close()
        if links.count == 1, LinkKind.douyinBrowserURL(links[0]) == nil, LinkKind.of(links[0]) == .videoSite {
            VideoSiteRunner.prefetchSubtitles(for: links[0])
        }
        let douyin = links.filter { LinkKind.douyinBrowserURL($0) != nil }
        let downloads = links.filter { LinkKind.douyinBrowserURL($0) == nil }
        let view = ClipboardPopup(links: downloads.isEmpty ? douyin : downloads,
                                  douyinLinks: douyin,
                                  onOpenDouyin: { [weak self] in self?.close(); DownloadStore.openDouyinLinks(douyin) },
                                  onAccept: { [weak self] in self?.close(); self?.store?.addFromPopup(downloads) },
                                  onOpenWeb: { [weak self] in
                                      self?.close()
                                      for link in links {
                                          if let url = URL(string: link) { NSWorkspace.shared.open(url) }
                                      }
                                  },
                                  onIgnore: { [weak self] in self?.close() })
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        let p = NSPanel(contentRect: host.frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = host
        if let screen = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: screen.maxX - host.frame.width - 16, y: screen.maxY - host.frame.height - 12))
        }
        p.orderFrontRegardless()
        panel = p
        closeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if !Task.isCancelled { self?.close() }
        }
    }

    func close() {
        closeTask?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct ClipboardPopup: View {
    let links: [String]
    let douyinLinks: [String]
    let onOpenDouyin: () -> Void
    let onAccept: () -> Void
    let onOpenWeb: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        let first = links[0]
        let douyinOnly = LinkKind.douyinBrowserURL(first) != nil
        let kind = LinkKind.of(first)
        let hasBaiduShare = links.contains { LinkKind.baiduShareURL($0) != nil }
        let hasQuarkShare = links.contains { LinkKind.quarkShareURL($0) != nil }
        let hasAlipanShare = links.contains { LinkKind.alipanShareURL($0) != nil }
        let hasXunleiShare = links.contains { LinkKind.xunleiShareURL($0) != nil }
        let isPanShare = hasBaiduShare || hasQuarkShare || hasAlipanShare || hasXunleiShare
        let isWeChatShare = LinkKind.isWeChatChannelShare(first)
        let isXVideo = LinkKind.xStatusID(first) != nil
        HStack(alignment: .top, spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(douyinOnly ? String(localized: "检测到 \(douyinLinks.count) 条抖音分享链接") :
                       !douyinLinks.isEmpty ? String(localized: "检测到 \(links.count) 条下载链接、\(douyinLinks.count) 条抖音分享链接") :
                       links.count > 1 ? String(localized: "剪贴板中有 \(links.count) 个链接") :
                       hasBaiduShare ? L("检测到百度网盘分享链接") :
                       hasQuarkShare ? L("检测到夸克网盘分享链接") :
                       hasAlipanShare ? L("检测到阿里云盘分享链接") :
                       hasXunleiShare ? L("检测到迅雷云盘分享链接") :
                       isWeChatShare ? L("检测到视频号链接") :
                       isXVideo ? L("检测到 X 视频") : L("检测到下载链接"))
                    .font(.system(size: 15, weight: .semibold))
                if !douyinOnly && !isPanShare && !isWeChatShare {
                    let rawName = DownloadStore.displayName(first)
                    let displayText = (kind == .magnet || kind == .torrentFile) ? PrettyTitle.clean(rawName) : rawName
                    Text(displayText)
                        .font(.system(size: 14)).lineLimit(1)
                        .truncationMode(kind == .videoSite ? .tail : .middle)
                }
                if !douyinLinks.isEmpty {
                    Text(DownloadStore.douyinBrowserHelp)
                        .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if hasBaiduShare {
                    let hasPwd = URL(string: first).flatMap(LinkKind.sharePasscode) != nil
                    Text(hasPwd ? L("已自动识别提取码，请选择下载方式") : L("请选择用闪电下载，或在百度网盘中打开"))
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                } else if hasQuarkShare || hasAlipanShare {
                    let hasPwd = URL(string: first).flatMap(LinkKind.sharePasscode) != nil
                    Text(hasPwd ? L("已自动识别提取码，点一下直接解析下载") : L("点一下直接解析下载，如需提取码会提示输入"))
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                } else if hasXunleiShare {
                    let pwd = URL(string: first).flatMap(LinkKind.sharePasscode)
                    Text(ThunderBridge.installed
                         ? (pwd.map { String(localized: "已识别提取码 \($0)，点一下通过迅雷通道下载") }
                            ?? L("点一下通过迅雷通道托管下载，下完自动回到下载目录"))
                         : L("本机未安装迅雷，可在浏览器中打开分享页"))
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                } else if isWeChatShare {
                    Text("直接解析下载")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
                } else if let kind {
                    let sourceLabel = kind == .videoSite ? VideoSiteRunner.siteName(first) : kind.label
                    Text("\(sourceLabel)　存到「\(Folders.displayName(Folders.directory(for: kind)))」")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 8) {
                    // 浮窗不是活动窗口，系统按钮会变灰；自己画琥珀色，始终醒目
                    Button(action: douyinOnly ? onOpenDouyin : onAccept) {
                        Text(douyinOnly ? L("在浏览器打开") : !douyinLinks.isEmpty ? L("下载其他链接") :
                             hasBaiduShare ? L("闪电下载") :
                             hasXunleiShare ? (ThunderBridge.installed ? L("闪电下载") : L("打开迅雷云盘")) :
                             isWeChatShare ? L("下载视频号") : links.count > 1 ? L("全部下载") : L("下载"))
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                            .frame(minWidth: 72).padding(.horizontal, 12).frame(height: 30)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.tint))
                    }
                    .buttonStyle(.plain)
                    if !douyinLinks.isEmpty && !douyinOnly {
                        Button(L("打开抖音链接"), action: onOpenDouyin)
                    } else if hasBaiduShare {
                        Button(L("百度网盘打开"), action: onOpenWeb).controlSize(.large)
                    } else if hasXunleiShare && ThunderBridge.installed {
                        Button(L("网页打开"), action: onOpenWeb).controlSize(.large)
                    }
                    Button("忽略", action: onIgnore).controlSize(.large)
                }
                .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(width: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}
