import Foundation
import MLX
import MLXNN

// Port of `google/embeddinggemma-2` (transformers `modeling_embedding_gemma2.py`):
// a bidirectional Gemma encoder with projection-only per-layer embeddings, plus
// the Gemma 4 vision tower adapted from mlx-swift-lm (MIT). Audio is not ported.

struct EmbeddingGemma2Config: Sendable {
    var hiddenSize = 512
    var layerCount = 24
    var headCount = 4
    var intermediateSize = 2048
    var perLayerInputSize = 512
    var embeddingSize = 768
    var vocabularySize = 262_144
    var rmsNormEps: Float = 1e-6
    var slidingWindow = 512
    var fullAttentionLayers: Set<Int> = [5, 11, 17, 23]
    var slidingHeadDim = 256
    var slidingKVHeads = 2
    var fullHeadDim = 512
    var fullKVHeads = 1
    var slidingRopeTheta: Float = 10_000
    var fullRopeTheta: Float = 1_000_000

    var visionHiddenSize = 768
    var visionLayerCount = 16
    var visionHeadCount = 12
    var visionHeadDim = 64
    var visionIntermediateSize = 3072
    var visionPatchSize = 16
    var visionPoolingKernel = 3
    var visionPositionEmbeddingSize = 10_240
    var visionRopeTheta: Float = 100
    var visionSoftTokens = 280

    var padTokenID = 0
    var bosTokenID = 2
    var eosTokenID = 1
    var imageTokenID = 258_880
    var beginImageTokenID = 255_999
    var endImageTokenID = 258_882
}

private final class EGRMSNorm: Module, UnaryLayer {
    let eps: Float
    let weight: MLXArray

    init(_ dimensions: Int, eps: Float) {
        self.eps = eps
        self.weight = MLXArray.ones([dimensions])
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        MLXFast.rmsNorm(x, weight: weight, eps: eps)
    }
}

private func egNormalizeWithoutScale(_ x: MLXArray, eps: Float) -> MLXArray {
    let xFloat = x.asType(.float32)
    return (xFloat * rsqrt(mean(xFloat.square(), axis: -1, keepDims: true) + eps)).asType(x.dtype)
}

private final class EGTextAttention: Module {
    let headCount: Int
    let kvHeadCount: Int
    let headDim: Int
    let ropeTheta: Float
    let eps: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: EGRMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: EGRMSNorm

    init(config: EmbeddingGemma2Config, layer: Int) {
        let isFull = config.fullAttentionLayers.contains(layer)
        headCount = config.headCount
        kvHeadCount = isFull ? config.fullKVHeads : config.slidingKVHeads
        headDim = isFull ? config.fullHeadDim : config.slidingHeadDim
        ropeTheta = isFull ? config.fullRopeTheta : config.slidingRopeTheta
        eps = config.rmsNormEps
        _qProj.wrappedValue = Linear(config.hiddenSize, headCount * headDim, bias: false)
        _kProj.wrappedValue = Linear(config.hiddenSize, kvHeadCount * headDim, bias: false)
        _vProj.wrappedValue = Linear(config.hiddenSize, kvHeadCount * headDim, bias: false)
        _oProj.wrappedValue = Linear(headCount * headDim, config.hiddenSize, bias: false)
        _qNorm.wrappedValue = EGRMSNorm(headDim, eps: eps)
        _kNorm.wrappedValue = EGRMSNorm(headDim, eps: eps)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, mask: MLXArray?) -> MLXArray {
        let (batch, length) = (x.dim(0), x.dim(1))
        var queries = qNorm(qProj(x).reshaped(batch, length, headCount, headDim)).transposed(0, 2, 1, 3)
        var keys = kNorm(kProj(x).reshaped(batch, length, kvHeadCount, headDim)).transposed(0, 2, 1, 3)
        let values = egNormalizeWithoutScale(vProj(x).reshaped(batch, length, kvHeadCount, headDim), eps: eps)
            .transposed(0, 2, 1, 3)
        queries = MLXFast.RoPE(queries, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1, offset: 0)
        keys = MLXFast.RoPE(keys, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1, offset: 0)
        let output = MLXFast.scaledDotProductAttention(
            queries: queries, keys: keys, values: values, scale: 1, mask: mask
        )
        return oProj(output.transposed(0, 2, 1, 3).reshaped(batch, length, -1))
    }
}

