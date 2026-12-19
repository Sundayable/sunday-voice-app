import Foundation
import MLX
import MLXFast
import MLXNN

// MARK: - KV Cache

public final class CohereKVCache {
    public private(set) var keys: MLXArray?
    public private(set) var values: MLXArray?
    public private(set) var offset: Int = 0
    private let step: Int = 256

    public init() {}

    public func update(keys newKeys: MLXArray, values newValues: MLXArray) -> (MLXArray, MLXArray) {
        let prev = offset
        let newLen = newKeys.dim(2)
        if keys == nil || (prev + newLen) > keys!.dim(2) {
            let b = newKeys.dim(0)
            let kvHeads = newKeys.dim(1)
            let headDim = newKeys.dim(3)
            let nSteps = (step + newLen - 1) / step
            let allocShape = [b, kvHeads, nSteps * step, headDim]
            let newK = MLXArray.zeros(allocShape, dtype: newKeys.dtype)
            let newV = MLXArray.zeros(allocShape, dtype: newValues.dtype)
            if var existingK = keys, var existingV = values {
                if prev % step != 0 {
                    existingK = existingK[0..., 0..., 0..<prev, 0...]
                    existingV = existingV[0..., 0..., 0..<prev, 0...]
                }
                keys = concatenated([existingK, newK], axis: 2)
                values = concatenated([existingV, newV], axis: 2)
            } else {
                keys = newK
                values = newV
            }
        }
        offset += newLen
        keys![0..., 0..., prev..<offset, 0...] = newKeys
        values![0..., 0..., prev..<offset, 0...] = newValues
        return (keys![0..., 0..., 0..<offset, 0...], values![0..., 0..., 0..<offset, 0...])
    }
}

public final class CohereDecoderLayerCache {
    public let selfCache = CohereKVCache()
    public var crossKV: (MLXArray, MLXArray)?
    public init() {}
}

// MARK: - Modules

final class CohereFeedForward: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(hiddenSize: Int, intermediateSize: Int, bias: Bool) {
        self._gateProj.wrappedValue = Linear(hiddenSize, intermediateSize, bias: bias)
        self._upProj.wrappedValue = Linear(hiddenSize, intermediateSize, bias: bias)
        self._downProj.wrappedValue = Linear(intermediateSize, hiddenSize, bias: bias)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

final class CohereAttention: Module {
    let heads: Int
    let headDim: Int
    let kvHeads: Int
    let scale: Float
    let isCross: Bool

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm
    let rope: RoPE?

    init(
        hiddenSize: Int,
        numHeads: Int,
        numKVHeads: Int,
        headDim: Int,
        qkvBias: Bool,
        outputBias: Bool,
        rmsNormEps: Float,
        ropeTheta: Float,
        isCross: Bool
    ) {
        self.heads = numHeads
        self.headDim = headDim
        self.kvHeads = numKVHeads
        self.scale = 1.0 / sqrt(Float(headDim))
        self.isCross = isCross
        self._qProj.wrappedValue = Linear(hiddenSize, numHeads * headDim, bias: qkvBias)
        self._kProj.wrappedValue = Linear(hiddenSize, numKVHeads * headDim, bias: qkvBias)
        self._vProj.wrappedValue = Linear(hiddenSize, numKVHeads * headDim, bias: qkvBias)
        self._oProj.wrappedValue = Linear(numHeads * headDim, hiddenSize, bias: outputBias)
        self._qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: rmsNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: rmsNormEps)
        self.rope = isCross ? nil : RoPE(dimensions: headDim, traditional: false, base: ropeTheta)
    }

