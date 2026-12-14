import Foundation

public struct CohereRopeParameters: Codable, Sendable {
    public let ropeType: String?
    public let ropeTheta: Float

    enum CodingKeys: String, CodingKey {
        case ropeType = "rope_type"
        case ropeTheta = "rope_theta"
    }

    public init(ropeType: String? = "default", ropeTheta: Float = 10_000.0) {
        self.ropeType = ropeType
        self.ropeTheta = ropeTheta
    }
}

public struct CohereEncoderConfig: Codable, Sendable {
    public let hiddenSize: Int
    public let numHiddenLayers: Int
    public let numAttentionHeads: Int
    public let intermediateSize: Int
    public let attentionBias: Bool
    public let mlpBias: Bool
    public let rmsNormEps: Float
    public let ropeParameters: CohereRopeParameters
    public let convolutionBias: Bool
    public let convKernelSize: Int
    public let subsamplingFactor: Int
    public let subsamplingConvChannels: Int
    public let subsamplingConvKernelSize: Int
    public let subsamplingConvStride: Int
    public let numMelBins: Int
    public let attentionOutputBias: Bool
    public let feedForwardResidualScale: Float

    enum CodingKeys: String, CodingKey {
        case hiddenSize = "hidden_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case intermediateSize = "intermediate_size"
        case attentionBias = "attention_bias"
        case mlpBias = "mlp_bias"
        case rmsNormEps = "rms_norm_eps"
        case ropeParameters = "rope_parameters"
        case convolutionBias = "convolution_bias"
        case convKernelSize = "conv_kernel_size"
        case subsamplingFactor = "subsampling_factor"
        case subsamplingConvChannels = "subsampling_conv_channels"
        case subsamplingConvKernelSize = "subsampling_conv_kernel_size"
        case subsamplingConvStride = "subsampling_conv_stride"
        case numMelBins = "num_mel_bins"
        case attentionOutputBias = "attention_output_bias"
        case feedForwardResidualScale = "feed_forward_residual_scale"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        numHiddenLayers = try c.decode(Int.self, forKey: .numHiddenLayers)
        numAttentionHeads = try c.decode(Int.self, forKey: .numAttentionHeads)
        intermediateSize = try c.decode(Int.self, forKey: .intermediateSize)
        attentionBias = try c.decodeIfPresent(Bool.self, forKey: .attentionBias) ?? false
        mlpBias = try c.decodeIfPresent(Bool.self, forKey: .mlpBias) ?? true
        rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 2.44140625e-10
        ropeParameters = try c.decodeIfPresent(CohereRopeParameters.self, forKey: .ropeParameters) ?? CohereRopeParameters()
        convolutionBias = try c.decodeIfPresent(Bool.self, forKey: .convolutionBias) ?? true
        convKernelSize = try c.decodeIfPresent(Int.self, forKey: .convKernelSize) ?? 9
        subsamplingFactor = try c.decodeIfPresent(Int.self, forKey: .subsamplingFactor) ?? 8
        subsamplingConvChannels = try c.decodeIfPresent(Int.self, forKey: .subsamplingConvChannels) ?? 256
        subsamplingConvKernelSize = try c.decodeIfPresent(Int.self, forKey: .subsamplingConvKernelSize) ?? 3
        subsamplingConvStride = try c.decodeIfPresent(Int.self, forKey: .subsamplingConvStride) ?? 2
        numMelBins = try c.decodeIfPresent(Int.self, forKey: .numMelBins) ?? 128
        attentionOutputBias = try c.decodeIfPresent(Bool.self, forKey: .attentionOutputBias) ?? true
        feedForwardResidualScale = try c.decodeIfPresent(Float.self, forKey: .feedForwardResidualScale) ?? 0.5
    }
}

public struct CohereDecoderConfig: Codable, Sendable {
    public let vocabSize: Int
    public let hiddenSize: Int
    public let numHiddenLayers: Int
    public let numAttentionHeads: Int
    public let numKeyValueHeads: Int
    public let headDim: Int
    public let intermediateSize: Int
    public let rmsNormEps: Float
    public let ropeParameters: CohereRopeParameters
    public let attentionBias: Bool
    public let mlpBias: Bool
    public let maxPositionEmbeddings: Int
    public let padTokenID: Int
    public let bosTokenID: Int
    public let eosTokenID: Int
    public let encoderHiddenSize: Int

