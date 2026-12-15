import Foundation
import UniformTypeIdentifiers

/// 视频是资源类型；影视是内容类别。下载协议和文件大小都不是影视证据。
enum MediaLibraryCategory {
    private static let nonFilm = try! NSRegularExpression(pattern:
        #"(?i)\b(?:tutorial|walkthrough|webinar|unboxing|tutorials|advertisement|gameplay|game[ ._-]+trailer|product[ ._-]+(?:demo|launch|teaser|trailer|film)|capability[ ._-]+film|behind[ ._-]+the[ ._-]+scenes|making[ ._-]+of)\b|教程|教学|教学片|直播回放|广告成片|产品(?:演示|发布|预告|宣传)|游戏(?:预告|宣传)|剪辑教程|幕后|拍摄花絮"#
    )
    private static let episode = try! NSRegularExpression(pattern:
        #"(?i)(?:^|[^a-z0-9])s\d{1,2}[ ._-]*e\d{1,3}(?:[^a-z0-9]|$)|\bseason[ ._-]*\d{1,2}\b|(?:第[0-9一二三四五六七八九十]+季)(?:[\s.:：·_-]|$)|(?:电视剧|电视連續劇|電視劇|剧集|劇集|美剧|美劇|韩剧|韓劇|日剧|日劇|短剧|短劇)(?:.{0,8}(?:全集|正片|预告|預告|第[0-9一二三四五六七八九十]+集))"#
    )
    private static let screenLabel = try! NSRegularExpression(pattern:
        #"(?i)(?:电影|電影|纪录片|紀錄片|院线|院線|影视|影視|美剧|美劇|剧集|劇集|电视剧|電視劇)[ ._:：·-]*(?:官方|正式|首支|终极|終極|先导|先導)?[ ._:：·-]*(?:预告|預告|先导片|先導片|正片|全片)|\b(?:feature[ ._-]+film|full[ ._-]+(?:movie|film)|(?:movie|film|tv[ ._-]+series|series)[ ._-]+(?:official[ ._-]+)?(?:trailer|teaser)|(?:trailer|teaser)[ ._-]+for[ ._-]+the[ ._-]+(?:movie|film|series))\b"#
    )
    private static let year = try! NSRegularExpression(pattern: #"(?<![0-9])(?:19|20)[0-9]{2}(?![0-9])"#)
    private static let resolution = try! NSRegularExpression(pattern: #"(?i)(?<![a-z0-9])(?:480p|576p|720p|1080p|2160p|4320p|4k)(?![a-z0-9])"#)
    private static let distribution = try! NSRegularExpression(pattern: #"(?i)\b(?:blu[. _-]?ray|web[. _-]?(?:dl|rip)|b[rd]rip|dvdrip|hdtv|remux|criterion)\b"#)
    private static let codec = try! NSRegularExpression(pattern: #"(?i)\b(?:h[. _]?26[45]|x26[45]|hevc|av1)\b"#)
    private static let releaseExtras = try! NSRegularExpression(pattern: #"(?i)\b(?:chs[ &+._-]*eng|cht[ &+._-]*eng|ddp[ ._-]*[57]\.1|truehd|dolby[ ._-]+atmos|mandarin[ ._-]+chs)\b|中英(?:双语|雙語|字幕)"#)
    private static let yearTrailer = try! NSRegularExpression(pattern: #"(?i)\bofficial[ ._-]+(?:trailer|teaser)\b"#)

    private static func matches(_ re: NSRegularExpression, _ value: String) -> Bool {
        re.firstMatch(in: value, range: NSRange(value.startIndex..., in:value)) != nil
    }

    static func screenWork(_ name: String) -> Bool {
        let value = String(name.prefix(260)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !matches(nonFilm, value) else { return false }
        if matches(episode, value) || matches(screenLabel, value)
            || value.range(of: #"《[^》]+》[ ：:·-]*(?:官方|正式|终极|終極|先导|先導)?[ ：:·-]*(?:电影预告|電影預告|官方预告|官方預告|正式预告|正式預告|纪录片|紀錄片)"#, options: .regularExpression) != nil { return true }
        if MovieSubtitleLookup.Release(value) != nil { return true }
        guard matches(year,value) else { return false }
        if matches(yearTrailer,value) { return true }
        return matches(resolution,value) && (matches(distribution,value) || (matches(codec,value) && matches(releaseExtras,value)))
    }

    // 迅雷旧记录可能只留有发行目录名，末尾的发布组不是文件扩展名。
    // 只在同一个名字中识别完整的发行信息；不凭缓存封面、年份、体积或下载渠道推断。
    private static let packageResolution = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])(?:u?hd[ ._-]?)?(?:480p|576p|720p|1080p|2160p|4320p|4k)(?![a-z0-9])"#)
    private static let packageAudio = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])(?:aac|ac3|eac3|dts|ddp|truehd)(?![a-z0-9])"#)
    private static let packageLanguage = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])(?:chs|cht|eng|zh-hans|zh-hant)(?![a-z0-9])|中英双语|中文字幕"#)
    private static let ordinaryClip = try! NSRegularExpression(pattern:
        #"(?i)会议|录屏|屏幕录制|培训|婚礼|家庭录像|\b(?:meeting|screencast|screen[. _-]*recording|wedding)\b"#)

    static func fromThunder(main: String?, name: String?, folder: String?, title: String, done: Bool) -> Category {
        let labels = [title, folder].compactMap { $0 }
        let stored = [name, folder, title].compactMap { $0 }
        let known = stored.first { FileSelection.videoExt.contains(($0 as NSString).pathExtension.lowercased()) }
        let file = main ?? known
        let base = fromFile(main: file, labels: labels)
        guard done else { return base }
        // 实际主文件优先；已知普通视频不借用同目录中另一部作品的发行特征。
        if let file {
            guard base != .other else { return base }
            if !screenWork(file), matches(nonFilm, file) || matches(ordinaryClip, file) { return .video }
        }
        guard base != .movie else { return base }
        let candidates = file.map { [$0] } ?? stored
        guard !candidates.contains(where: { matches(nonFilm, $0) || matches(ordinaryClip, $0) }) else { return base }
        func hasReleaseEvidence(_ value: String) -> Bool {
            guard value.count <= 260,
                  let y = year.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  y.range.location > 0, matches(packageResolution, value) else { return false }
            return matches(distribution, value) || (matches(codec, value) && matches(packageAudio, value)
                && matches(packageLanguage, value))
        }
        guard candidates.contains(where: hasReleaseEvidence) else { return base }
        // 已完成的旧任务有时只留下种子名和实际下载目录。只有目录本身有完整发行信息，
        // 才把记录里的 .torrent 视作来源；实际主文件是种子时，前面已返回「其他」。
        let folderHasReleaseEvidence = folder.map(hasReleaseEvidence) ?? false
        if file == nil && stored.contains(where: { text in
            let ext = (text as NSString).pathExtension.lowercased()
            if ext == "torrent" { return !(folderHasReleaseEvidence && text != folder) }
            return !ext.isEmpty && (FileSelection.subtitleExt.contains(ext) || UTType(filenameExtension: ext)?.isDeclared == true)
        }) { return .other }
        return .movie
    }

    static func fromFile(main: String?, labels: [String] = [], hostedOnCloud: Bool = false) -> Category {
        if hostedOnCloud { return .cloud }
        // Explicit evidence of a nonvideo file wins over packaging names (e.g. .zip or .pkg).
        let mediaName: String?
        if let main, !main.isEmpty, !(main as NSString).pathExtension.isEmpty {
            guard FileSelection.videoExt.contains((main as NSString).pathExtension.lowercased()) else { return .other }
            mediaName = main
        } else {
            mediaName = labels.first { FileSelection.videoExt.contains(($0 as NSString).pathExtension.lowercased()) }
        }
        guard let mediaName else { return .other }
        if matches(nonFilm, mediaName) { return .video }
        return ([mediaName] + labels).contains(where: screenWork) ? .movie : .video
    }
}
