import AVFoundation
import CoreMedia
import Foundation
import Speech
import LexiconCore

/// On-device speech recognition. Apple Speech finalizes at the first pause, so
/// we step utterance-by-utterance using segment timestamps instead of skipping
/// the rest of a 25-second window.
public final class SpeechEngine: ObservableObject {
    @Published public private(set) var isTranscribing = false
    @Published public private(set) var progressText = ""
    private var activeTask: SFSpeechRecognitionTask?
    private var heldRecognizer: SFSpeechRecognizer?
    private let cancelFlag = StopFlag()
    private var transcribeActivity: NSObjectProtocol?

    public init() {}

    public func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    public func cancel() {
        cancelFlag.on()
        Task { @MainActor in
            self.activeTask?.cancel()
        }
    }

    public func transcribe(
        file url: URL,
        localeIdentifier: String,
        contextualStrings: [String] = [],
        onPartial: ((String, TimeInterval) -> Void)? = nil
    ) async throws -> String {
        let status = await requestAuthorization()
        guard status == .authorized else { throw SpeechEngineError.notAuthorized }

        cancelFlag.reset()
        beginTranscribeActivity()
        await publish(busy: true, text: L10n.text("正在转写…"))
        let cleanedContext = Self.normalizedContextualStrings(contextualStrings)
        do {
            let text = try await transcribeFile(
                url,
                localeIdentifier: localeIdentifier,
                contextualStrings: cleanedContext,
                onPartial: onPartial
            )
            await finishSession()
            return text
        } catch {
            await finishSession()
            throw error
        }
    }

    private static func normalizedContextualStrings(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private func transcribeFile(
        _ url: URL,
        localeIdentifier: String,
        contextualStrings: [String],
        onPartial: ((String, TimeInterval) -> Void)?
    ) async throws -> String {
        let reader: PCMReader
        do {
            reader = try PCMReader(url: url)
        } catch {
            throw SpeechEngineError.invalidAudio(AudioFileIO.message(for: error))
        }
        if reader.duration < 0.4 {
            throw SpeechEngineError.invalidAudio(L10n.text("录音没有有效音频（时长为 0）。请重新录这一段。"))
        }
        await publish(busy: true, text: L10n.text("正在检查录音…"))
        if !(try reader.containsAudibleAudio()) {
            throw SpeechEngineError.invalidAudio(L10n.text("这份录音是静音（有时长，但样本全是 0），没法转写。不是听写包的问题，请重新录。"))
        }
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            return try await transcribeWithAnalyzer(
                url: url,
                localeIdentifier: localeIdentifier,
                duration: reader.duration,
                contextualStrings: contextualStrings,
                onPartial: onPartial
            )
        }
        return try await transcribeByUtterance(
            reader: reader,
            localeIdentifier: localeIdentifier,
            contextualStrings: contextualStrings,
            onPartial: onPartial
        )
    }

    private func transcribeByUtterance(
        reader: PCMReader,
        localeIdentifier: String,
        contextualStrings: [String],
        onPartial: ((String, TimeInterval) -> Void)?
    ) async throws -> String {
        switch SpeechLocaleSpec.parse(localeIdentifier) {
        case .single(let singleLocale):
            return try await transcribeSingleByUtterance(
                reader: reader,
                localeIdentifier: singleLocale,
                contextualStrings: contextualStrings,
                onPartial: onPartial
            )
        case .bilingual(let primary, let secondary):
            return try await transcribeBilingualByUtterance(
                reader: reader,
                primaryLocale: primary,
                secondaryLocale: secondary,
                contextualStrings: contextualStrings,
                onPartial: onPartial
            )
        }
    }

