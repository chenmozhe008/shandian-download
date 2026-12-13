import Foundation
import Testing
@testable import Shandian

struct SubtitleMeaningLayoutTests {
    typealias Cue=SubtitlePolisher.Cue
    let phrase=["This historic launch is just the first","phase of our national rollout."]
    let phase=["这次历史性启动只是第一","阶段的全国推广计划"]
    let opening="Well, we decided to live around that promise today."
    let long="Wherever you go in the world, however far you travel from home,"
    func cue(_ z:String,_ e:String,_ start:Int,_ end:Int)->Cue {
        .init(startMs:start,endMs:end,text:z,secondaryText:e)
    }
    @Test func leavesSourceAndTimeAndDoesNotCrossAnUnclearBoundary() {
        let a=[cue(phase[0],phrase[0],42_900,44_640),cue(phase[1],phrase[1],44_680,46_720)]
        let fixed=SubtitleMeaningLayout.apply(sources:phrase,to:a)
        #expect(fixed.map(\.text) == ["这次历史性启动","只是全国推广的第一阶段"])
        #expect(fixed.map(\.secondaryText)==a.map(\.secondaryText))
        #expect(fixed.map(\.startMs)==a.map(\.startMs))
        #expect(fixed.map(\.endMs)==a.map(\.endMs))
        for blank in [cue(phase[1],phrase[1],45_200,46_720), cue(phase[1],phrase[1],44_500,46_720),
                      cue(phase[1],"- "+phrase[1],44_680,46_720), cue(phase[1],"HOST: "+phrase[1],44_680,46_720),
                      cue("阶段说的是另一个地方",phrase[1],44_680,46_720), cue(phase[1],"[speaker 2] "+phrase[1],44_680,46_720)] {
            let old=[a[0],blank]
            #expect(SubtitleMeaningLayout.apply(sources:[phrase[0],blank.secondaryText!],to:old)==old)
        }
    }
    @Test func stripsOnlySafeFillerAndRetainsBothMeaningUnitsWhenShortening() {
        let source=[opening,"Well! We decided to go!","Well, did you actually decide?", "The well is deep.", long,long, "Wherever you go, it doesn't matter."]
        let a=[cue("嗯 我们决定今天兑现那个承诺",source[0],9500,12780), cue("嗯，我们决定出发！",source[1],14_000,15_000),
               cue("嗯，你究竟决定了吗？",source[2],16_000,17_800),cue("这口井很深",source[3],18_000,19_900),
               cue("无论你走到世界哪个角落 离开家有多远",source[4],59_740,63_260),
               cue("无论你走到世界哪个角落 离开家有多远",source[5],64_000,70_000),
               cue("无论你走到世界哪个角落 离开家有多远",source[6],71_000,73_500)]
        let out=SubtitleMeaningLayout.apply(sources:source,to:a)
        #expect(out[0].text=="我们决定今天兑现那个承诺")
        #expect(out[4].text=="无论身在何处 离家多远")
        for i in [1,2,3,5,6] { #expect(a[i]==out[i]) }
        #expect(SubtitleMeaningLayout.apply(sources:source,to:out)==out)
        #expect(out.map(\.secondaryText)==a.map(\.secondaryText))
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_MEANING_FIXTURES"] != nil))
    func replaysActualRubioAndExportsThroughRealAppPipeline() async throws {
        let folder=URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["SHANDIAN_MEANING_FIXTURES"]))
        let input=try Data(contentsOf:folder.appendingPathComponent("Rubio-最新.en.srt"))
        let original=SubtitlePolisher.parse(String(decoding:input,as:UTF8.self))
        let work=folder.appendingPathComponent("真实入口-旧译回放",isDirectory:true)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        let url=work.appendingPathComponent("Rubio.mp4")
        let english=work.appendingPathComponent("Rubio.en.srt")
        let realVideo = ProcessInfo.processInfo.environment["SHANDIAN_QA_RUBIO"]
        if let realVideo, !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: realVideo)
        }
        let expected:[Int]=[5,16,17,22]
        for (name,changed) in [("Rubio-0.22.107-实际.ass",expected),("Rubio-早期真实对照.ass",[5])] {
            let data=try Data(contentsOf:folder.appendingPathComponent(name))
            let rows=String(decoding:data,as:UTF8.self).split(separator:"\n").filter{$0.hasPrefix("Dialogue:")}
            try #require(rows.count==original.count)
            let c=zip(original,rows).map { o, l -> Cue in
                var value = o
                let body=String(l.split(separator:",",maxSplits:9,omittingEmptySubsequences:false)[9])
                let seg=body.components(separatedBy:#"\N{\rSecondary}"#)
                if seg.count > 1 {
                    value.text=seg[0].replacingOccurrences(of:#"\{[^}]+\}"#,with:"",options:.regularExpression)
                    value.secondaryText=seg[1]
                }
                return value
            }
            let result=SubtitleMeaningLayout.apply(sources:original.map(\.text),to:c)
            #expect(c.indices.filter{c[$0] != result[$0]}.map{$0+1}==changed)
            #expect(result.map(\.secondaryText)==c.map(\.secondaryText))
            if changed.count>1 {
                try input.write(to:english)
                var conf=SubtitlePolishConfig();conf.provider = .ollama;conf.bilingual=true;conf.aiEnabled=true
                let map=Dictionary(uniqueKeysWithValues:zip(original,c).map{($0.text,$1.text+"\n"+$0.text)})
                let started = ContinuousClock.now
                let decision = await SubtitlePolisher.process(videoURL:url,config:conf,mode:.translate,movieSubtitleLookup:MovieSubtitleLookup(fetch:{_,_ in nil}),aiTranslator:{src,_,_ in (src.map{map[$0] ?? $0},true)})
                let produced=try String(contentsOf:work.appendingPathComponent("Rubio.zh-en.ass"),encoding:.utf8)
                #expect(decision?.status == .success)
                if realVideo == nil {
                    let gold=SubtitlePolisher.renderASS(result,bilingual:true,allowCombinedText:false)
                    #expect(produced==gold)
                } else {
                    let actual = SubtitlePolisher.parseASSPlainText(produced)
                    #expect(actual.count == original.count)
                    #expect(actual.map(\.startMs) == original.map { $0.startMs / 10 * 10 })
                    #expect(actual.map(\.endMs) == original.map { $0.endMs / 10 * 10 })
                    #expect(zip(actual, original).allSatisfy { $0.text.hasSuffix($1.text) })
                    #expect(actual[4].text.hasPrefix("我们决定今天兑现那个承诺"))
                    #expect(actual[6].text.contains("www.America.gov/passport"))
                    #expect(actual[15].text.hasPrefix("这次历史性启动\n"))
                    #expect(actual[16].text.hasPrefix("只是全国推广的第一阶段\n"))
                    #expect(actual[21].text.hasPrefix("无论身在何处 离家多远\n"))
                    print("RUBIO COMBINED EXPORT", started.duration(to: .now), "status", String(describing: decision?.status))
                }
                #expect(try Data(contentsOf:english)==input)
                print("RUBIO REAL REPLAY edited",changed,"retained English and time",original.count)
            }
            #expect(try Data(contentsOf:folder.appendingPathComponent(name))==data)
        }
    }
}

extension SubtitleMeaningLayoutTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_MEANING_HOLDOUT"] != nil))
    func runsNewPublicTrackViaNativePrimaryThenExports() async throws {
        let p=URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["SHANDIAN_MEANING_HOLDOUT"]))
        let official=p.appendingPathComponent("NASA-Phantom-Planet.en.srt")
        let data=try Data(contentsOf:official)
        let work=p.appendingPathComponent("新留出-本机真实输出",isDirectory:true)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        let title="The Tale of the Phantom Planet"
        let source=work.appendingPathComponent(title+".en.srt")
        try data.write(to:source)
        let vid=work.appendingPathComponent(title+".mp4")
        let cues=SubtitlePolisher.parse(String(decoding:data,as:UTF8.self))
        #expect(cues.count==56)
        var c=SubtitlePolishConfig(); c.provider = .ollama; c.model="qwen3:8b"; c.aiEnabled=true;c.bilingual=true
        let start=ContinuousClock.now
        let result=try #require(await SubtitlePolisher.process(videoURL:vid,config:c,mode:.translate,movieSubtitleLookup:MovieSubtitleLookup(fetch:{_,_ in nil})))
        let elapsed=start.duration(to:.now)
        let ass=try String(contentsOf:work.appendingPathComponent(title+".zh-en.ass"),encoding:.utf8)
        let out=SubtitlePolisher.parseASSPlainText(ass)
        #expect(out.count==cues.count)
        #expect(out.map(\.startMs)==cues.map{$0.startMs/10*10})
        #expect(out.map(\.endMs)==cues.map{$0.endMs/10*10})
        #expect(try Data(contentsOf:source)==data)
        #expect(try Data(contentsOf:official)==data)
        let dual=ass.components(separatedBy:#"{\rSecondary}"#).count-1
        print("PHANTOM ACTIVE",elapsed,"rows",out.count,"dual",dual,"completion",result.status.rawValue)
    }
}