    enum CodingKeys: String, CodingKey {
        case vocabSize = "vocab_size"
        case hiddenSize = "hidden_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case numKeyValueHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case intermediateSize = "intermediate_size"
        case rmsNormEps = "rms_norm_eps"
        case ropeParameters = "rope_parameters"
        case attentionBias = "attention_bias"
        case mlpBias = "mlp_bias"
        case maxPositionEmbeddings = "max_position_embeddings"
        case padTokenID = "pad_token_id"
        case bosTokenID = "bos_token_id"
        case eosTokenID = "eos_token_id"
        case encoderHiddenSize = "encoder_hidden_size"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vocabSize = try c.decode(Int.self, forKey: .vocabSize)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        numHiddenLayers = try c.decode(Int.self, forKey: .numHiddenLayers)
        numAttentionHeads = try c.decode(Int.self, forKey: .numAttentionHeads)
        numKeyValueHeads = try c.decodeIfPresent(Int.self, forKey: .numKeyValueHeads) ?? numAttentionHeads
        headDim = try c.decodeIfPresent(Int.self, forKey: .headDim) ?? (hiddenSize / numAttentionHeads)
        intermediateSize = try c.decode(Int.self, forKey: .intermediateSize)
        rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 2.44140625e-10
        ropeParameters = try c.decodeIfPresent(CohereRopeParameters.self, forKey: .ropeParameters) ?? CohereRopeParameters()
        attentionBias = try c.decodeIfPresent(Bool.self, forKey: .attentionBias) ?? false
        mlpBias = try c.decodeIfPresent(Bool.self, forKey: .mlpBias) ?? false
        maxPositionEmbeddings = try c.decodeIfPresent(Int.self, forKey: .maxPositionEmbeddings) ?? 4096
        padTokenID = try c.decodeIfPresent(Int.self, forKey: .padTokenID) ?? 2
        bosTokenID = try c.decodeIfPresent(Int.self, forKey: .bosTokenID) ?? 4
        eosTokenID = try c.decodeIfPresent(Int.self, forKey: .eosTokenID) ?? 3
        encoderHiddenSize = try c.decode(Int.self, forKey: .encoderHiddenSize)
    }
}

public struct CohereQuantizationConfig: Codable, Sendable {
    public let groupSize: Int
    public let bits: Int
    public let mode: String?

    enum CodingKeys: String, CodingKey {
        case groupSize = "group_size"
        case bits
        case mode
    }
}

public struct CohereAsrV2Config: Codable, Sendable {
    public let modelType: String
    public let vocabSize: Int
    public let tieWordEmbeddings: Bool
    public let eosTokenID: Int
    public let decoderStartTokenID: Int
    public let encoderConfig: CohereEncoderConfig
    public let decoderConfig: CohereDecoderConfig
    public let quantization: CohereQuantizationConfig?
    public let quantizationConfig: CohereQuantizationConfig?

    public var effectiveQuantization: CohereQuantizationConfig? {
        quantization ?? quantizationConfig
    }

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case vocabSize = "vocab_size"
        case tieWordEmbeddings = "tie_word_embeddings"
        case eosTokenID = "eos_token_id"
        case decoderStartTokenID = "decoder_start_token_id"
        case encoderConfig = "encoder_config"
        case decoderConfig = "decoder_config"
        case quantization
        case quantizationConfig = "quantization_config"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "cohere_asr_v2"
        vocabSize = try c.decodeIfPresent(Int.self, forKey: .vocabSize) ?? 16384
        tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? true
        eosTokenID = try c.decodeIfPresent(Int.self, forKey: .eosTokenID) ?? 3
        decoderStartTokenID = try c.decodeIfPresent(Int.self, forKey: .decoderStartTokenID) ?? 13764
        encoderConfig = try c.decode(CohereEncoderConfig.self, forKey: .encoderConfig)
        decoderConfig = try c.decode(CohereDecoderConfig.self, forKey: .decoderConfig)
        quantization = try c.decodeIfPresent(CohereQuantizationConfig.self, forKey: .quantization)
        quantizationConfig = try c.decodeIfPresent(CohereQuantizationConfig.self, forKey: .quantizationConfig)
    }
}

public struct CohereProcessorConfig: Codable, Sendable {
    public struct FeatureExtractor: Codable, Sendable {
        public let featureSize: Int?
        public let samplingRate: Int?
        public let nFFT: Int?
        public let winLength: Int?
        public let hopLength: Int?
        public let preemphasis: Float?
        public let dither: Float?

        enum CodingKeys: String, CodingKey {
            case featureSize = "feature_size"
            case samplingRate = "sampling_rate"
            case nFFT = "n_fft"
            case winLength = "win_length"
            case hopLength = "hop_length"
            case preemphasis
            case dither
        }
    }

    public let featureExtractor: FeatureExtractor?

    enum CodingKeys: String, CodingKey {
        case featureExtractor = "feature_extractor"
    }
}