    func callAsFunction(
        _ x: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode = .none,
        cache: CohereDecoderLayerCache? = nil,
        memory: MLXArray? = nil
    ) -> MLXArray {
        let b = x.dim(0)
        let t = x.dim(1)
        var q = qNorm(qProj(x).reshaped([b, t, heads, headDim])).transposed(0, 2, 1, 3)

        var k: MLXArray
        var v: MLXArray
        if isCross, let cached = cache?.crossKV {
            (k, v) = cached
        } else {
            let source = isCross ? (memory ?? x) : x
            let sLen = source.dim(1)
            k = kNorm(kProj(source).reshaped([b, sLen, kvHeads, headDim])).transposed(0, 2, 1, 3)
            v = vProj(source).reshaped([b, sLen, kvHeads, headDim]).transposed(0, 2, 1, 3)
            if isCross, let cache {
                cache.crossKV = (k, v)
            }
        }

        if !isCross, let rope {
            let offset = cache?.selfCache.offset ?? 0
            q = rope(q, offset: offset)
            k = rope(k, offset: offset)
            if let cache {
                (k, v) = cache.selfCache.update(keys: k, values: v)
            }
        }

        let y = MLXFast.scaledDotProductAttention(
            queries: q,
            keys: k,
            values: v,
            scale: scale,
            mask: mask
        )
        return oProj(y.transposed(0, 2, 1, 3).reshaped([b, t, heads * headDim]))
    }
}

final class CohereConvolution: Module {
    @ModuleInfo var pointwise_conv1: Conv1d
    @ModuleInfo(key: "depthwise_conv") var depthwiseConv: Conv1d
    @ModuleInfo(key: "norm") var norm: BatchNorm
    @ModuleInfo var pointwise_conv2: Conv1d

    init(_ c: CohereEncoderConfig) {
        let d = c.hiddenSize
        let k = c.convKernelSize
        self._pointwise_conv1.wrappedValue = Conv1d(inputChannels: d, outputChannels: 2 * d, kernelSize: 1, bias: c.convolutionBias)
        self._depthwiseConv.wrappedValue = Conv1d(inputChannels: d, outputChannels: d, kernelSize: k, padding: k / 2, groups: d, bias: c.convolutionBias)
        self._norm.wrappedValue = BatchNorm(featureCount: d, eps: 1e-5)
        self._pointwise_conv2.wrappedValue = Conv1d(inputChannels: d, outputChannels: d, kernelSize: 1, bias: c.convolutionBias)
    }

    func callAsFunction(_ x: MLXArray, valid: MLXArray) -> MLXArray {
        let parts = pointwise_conv1(x).split(parts: 2, axis: -1)
        var h = parts[0] * sigmoid(parts[1])
        h = h * valid.expandedDimensions(axis: -1).asType(h.dtype)
        return pointwise_conv2(silu(norm(depthwiseConv(h))))
    }
}

final class CohereSubsampler: Module {
    @ModuleInfo(key: "layers") var layers: [Module]
    @ModuleInfo(key: "linear") var linear: Linear
    private let convStrides: [Int?]

    init(_ c: CohereEncoderConfig) {
        let k = c.subsamplingConvKernelSize
        let s = c.subsamplingConvStride
        let d = c.subsamplingConvChannels
        let count = Int(log2(Double(c.subsamplingFactor)))

        var list: [Module] = [
            Conv2d(inputChannels: 1, outputChannels: d, kernelSize: .init((k, k)), stride: .init((s, s)), padding: .init((k / 2, k / 2))),
            SiLU(),
        ]
        var strides: [Int?] = [s, nil]
        if count > 1 {
            for _ in 0..<(count - 1) {
                list.append(Conv2d(inputChannels: d, outputChannels: d, kernelSize: .init((k, k)), stride: .init((s, s)), padding: .init((k / 2, k / 2)), groups: d))
                list.append(Conv2d(inputChannels: d, outputChannels: d, kernelSize: .init((1, 1))))
                list.append(SiLU())
                strides.append(contentsOf: [s, 1, nil])
            }
        }
        self._layers.wrappedValue = list
        self.convStrides = strides

        var divisor = 1
        for _ in 0..<count { divisor *= s }
        let linearIn = d * (c.numMelBins / divisor)
        self._linear.wrappedValue = Linear(linearIn, c.hiddenSize)
    }

