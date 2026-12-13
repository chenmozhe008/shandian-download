import AppKit
import SwiftUI

/// 「关于闪电全能下载」：介绍 / 更新记录 / 反馈。结构沿用小清。
/// 介绍里只写功能事实和本机实测；不写竞品对比数字（单次测试不能当结论，10-27 用户指出）
enum AppInfo {
    static let author = "@沉默者之二"
    static let repository = URL(string: "https://github.com/chenmozhe008/shandian-download")!
    static let issues = URL(string: "https://github.com/chenmozhe008/shandian-download/issues/new?template=macos-bug.yml")!
    /// 卡片里显示的仓库地址，不用把整条 URL 塞进提示里
    static let repoLabel = "github.com/chenmozhe008/shandian-download"

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? L("开发版") }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-" }

    /// 本地自己改过、还没提交的构建：打包时 build_app.sh 看到工作区不干净就写这个键，
    /// 界面上按「开发版」标注，免得把没发布的改动当成正式版本
    static var isDev: Bool { (Bundle.main.infoDictionary?["SDDevBuild"] as? String) == "1" }

    /// 标题区的版本行，开发版在后面多一句提示
    static var versionLabel: String {
        let base = String(localized: "版本 \(version)（\(build)）")
        return isDev ? "\(base) · \(L("开发版"))" : base
    }

    /// 使用当前安装包的版本与构建号；不带主机名、用户名或系统内部构建号。
    static func diagnostics(in bundle: Bundle = .main) -> String {
        let info = bundle.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? L("开发版")
        let build = (info["CFBundleVersion"] as? String).map { "（\($0)）" } ?? ""
        let tag = info["SDDevBuild"] as? String == "1" ? " " + L("开发版") : ""
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "闪电全能下载 \(version)\(build)\(tag) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }

    /// 打开「关于」并停在指定页
    @MainActor static func showAbout(_ tab: AboutTab, _ openWindow: OpenWindowAction) {
        AboutState.shared.tab = tab
        openWindow(id: "about")
        NSApp.activate(ignoringOtherApps: true)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

enum AboutTab: String, CaseIterable { case intro = "介绍", changelog = "更新记录", feedback = "反馈" }

/// 窗口开着时从菜单、侧栏切页也要生效，所以用共享对象（@AppStorage 不会响应）
final class AboutState: ObservableObject {
    @MainActor static let shared = AboutState()
    @Published var tab: AboutTab = .intro
}

struct AboutView: View {
    let store: DownloadStore
    @ObservedObject private var state = AboutState.shared

    var body: some View {
        VStack(spacing: 0) {
            Header()
            Picker("", selection: $state.tab) {
                ForEach(AboutTab.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 270).padding(.vertical, 16)
            ScrollView {
                switch state.tab {
                case .intro: IntroPage()
                case .changelog: ChangelogPage()
                case .feedback: FeedbackPage(store: store)
                }
            }
        }
        .frame(width: 680, height: 720)
        .background(Theme.window)
        .tint(Theme.tint)
    }
}

/// 琥珀渐变标题区：图标、名字、一句话定位、版本与作者
private struct Header: View {
    var body: some View {
        HStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
                .shadow(color: .black.opacity(0.18), radius: 10, y: 5)
            VStack(alignment: .leading, spacing: 5) {
                Text("闪电全能下载").font(.system(size: 26, weight: .bold))
                Text("快速、全能、免费无广告的开源下载工具，支持 macOS 与 Windows。").font(.system(size: 13.5, weight: .medium))
                HStack(spacing: 12) {
                    Text(AppInfo.versionLabel + String(localized: "　作者 \(AppInfo.author)"))
                        .font(.system(size: 12)).opacity(0.75).monospacedDigit()
                    Button { NSWorkspace.shared.open(AppInfo.repository) } label: {
                        HStack(spacing: 6) { GitHubMark(size: 13); Text("GitHub") }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.60, green: 0.35, blue: 0.0))
                            .padding(.horizontal, 11).frame(height: 24)
                            .background(Capsule().fill(.white.opacity(0.92)))
                    }
                    .buttonStyle(.plain)
                    .help("在 GitHub 查看源代码：\(AppInfo.repoLabel)")
                }
                .padding(.top, 2)
            }
            .foregroundStyle(.white)
            Spacer()
        }
        .padding(.horizontal, 28).padding(.top, 44).padding(.bottom, 24)
        .background(
            LinearGradient(colors: [Color(red: 1.0, green: 0.72, blue: 0.20), Color(red: 0.93, green: 0.48, blue: 0.0)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(RadialGradient(colors: [.white.opacity(0.25), .clear], center: .topTrailing, startRadius: 0, endRadius: 320))
        )
    }
}

/// 分区小标题：琥珀色竖条 + 标题
private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(spacing: 8) {
            Capsule().fill(Theme.tint).frame(width: 4, height: 16)
            Text(text).font(.system(size: 15, weight: .bold))
        }
    }
}

