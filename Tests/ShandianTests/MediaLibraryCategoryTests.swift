import Foundation
import Testing
@testable import Shandian

@MainActor struct MediaLibraryCategoryTests {
    @Test func distinguishesFilmSeriesAndTrailersFromOrdinaryClips() {
        for name in [
            "The Odyssey 2026 1080p BluRay HEVC x265 5.1 BONE.mkv",
            "欢迎来龙餐馆.Once Upon A Time in the Middle East.2026.1080p.H265.AAC.Mandarin.CHS&ENG-BITBA.mp4",
            "Heart.of.the.Beast.2026.1080p.AMZN.WEB-DL.DDP5.1.H.264-KyoGo.mkv",
            "Western.Story.S01E04.1080p.mkv", "某剧 第2季 全集.mp4", "电视剧《某故事》正片.mp4",
            "电影预告《远方》.mp4", "The New Story.2026.Official.Trailer.mp4",
        ] { #expect(MediaLibraryCategory.fromFile(main: name) == .movie, "\(name)") }
        for name in [
            "最终成片.mp4", "133f84669b4e4510a5caf2204af9de9c.mp4", "会议.mov",
            "capability-film-137s.mp4", "方案 2026 1080p H265.mp4", "电视剧剪辑教程.mp4",
            "Product Launch Official Trailer 2026.mp4", "桌面录屏 2026.mp4",
        ] { #expect(MediaLibraryCategory.fromFile(main: name) == .video, "\(name)") }
        #expect(MediaLibraryCategory.fromFile(main:"data.zip",labels:["The Odyssey 2026 1080p BluRay"]) == .other)
        #expect(MediaLibraryCategory.fromFile(main:"The Odyssey 2026 1080p BluRay HEVC.mkv",hostedOnCloud:true) == .cloud)
        #expect(!MediaLibraryCategory.screenWork("电影预告怎么剪的教程"))
        #expect(MediaLibraryCategory.screenWork("电影预告《远方》"))
    }

    @Test func completedThunderHistoryUsesReleaseEvidenceWithoutNeedingFiles() {
        let a = "远岸.2024.HD1080P.AAC.H264.CHS-ENG.Group8"
        let b = "暮色.V2.2025.HD1080P.AAC.H264.CHS.Group7"
        func classify(_ name: String?, _ folder: String?, _ file: String? = nil,
                      title: String = "远岸 2024", done: Bool = true) -> Shandian.Category {
            MediaLibraryCategory.fromThunder(main: file, name: name, folder: folder, title: title, done: done)
        }
        #expect(classify(a, nil) == .movie)
        #expect(classify(nil, b) == .movie)
        #expect(classify(b, b, title: "暮色 V2 2025") == .movie)
        #expect(classify(a, a, a + ".mkv") == .movie)
        #expect(classify("Film.2025.1080p.WEB-DL.x264-Team", nil) == .movie)
        #expect(classify(a, a, done: false) == .other)
        #expect(classify(nil, nil) == .other)
        #expect(classify("会议 2026", "2026.1080p") == .other)
        #expect(classify("普通视频.2024.HD1080P.H264", nil) == .other)
        #expect(classify("甲.2026.HD1080P", "乙.AAC.H264.CHS") == .other)
        #expect(classify("教程." + a, nil) == .other)
        #expect(classify(a, a, "会议.mov") == .video)
        #expect(classify("随拍.mp4", nil) == .video)
        #expect(classify("随拍.mp4", a) == .video)
        #expect(classify("会议.mov", "Film.2025.1080p.WEB-DL.x264-Team") == .video)
        #expect(classify(nil, nil, title: "记录.2024.HD1080P.AAC.H264.CHS.dmg") == .other)
        #expect(classify("Vlog.mp4", "海报.JPG") == .video)
        #expect(classify("桌面录屏." + a + ".mp4", nil) == .video)
        for ext in ["dmg", "JPG", "zip", "srt", "pdf"] {
            #expect(classify(a, a, "附件." + ext) == .other)
            #expect(classify(a + "." + ext, a) == .other)
        }
    }

    @Test func oldThunderSeedNameCannotHideMovieEvidenceInTheDownloadFolder() {
        let seed = "远方-HD1080P-MKV-中文字幕-2.15GB.example.torrent"
        let folder = "【影视发布】远方.[国语配音+中文字幕].Far.Away.2026.1080p.iQIYI.WEB-DL.H264.AAC-Group"
        #expect(MediaLibraryCategory.fromThunder(main: nil, name: seed, folder: folder,
            title: "远方 HD1080P MKV torrent", done: true) == .movie)
        #expect(MediaLibraryCategory.fromThunder(main: nil, name: seed, folder: nil,
            title: folder, done: true) == .other)
        #expect(MediaLibraryCategory.fromThunder(main: seed, name: seed, folder: folder,
            title: "远方", done: true) == .other)
        #expect(MediaLibraryCategory.fromThunder(main: nil, name: seed, folder: folder,
            title: "远方", done: false) == .other)
        #expect(MediaLibraryCategory.fromThunder(main: nil, name: "附件.zip", folder: folder,
            title: "远方", done: true) == .other)
        #expect(MediaLibraryCategory.fromThunder(main: nil, name: seed, folder: "普通目录",
            title: "远方", done: true) == .other)
    }

    @Test func mapsTheEngineReceiptWithoutDependingOnProtocol() throws {
        func item(_ name: String, _ url: String, _ transport: String) throws -> Item {
            let data = try JSONSerialization.data(withJSONObject:[
                "id":"qa","protocol":transport,"status":"done",
                "meta":["req":["url":url],"res":["files":[["name":name,"size":100]]]],
                "progress":["speed":0,"downloaded":100],
            ])
            return DownloadStore.item(from: try JSONDecoder().decode(EngineTask.self, from: data))
        }
        let clip = try item("最终成片.mp4","https://example.test/file.mp4","http")
        #expect(clip.category == .video)
        #expect(clip.file?.lastPathComponent == "最终成片.mp4")
        #expect(try item("论文.zip","magnet:?xt=urn:btih:abcd","bt").category == .other)
        #expect(try item("Example.S01E06.mkv","magnet:?xt=urn:btih:abcd","bt").category == .movie)
        #expect(try item("电影预告.mp4","https://pan.baidu.com/example","http").category == .cloud)
    }
}
