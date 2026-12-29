import Foundation
import MLX
import MLXFFT
import MLXRandom

/// Log-mel spectrogram frontend matching `CohereAsrFeatureExtractor` / `mlx-audio` `CohereAudioFrontend`.
/// 16 kHz mono, 128 Slaney mel bins, n_fft=512, win_length=400, hop_length=160, preemphasis=0.97,
/// per-feature zero-mean unit-variance normalization.
public final class CohereAudioFrontend {
    public let sampleRate: Int
    public let nFFT: Int
    public let winLength: Int
    public let hopLength: Int
    public let numMels: Int
    public let preemphasis: Float
    public let dither: Float
    public let logZeroGuard: Float

    private let stftWindow: MLXArray
    private let melFilterbank: MLXArray

    public init(
        sampleRate: Int = 16_000,
        nFFT: Int = 512,
        winLength: Int = 400,
        hopLength: Int = 160,
        numMels: Int = 128,
        preemphasis: Float = 0.97,
        dither: Float = 1e-5,
        logZeroGuard: Float = pow(2.0, -24.0)
    ) {
        self.sampleRate = sampleRate
        self.nFFT = nFFT
        self.winLength = winLength
        self.hopLength = hopLength
        self.numMels = numMels
        self.preemphasis = preemphasis
        self.dither = dither
        self.logZeroGuard = logZeroGuard

        // Symmetric (periodic=False) Hann window padded to nFFT.
        var win = [Float](repeating: 0, count: nFFT)
        let leftPad = (nFFT - winLength) / 2
        let denom = Double(winLength - 1)
        for i in 0..<winLength {
            win[leftPad + i] = Float(0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / denom)))
        }
        self.stftWindow = MLXArray(win)
        self.melFilterbank = Self.slaneyMelFilterbank(
            sampleRate: sampleRate,
            nFFT: nFFT,
            nMels: numMels
        )
        eval(self.stftWindow, self.melFilterbank)
    }

    /// Extracts `(features: [1, T, numMels], lengths: [1])` from 16 kHz Float32 samples.
    public func extract(samples: [Float]) -> (features: MLXArray, length: Int) {
        let count = samples.count
        guard count > 0 else {
            return (MLXArray.zeros([1, 0, numMels], dtype: .float32), 0)
        }
        var x = MLXArray(samples)
        if dither > 0 {
            let key = MLXRandom.key(UInt64(count))
            let noise = MLXRandom.normal([count], dtype: .float32, key: key)
            x = x + dither * noise
        }
        if preemphasis > 0 && count > 1 {
            let head = x[0..<1]
            let tail = x[1..<count] - preemphasis * x[0..<(count - 1)]
            x = concatenated([head, tail], axis: 0)
        }

        // Center constant zero padding (nFFT / 2 on each side).
        let pad = nFFT / 2
        let padded = padded(x, widths: [.init((pad, pad))], mode: .constant, value: MLXArray(Float(0)))
        let paddedLen = count + 2 * pad
        let numFrames = 1 + (paddedLen - nFFT) / hopLength
        let frames = asStrided(padded, [numFrames, nFFT], strides: [hopLength, 1])
        let spec = MLXFFT.rfft(frames * stftWindow, axis: -1)
        let power = (spec.abs().square()).asType(.float32) // [numFrames, nFFT/2 + 1]
        var mel = matmul(melFilterbank, power.transposed()) // [numMels, numFrames]
        mel = log(mel + logZeroGuard)

        let seqLen = min(max(count / hopLength, 0), numFrames)
        if seqLen > 0 {
            let valid = mel[0..., 0..<seqLen]
            let mean = valid.mean(axis: 1, keepDims: true)
            let variance: MLXArray
            if seqLen > 1 {
                variance = (valid - mean).square().sum(axis: 1, keepDims: true) / Float(seqLen - 1)
            } else {
                variance = MLXArray.zeros(like: mean)
            }
            let std = sqrt(variance)
            mel = (mel - mean) / (std + Float(1e-5))
        }

        if seqLen < numFrames {
            let mask = (MLXArray(0..<numFrames).reshaped([1, numFrames]) .< Int32(seqLen))
            mel = which(mask, mel, MLXArray(Float(0)))
        }

        let transposed = mel.transposed().expandedDimensions(axis: 0).asType(.float32) // [1, numFrames, numMels]
        return (transposed, seqLen)
    }

    private static func hzToMelSlaney(_ freq: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        if freq >= minLogHz {
            return minLogMel + log(freq / minLogHz) / logStep
        }
        return freq / fSp
    }

    private static func melToHzSlaney(_ mel: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        if mel >= minLogMel {
            return minLogHz * exp(logStep * (mel - minLogMel))
        }
        return mel * fSp
    }

    /// Slaney triangular mel filterbank matching `mlx_audio.dsp.mel_filters(..., norm="slaney", mel_scale="slaney")`.
    private static func slaneyMelFilterbank(sampleRate: Int, nFFT: Int, nMels: Int) -> MLXArray {
        let nFreqs = nFFT / 2 + 1
        let fMin = 0.0
        let fMax = Double(sampleRate) / 2.0
        let mMin = hzToMelSlaney(fMin)
        let mMax = hzToMelSlaney(fMax)

        var fPts = [Double](repeating: 0, count: nMels + 2)
        for i in 0..<(nMels + 2) {
            let m = mMin + (mMax - mMin) * Double(i) / Double(nMels + 1)
            fPts[i] = melToHzSlaney(m)
        }

        var allFreqs = [Double](repeating: 0, count: nFreqs)
        for k in 0..<nFreqs {
            allFreqs[k] = fMax * Double(k) / Double(nFreqs - 1)
        }

        var weights = [Float](repeating: 0, count: nMels * nFreqs)
        for m in 0..<nMels {
            let fLeft = fPts[m]
            let fCenter = fPts[m + 1]
            let fRight = fPts[m + 2]
            let enorm = 2.0 / max(1e-12, fRight - fLeft)
            let denomDown = max(1e-12, fCenter - fLeft)
            let denomUp = max(1e-12, fRight - fCenter)
            for k in 0..<nFreqs {
                let f = allFreqs[k]
                let lower = (f - fLeft) / denomDown
                let upper = (fRight - f) / denomUp
                let val = max(0.0, min(lower, upper)) * enorm
                weights[m * nFreqs + k] = Float(val)
            }
        }
        return MLXArray(weights, [nMels, nFreqs])
    }
}
