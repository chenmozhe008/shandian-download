import Foundation

enum SubtitleGenre: String, Codable, CaseIterable, Sendable {
    case automatic, dialogue, tutorial, interview, general

    var label: String {
        switch self {
        case .automatic: L("自动判断")
        case .dialogue: L("影视对白")
        case .tutorial: L("技术演示")
        case .interview: L("访谈口述")
        case .general: L("通用字幕")
        }
    }

    func resolved(title: String, sources: [String]) -> Self {
        guard self == .automatic else { return self }
        let sample = sources.prefix(120)
        if MovieSubtitleLookup.Release(title) != nil ||
            title.range(of: #"(?i)\bS\d{1,2}E\d{1,3}\b"#, options: .regularExpression) != nil ||
            sample.filter({ $0.contains("\n-") || $0.hasPrefix("- ") }).count >= max(2, sample.count / 10) {
            return .dialogue
        }
        let topic = title + " " + sample.joined(separator: " ")
        let signals = ["developer", "developers", "programming", "debug", "codebase", "coding", "pull request",
                       "source code", "API", "terminal", "framework", "git", "compiler", "CI", "HTML", "tutorial", "SDK"]
        if signals.lazy.filter({ SubtitleTerminology.containsTerm($0, in: topic) }).prefix(2).count >= 2 {
            return .tutorial
        }
        if title.range(of: #"(?i)\b(interview|podcast|conversation|Q&A)\b|访谈|播客"#, options: .regularExpression) != nil {
            return .interview
        }
        return .general
    }

    var instructions: String {
        switch self {
        case .dialogue: "影视对白，按人物关系和情绪说人话，保留称呼、反讽和悬念，不解释台词。"
        case .tutorial: "技术演示，突出操作与结果。保留产品、命令、快捷键和版本号。根据上下文区分界面名称和普通动词。"
        case .interview: "访谈，略去无意义口头填充，保留立场、不确定语气、转折和有意的重复。"
        default: "简洁自然，保留说话人的语气。"
        }
    }

    func terms(for sources: [String]) -> [String] {
        guard self == .tutorial else { return [] }
        let reference = sources.joined(separator: " ")
        let terms = [
            ("table of contents", "目录"), ("table of content", "目录"), ("pull request", "拉取请求"),
            ("CI", "CI（持续集成）"), ("codebase", "代码库"), ("prompt", "提示词"),
            ("persistent mode", "持久模式"), ("context window", "上下文窗口"), ("repository", "代码仓库"),
            ("inference", "推理"), ("fine-tuning", "微调"), ("unit tests", "单元测试")
        ]
        var clues: [String] = []
        let lower = reference.lowercased()
        if lower.contains("console"), lower.range(of: #"\b(?:play(?:ing)? (?:any |a |the )?games?|game console|handheld)\b"#, options: .regularExpression) != nil {
            clues.append("console = 指游戏设备时译游戏机或掌机，开发工具中仍译控制台")
        }
        if lower.contains("telescope"), lower.contains("zoom") {
            clues.append("telescope = 望远镜（若演示变焦观景，是用望远镜看）")
        }
        return clues + terms.compactMap { key, value in
            SubtitleTerminology.containsTerm(key, in: reference) ? "\(key) = \(value)" : nil
        }
    }
}

/// Bound to source indices, including sparse retries and two-speaker cues. Budgets are soft.
struct SubtitleTranslationPlan: Sendable {
    let genre: SubtitleGenre
    let lineTarget: Int
    let budgets: [Int]

    init(genre: SubtitleGenre, width: Int, cues: [SubtitlePolisher.Cue]) {
        self.genre = genre
        let limit = width < 1080 ? min(12, max(6, (width - 80) / 40)) : min(16, max(10, (width - 144) / 70))
        lineTarget = limit
        budgets = cues.map {
            let duration = min(7000, max(0, $0.endMs - $0.startMs))
            return min(limit, max(4, duration * SubtitleStyleStandard.adultCharactersPerSecond / 1000))
        }
    }

    private init(genre: SubtitleGenre, lineTarget: Int, budgets: [Int]) {
        self.genre = genre
        self.lineTarget = lineTarget
        self.budgets = budgets
    }

    func selecting<S: Sequence>(_ indices: S) -> Self where S.Element == Int {
        Self(genre: genre, lineTarget: lineTarget, budgets: indices.map { budgets[$0] })
    }

    func guidance(groups: [[String]]) -> String {
        guard groups.count == budgets.count else { return "" }
        let targets = zip(groups, budgets).flatMap { group, budget in
            Array(repeating: String(max(4, budget / max(1, group.count))), count: group.count)
        }
        return "\(genre.instructions) 按编号顺序每条建议字数（半角算半字）：\(targets.joined(separator: "、"))。尽量一行，忠实优先，必要时可超。"
    }
}
