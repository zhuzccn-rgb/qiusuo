import Foundation

/// Parsed transcription language configuration.
public enum SpeechLocaleSpec: Equatable, Sendable {
    case single(String)
    case bilingual(primary: String, secondary: String)

    public static func parse(_ identifier: String) -> SpeechLocaleSpec {
        switch identifier {
        case "zh-en":
            return .bilingual(primary: "zh-CN", secondary: "en-US")
        case "yue-en":
            return .bilingual(primary: "zh-HK", secondary: "en-US")
        default:
            return .single(identifier)
        }
    }
}

/// A single recognized word or character span with audio timestamps and confidence.
public struct TimedSpeechToken: Equatable, Sendable {
    public let text: String
    public let start: TimeInterval
    public let end: TimeInterval
    public let confidence: Double

    public init(text: String, start: TimeInterval, end: TimeInterval, confidence: Double) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }

    var midpoint: TimeInterval {
        (start + end) * 0.5
    }
}

/// Fuses parallel primary (e.g. zh-CN / zh-HK) and secondary (en-US) token streams
/// using per-token timestamps and confidence scores so mixed-language speech preserves
/// accurate Chinese characters and English words in a single pass.
public enum BilingualTranscriptMerger: Sendable {
    private static let cjkConfidenceFloor: Double = 0.75
    private static let primarySpanMaxGap: TimeInterval = 0.35
    private static let cjkPunctuation = CharacterSet(charactersIn: "，。！？；：、（）【】《》“”‘’")

    public static func merge(
        primary: [TimedSpeechToken],
        secondary: [TimedSpeechToken]
    ) -> [TimedSpeechToken] {
        let cleanPrimary = normalize(primary)
        let cleanSecondary = normalize(secondary)
        if cleanPrimary.isEmpty { return cleanSecondary }
        if cleanSecondary.isEmpty { return cleanPrimary }

        // 1. Mark primary tokens that are confident CJK (plus trailing CJK punctuation).
        // Two-pointer scan keeps overlap lookup O(P + S) for long lectures.
        var isLocked = [Bool](repeating: false, count: cleanPrimary.count)
        var secOverlapStart = 0
        for (index, token) in cleanPrimary.enumerated() {
            if containsCJK(token.text) {
                while secOverlapStart < cleanSecondary.count,
                      cleanSecondary[secOverlapStart].end < token.start - 0.05 {
                    secOverlapStart += 1
                }
                let overlapping = overlappingTokens(
                    for: token,
                    in: cleanSecondary,
                    startingAt: secOverlapStart
                )
                let secConf = averageConfidence(overlapping)
                if token.confidence >= cjkConfidenceFloor
                    || overlapping.isEmpty
                    || token.confidence >= secConf + 0.10 {
                    isLocked[index] = true
                }
            } else if isPunctuationOnly(token.text), index > 0, isLocked[index - 1] {
                isLocked[index] = true
            }
        }

        // 2. Group locked primary tokens into contiguous spans (breaking on > 0.35s gaps).
        let lockedSpans = buildLockedSpans(tokens: cleanPrimary, isLocked: isLocked)
        if lockedSpans.isEmpty {
            return chooseGapTokens(primary: cleanPrimary, secondary: cleanSecondary)
        }

        // 3. Walk gaps between locked primary spans and pick the better stream per gap.
        var merged: [TimedSpeechToken] = []
        var cursorStart: TimeInterval = -.infinity
        var primaryScanIndex = 0
        var secondaryScanIndex = 0

        for span in lockedSpans {
            let gapPrimary = collectUnlocked(
                from: cleanPrimary,
                isLocked: isLocked,
                startIndex: &primaryScanIndex,
                untilIndex: span.firstIndex
            )
            let gapSecondary = secondaryTokens(
                in: cleanSecondary,
                scanIndex: &secondaryScanIndex,
                from: cursorStart,
                to: span.start,
                excluding: lockedSpans
            )
            merged.append(contentsOf: chooseGapTokens(primary: gapPrimary, secondary: gapSecondary))
            merged.append(contentsOf: cleanPrimary[span.firstIndex...span.lastIndex])
            primaryScanIndex = span.lastIndex + 1
            cursorStart = span.end
        }

        let tailPrimary = collectUnlocked(
            from: cleanPrimary,
            isLocked: isLocked,
            startIndex: &primaryScanIndex,
            untilIndex: cleanPrimary.count
        )
        let tailSecondary = secondaryTokens(
            in: cleanSecondary,
            scanIndex: &secondaryScanIndex,
            from: cursorStart,
            to: .infinity,
            excluding: lockedSpans
        )
        merged.append(contentsOf: chooseGapTokens(primary: tailPrimary, secondary: tailSecondary))

        return merged
    }

    /// Renders merged timed tokens into paragraph-stamped transcript text.
    public static func render(_ tokens: [TimedSpeechToken]) -> String {
        guard !tokens.isEmpty else { return "" }
        var output = ""
        var segmentText = ""
        var segmentStart: TimeInterval = tokens[0].start
        var previousTokenEnd: TimeInterval = 0
        var lastParagraphEnd: TimeInterval = 0

        for token in tokens {
            let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if !segmentText.isEmpty && TranscriptStitch.shouldBreak(previousEnd: previousTokenEnd, start: token.start) {
                output = TranscriptStitch.appendSegment(
                    existing: output,
                    incoming: segmentText,
                    start: segmentStart,
                    previousEnd: lastParagraphEnd
                )
                lastParagraphEnd = previousTokenEnd
                segmentText = trimmed
                segmentStart = token.start
            } else {
                if segmentText.isEmpty { segmentStart = token.start }
                segmentText = TranscriptStitch.append(segmentText, trimmed)
            }
            if token.end.isFinite {
                previousTokenEnd = max(previousTokenEnd, token.end)
            }
        }

        if !segmentText.isEmpty {
            output = TranscriptStitch.appendSegment(
                existing: output,
                incoming: segmentText,
                start: segmentStart,
                previousEnd: lastParagraphEnd
            )
        }
        return output
    }

