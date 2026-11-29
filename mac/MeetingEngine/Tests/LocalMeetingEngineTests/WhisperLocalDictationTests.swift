import XCTest
@testable import LocalMeetingEngine

final class WhisperLocalDictationTests: XCTestCase {
    func testResample24kInt16To16kFloatProducesExpectedLengthAndRange() {
        // 0.1 s @ 24 kHz mono = 2400 Int16 samples = 4800 bytes → 1600 Float samples @ 16 kHz.
        var samples = [Int16](repeating: 0, count: 2400)
        for i in 0..<samples.count {
            let v = sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0)
            samples[i] = Int16(max(-32767, min(32767, v * 16000.0)))
        }
        let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let out = WhisperLocalDictation.resample24kInt16To16kFloat(pcm)
        XCTAssertEqual(out.count, 1600)
        XCTAssertTrue(out.allSatisfy { $0 >= -1.0 && $0 <= 1.0 })
        XCTAssertGreaterThan(out.map(abs).max() ?? 0, 0.4)
    }

    func testBuildPromptStringDeduplicatesAndCapsLength() {
        let prompt = WhisperLocalDictation.buildPromptString(
            terms: ["Luma", "Vercel", "luma", "  Derma 9 shop ", "Next.js", ""],
            maxTerms: 10,
            maxChars: 36
        )
        XCTAssertEqual(prompt, "Luma, Vercel, Derma 9 shop, Next.js")
        let bounded = WhisperLocalDictation.buildPromptString(
            terms: ["Alpha", "Beta", "Gamma", "Delta"],
            maxTerms: 10,
            maxChars: 14
        )
        XCTAssertEqual(bounded, "Alpha, Beta")
    }

    func testSpeechLanguagePolicyEnforcesEnAndKoOnly() {
        XCTAssertEqual(SpeechLanguagePolicy.allowedLanguages.sorted(), ["en", "ko"])
        XCTAssertTrue(SpeechLanguagePolicy.isAllowed("en"))
        XCTAssertTrue(SpeechLanguagePolicy.isAllowed("ko"))
        XCTAssertTrue(SpeechLanguagePolicy.isAllowed("en-US"))
        XCTAssertTrue(SpeechLanguagePolicy.isAllowed("ko_KR"))
        XCTAssertFalse(SpeechLanguagePolicy.isAllowed("ja"))
        XCTAssertFalse(SpeechLanguagePolicy.isAllowed("es"))
        XCTAssertFalse(SpeechLanguagePolicy.isAllowed("fr"))
        XCTAssertTrue(SpeechLanguagePolicy.isUnsupportedExplicitHint("ja"))
        XCTAssertFalse(SpeechLanguagePolicy.isUnsupportedExplicitHint("ko"))
        XCTAssertFalse(SpeechLanguagePolicy.isUnsupportedExplicitHint(nil))
        XCTAssertEqual(SpeechLanguagePolicy.filterLanguages(["ja", "ko-KR", "en-US", "fr"]), ["en", "ko"])
    }

    func testSpeechLanguagePolicyFiltersDisallowedTranscriptsAndExpandsWithSingleList() {
        XCTAssertTrue(SpeechLanguagePolicy.isAllowedTranscript("이번 Ads report 확인해줘.", detectedLanguage: "ko"))
        XCTAssertTrue(SpeechLanguagePolicy.isAllowedTranscript("Ship Sunday Voice Pro.", detectedLanguage: "en"))
        XCTAssertFalse(SpeechLanguagePolicy.isAllowedTranscript("Bonjour tout le monde", detectedLanguage: "fr"))
        XCTAssertFalse(SpeechLanguagePolicy.isAllowedTranscript("おはようございます"))
        XCTAssertFalse(SpeechLanguagePolicy.isAllowedTranscript("Привет мир"))
        XCTAssertTrue(SpeechLanguagePolicy.isAllowedTranscript("おはようございます", detectedLanguage: "ja", allowed: ["ko", "en", "ja"]))
    }

    func testWhisperLocalDictationGracefullyIgnoresUnsupportedLanguageHint() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sv-lang-test-\(UUID().uuidString)")
        let local = WhisperLocalDictation(directory: dir)
        let pcm = Data(repeating: 0, count: 4800)
        // Unsupported language hint returns empty gracefully without requiring model files.
        let result = try await local.transcribe(pcm24kMono: pcm, languageHint: "ja", promptTerms: [])
        XCTAssertEqual(result, "")
    }

    func testLocalDecodeRetriesWithPreferredAllowedLanguageWhenAutoDetectMisclassifies() async throws {
        var fallbackCalls: [String] = []
        let outcome = try await WhisperLocalDictation.decodeWithFallback(
            audioSamplesCount: 16_000 * 11,
            explicitHint: nil,
            preferredLanguage: "ko",
            primary: { ("ja", "こんにちは") },
            fallback: { lang in
                fallbackCalls.append(lang)
                return lang == "ko" ? ("ko", "오늘 오후에 다시 확인해 볼게요.") : ("en", "")
            }
        )
        XCTAssertEqual(fallbackCalls, ["ko"])
        XCTAssertEqual(outcome.text, "오늘 오후에 다시 확인해 볼게요.")
        XCTAssertEqual(outcome.fallbackUsed, "ko")
        XCTAssertNil(outcome.emptyReason)
    }

    func testLocalDecodeRetriesWithoutPromptWhenPrimaryEmptyOnSubstantialAudio() async throws {
        var fallbackCalls: [String] = []
        let outcome = try await WhisperLocalDictation.decodeWithFallback(
            audioSamplesCount: 16_000 * 8,
            explicitHint: nil,
            preferredLanguage: "en",
            primary: { ("ko", "") },
            fallback: { lang in
                fallbackCalls.append(lang)
                return lang == "ko" ? ("ko", "로컬 받아쓰기가 끊기지 않아요.") : ("en", "")
            }
        )
        XCTAssertEqual(fallbackCalls, ["en", "ko"])
        XCTAssertEqual(outcome.text, "로컬 받아쓰기가 끊기지 않아요.")
        XCTAssertEqual(outcome.fallbackUsed, "ko")
    }

    func testLocalDecodeStillBlocksDisallowedScriptEvenAfterFallback() async throws {
        let outcome = try await WhisperLocalDictation.decodeWithFallback(
            audioSamplesCount: 16_000 * 5,
            explicitHint: nil,
            preferredLanguage: "ko",
            primary: { ("ja", "おはようございます") },
            fallback: { _ in ("ja", "おはようございます") }
        )
        XCTAssertEqual(outcome.text, "")
        XCTAssertNil(outcome.fallbackUsed)
        XCTAssertEqual(outcome.emptyReason, "disallowed_detected_ja_after_fallback")
    }

    func testResolveLanguageAlwaysPinsAllowedLanguage() {
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: "en", preferredLanguage: "ko"), "en")
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: nil, preferredLanguage: "ko"), "ko")
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: nil, preferredLanguage: "en"), "en")
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: "ja", preferredLanguage: "ko"), "ko")
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: "zh", preferredLanguage: "en"), "en")
        XCTAssertTrue(SpeechLanguagePolicy.allowedLanguages.contains(
            WhisperLocalDictation.resolveLanguage(explicitHint: nil, preferredLanguage: nil)
        ))
    }

    func testDecodingPlanUsesVADAndTwoWorkersOver30Seconds() {
        let shortPlan = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 15, language: "ko", relaxed: false)
        XCTAssertEqual(shortPlan.language, "ko")
        XCTAssertFalse(shortPlan.detectLanguage)
        XCTAssertEqual(shortPlan.temperatureFallbackCount, 1)
        XCTAssertFalse(shortPlan.useVADChunking)
        XCTAssertEqual(shortPlan.concurrentWorkerCount, 1)
        XCTAssertEqual(shortPlan.noSpeechThreshold, 0.75, accuracy: 0.001)

        let boundaryPlan = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 30, language: "ko", relaxed: false)
        XCTAssertFalse(boundaryPlan.useVADChunking)
        XCTAssertEqual(boundaryPlan.concurrentWorkerCount, 1)

        let longPlan = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 48, language: "ko", relaxed: false)
        XCTAssertEqual(longPlan.language, "ko")
        XCTAssertFalse(longPlan.detectLanguage)
        XCTAssertEqual(longPlan.temperatureFallbackCount, 1)
        XCTAssertTrue(longPlan.useVADChunking)
        XCTAssertEqual(longPlan.concurrentWorkerCount, 2)

        let relaxedPlan = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 48, language: "en", relaxed: true)
        XCTAssertEqual(relaxedPlan.noSpeechThreshold, 0.9, accuracy: 0.001)
        XCTAssertEqual(relaxedPlan.maxNoSpeechProb, 0.92, accuracy: 0.001)
        XCTAssertTrue(relaxedPlan.useVADChunking)
        XCTAssertEqual(relaxedPlan.concurrentWorkerCount, 2)
    }
}