    func callAsFunction(_ xIn: MLXArray, lengths lengthsIn: MLXArray) -> (MLXArray, MLXArray) {
        var lengths = lengthsIn
        let t0 = xIn.dim(1)
        let mask0 = (MLXArray(0..<t0).reshaped([1, t0]) .< lengths.reshaped([lengths.dim(0), 1]))
        var x = xIn * mask0.expandedDimensions(axis: -1).asType(xIn.dtype)
        x = x.expandedDimensions(axis: -1) // [B, T, F, 1]

        for (layer, maybeStride) in zip(layers, convStrides) {
            if let conv = layer as? Conv2d {
                x = conv(x)
                if let stride = maybeStride, stride != 1 {
                    lengths = floorDivide(lengths - 1, stride) + 1
                }
                let t = x.dim(1)
                let valid = (MLXArray(0..<t).reshaped([1, t]) .< lengths.reshaped([lengths.dim(0), 1]))
                x = x * valid.expandedDimensions(axes: [2, 3]).asType(x.dtype)
            } else if let act = layer as? SiLU {
                x = act(x)
            }
        }

        // Match PyTorch's channel-major flattening within each time step: [B, T, F', C] -> [B, T, C, F'] -> [B, T, C*F']
        let b = x.dim(0)
        let t = x.dim(1)
        x = x.transposed(0, 1, 3, 2).reshaped([b, t, -1])
        return (linear(x), lengths)
    }
}

final class CohereEncoderLayer: Module {
    let residualScale: Float

    @ModuleInfo(key: "feed_forward1") var feedForward1: CohereFeedForward
    @ModuleInfo(key: "feed_forward2") var feedForward2: CohereFeedForward
    @ModuleInfo(key: "self_attn") var selfAttn: CohereAttention
    @ModuleInfo(key: "conv") var conv: CohereConvolution
    @ModuleInfo(key: "norm_feed_forward1") var normFeedForward1: RMSNorm
    @ModuleInfo(key: "norm_feed_forward2") var normFeedForward2: RMSNorm
    @ModuleInfo(key: "norm_self_att") var normSelfAtt: RMSNorm
    @ModuleInfo(key: "norm_conv") var normConv: RMSNorm

    init(_ c: CohereEncoderConfig) {
        self.residualScale = c.feedForwardResidualScale
        self._feedForward1.wrappedValue = CohereFeedForward(hiddenSize: c.hiddenSize, intermediateSize: c.intermediateSize, bias: c.mlpBias)
        self._feedForward2.wrappedValue = CohereFeedForward(hiddenSize: c.hiddenSize, intermediateSize: c.intermediateSize, bias: c.mlpBias)
        self._selfAttn.wrappedValue = CohereAttention(
            hiddenSize: c.hiddenSize,
            numHeads: c.numAttentionHeads,
            numKVHeads: c.numAttentionHeads,
            headDim: c.hiddenSize / c.numAttentionHeads,
            qkvBias: c.attentionBias,
            outputBias: c.attentionOutputBias,
            rmsNormEps: c.rmsNormEps,
            ropeTheta: c.ropeParameters.ropeTheta,
            isCross: false
        )
        self._conv.wrappedValue = CohereConvolution(c)
        self._normFeedForward1.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        self._normFeedForward2.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        self._normSelfAtt.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        self._normConv.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }

    func callAsFunction(_ xIn: MLXArray, valid: MLXArray) -> MLXArray {
        let mask4D = valid.expandedDimensions(axes: [1, 2]) // [B, 1, 1, T]
        var x = xIn + residualScale * feedForward1(normFeedForward1(xIn))
        x = x + selfAttn(normSelfAtt(x), mask: .array(mask4D))
        x = x + conv(normConv(x), valid: valid)
        return x + residualScale * feedForward2(normFeedForward2(x))
    }
}

final class CohereEncoder: Module {
    @ModuleInfo(key: "subsampler") var subsampler: CohereSubsampler
    @ModuleInfo(key: "layers") var layers: [CohereEncoderLayer]
    @ModuleInfo(key: "out_norm") var outNorm: RMSNorm

