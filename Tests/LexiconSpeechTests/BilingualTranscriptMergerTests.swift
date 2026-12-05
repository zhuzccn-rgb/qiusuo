import XCTest
import LexiconSpeech

final class BilingualTranscriptMergerTests: XCTestCase {
    func testSpeechLocaleSpecParsing() {
        XCTAssertEqual(SpeechLocaleSpec.parse("zh-en"), .bilingual(primary: "zh-CN", secondary: "en-US"))
        XCTAssertEqual(SpeechLocaleSpec.parse("yue-en"), .bilingual(primary: "zh-HK", secondary: "en-US"))
        XCTAssertEqual(SpeechLocaleSpec.parse("zh-CN"), .single("zh-CN"))
        XCTAssertEqual(SpeechLocaleSpec.parse("en-US"), .single("en-US"))
    }

    func testPureChinesePrefersHighConfidencePrimaryTokens() {
        let primary = [
            TimedSpeechToken(text: "今", start: 0.0, end: 0.2, confidence: 0.99),
            TimedSpeechToken(text: "天", start: 0.2, end: 0.4, confidence: 0.99),
            TimedSpeechToken(text: "上", start: 0.4, end: 0.6, confidence: 0.98),
            TimedSpeechToken(text: "课", start: 0.6, end: 0.8, confidence: 0.99),
            TimedSpeechToken(text: "。", start: 0.8, end: 0.9, confidence: 0.95),
        ]
        let secondary = [
            TimedSpeechToken(text: "Xin", start: 0.0, end: 0.3, confidence: 0.30),
            TimedSpeechToken(text: "Tian", start: 0.3, end: 0.5, confidence: 0.38),
            TimedSpeechToken(text: "song", start: 0.5, end: 0.9, confidence: 0.42),
        ]

        let merged = BilingualTranscriptMerger.merge(primary: primary, secondary: secondary)
        XCTAssertEqual(BilingualTranscriptMerger.render(merged), "[0:00] 今天上课。")
    }

    func testMixedChineseAndEnglishReplacesGarbledLatinWithEnglishStream() {
        let primary = [
            TimedSpeechToken(text: "今", start: 0.0, end: 0.24, confidence: 0.997),
            TimedSpeechToken(text: "天", start: 0.24, end: 0.42, confidence: 0.997),
            TimedSpeechToken(text: "我", start: 0.42, end: 0.72, confidence: 0.998),
            TimedSpeechToken(text: "们", start: 0.72, end: 0.84, confidence: 0.997),
            TimedSpeechToken(text: "来", start: 0.84, end: 1.08, confidence: 0.997),
            TimedSpeechToken(text: "学", start: 1.08, end: 1.32, confidence: 0.996),
            TimedSpeechToken(text: "习", start: 1.32, end: 1.50, confidence: 0.999),
            TimedSpeechToken(text: "Neveranlitiewwitoncurncy", start: 1.50, end: 4.68, confidence: 0.514),
            TimedSpeechToken(text: "在", start: 4.68, end: 4.92, confidence: 0.988),
            TimedSpeechToken(text: "项", start: 4.92, end: 5.16, confidence: 0.991),
            TimedSpeechToken(text: "目", start: 5.16, end: 5.28, confidence: 0.999),
            TimedSpeechToken(text: "中", start: 5.28, end: 5.52, confidence: 0.993),
            TimedSpeechToken(text: "。", start: 5.52, end: 5.70, confidence: 0.90),
        ]
        let secondary = [
            TimedSpeechToken(text: "Xin", start: 0.0, end: 0.36, confidence: 0.289),
            TimedSpeechToken(text: "Tian", start: 0.36, end: 0.60, confidence: 0.374),
            TimedSpeechToken(text: "woman", start: 0.60, end: 0.84, confidence: 0.640),
            TimedSpeechToken(text: "Lai", start: 0.84, end: 1.20, confidence: 0.390),
            TimedSpeechToken(text: "Shui,", start: 1.20, end: 1.98, confidence: 0.363),
            TimedSpeechToken(text: "Navigation", start: 1.98, end: 2.52, confidence: 0.408),
            TimedSpeechToken(text: "Split", start: 2.52, end: 3.00, confidence: 0.290),
            TimedSpeechToken(text: "View", start: 3.00, end: 3.24, confidence: 0.320),
            TimedSpeechToken(text: "and", start: 3.24, end: 3.42, confidence: 0.955),
            TimedSpeechToken(text: "Swift", start: 3.42, end: 3.60, confidence: 0.779),
            TimedSpeechToken(text: "Concurrency.", start: 3.60, end: 4.44, confidence: 0.665),
        ]

        let merged = BilingualTranscriptMerger.merge(primary: primary, secondary: secondary)
        XCTAssertEqual(
            BilingualTranscriptMerger.render(merged),
            "[0:00] 今天我们来学习 Navigation Split View and Swift Concurrency. 在项目中。"
        )
    }

    func testKeepsHighConfidencePrimaryAcronymOverSpelledOutSecondary() {
        let primary = [
            TimedSpeechToken(text: "和", start: 5.0, end: 5.2, confidence: 0.99),
            TimedSpeechToken(text: "API", start: 5.2, end: 6.2, confidence: 0.92),
            TimedSpeechToken(text: "设", start: 6.2, end: 6.4, confidence: 0.99),
            TimedSpeechToken(text: "计", start: 6.4, end: 6.6, confidence: 0.99),
        ]
        let secondary = [
            TimedSpeechToken(text: "A,", start: 5.25, end: 5.55, confidence: 0.40),
            TimedSpeechToken(text: "P,", start: 5.55, end: 5.85, confidence: 0.33),
            TimedSpeechToken(text: "I,", start: 5.85, end: 6.15, confidence: 0.25),
        ]

        let merged = BilingualTranscriptMerger.merge(primary: primary, secondary: secondary)
        XCTAssertEqual(BilingualTranscriptMerger.render(merged), "[0:05] 和 API 设计")
    }

    func testFillsSilentPrimaryGapFromSecondaryAndPreservesParagraphBreaks() {
        let primary = [
            TimedSpeechToken(text: "第", start: 0.0, end: 0.2, confidence: 0.98),
            TimedSpeechToken(text: "一", start: 0.2, end: 0.4, confidence: 0.98),
            TimedSpeechToken(text: "步", start: 0.4, end: 0.6, confidence: 0.98),
        ]
        let secondary = [
            TimedSpeechToken(text: "Check", start: 3.0, end: 3.3, confidence: 0.92),
            TimedSpeechToken(text: "the", start: 3.3, end: 3.5, confidence: 0.95),
            TimedSpeechToken(text: "logs.", start: 3.5, end: 3.9, confidence: 0.91),
        ]

        let merged = BilingualTranscriptMerger.merge(primary: primary, secondary: secondary)
        XCTAssertEqual(
            BilingualTranscriptMerger.render(merged),
            "[0:00] 第一步\n[0:03] Check the logs."
        )
    }

    func testLocaleUnavailableErrorNamesRequestedLanguage() {
        let zhMessage = SpeechEngineError.localeUnavailable("zh-CN").localizedDescription
        XCTAssertFalse(zhMessage.contains("English（United States）"))
        XCTAssertTrue(zhMessage.contains("zh-CN") || zhMessage.contains("中文") || zhMessage.contains("Chinese"))

        let bilingualMessage = SpeechEngineError.localeUnavailable("zh-en").localizedDescription
        XCTAssertFalse(bilingualMessage.contains("English（United States）"))
    }
}
