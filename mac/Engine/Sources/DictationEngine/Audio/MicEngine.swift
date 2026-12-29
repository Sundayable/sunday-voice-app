import AVFoundation
import DictationAudioBridge
import os

/// Count source frames before conversion can round a quiet signal down to PCM16 zero.
struct DigitalSilenceMonitor {
    static let minimumSeconds = 0.6
    private var generation = -1
    private var frames = 0
    private var hasSignal = false
    private(set) var batchHasSignal = false
    private var restarted = false
    private var lastRestart = -Double.infinity

    mutating func observe(_ samples: [Float], rate: Double, generation: Int, now: Double) -> Bool {
        if self.generation != generation {
            self.generation = generation
            frames = 0; hasSignal = false; restarted = false
        }
        frames += samples.count
        batchHasSignal = samples.contains { $0 != 0 }
        hasSignal = hasSignal || batchHasSignal
        guard !hasSignal, !restarted, Double(frames) >= rate * Self.minimumSeconds,
              now - lastRestart >= 10 else { return false }
        restarted = true; lastRestart = now
        return true
    }
}

/// One long-lived microphone engine. It starts on the trigger press (before dictation is
/// confirmed), keeps the last ~1.2s in memory only, and stops after an idle deadline.
/// Audio leaves this class only through `beginStreaming`'s sink.
///
/// AVAudioEngine input taps deliver 100ms blocks on macOS regardless of the requested size,
/// so capture uses an AVAudioSinkNode (≈10ms render callbacks). The real-time callback only
/// copies samples into a preallocated ring; a consumer thread converts to PCM16 mono 24 kHz.
final class MicEngine {
    static let outputRate = 24000.0
    private let control = DispatchQueue(label: "koen.mic.control", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var sinkNode: AVAudioSinkNode?
    private var running = false
    private var idleDeadline = 0.0
    private var idleTimer: DispatchSourceTimer?
    private var configObserver: NSObjectProtocol?
    private var wiredFormat: AVAudioFormat?
    private var prepared = false

    // Real-time → consumer handoff. Guarded by rtLock; never allocates on the audio thread.
    private let rtLock = OSAllocatedUnfairLock()
    private let rtCapacity = 192_000
    private let rtSamples: UnsafeMutablePointer<Float>
    private var rtStart = 0, rtCount = 0
    private var rtRate = 48000.0, rtChannels = 1, rtGeneration = 0
    private var rtCallbacks = 0
    private let wake = DispatchSemaphore(value: 0)

    // Consumer state. Guarded by lock.
    private let lock = NSLock()
    private var chunks: [(end: Double, data: Data, hasSignal: Bool)] = []
    private var sink: ((Data) -> Void)?
    private var streamedAny = false
    private var streamFrames = 0
    private var streamHasSignal = false
    private var lastStreamSilent = false
    private var recentPeak: Float = 0
    private var startRequestedAt = 0.0
    private var firstFramesAt: Double?
    private var lastStartMs: Double?
    private var lastFirstFramesMs: Double?

    /// Called on the main queue when the engine cannot start; argument is a reason code.
    var onFailure: ((String) -> Void)?
    var onDigitalSilenceRestart: (() -> Void)?
    /// Called on the main queue the first time frames arrive after a cold start.
    var onFramesFlowing: ((Double) -> Void)?
    var preRollSeconds = 1.2

    init() {
        rtSamples = .allocate(capacity: rtCapacity)
        let thread = Thread { [unowned self] in self.consume() }
        thread.name = "Dictation microphone"; thread.qualityOfService = .userInteractive; thread.start()
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    var lastStreamWasDigitalSilence: Bool { lock.withLock { lastStreamSilent } }
    var level: Float { lock.lock(); defer { lock.unlock() }; return recentPeak }
    /// Last cold start: engine start() duration and request → first frames, in ms.
    var coldStartTiming: (start: Double?, firstFrames: Double?) { lock.lock(); defer { lock.unlock() }; return (lastStartMs, lastFirstFramesMs) }

    /// Build the engine graph ahead of the first press (no capture, no microphone indicator).
    func prepare() { control.async { if !self.isRunning { self.build() } } }

    /// Start capture if needed and keep it alive for at least `keepAlive` seconds.
    func warm(keepAlive: Double) {
        let now = uptime()
        control.async { self.extend(now + keepAlive); self.startIfNeeded(requestedAt: now) }
    }

    /// Flush buffered audio newer than `since` (capped), then stream live audio to `sink`.
    /// Returns the seconds of pre-roll delivered. Ordering is guaranteed by the lock.
    @discardableResult func beginStreaming(since: Double, maxPreRoll: Double, sink: @escaping (Data) -> Void) -> Double {
        lock.lock(); defer { lock.unlock() }
        let picked = selectPreRoll(chunks.map { ($0.end, $0.data.count) }, since: since, limitBytes: Int(maxPreRoll * MicEngine.outputRate) * 2)
        streamFrames = 0; streamHasSignal = false
        for index in picked {
            let chunk = chunks[index]
            streamFrames += chunk.data.count / 2
            streamHasSignal = streamHasSignal || chunk.hasSignal
            sink(chunk.data)
        }
        self.sink = sink; streamedAny = !picked.isEmpty
        return Double(streamFrames) / MicEngine.outputRate
    }

    func endStreaming(keepAlive: Double) {
        lock.lock()
        if sink != nil {
            lastStreamSilent = !streamHasSignal && Double(streamFrames) >= Self.outputRate * DigitalSilenceMonitor.minimumSeconds
        }
        sink = nil; streamedAny = false
        lock.unlock()
        let now = uptime()
        control.async { self.extend(now + keepAlive) }
    }

    func shutdown() { control.sync { self.stopEngine() } }

    func forceColdRestart() {
        control.async {
            self.idleDeadline = 0
            self.idleTimer?.cancel()
            self.teardownEngine()
            self.lock.withLock { self.chunks.removeAll(); self.recentPeak = 0 }
        }
    }

    // MARK: engine lifecycle (control queue)

    private func extend(_ deadline: Double) {
        idleDeadline = max(idleDeadline, deadline)
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + max(0, idleDeadline - uptime()) + 0.01)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); let streaming = self.sink != nil; self.lock.unlock()
            if streaming { self.extend(uptime() + 1) } else if uptime() >= self.idleDeadline { self.stopEngine() }
        }
        idleTimer = timer; timer.resume()
    }

    private func startIfNeeded(requestedAt: Double, allowDeviceSettleRetry: Bool = false) {
        lock.lock(); let alreadyRunning = running; lock.unlock()
        if alreadyRunning { return }
        let begin = uptime()
        let reusedPrepared = engine != nil && prepared
        guard let audio = build() else {
            if allowDeviceSettleRetry {
                control.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let shouldRetry = !self.running && (self.sink != nil || self.idleDeadline > uptime())
                    self.lock.unlock()
                    if shouldRetry {
                        self.startIfNeeded(requestedAt: uptime(), allowDeviceSettleRetry: false)
                    }
                }
                return
            }
            fail("no_microphone_input")
            return
        }
        lock.lock(); startRequestedAt = requestedAt; firstFramesAt = nil; lock.unlock()
        do {
            try Self.startEngineSafely(audio)
            lock.lock(); running = true; lastStartMs = (uptime() - begin) * 1000; lock.unlock()
        } catch {
            guard reusedPrepared else { fail("microphone_start_failed"); return }
            teardownEngine()
            guard let rebuilt = build(allowRebuild: false) else { fail("no_microphone_input"); return }
            do {
                try Self.startEngineSafely(rebuilt)
                lock.lock(); running = true; lastStartMs = (uptime() - begin) * 1000; lock.unlock()
            } catch { fail("microphone_start_failed") }
        }
    }

    /// Reconciles the live hardware input format with the input node's output bus format.
    /// After a CoreAudio / Bluetooth device switch, `outputFormat(forBus: 0)` can briefly hold
    /// a stale sample rate or channel count that causes `AVAudioEngine.connect` to throw an
    /// Objective-C `NSException` inside `AVAudioIONodeImpl::SetOutputFormat`.
    static func connectionFormat(hardware: AVAudioFormat, output: AVAudioFormat) -> AVAudioFormat? {
        guard hardware.sampleRate > 0, hardware.sampleRate.isFinite, hardware.channelCount > 0 else {
            return nil
        }
        if output.sampleRate == hardware.sampleRate,
           output.channelCount == hardware.channelCount,
           output.commonFormat == .pcmFormatFloat32,
           !output.isInterleaved {
            return output
        }
        if hardware.channelCount <= 2 {
            return AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: hardware.channelCount)
        }
        if let layout = hardware.channelLayout {
            return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hardware.sampleRate, interleaved: false, channelLayout: layout)
        }
        if hardware.commonFormat == .pcmFormatFloat32 && !hardware.isInterleaved {
            return hardware
        }
        return AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 2)
    }

    /// Executes an AVAudioEngine graph operation, converting any Objective-C NSException into a Swift Error.
    static func connectGraphSafely(_ operation: () -> Void) throws {
        var caught: NSError?
        guard SVAudioTryCatch(operation, &caught) else {
            throw caught ?? NSError(
                domain: "DictationAudioException",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "AVAudioEngine raised an Objective-C exception"]
            )
        }
    }

    /// Starts an AVAudioEngine while catching both Swift errors and Objective-C NSExceptions.
    static func startEngineSafely(_ engine: AVAudioEngine) throws {
        var swiftError: Error?
        try connectGraphSafely {
            do { try engine.start() }
            catch { swiftError = error }
        }
        if let swiftError { throw swiftError }
    }

    /// Create (or re-wire after a device change) input → sink, then prepare. Control queue only.
    @discardableResult private func build(allowRebuild: Bool = true) -> AVAudioEngine? {
        let reused = engine != nil
        let audio = engine ?? AVAudioEngine()
        let input = audio.inputNode
        guard let format = Self.connectionFormat(
            hardware: input.inputFormat(forBus: 0),
            output: input.outputFormat(forBus: 0)
        ) else {
            if reused && allowRebuild {
                teardownEngine()
                return build(allowRebuild: false)
            }
            return nil
        }
        if reused, sinkNode != nil, wiredFormat == format, prepared {
            rtLock.withLockUnchecked {
                rtRate = format.sampleRate; rtChannels = Int(format.channelCount); rtStart = 0; rtCount = 0; rtGeneration += 1; rtCallbacks = 0
            }
            return audio
        }
        do {
            try Self.connectGraphSafely {
                if self.sinkNode == nil {
                    let node = AVAudioSinkNode { [unowned self] _, frames, list in self.capture(frames, list) }
                    audio.attach(node); self.sinkNode = node
                }
                if self.wiredFormat != format, let node = self.sinkNode {
                    audio.disconnectNodeInput(node)
                    audio.connect(input, to: node, format: format)
                    self.wiredFormat = format
                }
                audio.prepare()
            }
        } catch {
            let exceptionName = (error as NSError).userInfo["exceptionName"] as? String ?? "NSException"
            Log.engine.error("mic_graph_exception reused=\(reused, privacy: .public) allow_rebuild=\(allowRebuild, privacy: .public) exception=\(exceptionName, privacy: .public)")
            if !reused {
                audio.stop()
                audio.reset()
            }
            teardownEngine()
            if allowRebuild {
                return build(allowRebuild: false)
            }
            return nil
        }
        rtLock.withLockUnchecked {
            rtRate = format.sampleRate; rtChannels = Int(format.channelCount); rtStart = 0; rtCount = 0; rtGeneration += 1; rtCallbacks = 0
        }
        if engine == nil {
            engine = audio
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: nil) { [weak self, weak audio] _ in
                self?.control.async {
                    guard let self, let audio, self.engine === audio else { return }
                    self.restartAfterDeviceChange()
                }
            }
        }
        prepared = true
        return audio
    }

    private func teardownEngine() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        if let audio = engine {
            audio.stop()
            audio.reset()
        }
        engine = nil
        sinkNode = nil
        wiredFormat = nil
        prepared = false
        rtLock.withLockUnchecked { rtCount = 0; rtGeneration += 1 }
        lock.lock(); running = false; lock.unlock()
    }

    private func restartAfterDeviceChange() {
        // Rebuild the graph only. The sink and its stream counts span engine generations.
        lock.lock(); let wanted = running || sink != nil; lock.unlock()
        teardownEngine()
        if wanted || idleDeadline > uptime() {
            startIfNeeded(requestedAt: uptime(), allowDeviceSettleRetry: true)
        }
    }

    private func stopEngine() {
        engine?.stop()
        lock.lock(); running = false; chunks.removeAll(); recentPeak = 0; lock.unlock()
        rtLock.withLockUnchecked { rtCount = 0; rtGeneration += 1 }
    }

    private func fail(_ code: String) {
        lock.lock(); running = false; lock.unlock()
        DispatchQueue.main.async { self.onFailure?(code) }
    }

    // MARK: real-time callback (audio I/O thread)

    private func capture(_ frames: AVAudioFrameCount, _ list: UnsafePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, let raw = first.mData else { return noErr }
        let samples = raw.assumingMemoryBound(to: Float.self)
        let stride = max(1, Int(first.mNumberChannels))
        let count = Int(frames)
        rtLock.withLockUnchecked {
            for i in 0..<count {
                let index = (rtStart + rtCount) % rtCapacity
                rtSamples[index] = samples[i * stride]
                if rtCount < rtCapacity { rtCount += 1 } else { rtStart = (rtStart + 1) % rtCapacity }
            }
            rtCallbacks += 1
        }
        wake.signal()
        return noErr
    }

    // MARK: consumer thread

    private func consume() {
        var pending = [Float](); var generation = -1; var rate = 48000.0
        var silence = DigitalSilenceMonitor()
        var pendingHasSignal = false
        var converter: AVAudioConverter?
        let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MicEngine.outputRate, channels: 1, interleaved: true)!
        while true {
            wake.wait()
            var drained = [Float](); var currentGeneration = 0; var currentRate = 0.0
            rtLock.withLockUnchecked {
                currentGeneration = rtGeneration; currentRate = rtRate
                if rtCount > 0 {
                    drained.reserveCapacity(rtCount)
                    for i in 0..<rtCount { drained.append(rtSamples[(rtStart + i) % rtCapacity]) }
                    rtStart = 0; rtCount = 0
                }
            }
            if currentGeneration != generation {
                generation = currentGeneration; rate = currentRate; pending.removeAll(); pendingHasSignal = false
                converter = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1).flatMap { AVAudioConverter(from: $0, to: output) }
            }
            if drained.isEmpty { continue }
            let restart = silence.observe(drained, rate: rate, generation: generation, now: uptime())
            pendingHasSignal = pendingHasSignal || silence.batchHasSignal
            pending.append(contentsOf: drained)
            lock.lock()
            if firstFramesAt == nil {
                let now = uptime(); firstFramesAt = now; lastFirstFramesMs = (now - startRequestedAt) * 1000
                let at = now; DispatchQueue.main.async { self.onFramesFlowing?(at) }
            }
            // First streamed audio leaves immediately; afterwards ~40ms batches keep IPC light.
            let urgent = sink != nil && !streamedAny
            lock.unlock()
            if !restart && !urgent && Double(pending.count) < rate * 0.04 { continue }
            if let converter, let data = convert(pending, rate: rate, converter: converter, output: output) {
                deliver(data, end: uptime(), hasSignal: pendingHasSignal)
            }
            pending.removeAll(); pendingHasSignal = false
            if restart {
                control.async { [generation] in
                    guard self.isRunning, self.rtLock.withLockUnchecked({ self.rtGeneration == generation }) else { return }
                    Log.engine.notice("mic_silent_restart")
                    self.restartAfterDeviceChange()
                    DispatchQueue.main.async { self.onDigitalSilenceRestart?() }
                }
            }
        }
    }

    private func convert(_ samples: [Float], rate: Double, converter: AVAudioConverter, output: AVAudioFormat) -> Data? {
        guard let inputFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let source = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let capacity = AVAudioFrameCount(Double(samples.count) * MicEngine.outputRate / rate) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        var consumed = false; var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true; status.pointee = .haveData; return source
        }
        guard error == nil, converted.frameLength > 0, let pointer = converted.int16ChannelData?[0] else { return nil }
        return Data(bytes: pointer, count: Int(converted.frameLength) * 2)
    }

    private func deliver(_ data: Data, end: Double, hasSignal: Bool) {
        var peak: Int16 = 0
        data.withUnsafeBytes { raw in for v in raw.bindMemory(to: Int16.self) { peak = max(peak, v == Int16.min ? Int16.max : abs(v)) } }
        lock.lock(); defer { lock.unlock() }
        chunks.append((end, data, hasSignal))
        let limit = Int(preRollSeconds * MicEngine.outputRate) * 2
        var total = chunks.reduce(0) { $0 + $1.data.count }
        while total > limit, chunks.count > 1 { total -= chunks.removeFirst().data.count }
        recentPeak = Float(peak) / 32768
        if let sink {
            streamFrames += data.count / 2
            streamHasSignal = streamHasSignal || hasSignal
            sink(data); streamedAny = true
        }
    }
}

/// Pure pre-roll selection, shared with tests: newest chunks after `since`, capped to `limitBytes`.
func selectPreRoll(_ chunks: [(end: Double, bytes: Int)], since: Double, limitBytes: Int) -> [Int] {
    var picked = chunks.indices.filter { chunks[$0].end > since }
    var total = picked.reduce(0) { $0 + chunks[$1].bytes }
    while total > limitBytes, !picked.isEmpty { total -= chunks[picked.removeFirst()].bytes }
    return picked
}
