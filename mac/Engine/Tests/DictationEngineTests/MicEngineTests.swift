import AVFoundation
import XCTest
@testable import DictationEngine

final class MicEngineTests: XCTestCase {
    func testDigitalSilenceTriggersOnceAtSixTenthsOfASecond() {
        var monitor = DigitalSilenceMonitor()
        let zeros = [Float](repeating: 0, count: 14_400)
        XCTAssertFalse(monitor.observe(zeros, rate: 48_000, generation: 1, now: 0.3))
        XCTAssertTrue(monitor.observe(zeros, rate: 48_000, generation: 1, now: 0.6))
        XCTAssertFalse(monitor.observe(zeros, rate: 48_000, generation: 1, now: 12))
    }

    func testTinyNonzeroSampleRulesOutDigitalSilenceForWholeGeneration() {
        var monitor = DigitalSilenceMonitor()
        XCTAssertFalse(monitor.observe([0, -1e-12, 0], rate: 48_000, generation: 1, now: 0))
        XCTAssertFalse(monitor.observe([Float](repeating: 0, count: 48_000), rate: 48_000, generation: 1, now: 1))
    }

    func testShortDigitalSilenceDoesNotTrigger() {
        var monitor = DigitalSilenceMonitor()
        XCTAssertFalse(monitor.observe([Float](repeating: 0, count: 9_599), rate: 16_000, generation: 1, now: 30))
    }

    func testNewGenerationResetsFrameCountAndSignal() {
        var monitor = DigitalSilenceMonitor()
        let zeros = [Float](repeating: 0, count: 4_800)
        XCTAssertFalse(monitor.observe(zeros + [1], rate: 16_000, generation: 1, now: 1))
        XCTAssertFalse(monitor.observe(zeros, rate: 16_000, generation: 2, now: 2))
        XCTAssertTrue(monitor.observe(zeros, rate: 16_000, generation: 2, now: 2.3))
    }

    func testDigitalSilenceCooldownSurvivesGenerationChange() {
        var monitor = DigitalSilenceMonitor()
        let zeros = [Float](repeating: 0, count: 9_600)
        XCTAssertTrue(monitor.observe(zeros, rate: 16_000, generation: 1, now: 1))
        XCTAssertFalse(monitor.observe(zeros, rate: 16_000, generation: 2, now: 10.99))
        XCTAssertTrue(monitor.observe([0], rate: 16_000, generation: 2, now: 11))
    }

    func testConnectGraphSafelyCatchesRealAVAudioEngineConnectException() {
        // Reproduces the uncatchable Objective-C NSException raised inside AVAudioEngine.connect
        // (e.g. AVAudioEngineGraph::_Connect / AVAudioIONodeImpl::SetOutputFormat) that previously
        // terminated the app with SIGABRT on koen.mic.control.
        let engine = AVAudioEngine()
        let unattachedSource = AVAudioPlayerNode()
        let unattachedSink = AVAudioSinkNode { _, _, _ in noErr }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

        XCTAssertThrowsError(try MicEngine.connectGraphSafely {
            engine.connect(unattachedSource, to: unattachedSink, format: format)
        }) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, "DictationAudioException")
            XCTAssertNotNil(nsError.userInfo["exceptionName"] as? String)
        }
    }

    func testConnectGraphSafelyCatchesDirectNSExceptionAndPreservesName() {
        XCTAssertThrowsError(try MicEngine.connectGraphSafely {
            NSException(
                name: .invalidArgumentException,
                reason: "required condition is false: format.sampleRate == hwFormat.sampleRate",
                userInfo: nil
            ).raise()
        }) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, "DictationAudioException")
            XCTAssertEqual(nsError.userInfo["exceptionName"] as? String, NSExceptionName.invalidArgumentException.rawValue)
            XCTAssertTrue(nsError.localizedDescription.contains("format.sampleRate == hwFormat.sampleRate"))
        }
    }

    func testConnectGraphSafelyReturnsNormallyWhenBlockSucceeds() throws {
        var executed = false
        try MicEngine.connectGraphSafely {
            executed = true
        }
        XCTAssertTrue(executed)
    }

    func testConnectionFormatRejectsZeroSampleRateHardwareFormat() throws {
        var zeroDesc = AudioStreamBasicDescription(
            mSampleRate: 0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let zeroHardware = try XCTUnwrap(AVAudioFormat(streamDescription: &zeroDesc))
        let staleOutput = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))

        XCTAssertNil(MicEngine.connectionFormat(hardware: zeroHardware, output: staleOutput))
    }

    func testConnectionFormatReconcilesStaleOutputRateAfterBluetoothSwitch() throws {
        // Built-in mic was 48 kHz; AirPods HFP switched live hardware to 16 kHz while outputFormat stayed 48 kHz.
        let hfpHardware = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let staleOutput = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))

        let resolved = try XCTUnwrap(MicEngine.connectionFormat(hardware: hfpHardware, output: staleOutput))
        XCTAssertEqual(resolved.sampleRate, 16_000)
        XCTAssertEqual(resolved.channelCount, 1)
        XCTAssertEqual(resolved.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(resolved.isInterleaved)
    }

    func testConnectionFormatPreservesMatchingOutputFormat() throws {
        let hardware = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let output = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))

        let resolved = try XCTUnwrap(MicEngine.connectionFormat(hardware: hardware, output: output))
        XCTAssertEqual(resolved, output)
    }

    func testConnectionFormatNormalizesInt16InterleavedHardwareToFloat32() throws {
        let usbHardware = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true))
        let staleOutput = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))

        let resolved = try XCTUnwrap(MicEngine.connectionFormat(hardware: usbHardware, output: staleOutput))
        XCTAssertEqual(resolved.sampleRate, 44_100)
        XCTAssertEqual(resolved.channelCount, 1)
        XCTAssertEqual(resolved.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(resolved.isInterleaved)
    }

    func testConnectionFormatPreservesMultiChannelHardwareLayout() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic))
        let multiHardware = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
        let staleOutput = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))

        let resolved = try XCTUnwrap(MicEngine.connectionFormat(hardware: multiHardware, output: staleOutput))
        XCTAssertEqual(resolved.sampleRate, 48_000)
        XCTAssertEqual(resolved.channelCount, 4)
        XCTAssertEqual(resolved.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(resolved.isInterleaved)
    }
}
