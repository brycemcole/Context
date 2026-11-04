import CoreGraphics
import Foundation
import MLX
import MLXNN
import Tokenizers

/// Runs EmbeddingGemma 2 on-device. Not thread-safe; callers serialize use.
final class EmbeddingGemma2Engine: @unchecked Sendable {
    static let queryPrompt = "task: search result | query: "
    static let maxTextTokens = 512

    let config = EmbeddingGemma2Config()
    private let store: EmbeddingGemma2Store
    private let header: EmbeddingGemma2Header
    private let tokenizer: any Tokenizer
    private let text: EmbeddingGemma2TextModel
    private var vision: (model: EmbeddingGemma2VisionModel, projector: EmbeddingGemma2VisionProjector)?

    init(store: EmbeddingGemma2Store) async throws {
        // Every image size allocates differently shaped buffers; MLX's default
        // unbounded cache kept them all and grew past 10 GB over a library.
        MLX.GPU.set(cacheLimit: 64 * 1024 * 1024)
        self.store = store
        header = try store.loadHeader()
        tokenizer = try await AutoTokenizer.from(modelFolder: store.tokenizerFolder)
        text = EmbeddingGemma2TextModel(config: config)
        try text.update(parameters: loadParameters(prefix: "language_model."), verify: [.all])
        eval(text)
    }

    var hasVision: Bool { vision != nil }

    func loadVision() throws {
        guard vision == nil else { return }
        let model = EmbeddingGemma2VisionModel(config: config)
        try model.update(parameters: loadParameters(prefix: "vision_tower."), verify: [.all])
        let projector = EmbeddingGemma2VisionProjector(config: config)
        try projector.update(parameters: loadParameters(prefix: "embed_vision."), verify: [.all])
        eval(model, projector)
        vision = (model, projector)
    }

    func unloadVision() {
        vision = nil
        MLX.GPU.clearCache()
    }

    func tokenIDs(for string: String) -> [Int] {
        var ids = tokenizer.encode(text: string, addSpecialTokens: true)
        if ids.count > Self.maxTextTokens {
            ids = Array(ids.prefix(Self.maxTextTokens - 1)) + [config.eosTokenID]
        }
        return ids
    }

    func embedQuery(_ query: String) -> [Float] {
        embed(tokenIDs: tokenIDs(for: Self.queryPrompt + query))
    }

    func embedDocument(title: String?, text body: String) -> [Float] {
        embed(tokenIDs: tokenIDs(for: Self.documentPrompt(title: title) + body))
    }

    static func documentPrompt(title: String?) -> String {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        return "title: \(title?.isEmpty == false ? title! : "none") | text: "
    }

    func embed(tokenIDs ids: [Int]) -> [Float] {
        let embeddings = text.embed(MLXArray(ids.map(Int32.init)).reshaped(1, ids.count))
        let vector = text.encode(inputEmbeddings: embeddings)
        eval(vector)
        return vector.reshaped(-1).asArray(Float.self)
    }

    /// Embeds an image the way `encode_document` does:
    /// `<bos>title: none | text: <|image>` + soft tokens + `<image|><eos>`.
    func embedImage(_ image: CGImage) throws -> [Float] {
        try loadVision()
        guard let vision else { throw EmbeddingGemma2Error.unavailable }
        let size = EmbeddingGemma2VisionModel.targetSize(width: image.width, height: image.height, config: config)
        let pixels = try Self.pixels(image, width: size.width, height: size.height)
        let softTokens = vision.projector(vision.model(pixels.asType(.bfloat16)))
        let prefix = text.embed(MLXArray(imagePrefixTokenIDs.map(Int32.init)).reshaped(1, -1))
        let suffix = text.embed(MLXArray(imageSuffixTokenIDs.map(Int32.init)).reshaped(1, -1))
        let sequence = concatenated([prefix, softTokens.asType(prefix.dtype), suffix], axis: 1)
        let vector = text.encode(inputEmbeddings: sequence)
        eval(vector)
        return vector.reshaped(-1).asArray(Float.self)
    }

    var imagePrefixTokenIDs: [Int] {
        var ids = tokenizer.encode(text: Self.documentPrompt(title: nil), addSpecialTokens: true)
        if ids.last == config.eosTokenID { ids.removeLast() }
        return ids + [config.beginImageTokenID]
    }
    var imageSuffixTokenIDs: [Int] { [config.endImageTokenID, config.eosTokenID] }

    /// RGB pixels in 0...1 as [1, 3, height, width].
    static func pixels(_ image: CGImage, width: Int, height: Int) throws -> MLXArray {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw EmbeddingGemma2Error.unavailable }
        let array = MLXArray(rgba, [height, width, 4])[0..., 0..., ..<3].asType(.float32) / 255
        return array.transposed(2, 0, 1).reshaped(1, 3, height, width)
    }

    private func loadParameters(prefix: String) throws -> ModuleParameters {
        let spans = header.spans(for: prefix == "language_model." ? .text : .vision)
        var mapped: [ClosedRange<Int64>: Data] = [:]
        for span in spans {
            mapped[span] = try Data(contentsOf: store.spanURL(span), options: .alwaysMapped)
        }
        var arrays: [String: MLXArray] = [:]
        for (name, info) in header.tensors where name.hasPrefix(prefix) {
            guard info.dtype == "BF16",
                  let span = spans.first(where: { $0.contains(info.start) }),
                  let data = mapped[span] else { throw EmbeddingGemma2Error.missingTensor(name) }
            let start = Int(info.start - span.lowerBound), end = Int(info.end - span.lowerBound)
            arrays[String(name.dropFirst(prefix.count))] = MLXArray(data.subdata(in: start..<end), info.shape, dtype: .bfloat16)
        }
        return ModuleParameters.unflattened(arrays)
    }
}