/// 白底卡片（深色模式下是略亮的灰），带细边和轻阴影
private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
            .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
    }
}

/// 琥珀渐变图标块
private struct IconTile: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.74, blue: 0.25), Color(red: 0.94, green: 0.52, blue: 0.0)],
                                     startPoint: .top, endPoint: .bottom)))
    }
}

/// 「代码完全开源」入口：开源是下载工具的信任基础，把仓库做成一眼能点的卡片
private struct OpenSourceCard: View {
    var body: some View {
        Button { NSWorkspace.shared.open(AppInfo.repository) } label: {
            HStack(spacing: 12) {
                GitHubMark(size: 20).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(red: 0.14, green: 0.16, blue: 0.18)))
                VStack(alignment: .leading, spacing: 3) {
                    Text("代码完全开源").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.text)
                    Text(AppInfo.repoLabel).font(.system(size: 12)).foregroundStyle(Theme.sub)
                }
                Spacer(minLength: 8)
                Label("在 GitHub 查看", systemImage: "arrow.up.right")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 34)
                    .background(Capsule().fill(Theme.tint))
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
            .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("在 GitHub 查看源代码")
    }
}

private struct IntroPage: View {
    private let points: [(String, String, String)] = [
        ("play.rectangle.fill", L("常见视频都能下载"), L("支持 B 站、抖音、小红书、微信视频号、新片场、YouTube、X、Instagram、Facebook 等主流平台。")),
        ("captions.bubble.fill", L("AI 双语字幕翻译"), L("外语视频可自动生成中英双语字幕，支持本机免费模型或云端服务；无字幕视频也可本地转写。")),
        ("cloud.fill", L("网盘与磁力全速直下"), L("百度、阿里、夸克网盘分享直接解析；自动优化 BT/磁力连接，冷门资源可转交迅雷或云盘加速。")),
        ("doc.zipper", L("网页音效与文档打包"), L("自动嗅探网页里的音效和音视频素材；飞书、轻雀文档里的视频也能一键打包下载。")),
        ("globe", L("海外连接与镜像加速"), L("自动跟随本机代理访问海外站点；GitHub 与 Hugging Face 公开文件支持自动测速加速。")),
        ("checkmark.seal.fill", L("完全开源，免费无广告"), L("基于 GPL-3.0 开源，内置定制版 Gopeed 内核与 yt-dlp，支持浏览器扩展一键接管与 MCP 接入。")),
    ]
    private let notes: [(String, String)] = [
        ("doc.on.clipboard", L("复制链接后在窗口按 ⌘V 或拖入种子即可下载；装好浏览器扩展后，网页视频、音效和网盘分享可直接一键发送。")),
        ("cloud", L("百度、阿里、夸克网盘直接复制带提取码的分享文案即可解析下载；登录均在官方页面完成，不保存账号密码。")),
        ("play.tv", L("下载中的电影支持「边下边播」：优先下载片头数据，可直接用 IINA 或 VLC 打开预览。")),
        ("captions.bubble", L("视频字幕翻译与本地语音转写均为可选功能，可在「设置 → 视频字幕」按需开启，支持本机免费模型或云端服务。")),
        ("externaldrive", L("磁力/种子、视频网站和其他文件会分别记住保存位置，也可在「设置 → 下载」修改默认文件夹。")),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(L("软件介绍"))
                Text("无论是 B 站、抖音、小红书、微信视频号、新片场、YouTube、X、Instagram、Facebook 等常见视频，还是百度网盘、阿里云盘、夸克网盘、电影磁力链接，甚至网页音效与飞书文档里的视频，都能直接抓取或一键打包下载。常见资源想下就能下，而且速度很快。")
                    .font(.system(size: 13.5)).foregroundStyle(Theme.text).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                OpenSourceCard().padding(.top, 4)
                Text("全部代码以 GPL-3.0 许可公开，下载内核为开源项目 Gopeed 的定制版本，视频下载由 yt-dlp 提供。欢迎在 GitHub 提交问题、建议或代码。")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.sub).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(L("核心优势"))
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(points, id: \.1) { p in
                        Card {
                            VStack(alignment: .leading, spacing: 10) {
                                IconTile(symbol: p.0)
                                Text(p.1).font(.system(size: 14, weight: .bold))
                                Text(p.2).font(.system(size: 12.5)).foregroundStyle(Theme.text.opacity(0.72)).lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                        }
                        .frame(maxHeight: .infinity)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(L("使用说明"))
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(notes, id: \.1) { n in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: n.0).font(.system(size: 13)).foregroundStyle(Theme.tint).frame(width: 18)
                            Text(n.1).font(.system(size: 13)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 28).padding(.bottom, 28)
    }
}

/// 一行排不下自动换行的标签
struct FlowChips: View {
    let items: [String]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(items, id: \.self) { s in
                Text(s).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.tint)
                    .frame(maxWidth: .infinity).frame(height: 30)
                    .background(Capsule().fill(Theme.tint.opacity(0.12)))
            }
        }
    }
}

