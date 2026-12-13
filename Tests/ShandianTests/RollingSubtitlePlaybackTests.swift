import XCTest
@testable import Shandian

final class RollingSubtitlePlaybackTests: XCTestCase {
    private typealias Cue = SubtitlePolisher.Cue
    private func source() -> [Cue] {
        [.init(startMs: 1200,endMs: 4400,text:"Today we are unveiling Vector"),
         .init(startMs: 4400,endMs: 7100,text:"Studio. Built for demanding projects"),
         .init(startMs: 7100,endMs: 9900,text:"in design and engineering.")]
    }
    private func group() -> [Cue] {
        [.init(startMs: 1200,endMs: 9900,text:source().map(\.text).joined(separator:" "))]
    }
    func testOpeningDoesNotShowFutureSentence() {
        let audio = [RollingSubtitlePlayback.Word(text:"built",start:5630),
                     .init(text:"for",start:5820),.init(text:"demanding",start:6090)]
        let out = RollingSubtitlePlayback.timed(group(),original:source(),audio:audio)
        XCTAssertEqual(out.map(\.text),["Today we are unveiling Vector Studio.","Built for demanding projects in design and engineering."])
        XCTAssertEqual(out.map(\.startMs),[1200,5480])
        XCTAssertEqual(out.map(\.endMs),[5480,9900])
        XCTAssertFalse(out.first?.text.contains("demanding") ?? true)
    }
    func testNoWhisperDoesNotDisplayJoinedParagraphOrGuessSeconds() {
        let out = RollingSubtitlePlayback.timed(group(),original:source(),audio:[])
        XCTAssertEqual(out.map(\.text),source().map(\.text))
        XCTAssertEqual(out.map(\.startMs),[1200,4400,7100])
    }
    func testRepeatedAudioAnchorDoesNotGuess() {
        let hits = [5500,6700].flatMap { time in
            [RollingSubtitlePlayback.Word(text:"built",start:time),.init(text:"for",start:time+160),.init(text:"demanding",start:time+320)]
        }
        let out = RollingSubtitlePlayback.timed(group(),original:source(),audio:hits)
        XCTAssertEqual(out.map(\.startMs),[1200,4400,7100])
    }
    func testWhisperSubwordTokensAreRebuilt() throws {
        let payload = #"{"transcription":[{"tokens":[{"text":"[_BEG_]","t_dtw":0},{"text":" Build","t_dtw":560},{"text":"ing","t_dtw":578},{"text":" your","t_dtw":591},{"text":" next","t_dtw":614}]}]}"#
        XCTAssertEqual(RollingSubtitlePlayback.whisperWords(Data(payload.utf8)).map(\.text),["building","your","next"])
    }
}