    init(_ c: CohereEncoderConfig) {
        self._subsampler.wrappedValue = CohereSubsampler(c)
        self._layers.wrappedValue = (0..<c.numHiddenLayers).map { _ in CohereEncoderLayer(c) }
        self._outNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }

    func callAsFunction(_ features: MLXArray, lengths: MLXArray) -> (MLXArray, MLXArray) {
        var (x, outLengths) = subsampler(features, lengths: lengths)
        let t = x.dim(1)
        let valid = (MLXArray(0..<t).reshaped([1, t]) .< outLengths.reshaped([outLengths.dim(0), 1]))
        for (idx, layer) in layers.enumerated() {
            x = layer(x, valid: valid)
            if (idx + 1) % 12 == 0 {
                asyncEval(x)
            }
        }
        return (outNorm(x), valid)
    }
}

final class CohereDecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: CohereAttention
    @ModuleInfo(key: "encoder_attn") var encoderAttn: CohereAttention
    @ModuleInfo(key: "mlp") var mlp: CohereFeedForward
    @ModuleInfo(key: "input_layernorm") var inputLayerNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayerNorm: RMSNorm
    @ModuleInfo(key: "final_layernorm") var finalLayerNorm: RMSNorm

    init(_ c: CohereDecoderConfig) {
        self._selfAttn.wrappedValue = CohereAttention(
            hiddenSize: c.hiddenSize,
            numHeads: c.numAttentionHeads,
            numKVHeads: c.numKeyValueHeads,
            headDim: c.headDim,
            qkvBias: c.attentionBias,
            outputBias: c.attentionBias,
            rmsNormEps: c.rmsNormEps,
            ropeTheta: c.ropeParameters.ropeTheta,
            isCross: false
        )
        self._encoderAttn.wrappedValue = CohereAttention(
            hiddenSize: c.hiddenSize,
            numHeads: c.numAttentionHeads,
            numKVHeads: c.numAttentionHeads,
            headDim: c.headDim,
            qkvBias: c.attentionBias,
            outputBias: c.attentionBias,
            rmsNormEps: c.rmsNormEps,
            ropeTheta: c.ropeParameters.ropeTheta,
            isCross: true
        )
        self._mlp.wrappedValue = CohereFeedForward(hiddenSize: c.hiddenSize, intermediateSize: c.intermediateSize, bias: c.mlpBias)
        self._inputLayerNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        self._postAttentionLayerNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        self._finalLayerNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }

    func callAsFunction(
        _ xIn: MLXArray,
        memory: MLXArray,
        selfMask: MLXFast.ScaledDotProductAttentionMaskMode,
        validMask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: CohereDecoderLayerCache
    ) -> MLXArray {
        var x = xIn + selfAttn(inputLayerNorm(xIn), mask: selfMask, cache: cache)
        x = x + encoderAttn(postAttentionLayerNorm(x), mask: validMask, cache: cache, memory: memory)
        return x + mlp(finalLayerNorm(x))
    }
}

final class CohereDecoder: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [CohereDecoderLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm
    @ModuleInfo(key: "proj") var proj: Linear

    init(_ c: CohereDecoderConfig) {
        self._embedTokens.wrappedValue = Embedding(embeddingCount: c.vocabSize, dimensions: c.hiddenSize)
        self._layers.wrappedValue = (0..<c.numHiddenLayers).map { _ in CohereDecoderLayer(c) }
        self._norm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        self._proj.wrappedValue = Linear(c.encoderHiddenSize, c.hiddenSize, bias: false)
    }

    func callAsFunction(_ ids: MLXArray, memory: MLXArray, valid: MLXArray, caches: [CohereDecoderLayerCache]) -> MLXArray {
        var x = embedTokens(ids)
        let selfMask: MLXFast.ScaledDotProductAttentionMaskMode = ids.dim(1) > 1 ? .causal : .none
        let validMask: MLXFast.ScaledDotProductAttentionMaskMode = .array(valid.expandedDimensions(axes: [1, 2]))
        for (layer, cache) in zip(layers, caches) {
            x = layer(x, memory: memory, selfMask: selfMask, validMask: validMask, cache: cache)
        }
        return norm(x)
    }
}