    private func transcribeSingleByUtterance(
        reader: PCMReader,
        localeIdentifier: String,
        contextualStrings: [String],
        onPartial: ((String, TimeInterval) -> Void)?
    ) async throws -> String {
        let locales = Self.localeCandidates(preferred: localeIdentifier)
        var localeIndex = 0
        var noSpeechStreak = 0
        var parts: [String] = []
        var cursor: TimeInterval = 0
        var lastText = ""
        let total = Self.clock(reader.duration)

        while cursor < reader.duration {
            if cancelFlag.isOn { break }
            let marked = cursor
            await publish(busy: true, text: L10n.text("转写 \(Self.clock(cursor)) / \(total)"))
            cursor = try UtteranceSilenceSkip.skipLeading(reader: reader, from: cursor)
            if cursor >= reader.duration { break }

            let locale = locales[min(localeIndex, locales.count - 1)]
            if cursor != marked {
                await publish(busy: true, text: L10n.text("转写 \(Self.clock(cursor)) / \(total)"))
            }

            do {
                let utterance = try await recognizeUtterance(
                    reader: reader,
                    at: cursor,
                    localeIdentifier: locale,
                    contextualStrings: contextualStrings
                )
                if utterance.text.isEmpty || utterance.seconds < 0.2 {
                    noSpeechStreak += 1
                    cursor += 1.6
                    if noSpeechStreak >= 3, localeIndex + 1 < locales.count {
                        localeIndex += 1
                    }
                } else {
                    noSpeechStreak = 0
                    let text = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, text != lastText {
                        if !lastText.isEmpty, text.hasPrefix(lastText), !parts.isEmpty {
                            parts[parts.count - 1] = text
                        } else if lastText.hasSuffix(text) {
                            // repeat of a fragment already captured
                        } else {
                            parts.append(text)
                        }
                        lastText = text
                    }
                    onPartial?(parts.reduce("") { TranscriptStitch.append($0, $1) }, cursor)
                    cursor += max(utterance.seconds - 0.12, 0.35)
                }
            } catch {
                if Self.isNoSpeech(error) {
                    noSpeechStreak += 1
                    cursor += 1.6
                    if noSpeechStreak >= 3, localeIndex + 1 < locales.count {
                        localeIndex += 1
                    }
                } else {
                    throw SpeechEngineError.speechKit(error.localizedDescription)
                }
            }
            if cursor <= marked { cursor = marked + 0.35 }
        }

        let joined = parts.reduce("") { TranscriptStitch.append($0, $1) }
        if cancelFlag.isOn {
            if joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SpeechEngineError.cancelled
            }
            return joined
        }
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeechEngineError.emptyResult
        }
        return joined
    }

    private func transcribeBilingualByUtterance(
        reader: PCMReader,
        primaryLocale: String,
        secondaryLocale: String,
        contextualStrings: [String],
        onPartial: ((String, TimeInterval) -> Void)?
    ) async throws -> String {
        try await MainActor.run {
            _ = try self.recognizer(for: primaryLocale)
            _ = try self.recognizer(for: secondaryLocale)
        }
        var allPrimary: [TimedSpeechToken] = []
        var allSecondary: [TimedSpeechToken] = []
        var cursor: TimeInterval = 0
        let total = Self.clock(reader.duration)

        while cursor < reader.duration {
            if cancelFlag.isOn { break }
            let marked = cursor
            await publish(busy: true, text: L10n.text("转写 \(Self.clock(cursor)) / \(total)"))
            cursor = try UtteranceSilenceSkip.skipLeading(reader: reader, from: cursor)
            if cursor >= reader.duration { break }
            if cursor != marked {
                await publish(busy: true, text: L10n.text("转写 \(Self.clock(cursor)) / \(total)"))
            }

            let primaryResult = try? await recognizeUtteranceResult(
                reader: reader,
                at: cursor,
                localeIdentifier: primaryLocale,
                contextualStrings: contextualStrings
            )
            let secondaryResult = try? await recognizeUtteranceResult(
                reader: reader,
                at: cursor,
                localeIdentifier: secondaryLocale,
                contextualStrings: contextualStrings
            )

            let pTokens = primaryResult?.tokens ?? []
            let sTokens = secondaryResult?.tokens ?? []
            let spanSeconds = max(primaryResult?.seconds ?? 0, secondaryResult?.seconds ?? 0)

            if pTokens.isEmpty && sTokens.isEmpty || spanSeconds < 0.2 {
                cursor += 1.6
            } else {
                allPrimary.append(contentsOf: pTokens)
                allSecondary.append(contentsOf: sTokens)
                let merged = BilingualTranscriptMerger.merge(primary: allPrimary, secondary: allSecondary)
                let rendered = BilingualTranscriptMerger.render(merged)
                onPartial?(rendered, cursor + spanSeconds)
                cursor += max(spanSeconds - 0.12, 0.35)
            }
            if cursor <= marked { cursor = marked + 0.35 }
        }

        let merged = BilingualTranscriptMerger.merge(primary: allPrimary, secondary: allSecondary)
        let joined = BilingualTranscriptMerger.render(merged)
        if cancelFlag.isOn {
            if joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SpeechEngineError.cancelled
            }
            return joined
        }
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeechEngineError.emptyResult
        }
        return joined
    }

    @MainActor
    private func publish(busy: Bool, text: String) {
        isTranscribing = busy
        progressText = busy ? text : ""
    }

    @MainActor
    private func finishSession() {
        activeTask?.cancel()
        activeTask = nil
        isTranscribing = false
        progressText = ""
        endTranscribeActivity()
    }

    private func beginTranscribeActivity() {
        endTranscribeActivity()
        transcribeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: L10n.text("求索正在转写")
        )
    }

    private func endTranscribeActivity() {
        if let transcribeActivity {
            ProcessInfo.processInfo.endActivity(transcribeActivity)
            self.transcribeActivity = nil
        }
    }

    private static func localeCandidates(preferred: String) -> [String] {
        var list = [preferred]
        if preferred != "en-US" { list.append("en-US") }
        return list
    }

    static func isNoSpeech(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.localizedDescription.localizedCaseInsensitiveContains("no speech") { return true }
        return ns.domain.contains("Assistant") && (ns.code == 1110 || ns.code == 203)
    }

    private static func clock(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    @available(macOS 26.0, *)
    private func transcribeWithAnalyzer(
        url: URL,
        localeIdentifier: String,
        duration: TimeInterval,
        contextualStrings: [String],
        onPartial: ((String, TimeInterval) -> Void)?
    ) async throws -> String {
        switch SpeechLocaleSpec.parse(localeIdentifier) {
        case .single(let singleLocale):
            return try await transcribeSingleWithAnalyzer(
                url: url,
                localeIdentifier: singleLocale,
                duration: duration,
                contextualStrings: contextualStrings,
                onPartial: onPartial
            )
        case .bilingual(let primary, let secondary):
            return try await transcribeBilingualWithAnalyzer(
                url: url,
                primaryLocaleIdentifier: primary,
                secondaryLocaleIdentifier: secondary,
                duration: duration,
                contextualStrings: contextualStrings,
                onPartial: onPartial
            )
        }
    }

    @available(macOS 26.0, *)
    private func resolveSupportedLocale(for localeIdentifier: String) async throws -> Locale {
        let requested = Locale(identifier: localeIdentifier)
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) ?? requested
        let supported = await SpeechTranscriber.supportedLocales
        let supportedIDs = Set(supported.map { $0.identifier(.bcp47) })
        guard supportedIDs.contains(locale.identifier(.bcp47)) || supportedIDs.contains(requested.identifier(.bcp47)) else {
            throw SpeechEngineError.localeUnavailable(localeIdentifier)
        }
        return locale
    }

    @available(macOS 26.0, *)
    private func transcribeSingleWithAnalyzer(
        url: URL,
        localeIdentifier: String,
        duration: TimeInterval,
        contextualStrings: [String],
        onPartial: ((String, TimeInterval) -> Void)?
    ) async throws -> String {
        let locale = try await resolveSupportedLocale(for: localeIdentifier)

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [.etiquetteReplacements],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        try await ensureAnalyzerAssets(for: [transcriber])
        if cancelFlag.isOn { throw SpeechEngineError.cancelled }

        let file = try AVAudioFile(forReading: url)
        // 2b stays off until a same-file A/B shows Analyzer+SpeechDetector is not worse.
        let analyzer = try await makeAnalyzer(transcriber: transcriber)
        await applyContextualStrings(contextualStrings, to: analyzer)
        let total = Self.clock(duration)
        await publish(busy: true, text: L10n.text("转写 0:00 / \(total)"))

        let collect = Task { () -> String in
            var text = ""
            var lastEnd: TimeInterval = 0
            for try await result in transcriber.results {
                if self.cancelFlag.isOn { break }
                guard result.isFinal else { continue }
                let piece = String(result.text.characters)
                let start = CMTimeGetSeconds(result.range.start)
                text = TranscriptStitch.appendSegment(
                    existing: text,
                    incoming: piece,
                    start: start,
                    previousEnd: lastEnd
                )
                let end = CMTimeGetSeconds(result.range.end)
                if end.isFinite { lastEnd = max(lastEnd, end) }
                await self.publish(busy: true, text: L10n.text("转写 \(Self.clock(lastEnd)) / \(total)"))
                onPartial?(text, lastEnd)
            }
            return text
        }

        let watchCancel = Task {
            while !self.cancelFlag.isOn {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
            }
            await analyzer.cancelAndFinishNow()
        }

        do {
            try await runAnalyzer(analyzer, file: file)
        } catch {
            watchCancel.cancel()
            await analyzer.cancelAndFinishNow()
            if cancelFlag.isOn { throw SpeechEngineError.cancelled }
            if Self.attachSpeechDetectorToAnalyzer {
                do {
                    file.framePosition = 0
                    let fallback = SpeechAnalyzer(modules: [transcriber])
                    try await runAnalyzer(fallback, file: file)
                } catch {
                    if cancelFlag.isOn { throw SpeechEngineError.cancelled }
                    throw SpeechEngineError.speechKit(error.localizedDescription)
                }
            } else {
                throw SpeechEngineError.speechKit(error.localizedDescription)
            }
        }
        watchCancel.cancel()

        if cancelFlag.isOn {
            let partial = (try? await collect.value) ?? ""
            if partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SpeechEngineError.cancelled
            }
            return partial
        }

        let joined = try await collect.value
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeechEngineError.emptyResult
        }
        return joined
    }

    /// Phase 2b: do not flip this on without a same-file A/B against Analyzer alone.
    private static let attachSpeechDetectorToAnalyzer = false

    @available(macOS 26.0, *)
    private func transcribeBilingualWithAnalyzer(
        url: URL,
        primaryLocaleIdentifier: String,
        secondaryLocaleIdentifier: String,
        duration: TimeInterval,
        contextualStrings: [String],
        onPartial: ((String, TimeInterval) -> Void)?
    ) async throws -> String {
        let primaryLocale = try await resolveSupportedLocale(for: primaryLocaleIdentifier)
        let secondaryLocale = try await resolveSupportedLocale(for: secondaryLocaleIdentifier)

        let attributes: Set<SpeechTranscriber.ResultAttributeOption> = [.audioTimeRange, .transcriptionConfidence]
        let primaryTranscriber = SpeechTranscriber(
            locale: primaryLocale,
            transcriptionOptions: [.etiquetteReplacements],
            reportingOptions: [],
            attributeOptions: attributes
        )
        let secondaryTranscriber = SpeechTranscriber(
            locale: secondaryLocale,
            transcriptionOptions: [.etiquetteReplacements],
            reportingOptions: [],
            attributeOptions: attributes
        )
        try await ensureAnalyzerAssets(for: [primaryTranscriber, secondaryTranscriber])
        if cancelFlag.isOn { throw SpeechEngineError.cancelled }

        let file = try AVAudioFile(forReading: url)
        let analyzer = SpeechAnalyzer(modules: [primaryTranscriber, secondaryTranscriber])
        await applyContextualStrings(contextualStrings, to: analyzer)
        let total = Self.clock(duration)
        await publish(busy: true, text: L10n.text("转写 0:00 / \(total)"))

        let accumulator = BilingualStreamAccumulator()
        let collectPrimary = Task {
            for try await result in primaryTranscriber.results {
                if self.cancelFlag.isOn { break }
                guard result.isFinal else { continue }
                let tokens = Self.timedTokens(from: result)
                let (rendered, lastEnd) = accumulator.appendPrimary(tokens)
                await self.publish(busy: true, text: L10n.text("转写 \(Self.clock(lastEnd)) / \(total)"))
                onPartial?(rendered, lastEnd)
            }
        }
        let collectSecondary = Task {
            for try await result in secondaryTranscriber.results {
                if self.cancelFlag.isOn { break }
                guard result.isFinal else { continue }
                let tokens = Self.timedTokens(from: result)
                let (rendered, lastEnd) = accumulator.appendSecondary(tokens)
                await self.publish(busy: true, text: L10n.text("转写 \(Self.clock(lastEnd)) / \(total)"))
                onPartial?(rendered, lastEnd)
            }
        }

        let watchCancel = Task {
            while !self.cancelFlag.isOn {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
            }
            await analyzer.cancelAndFinishNow()
        }

        do {
            try await runAnalyzer(analyzer, file: file)
        } catch {
            watchCancel.cancel()
            collectPrimary.cancel()
            collectSecondary.cancel()
            await analyzer.cancelAndFinishNow()
            if cancelFlag.isOn { throw SpeechEngineError.cancelled }
            throw SpeechEngineError.speechKit(error.localizedDescription)
        }
        watchCancel.cancel()

        _ = try? await collectPrimary.value
        _ = try? await collectSecondary.value

        let finalText = accumulator.renderedText()
        if cancelFlag.isOn {
            if finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SpeechEngineError.cancelled
            }
            return finalText
        }
        guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeechEngineError.emptyResult
        }
        return finalText
    }

    @available(macOS 26.0, *)
    private static func timedTokens(from result: SpeechTranscriber.Result) -> [TimedSpeechToken] {
        let fallbackStart = CMTimeGetSeconds(result.range.start)
        let fallbackEnd = CMTimeGetSeconds(result.range.end)
        var tokens: [TimedSpeechToken] = []
        for run in result.text.runs {
            let piece = String(result.text[run.range].characters)
            let range = run.audioTimeRange
            let start = range.map { CMTimeGetSeconds($0.start) } ?? fallbackStart
            let end = range.map { CMTimeGetSeconds($0.end) } ?? fallbackEnd
            let conf = run.transcriptionConfidence ?? 0.5
            tokens.append(TimedSpeechToken(text: piece, start: start, end: end, confidence: conf))
        }
        if tokens.isEmpty {
            let full = String(result.text.characters)
            if !full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tokens.append(TimedSpeechToken(text: full, start: fallbackStart, end: fallbackEnd, confidence: 0.5))
            }
        }
        return tokens
    }

    @available(macOS 26.0, *)
    private func applyContextualStrings(_ strings: [String], to analyzer: SpeechAnalyzer) async {
        guard !strings.isEmpty else { return }
        let context = AnalysisContext()
        context.contextualStrings = [.general: strings]
        try? await analyzer.setContext(context)
    }

    @available(macOS 26.0, *)
    private func makeAnalyzer(transcriber: SpeechTranscriber) async throws -> SpeechAnalyzer {
        guard Self.attachSpeechDetectorToAnalyzer else {
            return SpeechAnalyzer(modules: [transcriber])
        }
        let detector = SpeechDetector(
            detectionOptions: SpeechDetector.DetectionOptions(sensitivityLevel: .medium),
            reportResults: false
        )
        return SpeechAnalyzer(modules: [transcriber, detector])
    }

    @available(macOS 26.0, *)
    private func runAnalyzer(_ analyzer: SpeechAnalyzer, file: AVAudioFile) async throws {
        if let lastSample = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: lastSample)
        } else {
            await analyzer.cancelAndFinishNow()
        }
    }

    @available(macOS 26.0, *)
    private func ensureAnalyzerAssets(for transcribers: [SpeechTranscriber]) async throws {
        let status = await AssetInventory.status(forModules: transcribers)
        if status == .unsupported {
            let id = transcribers.first?.selectedLocales.first?.identifier ?? "en-US"
            throw SpeechEngineError.localeUnavailable(id)
        }
        if status == .installed { return }
        await publish(busy: true, text: L10n.text("正在下载听写模型（只需一次）…"))
        if let request = try await AssetInventory.assetInstallationRequest(supporting: transcribers) {
            try await request.downloadAndInstall()
        }
    }

    private func recognizeUtterance(
        reader: PCMReader,
        at start: TimeInterval,
        localeIdentifier: String,
        contextualStrings: [String]
    ) async throws -> (text: String, seconds: TimeInterval) {
        let result = try await recognizeUtteranceResult(
            reader: reader,
            at: start,
            localeIdentifier: localeIdentifier,
            contextualStrings: contextualStrings
        )
        return (result.text, result.seconds)
    }

    private func recognizeUtteranceResult(
        reader: PCMReader,
        at start: TimeInterval,
        localeIdentifier: String,
        contextualStrings: [String]
    ) async throws -> (text: String, seconds: TimeInterval, tokens: [TimedSpeechToken]) {
        try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                let recognizer: SFSpeechRecognizer
                do {
                    recognizer = try self.recognizer(for: localeIdentifier)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let request = SFSpeechAudioBufferRecognitionRequest()
                request.shouldReportPartialResults = true
                request.requiresOnDeviceRecognition = true
                request.taskHint = .dictation
                if !contextualStrings.isEmpty {
                    request.contextualStrings = contextualStrings
                }
                if #available(macOS 14.0, *) {
                    request.addsPunctuation = true
                }

                let box = UtteranceBox(offset: start)
                let gate = ResumeGate()
                let stop = StopFlag()
                let cancelFlag = self.cancelFlag

                self.activeTask?.cancel()
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result {
                        box.update(result, sampleRate: PCMReader.targetRate)
                        if result.isFinal {
                            stop.on()
                            gate.go { continuation.resume(returning: box.fullSnapshot()) }
                        }
                    }
                    if let error {
                        stop.on()
                        gate.go {
                            if box.text.isEmpty {
                                continuation.resume(throwing: error)
                            } else {
                                continuation.resume(returning: box.fullSnapshot())
                            }
                        }
                        return
                    }
                    if result == nil {
                        stop.on()
                        gate.go { continuation.resume(returning: box.fullSnapshot()) }
                    }
                }
                self.activeTask = task

                let watchdog = Task {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled else { return }
                    stop.on()
                    await MainActor.run {
                        task.cancel()
                        request.endAudio()
                    }
                    gate.go { continuation.resume(returning: ("", 0, [])) }
                }

                Task.detached {
                    defer { watchdog.cancel() }
                    var fed: TimeInterval = 0
                    let slice: TimeInterval = 0.22
                    let maxFeed: TimeInterval = 18
                    do {
                        while fed < maxFeed, !stop.isOn, !cancelFlag.isOn {
                            guard let piece = try reader.slice(at: start + fed, length: slice) else { break }
                            if piece.buffer.frameLength == 0 { break }
                            if fed > 1.0, piece.rms < 0.003, box.text.isEmpty {
                                break
                            }
                            request.append(piece.buffer)
                            fed += Double(piece.buffer.frameLength) / PCMReader.targetRate
                            try await Task.sleep(nanoseconds: 12_000_000)
                        }
                        stop.on()
                        if box.text.isEmpty, !box.isFinal {
                            await MainActor.run { task.cancel() }
                            gate.go { continuation.resume(returning: ("", 0, [])) }
                            return
                        }
                        request.endAudio()
                    } catch {
                        stop.on()
                        gate.go { continuation.resume(throwing: error) }
                        return
                    }
                    for _ in 0..<6 {
                        if cancelFlag.isOn || box.isFinal { break }
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                    gate.go { continuation.resume(returning: box.fullSnapshot()) }
                }
            }
        }
    }

    @MainActor
    private func recognizer(for localeIdentifier: String) throws -> SFSpeechRecognizer {
        if let held = heldRecognizer, held.locale.identifier == localeIdentifier, held.isAvailable {
            return held
        }
        guard let created = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              created.isAvailable else {
            throw SpeechEngineError.localeUnavailable(localeIdentifier)
        }
        heldRecognizer = created
        return created
    }
}