private final class EGTextMLP: Module, UnaryLayer {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(_ hidden: Int, _ intermediate: Int) {
        _gateProj.wrappedValue = Linear(hidden, intermediate, bias: false)
        _upProj.wrappedValue = Linear(hidden, intermediate, bias: false)
        _downProj.wrappedValue = Linear(intermediate, hidden, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(geluApproximate(gateProj(x)) * upProj(x))
    }
}

private final class EGPerLayerBlock: Module {
    @ModuleInfo(key: "per_layer_input_gate") var gate: Linear
    @ModuleInfo(key: "per_layer_projection") var projection: Linear
    @ModuleInfo(key: "post_per_layer_input_norm") var norm: EGRMSNorm

    init(config: EmbeddingGemma2Config) {
        _gate.wrappedValue = Linear(config.hiddenSize, config.perLayerInputSize, bias: false)
        _projection.wrappedValue = Linear(config.perLayerInputSize, config.hiddenSize, bias: false)
        _norm.wrappedValue = EGRMSNorm(config.hiddenSize, eps: config.rmsNormEps)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, perLayerInput: MLXArray) -> MLXArray {
        x + norm(projection(geluApproximate(gate(x)) * perLayerInput))
    }
}

private final class EGTextLayer: Module {
    let isFull: Bool
    @ModuleInfo(key: "self_attn") var attention: EGTextAttention
    @ModuleInfo var mlp: EGTextMLP
    @ModuleInfo(key: "input_layernorm") var inputNorm: EGRMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionNorm: EGRMSNorm
    @ModuleInfo(key: "pre_feedforward_layernorm") var preFeedforwardNorm: EGRMSNorm
    @ModuleInfo(key: "post_feedforward_layernorm") var postFeedforwardNorm: EGRMSNorm
    @ModuleInfo(key: "ple_block") var perLayerBlock: EGPerLayerBlock
    @ParameterInfo(key: "layer_scalar") var layerScalar: MLXArray

    init(config: EmbeddingGemma2Config, layer: Int) {
        isFull = config.fullAttentionLayers.contains(layer)
        _attention.wrappedValue = EGTextAttention(config: config, layer: layer)
        _mlp.wrappedValue = EGTextMLP(config.hiddenSize, config.intermediateSize)
        _inputNorm.wrappedValue = EGRMSNorm(config.hiddenSize, eps: config.rmsNormEps)
        _postAttentionNorm.wrappedValue = EGRMSNorm(config.hiddenSize, eps: config.rmsNormEps)
        _preFeedforwardNorm.wrappedValue = EGRMSNorm(config.hiddenSize, eps: config.rmsNormEps)
        _postFeedforwardNorm.wrappedValue = EGRMSNorm(config.hiddenSize, eps: config.rmsNormEps)
        _perLayerBlock.wrappedValue = EGPerLayerBlock(config: config)
        _layerScalar.wrappedValue = MLXArray.ones([1])
        super.init()
    }

    func callAsFunction(_ x: MLXArray, perLayerInput: MLXArray, mask: MLXArray?) -> MLXArray {
        var h = x + postAttentionNorm(attention(inputNorm(x), mask: mask))
        h = h + postFeedforwardNorm(mlp(preFeedforwardNorm(h)))
        return perLayerBlock(h, perLayerInput: perLayerInput) * layerScalar
    }
}

private final class EGPerLayerEmbedding: Module {
    let layerCount: Int
    let size: Int
    let scale: Float
    @ModuleInfo(key: "per_layer_model_projection") var projection: Linear
    @ModuleInfo(key: "per_layer_projection_norm") var norm: EGRMSNorm

