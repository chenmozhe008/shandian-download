import Foundation
import Testing
@testable import Shandian

struct SubtitleExportCautionTests {
    @Test func marksPreciseSignalsButNotVerifiedConversionsOrNames() {
        func marks(_ s:String,_ t:String)->Bool { SubtitleExportCaution.needsReview(source:s,target:t) }
        #expect(marks("Visit example.org backslash passport","请访问 example.org 反斜杠护照"))
        #expect(!marks("Visit example.org backslash passport","请访问 example.org/passport"))
        #expect(!marks("Use a backslash in the shell.","在命令行使用反斜杠"))
        #expect(!marks("Pay $25,000 in the morning.","早上付 $2.5 万"))
        #expect(marks("Pay $25,000 in the morning.","早上付 $2500"))
        #expect(marks("Measure 50 micrograms.","测量 50 毫克"))
        #expect(!marks("Measure 1000 milligrams.","测量 1 克"))
        #expect(!marks("Measure 1 liter.","测量 1000 毫升"))
        #expect(!marks("The tank is 5 liters.","油箱重 5 公斤")) // incompatible dimensions: out of narrow automatic scope.
        #expect(marks("Use 50 micrograms, not 50 milligrams.","用 50 毫克，不是 50 微克"))
        #expect(!marks("Use 50 micrograms, not 50 milligrams.","用 50 微克，不是 50 毫克"))
        #expect(!marks("ICESat-2","ICESat-2"))
        #expect(!marks("Aldo.","Aldo."))
    }
    @Test func messageOmitsTimeCodesAndPreservesExistingOutcome() {
        let sources=Array(repeating:"Measure 50 micrograms.",count:4)
        let cues=[12_400,66_010,3_661_100,3_790_100].map { t in
            SubtitlePolisher.Cue(startMs:t,endMs:t+600,text:"测量 50 毫克", secondaryText:sources[0])
        }
        let raw=SubtitlePolisher.ProcessingResult("已生成双语字幕",.success,translated:true)
        let addition=SubtitleExportCaution.appending(to:raw.message,sources:sources,cues:cues)
        let decorated=SubtitlePolisher.ProcessingResult(addition,raw.status,translated:raw.translated)
        #expect(decorated.message.hasPrefix(raw.message+" · "))
        #expect(addition == raw.message + " · " + L("建议核对字幕"))
        #expect(!addition.contains("0:12") && !addition.contains("1:06"))
        #expect(decorated.status==raw.status && decorated.playsTranslationSound==raw.playsTranslationSound)
        #expect(SubtitleExportCaution.appending(to:raw.message,sources:[],cues:cues)==raw.message)
    }
    @Test func alsoHidesOldStoredReviewTimesWithoutChangingOtherNumbers() {
        let note = L("建议核对字幕")
        #expect(SubtitleExportCaution.compactDisplay("已生成双语字幕 · 建议核对字幕 0:15") == "已生成双语字幕 · " + note)
        #expect(SubtitleExportCaution.compactDisplay("已生成双语字幕 · 建议核对字幕 0:15、1:08、1:00:01 等 4 处") == "已生成双语字幕 · " + note)
        #expect(SubtitleExportCaution.compactDisplay("Bilingual captions · Check captions at 0:15 (4 places)") == "Bilingual captions · " + note)
        #expect(SubtitleExportCaution.compactDisplay("视频时长 0:15，字幕处理 100%") == "视频时长 0:15，字幕处理 100%")
    }

    @Test func realOutputNoticesOnlyOnExistingExportResult() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let input="1\n00:00:19,640 --> 00:00:21,300\nVisit example.org backslash passport\n"
        let video=folder.appendingPathComponent("Test.mp4")
        let source=folder.appendingPathComponent("Test.en.srt")
        try input.write(to:source,atomically:true,encoding:.utf8)
        var c=SubtitlePolishConfig(); c.aiEnabled=true; c.bilingual=true
        let result=try #require(await SubtitlePolisher.process(videoURL:video,config:c,mode:.translate,movieSubtitleLookup:MovieSubtitleLookup(fetch:{_,_ in nil}),aiTranslator:{ sources,_,_ in (sources.map { "访问 example.org 反斜杠护照\n"+$0 },true) }))
        #expect(result.status == .success)
        #expect(result.playsTranslationSound)
        #expect(result.message.contains(L("建议核对字幕")))
        #expect(!result.message.prefix(while: { !$0.isNewline }).contains("0:19"))
        #expect(result.message.contains("00:00:19"))
        let ass=try String(contentsOf:folder.appendingPathComponent("Test.zh-en.ass"),encoding:.utf8)
        #expect(ass.contains("访问 example.org 反斜杠护照"))
        #expect(ass.contains("Visit example.org backslash passport"))
        #expect(ass.contains("0:00:19.64,0:00:21.30"))
        #expect(try String(contentsOf:source,encoding:.utf8)==input)
    }

    @Test func ignoresReadingSpeedAndLineLengthWithoutSemanticErrors() {
        let sources = ["This is a very fast spoken sentence with no numbers or links."]
        let cues = [SubtitlePolisher.Cue(
            startMs: 15_000,
            endMs: 16_200,
            text: "这是一句语速非常快而且单行字数略长但翻译意思完全正确的字幕",
            secondaryText: sources[0]
        )]
        #expect(SubtitleExportCaution.readingTooFast(cues[0]))
        #expect(SubtitleStyleStandard.exceedsLineTarget(cues[0].text))
        let plain = SubtitleExportCaution.appending(to: "已生成双语字幕", sources: sources, cues: cues, renderTimes: [15_000], details: true)
        #expect(plain == "已生成双语字幕")
    }
}