private final class BilingualStreamAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var primaryTokens: [TimedSpeechToken] = []
    private var secondaryTokens: [TimedSpeechToken] = []
    private var lastEnd: TimeInterval = 0

    func appendPrimary(_ tokens: [TimedSpeechToken]) -> (String, TimeInterval) {
        append(tokens, isPrimary: true)
    }

    func appendSecondary(_ tokens: [TimedSpeechToken]) -> (String, TimeInterval) {
        append(tokens, isPrimary: false)
    }

    private func append(_ tokens: [TimedSpeechToken], isPrimary: Bool) -> (String, TimeInterval) {
        lock.lock()
        if isPrimary {
            primaryTokens.append(contentsOf: tokens)
        } else {
            secondaryTokens.append(contentsOf: tokens)
        }
        if let end = tokens.map(\.end).max(), end.isFinite {
            lastEnd = max(lastEnd, end)
        }
        let primarySnapshot = primaryTokens
        let secondarySnapshot = secondaryTokens
        let end = lastEnd
        lock.unlock()
        let merged = BilingualTranscriptMerger.merge(primary: primarySnapshot, secondary: secondarySnapshot)
        let rendered = BilingualTranscriptMerger.render(merged)
        return (rendered, end)
    }

    func renderedText() -> String {
        lock.lock()
        let primarySnapshot = primaryTokens
        let secondarySnapshot = secondaryTokens
        lock.unlock()
        let merged = BilingualTranscriptMerger.merge(primary: primarySnapshot, secondary: secondarySnapshot)
        return BilingualTranscriptMerger.render(merged)
    }
}