    // MARK: - Helpers

    private struct LockedSpan {
        let firstIndex: Int
        let lastIndex: Int
        let start: TimeInterval
        let end: TimeInterval
    }

    private static func buildLockedSpans(tokens: [TimedSpeechToken], isLocked: [Bool]) -> [LockedSpan] {
        var spans: [LockedSpan] = []
        var first: Int?
        var last: Int?

        for i in tokens.indices {
            guard isLocked[i] else {
                if let f = first, let l = last {
                    spans.append(LockedSpan(firstIndex: f, lastIndex: l, start: tokens[f].start, end: tokens[l].end))
                    first = nil
                    last = nil
                }
                continue
            }
            if let l = last, tokens[i].start - tokens[l].end > primarySpanMaxGap {
                if let f = first {
                    spans.append(LockedSpan(firstIndex: f, lastIndex: l, start: tokens[f].start, end: tokens[l].end))
                }
                first = i
                last = i
            } else {
                if first == nil { first = i }
                last = i
            }
        }
        if let f = first, let l = last {
            spans.append(LockedSpan(firstIndex: f, lastIndex: l, start: tokens[f].start, end: tokens[l].end))
        }
        return spans
    }

    private static func secondaryTokens(
        in tokens: [TimedSpeechToken],
        scanIndex: inout Int,
        from start: TimeInterval,
        to end: TimeInterval,
        excluding lockedSpans: [LockedSpan]
    ) -> [TimedSpeechToken] {
        while scanIndex < tokens.count, tokens[scanIndex].midpoint < start {
            scanIndex += 1
        }
        var result: [TimedSpeechToken] = []
        while scanIndex < tokens.count, tokens[scanIndex].midpoint < end {
            let token = tokens[scanIndex]
            scanIndex += 1
            let duration = max(token.end - token.start, 0.01)
            var excluded = false
            for span in lockedSpans {
                if span.start > token.end { break }
                let overlap = min(token.end, span.end) - max(token.start, span.start)
                if overlap > duration * 0.25 {
                    excluded = true
                    break
                }
            }
            if !excluded {
                result.append(token)
            }
        }
        return result
    }

    private static func collectUnlocked(
        from tokens: [TimedSpeechToken],
        isLocked: [Bool],
        startIndex: inout Int,
        untilIndex: Int
    ) -> [TimedSpeechToken] {
        var result: [TimedSpeechToken] = []
        while startIndex < untilIndex {
            if !isLocked[startIndex] {
                result.append(tokens[startIndex])
            }
            startIndex += 1
        }
        return result
    }

    private static func chooseGapTokens(
        primary: [TimedSpeechToken],
        secondary: [TimedSpeechToken]
    ) -> [TimedSpeechToken] {
        if primary.isEmpty { return secondary }
        if secondary.isEmpty { return primary }

        let primaryConf = averageConfidence(primary)
        let secondaryConf = averageConfidence(secondary)
        let primaryHasCJK = primary.contains { containsCJK($0.text) }

        if !primaryHasCJK {
            // Primary emitted Latin (e.g. garbled English or a clean short acronym like "API").
            if primaryConf >= 0.88 && primaryConf > secondaryConf + 0.25 {
                return primary
            }
            return secondary
        }

        // Primary emitted low-confidence CJK; prefer secondary if its confidence is higher.
        return secondaryConf > primaryConf ? secondary : primary
    }

    private static func normalize(_ tokens: [TimedSpeechToken]) -> [TimedSpeechToken] {
        tokens
            .compactMap { token -> TimedSpeechToken? in
                let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let start = token.start.isFinite ? max(0, token.start) : 0
                let end = token.end.isFinite ? max(start, token.end) : start
                let conf = token.confidence.isFinite ? min(1, max(0, token.confidence)) : 0.5
                return TimedSpeechToken(text: trimmed, start: start, end: end, confidence: conf)
            }
            .sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.end < $1.end
            }
    }

    private static func overlappingTokens(
        for target: TimedSpeechToken,
        in candidates: [TimedSpeechToken],
        startingAt startIndex: Int
    ) -> [TimedSpeechToken] {
        var result: [TimedSpeechToken] = []
        var index = startIndex
        while index < candidates.count {
            let candidate = candidates[index]
            if candidate.start > target.end + 0.05 { break }
            let overlap = min(target.end, candidate.end) - max(target.start, candidate.start)
            if overlap > 0 || (candidate.midpoint >= target.start - 0.05 && candidate.midpoint <= target.end + 0.05) {
                result.append(candidate)
            }
            index += 1
        }
        return result
    }

    private static func averageConfidence(_ tokens: [TimedSpeechToken]) -> Double {
        guard !tokens.isEmpty else { return 0 }
        let total = tokens.reduce(0.0) { $0 + $1.confidence }
        return total / Double(tokens.count)
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.contains { TranscriptStitch.isCJK($0) }
    }

    private static func isPunctuationOnly(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { cjkPunctuation.contains($0) }
    }
}