private struct Bullet: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(Theme.tint).frame(width: 5, height: 5).offset(y: -2)
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Only a real 1.0.0 history row can have a story. The story is never an update or a release note.
private struct LaunchStoryCard: View {
    @State private var expanded = false
    private var paragraphs: [String] {
        AppLanguage.isEnglish ? [
            "I used to switch between several tools just to download one video. Even after I finally downloaded some videos from abroad, I still couldn’t understand them. I had to find subtitles and translate them. To download a movie, I even had to buy an app. I thought, now that we have AI, why not make a simple, free tool that handles all of this in one place? That’s how Shandian started.",
            "At first I wrote it just for myself. Then my friends started installing it too. Some used it to find reference material, others to download tutorials. People would often just send me a link and ask me to download it for them. I kept tweaking the app in my spare time after work. It felt good to see a little tool I’d made for my own convenience start helping other people too. Now it’s finally the 1.0 I had in mind.",
            "Shandian can now handle most downloads from popular video sites (including WeChat Channels), cloud drives and magnet links (a common way to share movies) in one click. Once you’ve downloaded a video in English, you can create bilingual subtitles. Even if the video has no captions, Shandian can transcribe the audio first. I spent three days fine-tuning the subtitles alone.",
            "With local MCP support, you can now hand downloads off to an AI agent. Ask your assistant to find a video, for example, and it can pass the link straight to Shandian to download the video and create bilingual subtitles. No more switching back and forth between apps.",
            "A lot of people think AI makes coding easy. What I learned from building Shandian is that AI changes the tools, but it doesn’t do the painstaking work of getting a product right. I had no coding experience. In the early days, I spent many evenings working through features bit by bit, making changes and testing them over and over. AI helped me get past that first hurdle and turn a small frustration into an app I could actually use. Having started from scratch, I’m happy just to have made it this far.",
            "Shandian will stay free, ad-free and open source. If a link won’t download or you run into any other problem, please let me know. Every bit of feedback makes the app better. Sharing the code is my way of giving back to the open-source community.",
            "This is version 1.0 for macOS. My college roommate, @cgeek-dev, independently maintains the Windows version. He put a lot of work into rebuilding it almost from scratch with Tauri. Working on Shandian has brought us back in close touch, talking things through and working together again.",
            "I’m grateful for AI and for the incredible times we live in!"
        ] : [
            "以前为了下一段视频，经常得在好几个工具之间来回切。碰到国外的一些视频，好不容易下好了还是听不懂，又得另外找字幕、做翻译；下个电影还得购买付费的工具。我就想，既然都到 AI 时代了，能不能自己做一个顺手的工具，不花钱，把这些麻烦事一次解决？于是就有了闪电下载。",
            "最早只是写来自己用，后来身边的朋友也跟着装上了。有人拿它找参考素材，有人拿来下载教程，也经常有人直接甩过来一个链接让我下载。我就在下班后的业余时间反复打磨和优化。看着一个原本图省事的小工具，慢慢也能帮别人，其实挺开心的。现在，它终于做到了我当初设想的 1.0。",
            "目前，常见的视频网站（包括视频号）、常见网盘和磁力链接（很多电影都是磁力），基本都能在闪电里一键搞定。英文视频下完，还可以接着生成双语字幕，哪怕原视频本身没带字幕也能识别出来。光字幕这一项就反复打磨了三天。",
            "现在它也接入了本机 MCP，可以把下载直接交给 Agent 工具。比如让 AI 帮你找一段视频，顺手就能交给闪电去下载、做双语字幕，不用自己在不同软件之间来回折腾。",
            "很多人觉得现在有 AI 写代码很简单，但我做下来最深的感受是：AI 只是把工具换了，并没有省掉真正打磨产品的功夫。我本身没有代码基础，前期很多功能都是靠业余时间一点点熬出来的，反复改、反复测。AI 让我跨过了写代码的门槛，把一个原本嫌麻烦的小念头做成了能用的软件。能零基础把这件事做成，对我来说已经是很开心的一件事了。",
            "闪电会继续免费、无广告、开源。用的时候遇到哪个链接下不来，或者有什么问题，都欢迎及时反馈。你的每一条反馈都会让它更好用——用开源回馈开源。",
            "这次发布的是 macOS 1.0。Windows 版由我大学室友（@cgeek-dev）独立维护，他用 Tauri 几乎从头重构了一遍，花了不少心血，我们也因此又开始密切沟通和配合了。",
            "感谢 AI，感谢身处的这个难以置信的时代！"
        ]
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: "book").foregroundStyle(Theme.tint)
                    Text(verbatim: AppLanguage.isEnglish ? "The story of 1.0" : "1.0 发布故事")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: AppLanguage.isEnglish
                                 ? (expanded ? "Collapse" : "Read more")
                                 : (expanded ? "收起全文" : "展开全文"))
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("launch-story-toggle")
                }
                ForEach(Array(paragraphs.prefix(expanded ? paragraphs.count : 1).enumerated()), id: \.offset) { _, text in
                    Text(verbatim: text).font(.system(size: 13.5)).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }
}