    init(config: EmbeddingGemma2Config) {
        layerCount = config.layerCount
        size = config.perLayerInputSize
        scale = pow(Float(config.hiddenSize), -0.5)
        _projection.wrappedValue = Linear(config.hiddenSize, layerCount * size, bias: false)
        _norm.wrappedValue = EGRMSNorm(size, eps: config.rmsNormEps)
        super.init()
    }

    func callAsFunction(_ embeddings: MLXArray) -> MLXArray {
        let projected = projection(embeddings) * MLXArray(scale).asType(embeddings.dtype)
        return norm(projected.reshaped(embeddings.dim(0), embeddings.dim(1), layerCount, size))
    }
}

final class EmbeddingGemma2TextModel: Module {
    let config: EmbeddingGemma2Config
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") fileprivate var layers: [EGTextLayer]
    @ModuleInfo(key: "norm") fileprivate var norm: EGRMSNorm
    @ModuleInfo(key: "ple") fileprivate var perLayerEmbedding: EGPerLayerEmbedding
    @ModuleInfo(key: "embedding_projection") var embeddingProjection: Linear

    init(config: EmbeddingGemma2Config) {
        self.config = config
        _embedTokens.wrappedValue = Embedding(embeddingCount: config.vocabularySize, dimensions: config.hiddenSize)
        _layers.wrappedValue = (0..<config.layerCount).map { EGTextLayer(config: config, layer: $0) }
        _norm.wrappedValue = EGRMSNorm(config.hiddenSize, eps: config.rmsNormEps)
        _perLayerEmbedding.wrappedValue = EGPerLayerEmbedding(config: config)
        _embeddingProjection.wrappedValue = Linear(config.hiddenSize, config.embeddingSize, bias: false)
        super.init()
    }

    /// Token embeddings scaled the way Gemma does (sqrt(hidden), rounded in the weight dtype).
    func embed(_ tokenIDs: MLXArray) -> MLXArray {
        let table = embedTokens.weight
        return embedTokens(tokenIDs) * MLXArray(Float(config.hiddenSize).squareRoot()).asType(table.dtype)
    }

    /// Encodes one or more already-embedded sequences into unit-length vectors.
    /// `validLengths` marks right padding; when nil every position is real.
    func encode(inputEmbeddings: MLXArray, validLengths: [Int]? = nil) -> MLXArray {
        let (batch, length) = (inputEmbeddings.dim(0), inputEmbeddings.dim(1))
        let perLayerInputs = perLayerEmbedding(inputEmbeddings)

        var keyMask: MLXArray?
        if let validLengths, validLengths.contains(where: { $0 < length }) {
            let positions = MLXArray(0..<Int32(length)).reshaped(1, length)
            let lengths = MLXArray(validLengths.map(Int32.init)).reshaped(batch, 1)
            keyMask = positions .< lengths
        }
        let fullMask = keyMask.map { additiveMask($0.reshaped(batch, 1, 1, length), dtype: inputEmbeddings.dtype) }
        var slidingMask = fullMask
        if length > config.slidingWindow {
            let i = MLXArray(0..<Int32(length)).reshaped(length, 1)
            let j = MLXArray(0..<Int32(length)).reshaped(1, length)
            var allowed = abs(i - j) .< Int32(config.slidingWindow)
            allowed = allowed.reshaped(1, 1, length, length)
            if let keyMask { allowed = allowed .&& keyMask.reshaped(batch, 1, 1, length) }
            slidingMask = additiveMask(allowed, dtype: inputEmbeddings.dtype)
        }

        var h = inputEmbeddings
        for (index, layer) in layers.enumerated() {
            h = layer(h, perLayerInput: perLayerInputs[0..., 0..., index, 0...],
                      mask: layer.isFull ? fullMask : slidingMask)
        }
        let projected = embeddingProjection(norm(h)).asType(.float32)

        let pooled: MLXArray
        if let keyMask {
            let weights = keyMask.asType(.float32).reshaped(batch, length, 1)
            pooled = (projected * weights).sum(axis: 1) / weights.sum(axis: 1)
        } else {
            pooled = projected.mean(axis: 1)
        }
        return pooled / maximum(sqrt((pooled * pooled).sum(axis: -1, keepDims: true)), MLXArray(Float(1e-12)))
    }

