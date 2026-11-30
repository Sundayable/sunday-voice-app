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

    func testResolveExplicitLanguageDoesNotPinBilingualToUILanguage() {
        XCTAssertEqual(WhisperLocalDictation.resolveExplicitLanguage(explicitHint: "en"), "en")
        XCTAssertEqual(WhisperLocalDictation.resolveExplicitLanguage(explicitHint: "ko"), "ko")
        XCTAssertNil(WhisperLocalDictation.resolveExplicitLanguage(explicitHint: nil))
        XCTAssertNil(WhisperLocalDictation.resolveExplicitLanguage(explicitHint: "ja"))
        // Fallback helper still resolves an allowed language for prewarm/recovery.
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: "en", preferredLanguage: "ko"), "en")
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: nil, preferredLanguage: "ko"), "ko")
        XCTAssertEqual(WhisperLocalDictation.resolveLanguage(explicitHint: nil, preferredLanguage: "en"), "en")
        XCTAssertTrue(SpeechLanguagePolicy.allowedLanguages.contains(
            WhisperLocalDictation.resolveLanguage(explicitHint: nil, preferredLanguage: nil)
        ))
    }

    func testDecodingPlanAutoDetectsWhenBilingualAndPinsWhenExplicit() {
        let bilingualShort = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 15, language: nil, relaxed: false)
        XCTAssertNil(bilingualShort.language)
        XCTAssertTrue(bilingualShort.detectLanguage)
        XCTAssertEqual(bilingualShort.temperatureFallbackCount, 2)
        XCTAssertFalse(bilingualShort.useVADChunking)
        XCTAssertEqual(bilingualShort.concurrentWorkerCount, 1)
        XCTAssertEqual(bilingualShort.noSpeechThreshold, 0.75, accuracy: 0.001)

        let explicitEnglish = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 15, language: "en", relaxed: false)
        XCTAssertEqual(explicitEnglish.language, "en")
        XCTAssertFalse(explicitEnglish.detectLanguage)
        XCTAssertEqual(explicitEnglish.temperatureFallbackCount, 2)

        let boundaryPlan = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 30, language: nil, relaxed: false)
        XCTAssertFalse(boundaryPlan.useVADChunking)
        XCTAssertEqual(boundaryPlan.concurrentWorkerCount, 1)

        let longPlan = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 48, language: nil, relaxed: false)
        XCTAssertNil(longPlan.language)
        XCTAssertTrue(longPlan.detectLanguage)
        XCTAssertEqual(longPlan.temperatureFallbackCount, 2)
        XCTAssertTrue(longPlan.useVADChunking)
        XCTAssertEqual(longPlan.concurrentWorkerCount, 2)

        let relaxedPlan = WhisperLocalDictation.decodingPlan(sampleCount: 16_000 * 48, language: "en", relaxed: true)
        XCTAssertEqual(relaxedPlan.noSpeechThreshold, 0.9, accuracy: 0.001)
        XCTAssertEqual(relaxedPlan.maxNoSpeechProb, 0.92, accuracy: 0.001)
        XCTAssertTrue(relaxedPlan.useVADChunking)
        XCTAssertEqual(relaxedPlan.concurrentWorkerCount, 2)
    }

    func testRestrictedLanguageTokenIDsKeepOnlyAllowedLanguages() {
        let added: [[String: Any]] = [
            ["id": 50259, "content": "<|en|>"],
            ["id": 50264, "content": "<|ko|>"],
            ["id": 50266, "content": "<|ja|>"],
            ["id": 50260, "content": "<|zh|>"],
            ["id": 50262, "content": "<|es|>"],
            ["id": 50359, "content": "<|transcribe|>"],
        ]
        let restricted = LocalWhisperTokenizer.restrictedLanguageTokenIDs(addedTokens: added, allowedLanguages: ["ko", "en"])
        XCTAssertEqual(restricted, Set([50259, 50264]))
    }

    func testResamplerAttenuatesHighFrequencyAliasingAbove8kHz() {
        // 10 kHz tone at 24 kHz is above the 8 kHz Nyquist limit of 16 kHz audio.
        // An anti-aliased resampler must strongly attenuate it rather than folding it into 6 kHz.
        let count = 24_000 // 1.0 s @ 24 kHz
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let v = sin(2.0 * .pi * 10_000.0 * Double(i) / 24_000.0)
            samples[i] = Int16(max(-32767, min(32767, v * 20_000.0)))
        }
        let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let out = WhisperLocalDictation.resample24kInt16To16kFloat(pcm)
        XCTAssertEqual(out.count, 16_000)
        // Skip filter edge transients (first/last 400 samples) and verify RMS is strongly attenuated.
        let mid = out[400..<(out.count - 400)]
        let rms = sqrt(mid.reduce(0.0) { $0 + Double($1 * $1) } / Double(mid.count))
        XCTAssertLessThan(rms, 0.05, "Anti-aliased resampler must attenuate 10 kHz content above 16 kHz Nyquist (got RMS \(rms))")
    }

    /// Regression test for Bug A: Korean speech in "original / as spoken" (languageHint == nil) must
    /// produce Korean Hangul even when the Mac / app UI preferredLanguage is "en", and English speech
    /// must produce English even when preferredLanguage is "ko".
    func testKoreanAndEnglishAudioFixturesHonorSpokenLanguageRegardlessOfUILanguage() async throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let modelDir = support.appendingPathComponent("SundayVoice/MeetingModels", isDirectory: true)
        guard WhisperMeetingTranscriber.readyModelURL(in: modelDir) != nil else {
            throw XCTSkip("Cached WhisperKit model not present on this host")
        }

        func loadFixturePCM(_ name: String) throws -> Data {
            guard let url = Bundle.module.url(forResource: name, withExtension: "wav", subdirectory: "Fixtures") else {
                XCTFail("Missing fixture \(name).wav")
                throw NSError(domain: "Fixture", code: 1)
            }
            let raw = try Data(contentsOf: url)
            // Standard 44-byte WAV header for 24 kHz mono Int16 PCM generated by afconvert.
            guard raw.count > 44, let dataRange = raw.range(of: Data("data".utf8)) else {
                XCTFail("Invalid WAV fixture \(name).wav")
                throw NSError(domain: "Fixture", code: 2)
            }
            let pcmStart = dataRange.upperBound + 4
            return raw.subdata(in: pcmStart..<raw.count)
        }

        let local = WhisperLocalDictation(directory: modelDir)
        let koHello = try loadFixturePCM("ko_hello_24k")
        let koSentence = try loadFixturePCM("ko_sentence_24k")
        let enThanks = try loadFixturePCM("en_thanks_24k")

        // Korean audio with English UI preference ("en") MUST output Korean, never English translation.
        let helloOut = try await local.transcribe(pcm24kMono: koHello, languageHint: nil, promptTerms: [], preferredLanguage: "en")
        XCTAssertFalse(helloOut.isEmpty, "Korean hello fixture must transcribe non-empty")
        XCTAssertTrue(helloOut.range(of: "[가-힣]", options: .regularExpression) != nil,
                      "Expected Korean Hangul output for ko_hello_24k under preferredLanguage='en', got: \(helloOut)")
        XCTAssertTrue(helloOut.contains("안녕"), "Expected '안녕' in Korean output, got: \(helloOut)")

        let sentenceOut = try await local.transcribe(pcm24kMono: koSentence, languageHint: nil, promptTerms: [], preferredLanguage: "en")
        XCTAssertTrue(sentenceOut.range(of: "[가-힣]", options: .regularExpression) != nil,
                      "Expected Korean Hangul output for ko_sentence_24k under preferredLanguage='en', got: \(sentenceOut)")
        XCTAssertTrue(sentenceOut.contains("발음") || sentenceOut.contains("버전"),
                      "Expected accurate Korean words in ko_sentence_24k output, got: \(sentenceOut)")

        // English audio with Korean UI preference ("ko") MUST output English, never Hangul transliteration.
        let enOut = try await local.transcribe(pcm24kMono: enThanks, languageHint: nil, promptTerms: [], preferredLanguage: "ko")
        XCTAssertFalse(enOut.isEmpty, "English fixture must transcribe non-empty")
        XCTAssertNil(enOut.range(of: "[가-힣]", options: .regularExpression),
                     "Expected English output for en_thanks_24k under preferredLanguage='ko', got: \(enOut)")
        XCTAssertTrue(enOut.lowercased().contains("thanks") || enOut.lowercased().contains("good"),
                      "Expected English words in en_thanks_24k output, got: \(enOut)")
    }
}
