import XCTest
import DictationEngine
@testable import Sunday_Voice

@MainActor
final class DiagnosticsTests: XCTestCase {
    func testCrashSummaryExcludesOtherAppsPathsAndUnapprovedFields() throws {
        let report: [String: Any] = ["bundleInfo": ["CFBundleIdentifier": "test.voice"],
            "exception": ["type": "EXC_BAD_ACCESS", "signal": "SIGSEGV", "secret": "private"],
            "threads": [["triggered": true, "frames": [["symbol": "Voice.capture()"], ["symbol": "/Users/private/name"], ["symbol": "user@example.com"]]]],
            "path": "/Users/private/app", "token": "secret"]
        let data = Data("{}\n".utf8) + (try JSONSerialization.data(withJSONObject: report))
        let summary = try XCTUnwrap(CrashSummary.extract(data, bundleID: "test.voice"))
        XCTAssertTrue(summary.contains("EXC_BAD_ACCESS"))
        XCTAssertTrue(summary.contains("Voice.capture()"))
        XCTAssertFalse(summary.contains("private"))
        XCTAssertFalse(summary.contains("example.com"))
        XCTAssertFalse(summary.contains("secret"))
        XCTAssertNil(CrashSummary.extract(data, bundleID: "other.app"))
    }

    func testCoarseErrorCodesAndLatencyBucketsMapExpectedFailureClasses() {
        XCTAssertEqual(AnonymousStats.coarseErrorCode("local_model_missing"), "local_model_missing")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("http 402 payment_required"), "http_402")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("403 forbidden"), "http_403")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("502 bad gateway"), "http_5xx")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("rate_limited"), "rate_limited")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("STT_rate_limited"), "rate_limited")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("429"), "rate_limited")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("STT_stt_disconnected"), "stt_error")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("STT_stt_incomplete"), "stt_error")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("transcription_failed"), "stt_error")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("model_download_failed"), "model_download_failed")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("microphone denied"), "mic_denied")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("accessibility missing"), "ax_missing")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("ax_missing"), "ax_missing")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("secure_field"), "secure_field")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("paste_failed"), "paste_failed")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("crash"), "crash")
        XCTAssertEqual(AnonymousStats.coarseErrorCode("hang"), "hang")
        XCTAssertEqual(AnonymousStats.latencyBucket(ms: 250), "lt_500ms")
        XCTAssertEqual(AnonymousStats.latencyBucket(ms: 750), "500ms_1s")
        XCTAssertEqual(AnonymousStats.latencyBucket(ms: 1500), "1s_2s")
        XCTAssertEqual(AnonymousStats.latencyBucket(ms: 3500), "2s_5s")
        XCTAssertEqual(AnonymousStats.latencyBucket(ms: 7500), "5s_10s")
        XCTAssertEqual(AnonymousStats.latencyBucket(ms: 12000), "gt_10s")
    }

    func testRetentionPingsFireAtD1AndD7OnceEach() async throws {
        let stats = AnonymousStats()
        var firstSeen: String? = "2026-11-20"
        var d1Sent = false
        var d7Sent = false
        var bodies: [[String: Any]] = []
        stats.isEnabled = { true }
        stats.installID = { "00000000-0000-4000-8000-000000000099" }
        stats.firstSeenDay = { firstSeen }
        stats.setFirstSeenDay = { firstSeen = $0 }
        stats.hasSentD1 = { d1Sent }
        stats.markD1Sent = { d1Sent = true }
        stats.hasSentD7 = { d7Sent }
        stats.markD7Sent = { d7Sent = true }
        stats.now = { Date(timeIntervalSince1970: 1795996800) } // 2026-11-28 UTC -> 8 days after 11-20
        stats.sendRequest = { req in
            if let data = req.httpBody, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                await MainActor.run { bodies.append(obj) }
            }
        }

        stats.recordRetentionIfNeeded(localMode: true)
        stats.recordRetentionIfNeeded(localMode: true)
        try await Task.sleep(nanoseconds: 80_000_000)

        let pings = bodies.compactMap { $0["retention_ping"] as? String }.sorted()
        XCTAssertEqual(pings, ["d1", "d7"])
    }

    func testFeedbackClientRespectsExplicitLogConsentAndWorksSignedOut() async throws {
        let client = FeedbackClient()
        var captured: [[String: Any]] = []
        client.sendRequest = { req in
            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
            if let data = req.httpBody, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                await MainActor.run { captured.append(obj) }
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("{\"ok\":true}".utf8), resp)
        }

        try await client.submit(
            category: .bug,
            message: "Mic button did not respond",
            contactEmail: nil,
            attachLogs: false,
            logs: "should-not-send",
            localMode: true
        )
        try await client.submit(
            category: .feedback,
            message: "Great local dictation speed",
            contactEmail: "user@example.com",
            attachLogs: true,
            logs: "{\"name\":\"app_launch\"}",
            localMode: true
        )

        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[0]["attach_logs"] as? Bool, false)
        XCTAssertNil(captured[0]["logs"])
        XCTAssertNil(captured[0]["contact_email"])
        XCTAssertEqual(captured[1]["attach_logs"] as? Bool, true)
        XCTAssertEqual(captured[1]["logs"] as? String, "{\"name\":\"app_launch\"}")
        XCTAssertEqual(captured[1]["contact_email"] as? String, "user@example.com")
    }

    func testUpdateChannelSwitchesBetaAppcastFeed() {
        let saved = UserDefaults.standard.object(forKey: "updateChannel")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: "updateChannel") }
            else { UserDefaults.standard.removeObject(forKey: "updateChannel") }
        }
        Prefs.updateChannel = "stable"
        XCTAssertEqual(Prefs.updateChannel, "stable")
        Prefs.updateChannel = "beta"
        XCTAssertEqual(Prefs.updateChannel, "beta")
    }

    func testLiveTelemetryGuardBlocksXCTestPreviewsAndDevBundles() {
        XCTAssertTrue(AnonymousStats.isLiveTelemetryAllowed(environment: [:], bundleID: "ca.sundayable.sunday-voice"))
        XCTAssertFalse(AnonymousStats.isLiveTelemetryAllowed(
            environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"],
            bundleID: "ca.sundayable.sunday-voice"
        ))
        XCTAssertFalse(AnonymousStats.isLiveTelemetryAllowed(
            environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
            bundleID: "ca.sundayable.sunday-voice"
        ))
        XCTAssertFalse(AnonymousStats.isLiveTelemetryAllowed(environment: [:], bundleID: "ca.sundayable.sunday-voice.dev"))
        XCTAssertFalse(AnonymousStats.isLiveTelemetryAllowed(environment: [:], bundleID: "ca.sundayable.sunday-voice.testrun"))
        XCTAssertFalse(AnonymousStats.isLiveTelemetryAllowed(environment: [:], bundleID: "ca.sundayable.sunday-voice-qa2"))
        XCTAssertFalse(AnonymousStats.shared.isEnabled(), "Shared AnonymousStats must stay disabled under XCTest")
    }

    func testMetricKitCrashDedupSkipsWindowAlreadyReportedByIPS() {
        let windowStart = Date(timeIntervalSince1970: 1_800_000_000)
        let windowEnd = Date(timeIntervalSince1970: 1_800_086_400)

        // No prior .ips report -> must report
        XCTAssertTrue(AnonymousHealthMonitor.shouldReportMetricKitCrash(
            payloadStart: windowStart, payloadEnd: windowEnd, lastIPSReportedAt: nil
        ))
        // .ips already reported inside this 24h window -> suppress duplicate
        XCTAssertFalse(AnonymousHealthMonitor.shouldReportMetricKitCrash(
            payloadStart: windowStart, payloadEnd: windowEnd, lastIPSReportedAt: 1_800_040_000
        ))
        // .ips reported for an older window -> must report new MetricKit window
        XCTAssertTrue(AnonymousHealthMonitor.shouldReportMetricKitCrash(
            payloadStart: windowStart, payloadEnd: windowEnd, lastIPSReportedAt: 1_799_900_000
        ))
    }

    func testFrictionEventsRespectLocalModePrivacyAndForwardStructuredMetadata() {
        let frictionNames = [
            "dictation_retry",
            "dictation_correction",
            "dictation_undo",
            "dictation_redictation",
            "dictation_empty",
        ]
        for name in frictionNames {
            XCTAssertFalse(Diagnostics.uploadsEvent(name, localDictation: true), "\(name) must stay on-device in offline Local Mode")
            XCTAssertTrue(Diagnostics.uploadsEvent(name, localDictation: false), "\(name) must upload in signed-in Pro cloud mode")
        }

        let evt = DiagnosticEvent(
            "dictation_retry",
            turnID: "00000000-0000-4000-8000-000000000001",
            durationMS: 1200,
            errorCode: "STT_rate_limited",
            outcome: "manual",
            mode: "bilingual",
            appBundleID: "com.tinyspeck.slackmacgap"
        )
        let meta = Diagnostics.metadataPayload(for: evt, base: ["app_version": "0.3.39"])
        XCTAssertEqual(meta["app_version"] as? String, "0.3.39")
        XCTAssertEqual(meta["duration_ms"] as? Double, 1200)
        XCTAssertEqual(meta["error_code"] as? String, "STT_rate_limited")
        XCTAssertEqual(meta["outcome"] as? String, "manual")
        XCTAssertEqual(meta["mode"] as? String, "bilingual")
        XCTAssertEqual(meta["app_bundle_id"] as? String, "com.tinyspeck.slackmacgap")
        XCTAssertNil(meta["text"])
    }

    func testHangWatchdogIgnoresAppNapCoalescingAndWakeGaps() {
        var wd = MainThreadHangWatchdogState(startUptime: 100.0)

        // Normal cadence: ping -> pong -> ping -> pong never reports a hang.
        guard case .sendPing(let p1) = wd.tick(at: 102.0) else {
            return XCTFail("Expected initial ping")
        }
        wd.receivePong(pingID: p1)
        XCTAssertFalse(wd.reportedHangThisSession)

        // Simulate macOS App Nap / timer coalescing delaying the utility timer by 25 seconds:
        // must NOT false-positive as a hang; must reset and send a fresh probe instead.
        guard case .sendPing(let p2) = wd.tick(at: 127.0) else {
            return XCTFail("Expected fresh probe after App Nap gap, not hang")
        }
        XCTAssertFalse(wd.reportedHangThisSession)

        // Even if a ping was in flight before a Dark Wake / suspend gap (>4.5s),
        // the wake tick must reset the unanswered counter and send a fresh probe.
        XCTAssertEqual(wd.tick(at: 129.0), .noop)
        guard case .sendPing(let p3) = wd.tick(at: 145.0) else {
            return XCTFail("Expected fresh probe after suspend gap with in-flight ping")
        }
        XCTAssertNotEqual(p2, p3)
        XCTAssertFalse(wd.reportedHangThisSession)

        // Explicit sleep/wake clears pending state and ignores ticks during sleep.
        wd.setPaused(true, at: 146.0)
        XCTAssertEqual(wd.tick(at: 148.0), .noop)
        XCTAssertEqual(wd.tick(at: 160.0), .noop)
        wd.setPaused(false, at: 161.0)
        guard case .sendPing(let p4) = wd.tick(at: 163.0) else {
            return XCTFail("Expected fresh probe after wake")
        }
        wd.receivePong(pingID: p4)
        XCTAssertFalse(wd.reportedHangThisSession)
    }

    func testHangWatchdogReportsRealSustainedMainThreadHangOnce() {
        var wd = MainThreadHangWatchdogState(startUptime: 10.0)

        // Tick at t=12 sends ping #1; main thread stops responding.
        guard case .sendPing(let p1) = wd.tick(at: 12.0) else {
            return XCTFail("Expected ping #1")
        }
        XCTAssertEqual(wd.tick(at: 14.0), .noop) // 2s elapsed, 1 tick
        XCTAssertEqual(wd.tick(at: 16.0), .noop) // 4s elapsed, 2 ticks
        XCTAssertEqual(wd.tick(at: 18.0), .noop) // 6s elapsed, 3 ticks
        XCTAssertEqual(wd.tick(at: 20.0), .noop) // 8s elapsed (< 9s), 4 ticks
        XCTAssertEqual(wd.tick(at: 22.0), .reportHang) // 10s elapsed (>= 9s), 5 ticks -> confirmed hang!
        XCTAssertTrue(wd.reportedHangThisSession)

        // Subsequent ticks do not double-report within the same session.
        XCTAssertEqual(wd.tick(at: 24.0), .noop)
        XCTAssertEqual(wd.tick(at: 26.0), .noop)

        // Late pong after recovery still safely clears pending state without crashing.
        wd.receivePong(pingID: p1)
        XCTAssertTrue(wd.reportedHangThisSession)
    }

    func testMetricKitBuildAndHangFilteringRejectsStaleBuildsMicroHitchesAndDuplicates() {
        let windowStart = Date(timeIntervalSince1970: 1_800_000_000)
        let windowEnd = Date(timeIntervalSince1970: 1_800_086_400)

        // 1) Stale build from before Sparkle auto-update must be rejected.
        XCTAssertFalse(AnonymousHealthMonitor.matchesCurrentAppBuild(
            diagnosticVersion: "0.3.52", diagnosticBuild: "97",
            currentVersion: "0.3.53", currentBuild: "98"
        ))
        XCTAssertTrue(AnonymousHealthMonitor.matchesCurrentAppBuild(
            diagnosticVersion: "0.3.53", diagnosticBuild: "98",
            currentVersion: "0.3.53", currentBuild: "98"
        ))

        // 2) Short MetricKit micro-hitches (<5s) must not count as severe hangs.
        XCTAssertFalse(AnonymousHealthMonitor.shouldReportMetricKitHang(
            hangDurationSeconds: 1.2,
            payloadStart: windowStart, payloadEnd: windowEnd,
            lastWatchdogHangAt: nil,
            diagnosticVersion: "0.3.53", diagnosticBuild: "98",
            currentVersion: "0.3.53", currentBuild: "98"
        ))

        // 3) Stale-build >=5s hang must not poison the newly installed beta build.
        XCTAssertFalse(AnonymousHealthMonitor.shouldReportMetricKitHang(
            hangDurationSeconds: 7.5,
            payloadStart: windowStart, payloadEnd: windowEnd,
            lastWatchdogHangAt: nil,
            diagnosticVersion: "0.3.52", diagnosticBuild: "97",
            currentVersion: "0.3.53", currentBuild: "98"
        ))

        // 4) Hang already reported by the in-process watchdog inside this window must not double-count.
        XCTAssertFalse(AnonymousHealthMonitor.shouldReportMetricKitHang(
            hangDurationSeconds: 9.5,
            payloadStart: windowStart, payloadEnd: windowEnd,
            lastWatchdogHangAt: 1_800_040_000,
            diagnosticVersion: "0.3.53", diagnosticBuild: "98",
            currentVersion: "0.3.53", currentBuild: "98"
        ))

        // 5) Genuine >=5s hang on the current build with no prior watchdog report must report.
        XCTAssertTrue(AnonymousHealthMonitor.shouldReportMetricKitHang(
            hangDurationSeconds: 6.0,
            payloadStart: windowStart, payloadEnd: windowEnd,
            lastWatchdogHangAt: nil,
            diagnosticVersion: "0.3.53", diagnosticBuild: "98",
            currentVersion: "0.3.53", currentBuild: "98"
        ))
    }
}
