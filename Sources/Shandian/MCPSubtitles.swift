import Foundation

struct MCPSubtitleRequest: Codable, Sendable {
    let action: String
    var id: UUID?
    var url: String?
    var file: String?
}

struct MCPVideoSummary: Codable, Sendable {
    let id: UUID
    let title: String
    let videoStatus: String
    let stage: String?
    let progress: Double?
    let subtitleStatus: String?
    let message: String?
}

struct MCPSubtitleReply: Codable, Sendable {
    let status: String
    var id: UUID?
    var stage: String?
    var progress: Double?
    var videoStatus: String?
    var videoPath: String?
    var subtitleStatus: String?
    var subtitlePath: String?
    var message: String?
    var settings: String?
    var videos: [MCPVideoSummary]?
}

struct MCPSubtitleJob {
    let input: String
    var videoID: UUID?
    var localVideo: URL?
    var localResult: SubtitlePolisher.ProcessingResult?
}

enum MCPSubtitlePolicy {
    static let settings = "闪电全能下载 → 设置 → 视频字幕 → AI 字幕翻译与校对"

    static func configState(_ config: SubtitlePolishConfig, localModels: [String]? = nil) -> MCPSubtitleReply {
        guard config.isConfiguredForAI else {
            return .init(status: "needs_setup", message: "请开启字幕翻译，并选择本机模型或配置已有的 API。", settings: settings)
        }
        guard config.provider == .ollama else {
            return .init(status: "configured", message: "已选择字幕服务，实际翻译时验证连接。云端服务可能按用量计费。")
        }
        guard let localModels else {
            return .init(status: "local_unreachable", message: "请启动 Ollama，再点「重新检测」。", settings: settings)
        }
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        func normalized(_ id: String) -> String { id.contains(":") ? id : id + ":latest" }
        guard localModels.contains(where: { normalized($0) == normalized(model) }) else {
            return .init(status: "local_model_missing", message: "所选模型未下载。可在「视频字幕」里选一个已安装模型，或从模型卡片下载。", settings: settings)
        }
        return .init(status: "configured", message: "本机模型已就绪。")
    }

    static func localVideo(_ raw: String) -> URL? {
        guard raw.hasPrefix("/"), raw.utf8.count <= 8_192 else { return nil }
        let url = URL(fileURLWithPath: raw).standardizedFileURL
        let recovered = url.resolvingSymlinksInPath()
        guard ["mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "flv", "wmv", "mpg", "mpeg", "mts", "m2ts"].contains(recovered.pathExtension.lowercased()),
              (try? recovered.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: recovered.path) else { return nil }
        return recovered
    }

    static func videoLink(_ raw: String) -> String? {
        guard raw.utf8.count <= 8_192, let p = URLComponents(string: raw), ["https", "http"].contains(p.scheme?.lowercased() ?? ""),
              let h = p.host, !h.isEmpty, p.user == nil, p.password == nil,
              LinkKind.of(raw) == .videoSite, !LinkKind.isLiveStreamURL(raw), !LinkKind.isBilibiliLiveHomePage(raw),
              !LinkKind.isWeChatChannelShare(raw), LinkKind.baiduShareURL(raw) == nil,
              LinkKind.xunleiShareURL(raw) == nil, LinkKind.quarkShareURL(raw) == nil,
              LinkKind.alipanShareURL(raw) == nil, FeishuMedia.documentURL(raw) == nil else { return nil }
        return raw
    }

    static func outcome(id: UUID, video: String?, result: SubtitlePolisher.ProcessingResult) -> MCPSubtitleReply {
        let path = result.outputURL?.path
        let isBilingual = path.map {
            URL(fileURLWithPath: $0).pathExtension.lowercased() == "ass"
                && FileManager.default.isReadableFile(atPath: $0)
        } ?? false
        let subtitleStatus = result.status == .skipped ? "skipped"
            : (isBilingual ? (result.status == .success ? "done" : "partial") : "not_produced")
        return .init(status: "finished", id: id, videoStatus: "done", videoPath: video,
                     subtitleStatus: subtitleStatus, subtitlePath: isBilingual ? path : nil, message: result.message)
    }
}