private final class UtteranceBox: @unchecked Sendable {
    private let lock = NSLock()
    private let offset: TimeInterval
    private var _text = ""
    private var _seconds: TimeInterval = 0
    private var _tokens: [TimedSpeechToken] = []
    private var _final = false

    init(offset: TimeInterval = 0) {
        self.offset = offset
    }

    var isFinal: Bool {
        lock.lock(); defer { lock.unlock() }
        return _final
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return _text
    }

    func update(_ result: SFSpeechRecognitionResult, sampleRate: Double) {
        let text = result.bestTranscription.formattedString
        var seconds: TimeInterval = 0
        let segments = result.bestTranscription.segments
        if let last = segments.last {
            let end = last.timestamp + last.duration
            if end > 0.12 { seconds = end }
        }
        if seconds < 0.12 {
            let words = text.split { $0.isWhitespace || $0.isNewline }.count
            seconds = max(0.45, Double(words) / 2.5)
        }
        let tokens = segments.map { segment in
            TimedSpeechToken(
                text: segment.substring,
                start: offset + segment.timestamp,
                end: offset + segment.timestamp + segment.duration,
                confidence: Double(segment.confidence)
            )
        }
        lock.lock()
        if text.count >= _text.count {
            _text = text
            _tokens = tokens
        }
        if seconds > _seconds { _seconds = seconds }
        if result.isFinal { _final = true }
        lock.unlock()
        _ = sampleRate
    }