final class CohereModelContainer: Module {
    @ModuleInfo(key: "encoder") var encoder: CohereEncoder
    @ModuleInfo(key: "decoder") var decoder: CohereDecoder

    init(_ c: CohereAsrV2Config) {
        self._encoder.wrappedValue = CohereEncoder(c.encoderConfig)
        self._decoder.wrappedValue = CohereDecoder(c.decoderConfig)
    }
}

// MARK: - Top-level Model

public struct CohereTranscriptionSegment: Codable, Sendable, Equatable {
    public let start: Double
    public let end: Double
    public let text: String
}

public struct CohereTranscriptionOutput: Codable, Sendable, Equatable {
    public let text: String
    public let segments: [CohereTranscriptionSegment]
    public let inferenceMs: Double
}

public final class CohereAsrV2Model: Module {
    public let config: CohereAsrV2Config
    public let tokenizer: CohereTokenizer
    public let frontend: CohereAudioFrontend
    private let inputDType: DType

    @ModuleInfo(key: "model") var model: CohereModelContainer
    @ModuleInfo(key: "proj_out") var projOut: Linear?

    public init(config: CohereAsrV2Config, tokenizer: CohereTokenizer, frontend: CohereAudioFrontend, inputDType: DType) {
        self.config = config
        self.tokenizer = tokenizer
        self.frontend = frontend
        self.inputDType = inputDType
        self._model.wrappedValue = CohereModelContainer(config)
        self._projOut.wrappedValue = config.tieWordEmbeddings
            ? nil
            : Linear(config.decoderConfig.hiddenSize, config.vocabSize, bias: false)
    }

    public static func load(from directory: URL) throws -> CohereAsrV2Model {
        let configURL = directory.appendingPathComponent("config.json")
        let configData = try Data(contentsOf: configURL)
        let config = try JSONDecoder().decode(CohereAsrV2Config.self, from: configData)

        let tokenizerURL = directory.appendingPathComponent("tokenizer.json")
        let tokenizer = try CohereTokenizer(url: tokenizerURL)

        var dither: Float = 1e-5
        var preemph: Float = 0.97
        let procURL = directory.appendingPathComponent("processor_config.json")
        if let procData = try? Data(contentsOf: procURL),
           let proc = try? JSONDecoder().decode(CohereProcessorConfig.self, from: procData),
           let fe = proc.featureExtractor {
            if let d = fe.dither { dither = d }
            if let p = fe.preemphasis { preemph = p }
        }
        let frontend = CohereAudioFrontend(
            sampleRate: 16_000,
            nFFT: 512,
            winLength: 400,
            hopLength: 160,
            numMels: config.encoderConfig.numMelBins,
            preemphasis: preemph,
            dither: dither
        )

        let weightsURL = directory.appendingPathComponent("model.safetensors")
        let rawWeights = try MLX.loadArrays(url: weightsURL)

        // Filter out optional alignment heads (loaded only if needed; keeps Nano/2B lean in RAM).
        var weights: [String: MLXArray] = [:]
        weights.reserveCapacity(rawWeights.count)
        for (k, v) in rawWeights {
            if k.hasPrefix("word_boundary_head.") || k.hasPrefix("word_timestamp_head.") || k.hasPrefix("preprocessor.") {
                continue
            }
            weights[k] = v
        }

        let inputDType = weights["model.encoder.subsampler.layers.0.weight"]?.dtype ?? .bfloat16
        let instance = CohereAsrV2Model(config: config, tokenizer: tokenizer, frontend: frontend, inputDType: inputDType)

        if let quant = config.effectiveQuantization {
            MLXNN.quantize(model: instance, groupSize: quant.groupSize, bits: quant.bits) { path, _ in
                weights["\(path).scales"] != nil
            }
        }

        try instance.update(parameters: ModuleParameters.unflattened(weights), verify: .noUnusedKeys)
        instance.train(false)
        eval(instance)
        return instance
    }

