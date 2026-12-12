import SwiftUI

/// Intentionally separate from the subtitles writer; the only row action is
/// going to the provider's validated HTTPS detail page in the user's browser.
struct SubtitleDiscoverySheet: View {
    let release: MovieSubtitleLookup.Release
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var report: MovieSubtitleLookup.DiscoveryReport?

    init(release: MovieSubtitleLookup.Release) {
        self.init(release: release, initialReport: nil)
    }

    init(release: MovieSubtitleLookup.Release, initialReport: MovieSubtitleLookup.DiscoveryReport?) {
        self.release = release
        _report = State(initialValue: initialReport)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("在线字幕候选")).font(.title2.weight(.semibold))
            Text(release.searchTitle).font(.headline).textSelection(.enabled)
            Text(L("只搜索片名和年份或集数，不上传视频或字幕。候选未经核验，不会自动使用。"))
                .foregroundStyle(.secondary)
            if let report {
                ForEach(MovieSubtitleLookup.Site.allCases, id: \.self) { site in
                    Text(site.label + " · " + label(report.status[site] ?? .timedOut))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !report.candidates.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(report.candidates) { row in
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.title).lineLimit(2)
                                    Text(row.site.label + " · " + (row.matchesReleaseName
                                        ? L("发布名相同，文件未核验")
                                        : L("同片或同集，发布版本不同")))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let url = row.browserURL {
                                    Button(L("打开来源页面")) { openURL(url) }
                                }
                            }
                            Divider()
                        }
                    }
                }
            } else {
                ProgressView(L("正在查找候选…"))
            }
            HStack {
                Spacer()
                Button(L("关闭")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 540)
        .task {
            guard report == nil else { return }
            let result = await MovieSubtitleLookup.discover(release)
            if !Task.isCancelled { report = result }
        }
    }

    private func label(_ status: MovieSubtitleLookup.DiscoveryStatus) -> String {
        switch status {
        case .found: L("找到候选")
        case .noMatch: L("未找到匹配的候选")
        case .blocked: L("站点限制访问")
        case .unavailable: L("暂时无法查询")
        case .timedOut: L("查询超时")
        }
    }
}