    func fullSnapshot() -> (text: String, seconds: TimeInterval, tokens: [TimedSpeechToken]) {
        lock.lock(); defer { lock.unlock() }
        _final = true
        return (_text, _seconds, _tokens)
    }
}

private final class StopFlag: @unchecked Sendable {
    private var onFlag = false
    private let lock = NSLock()
    var isOn: Bool {
        lock.lock(); defer { lock.unlock() }
        return onFlag
    }
    func on() {
        lock.lock()
        onFlag = true
        lock.unlock()
    }
    func reset() {
        lock.lock()
        onFlag = false
        lock.unlock()
    }
}

private final class ResumeGate: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func go(_ work: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { work() }
    }
}

public enum SpeechEngineError: LocalizedError {
    case notAuthorized
    case localeUnavailable(String)
    case emptyResult
    case invalidAudio(String)
    case speechKit(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return L10n.text("未授权语音识别。请在系统设置 → 隐私与安全性 → 语音识别中允许「求索」。")
        case .localeUnavailable(let id):
            let name = Self.localizedLocaleName(id)
            return L10n.text("系统没有安装 \(name) 的离线语音包。请打开系统设置 → 键盘 → 听写，下载对应语言。")
        case .emptyResult:
            return L10n.text("没有识别到语音。请确认麦克风有声音后再转写。")
        case .invalidAudio(let message):
            return message
        case .speechKit(let message):
            return message
        case .cancelled:
            return L10n.text("已停止转写。")
        }
    }

    private static func localizedLocaleName(_ identifier: String) -> String {
        switch identifier {
        case "en-US", "en_US":
            return L10n.text("英语")
        case "zh-CN", "zh_CN", "zh-Hans", "zh-Hans-CN":
            return L10n.text("中文（普通话）")
        case "zh-HK", "zh_HK", "yue-CN", "yue_CN":
            return L10n.text("粤语")
        case "zh-en":
            return L10n.text("中英混合（普通话 + 英语）")
        case "yue-en":
            return L10n.text("中英混合（粤语 + 英语）")
        default:
            return identifier
        }
    }
}
