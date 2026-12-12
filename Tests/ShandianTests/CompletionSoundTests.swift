import Testing
@testable import Shandian

@Test func onlySuccessfulTranslationUsesTranslationChime() {
    typealias Result = SubtitlePolisher.ProcessingResult
    #expect(Result("译文", .success, translated: true).playsTranslationSound)
    #expect(!Result("整理完成", .success).playsTranslationSound)
    #expect(!Result("部分译文", .warning, translated: true).playsTranslationSound)
    #expect(!Result("跳过", .skipped).playsTranslationSound)
}
