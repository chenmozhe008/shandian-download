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