    public func transcribe(
        samples: [Float],
        language: String = "auto",
        transcriptMode: String = "clean",
        maxTokens: Int = 1024
    ) throws -> CohereTranscriptionOutput {
        let started = ProcessInfo.processInfo.systemUptime
        guard !samples.isEmpty else {
            return CohereTranscriptionOutput(text: "", segments: [], inferenceMs: 0)
        }

        let prompt = try tokenizer.promptTokens(
            decoderStartTokenID: config.decoderStartTokenID,
            language: language,
            transcriptMode: transcriptMode
        )
        let budget = min(maxTokens, max(1, config.decoderConfig.maxPositionEmbeddings - prompt.count))
        let sampleRate = frontend.sampleRate
        let chunkSize = 35 * sampleRate
        let searchSize = 5 * sampleRate
        let energyWindow = 1600

        var segments: [CohereTranscriptionSegment] = []
        var position = 0

        while position < samples.count {
            var end = min(position + chunkSize, samples.count)
            if end < samples.count {
                let searchStart = max(position + energyWindow, end - searchSize)
                var bestEnd = end
                var bestEnergy = Float.greatestFiniteMagnitude
                var idx = searchStart
                while idx + energyWindow <= end {
                    var sum: Float = 0
                    for j in idx..<(idx + energyWindow) {
                        let s = samples[j]
                        sum += s * s
                    }
                    if sum < bestEnergy {
                        bestEnergy = sum
                        bestEnd = idx
                    }
                    idx += energyWindow
                }
                end = bestEnd
            }

            let slice = Array(samples[position..<end])
            let (rawFeatures, seqLen) = frontend.extract(samples: slice)
            let features = rawFeatures.asType(inputDType)
            let lengths = MLXArray([Int32(seqLen)])

            let (encoded, valid) = model.encoder(features, lengths: lengths)
            let memory = model.decoder.proj(encoded)
            let caches = (0..<config.decoderConfig.numHiddenLayers).map { _ in CohereDecoderLayerCache() }

            let ids = MLXArray(prompt.map { Int32($0) }).reshaped([1, prompt.count])
            var tokens: [Int] = []
            tokens.reserveCapacity(128)

            func stepToken(_ inputIDs: MLXArray) -> MLXArray {
                let hidden = model.decoder(inputIDs, memory: memory, valid: valid, caches: caches)
                let lastHidden = hidden[0..., (hidden.dim(1) - 1)..., 0...]
                let logits: MLXArray
                if config.tieWordEmbeddings {
                    logits = model.decoder.embedTokens.asLinear(lastHidden)
                } else if let projOut {
                    logits = projOut(lastHidden)
                } else {
                    logits = model.decoder.embedTokens.asLinear(lastHidden)
                }
                return argMax(logits[0..., -1, 0...], axis: -1)
            }

            // 1-step async GPU pipelining: kick off token N+1 before synchronizing token N.
            var pending = stepToken(ids)
            asyncEval(pending)
            for step in 0..<budget {
                let nextPending: MLXArray? = (step + 1 < budget) ? stepToken(pending.reshaped([1, 1])) : nil
                if let nextPending { asyncEval(nextPending) }
                let tokenID = Int(pending.item(Int32.self))
                if tokenID == config.eosTokenID {
                    break
                }
                tokens.append(tokenID)
                guard let nextPending else { break }
                pending = nextPending
            }

            let text = tokenizer.decode(tokens, skipSpecialTokens: true)
            if !text.isEmpty {
                segments.append(
                    CohereTranscriptionSegment(
                        start: Double(position) / Double(sampleRate),
                        end: Double(end) / Double(sampleRate),
                        text: text
                    )
                )
            }
            position = end
        }

        let joined = segments.map(\.text).joined(separator: " ")
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        return CohereTranscriptionOutput(text: joined, segments: segments, inferenceMs: elapsedMs)
    }
}