private struct LaunchNote: View {
    let text: String
    var body: some View {
        let delimiter = AppLanguage.isEnglish ? ": " : "："
        if let cut = text.range(of: delimiter), text.distance(from: text.startIndex, to: cut.lowerBound) < 28 {
            let label = Text(verbatim: String(text[..<cut.upperBound])).fontWeight(.semibold)
            let rest = Text(verbatim: String(text[cut.upperBound...]))
            Text("\(label)\(rest)").font(.system(size: 13)).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Bullet(text: text)
        }
    }
}

private struct ChangelogPage: View {
    @State private var online: [HistoryEntry] = []
    @State private var message: String?
    @State private var loading = false
    private let cacheKey = "shandianReleaseHistory"

    private var releases: [HistoryEntry] {
        ReleaseHistory.merge(local: ReleaseHistory.bundled(), online: online)
    }

    @MainActor private func loadHistory() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if online.isEmpty, let data = UserDefaults.standard.data(forKey: cacheKey), let cached = ReleaseHistory.online(data) { online = cached }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/chenmozhe008/shandian-download/releases?per_page=100")!, timeoutInterval: 25)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await GitHubAPI.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let rows = ReleaseHistory.online(data) else { throw URLError(.badServerResponse) }
            online = rows
            UserDefaults.standard.set(data, forKey: cacheKey)
            message = rows.isEmpty ? L("GitHub 暂无正式发布记录，下面显示本机记录。") : nil
        } catch {
            message = L("暂时连不上 GitHub，下面显示本机记录。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(loading ? L("正在获取…") : L("刷新发布记录")) { Task { await loadHistory() } }.disabled(loading)
                Spacer()
                Link("GitHub 发布页", destination: URL(string: "https://github.com/chenmozhe008/shandian-download/releases")!)
            }
            if let message { Text(message).font(.callout).foregroundStyle(Theme.sub) }
            ForEach(Array(releases.enumerated()), id: \.element.id) { i, r in
                let launch = !r.isDevelopment && r.version == "1.0.0"
                if launch { LaunchStoryCard() }
                Card {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("v" + r.version).font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 10).frame(height: 24)
                                .background(Capsule().fill(Theme.tint))
                            if launch {
                                Text(verbatim: AppLanguage.isEnglish ? "macOS Release" : "macOS 正式版")
                                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
                            }
                            if i == 0 {
                                Text("最新").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.tint)
                                    .padding(.horizontal, 8).frame(height: 22)
                                    .background(Capsule().strokeBorder(Theme.tint, lineWidth: 1))
                            }
                            if r.isDevelopment {
                                Text("开发版").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.sub)
                                    .padding(.horizontal, 8).frame(height: 22)
                                    .background(Capsule().fill(Theme.faint))
                                    .help("本机自己改过、还没发布的版本")
                            }
                            Spacer()
                            if let page = r.page { Link("发布页", destination: page).font(.caption) }
                            if !r.date.isEmpty { Text(r.date).font(.system(size: 12)).foregroundStyle(Theme.sub).monospacedDigit() }
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(r.notes, id: \.self) { note in
                                if launch { LaunchNote(text: note) }
                                else { Bullet(text: note) }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28).padding(.bottom, 28)
        .task { await loadHistory() }
    }
}