    private func additiveMask(_ allowed: MLXArray, dtype: DType) -> MLXArray {
        MLX.where(allowed, MLXArray(Float(0)), MLXArray(-Float.greatestFiniteMagnitude / 2)).asType(dtype)
    }
}

// MARK: - Vision (Gemma 4 vision tower)

private final class EGClippableLinear: Module, UnaryLayer {
    @ModuleInfo(key: "linear") var linear: Linear

    init(_ input: Int, _ output: Int) {
        _linear.wrappedValue = Linear(input, output, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { linear(x) }
}

private func egRotateHalf(_ x: MLXArray) -> MLXArray {
    let half = x.dim(-1) / 2
    return concatenated([-x[.ellipsis, half...], x[.ellipsis, ..<half]], axis: -1)
}

/// Axial 2D RoPE: the head is split in half, x positions rotate the first half
/// and y positions the second.
private func egApplyAxialRoPE(_ inputs: MLXArray, positions: MLXArray, base: Float) -> MLXArray {
    let headDim = inputs.dim(-1)
    let dimensions = positions.dim(-1)
    let channels = 2 * (headDim / (2 * dimensions))
    let half = channels / 2
    var parts: [MLXArray] = []
    for d in 0..<dimensions {
        let part = inputs[.ellipsis, (d * channels)..<((d + 1) * channels)]
        let exponents = (2.0 / Float(channels)) * MLXArray(0..<half).asType(.float32)
        let timescale = MLX.pow(MLXArray(base), exponents)
        let sinusoid = positions[.ellipsis, d..<(d + 1)].asType(.float32) / timescale
        let cosValue = expandedDimensions(concatenated([cos(sinusoid), cos(sinusoid)], axis: -1).asType(inputs.dtype), axis: 2)
        let sinValue = expandedDimensions(concatenated([sin(sinusoid), sin(sinusoid)], axis: -1).asType(inputs.dtype), axis: 2)
        parts.append(part * cosValue + egRotateHalf(part) * sinValue)
    }
    return concatenated(parts, axis: -1)
}

private final class EGVisionAttention: Module {
    let headCount: Int
    let headDim: Int
    let base: Float
    let eps: Float
    @ModuleInfo(key: "q_proj") var qProj: EGClippableLinear
    @ModuleInfo(key: "k_proj") var kProj: EGClippableLinear
    @ModuleInfo(key: "v_proj") var vProj: EGClippableLinear
    @ModuleInfo(key: "o_proj") var oProj: EGClippableLinear
    @ModuleInfo(key: "q_norm") var qNorm: EGRMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: EGRMSNorm

    init(config: EmbeddingGemma2Config) {
        headCount = config.visionHeadCount
        headDim = config.visionHeadDim
        base = config.visionRopeTheta
        eps = config.rmsNormEps
        let width = headCount * headDim
        _qProj.wrappedValue = EGClippableLinear(config.visionHiddenSize, width)
        _kProj.wrappedValue = EGClippableLinear(config.visionHiddenSize, width)
        _vProj.wrappedValue = EGClippableLinear(config.visionHiddenSize, width)
        _oProj.wrappedValue = EGClippableLinear(width, config.visionHiddenSize)
        _qNorm.wrappedValue = EGRMSNorm(headDim, eps: eps)
        _kNorm.wrappedValue = EGRMSNorm(headDim, eps: eps)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, positions: MLXArray) -> MLXArray {
        let (batch, length) = (x.dim(0), x.dim(1))
        var queries = qNorm(qProj(x).reshaped(batch, length, headCount, headDim))
        var keys = kNorm(kProj(x).reshaped(batch, length, headCount, headDim))
        let values = egNormalizeWithoutScale(vProj(x).reshaped(batch, length, headCount, headDim), eps: eps)
        queries = egApplyAxialRoPE(queries, positions: positions, base: base)
        keys = egApplyAxialRoPE(keys, positions: positions, base: base)
        let output = MLXFast.scaledDotProductAttention(
            queries: queries.transposed(0, 2, 1, 3),
            keys: keys.transposed(0, 2, 1, 3),
            values: values.transposed(0, 2, 1, 3),
            scale: 1, mask: nil
        )
        return oProj(output.transposed(0, 2, 1, 3).reshaped(batch, length, -1))
    }
}

private final class EGVisionMLP: Module, UnaryLayer {
    @ModuleInfo(key: "gate_proj") var gateProj: EGClippableLinear
    @ModuleInfo(key: "up_proj") var upProj: EGClippableLinear
    @ModuleInfo(key: "down_proj") var downProj: EGClippableLinear

    init(config: EmbeddingGemma2Config) {
        _gateProj.wrappedValue = EGClippableLinear(config.visionHiddenSize, config.visionIntermediateSize)
        _upProj.wrappedValue = EGClippableLinear(config.visionHiddenSize, config.visionIntermediateSize)
        _downProj.wrappedValue = EGClippableLinear(config.visionIntermediateSize, config.visionHiddenSize)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(geluApproximate(gateProj(x)) * upProj(x))
    }
}

private final class EGVisionBlock: Module {
    @ModuleInfo(key: "self_attn") var attention: EGVisionAttention
    @ModuleInfo var mlp: EGVisionMLP
    @ModuleInfo(key: "input_layernorm") var inputNorm: EGRMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionNorm: EGRMSNorm
    @ModuleInfo(key: "pre_feedforward_layernorm") var preFeedforwardNorm: EGRMSNorm
    @ModuleInfo(key: "post_feedforward_layernorm") var postFeedforwardNorm: EGRMSNorm

    init(config: EmbeddingGemma2Config) {
        let size = config.visionHiddenSize
        _attention.wrappedValue = EGVisionAttention(config: config)
        _mlp.wrappedValue = EGVisionMLP(config: config)
        _inputNorm.wrappedValue = EGRMSNorm(size, eps: config.rmsNormEps)
        _postAttentionNorm.wrappedValue = EGRMSNorm(size, eps: config.rmsNormEps)
        _preFeedforwardNorm.wrappedValue = EGRMSNorm(size, eps: config.rmsNormEps)
        _postFeedforwardNorm.wrappedValue = EGRMSNorm(size, eps: config.rmsNormEps)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, positions: MLXArray) -> MLXArray {
        let h = x + postAttentionNorm(attention(inputNorm(x), positions: positions))
        return h + postFeedforwardNorm(mlp(preFeedforwardNorm(h)))
    }
}

private final class EGVisionPatchEmbedder: Module {
    let patchSize: Int
    let hiddenSize: Int
    @ModuleInfo(key: "input_proj") var inputProjection: Linear
    @ParameterInfo(key: "position_embedding_table") var positionTable: MLXArray

    init(config: EmbeddingGemma2Config) {
        patchSize = config.visionPatchSize
        hiddenSize = config.visionHiddenSize
        _inputProjection.wrappedValue = Linear(3 * patchSize * patchSize, hiddenSize, bias: false)
        _positionTable.wrappedValue = MLXArray.zeros([2, config.visionPositionEmbeddingSize, hiddenSize])
        super.init()
    }

    /// `pixels` is [1, 3, H, W] in 0...1.
    func callAsFunction(_ pixels: MLXArray, positions: MLXArray) -> MLXArray {
        let (channels, height, width) = (pixels.dim(1), pixels.dim(2), pixels.dim(3))
        let rows = height / patchSize, columns = width / patchSize
        var patches = pixels.reshaped(1, channels, rows, patchSize, columns, patchSize)
            .transposed(0, 2, 4, 3, 5, 1)
            .reshaped(1, rows * columns, channels * patchSize * patchSize)
        patches = 2 * (patches - 0.5)
        let hidden = inputProjection(patches.asType(inputProjection.weight.dtype))
        let x = take(positionTable[0], positions[0..., 0..., 0].flattened(), axis: 0)
        let y = take(positionTable[1], positions[0..., 0..., 1].flattened(), axis: 0)
        return hidden + x.reshaped(1, -1, hiddenSize) + y.reshaped(1, -1, hiddenSize)
    }
}

private final class EGVisionEncoder: Module {
    @ModuleInfo(key: "layers") var layers: [EGVisionBlock]

    init(config: EmbeddingGemma2Config) {
        _layers.wrappedValue = (0..<config.visionLayerCount).map { _ in EGVisionBlock(config: config) }
        super.init()
    }
}

final class EmbeddingGemma2VisionModel: Module {
    let config: EmbeddingGemma2Config
    @ModuleInfo(key: "patch_embedder") fileprivate var patchEmbedder: EGVisionPatchEmbedder
    @ModuleInfo(key: "encoder") fileprivate var encoder: EGVisionEncoder

    init(config: EmbeddingGemma2Config) {
        self.config = config
        _patchEmbedder.wrappedValue = EGVisionPatchEmbedder(config: config)
        _encoder.wrappedValue = EGVisionEncoder(config: config)
        super.init()
    }

    /// Returns pooled soft tokens [1, rows*columns/k², hidden] for pixels sized
    /// to a multiple of patchSize * poolingKernel.
    func callAsFunction(_ pixels: MLXArray) -> MLXArray {
        let patch = config.visionPatchSize, kernel = config.visionPoolingKernel
        let rows = pixels.dim(2) / patch, columns = pixels.dim(3) / patch
        let grid = meshGrid([MLXArray(0..<Int32(columns)), MLXArray(0..<Int32(rows))])
        let positions = stacked([grid[0].flattened(), grid[1].flattened()], axis: 1).reshaped(1, rows * columns, 2)

        var h = patchEmbedder(pixels, positions: positions)
        for layer in encoder.layers { h = layer(h, positions: positions) }

        let outputLength = rows * columns / (kernel * kernel)
        let cells = floor(positions[0].asType(.float32) / Float(kernel)).asType(.int32)
        let cellIndex = cells[0..., 0] + Int32(columns / kernel) * cells[0..., 1]
        let weights = (expandedDimensions(cellIndex, axis: -1) .== MLXArray(0..<Int32(outputLength)))
            .asType(.float32) / Float(kernel * kernel)
        let pooled = einsum("lL,bld->bLd", weights, h.asType(.float32))
        return (pooled * Float(config.visionHiddenSize).squareRoot()).asType(h.dtype)
    }

    /// Aspect-preserving size whose sides are multiples of patch * kernel and
    /// whose patch count fits the soft-token budget (Gemma4ImageProcessor).
    static func targetSize(width: Int, height: Int, config: EmbeddingGemma2Config) -> (width: Int, height: Int) {
        let kernel = config.visionPoolingKernel, patch = config.visionPatchSize
        let side = kernel * patch
        let maxPatches = config.visionSoftTokens * kernel * kernel
        let w = Double(max(width, 1)), h = Double(max(height, 1))
        let factor = (Double(maxPatches * patch * patch) / (w * h)).squareRoot()
        var targetHeight = Int((factor * h / Double(side)).rounded(.down))
        var targetWidth = Int((factor * w / Double(side)).rounded(.down))
        if targetHeight == 0 {
            targetHeight = 1
            targetWidth = max(min(Int((w / h).rounded(.down)), config.visionSoftTokens), 1)
        } else if targetWidth == 0 {
            targetWidth = 1
            targetHeight = max(min(Int((h / w).rounded(.down)), config.visionSoftTokens), 1)
        }
        return (targetWidth * side, targetHeight * side)
    }
}

final class EmbeddingGemma2VisionProjector: Module, UnaryLayer {
    let eps: Float
    @ModuleInfo(key: "embedding_projection") var projection: Linear

    init(config: EmbeddingGemma2Config) {
        eps = config.rmsNormEps
        _projection.wrappedValue = Linear(config.visionHiddenSize, config.hiddenSize, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        projection(egNormalizeWithoutScale(x, eps: eps))
    }
}