/// About and Settings share the same two actions. A missing failure never disables GitHub.
struct FeedbackRoutes: View {
    @Environment(\.openURL) private var openURL
    private enum Route { case github, local }
    @FocusState private var focus: Route?
    let hasRecentFailures: Bool
    let export: () -> Void

    private func focusRing(_ route: Route) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(focus == route ? Color(nsColor: .keyboardFocusIndicatorColor) : .clear, lineWidth: 3)
            .padding(-3)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var github: some View {
        Button { openURL(AppInfo.issues) } label: {
            HStack(spacing: 6) {
                Text(L("在 GitHub 提交问题"))
                Image(systemName: "arrow.up.right").accessibilityHidden(true)
            }
            .fontWeight(.semibold)
            .foregroundStyle(Color.black)
        }
        .buttonStyle(ShandianPrimaryButtonStyle())
        .focused($focus, equals: .github)
        .overlay { focusRing(.github) }
        .accessibilityIdentifier("feedback.github")
        .accessibilityHint(Text(L("在浏览器中打开反馈表单。需登录，提交后公开可见。")))
    }

    private var local: some View {
        Button(action: export) {
            Label(L("导出脱敏诊断…"), systemImage: "square.and.arrow.down")
                .foregroundStyle(Theme.text)
        }
        .buttonStyle(ShandianSecondaryButtonStyle())
        .focused($focus, equals: .local)
        .overlay { focusRing(.local) }
        .accessibilityIdentifier("feedback.export")
        .accessibilityHint(Text(L("只保存 TXT 文件，不自动上传。")))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { github; local }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { github; local }
            }
            Text(L("GitHub 反馈需登录，提交后公开可见。不附诊断也能反馈。"))
            Text(L("可把导出的 TXT 交给 Agent 起草，确认后再用有权限的账号提交。"))
            Divider()
            Text(hasRecentFailures
                 ? L("诊断包含版本、组件状态和近 24 小时内最多 5 条失败摘要，不含视频链接。不会自动上传。")
                 : L("近 24 小时没有可导出的失败记录。仍可反馈，导出只含版本、系统和组件状态。"))
                .font(.system(size: 12))
                .foregroundStyle(Theme.text.opacity(0.80))
        }
        .font(.system(size: 13))
        .foregroundStyle(Theme.text)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LiveFeedbackRoutes: View {
    @ObservedObject var store: DownloadStore
    var body: some View {
        TimelineView(.everyMinute) { _ in
            FeedbackRoutes(hasRecentFailures: store.hasRecentFailure(at: Date())) {
                store.exportDiagnostics()
            }
        }
    }
}

struct FeedbackPage: View {
    let store: DownloadStore
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("反馈问题")).font(.system(size: 17, weight: .bold))
                LiveFeedbackRoutes(store: store)
            }
        }
        .padding(.horizontal, 28).padding(.bottom, 26)
    }
}
