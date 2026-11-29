import Foundation
import MLX
import Tokenizers

public enum EmbeddingTask: String, CaseIterable, Sendable {
    case search, document, code, similarity, classification, clustering, question, fact, raw
    public func format(_ text: String, title: String? = nil) -> String {
        switch self {
        case .document: return "title: \(title ?? "none") | text: \(text)"
        case .search: return "task: search result | query: \(text)"
        case .code: return "task: code retrieval | query: \(text)"
        case .similarity: return "task: sentence similarity | query: \(text)"
        case .classification: return "task: classification | query: \(text)"
        case .clustering: return "task: clustering | query: \(text)"
        case .question: return "task: question answering | query: \(text)"
        case .fact: return "task: fact checking | query: \(text)"
        case .raw: return text
        }
    }
}

/// Pre-parsed special token IDs for image/audio sequences so `TextEncoder` doesn't need to
/// keep a duplicate ~100 MB `swift-transformers` `AutoTokenizer` resident when a fast tokenizer
/// handles text tokenization externally.
public struct MediaTokenIDs: Sendable, Equatable {
    public let bos: Int
    public let eos: Int
    public let imageStart: Int
    public let imagePatch: Int
    public let imageEnd: Int
    public let audioStart: Int?
    public let audioPatch: Int?
    public let audioEnd: Int?

    public init(
        bos: Int, eos: Int,
        imageStart: Int, imagePatch: Int, imageEnd: Int,
        audioStart: Int? = nil, audioPatch: Int? = nil, audioEnd: Int? = nil
    ) {
        self.bos = bos
        self.eos = eos
        self.imageStart = imageStart
        self.imagePatch = imagePatch
        self.imageEnd = imageEnd
        self.audioStart = audioStart
        self.audioPatch = audioPatch
        self.audioEnd = audioEnd
    }
}

/// Serial actor keeps MLX execution off the UI actor and prevents overlapping forwards.
public actor TextEncoder {
    private let directory: URL
    private let model: TextModel
    private var cachedTokenizer: (any Tokenizer)?
    private var tokenizerGeneration: UInt64 = 0
    private var tokenizerLoad: (generation: UInt64, task: Task<any Tokenizer, Error>)?
    private let mediaTokens: MediaTokenIDs?
    private var vision: VisionModel?
    private var audio: AudioModel?
    private var imageTokenCache: [Int: [Int]] = [:]

    public init(
        directory: URL, float32: Bool = false, loadTokenizer: Bool = true,
        mediaTokens: MediaTokenIDs? = nil, progress: (@Sendable (String) -> Void)? = nil
    ) async throws {
        self.directory = directory
        self.mediaTokens = mediaTokens
        if loadTokenizer {
            progress?("loading_tokenizer")
            cachedTokenizer = try await AutoTokenizer.from(modelFolder: directory)
        }
        progress?("loading_weights")
        model = try TextModel(directory: directory, float32: float32)
        progress?("ready")
    }

    public var hasLoadedTokenizer: Bool { cachedTokenizer != nil }

    public func unloadTokenizer() {
        tokenizerGeneration &+= 1
        tokenizerLoad = nil
        cachedTokenizer = nil
    }

    private func requireTokenizer() async throws -> any Tokenizer {
        if let cachedTokenizer { return cachedTokenizer }
        let generation = tokenizerGeneration
        let task: Task<any Tokenizer, Error>
        if let inFlight = tokenizerLoad, inFlight.generation == generation {
            task = inFlight.task
        } else {
            let directory = self.directory
            let created = Task<any Tokenizer, Error> {
                try await AutoTokenizer.from(modelFolder: directory)
            }
            tokenizerLoad = (generation, created)
            task = created
        }
        do {
            let loaded = try await task.value
            if tokenizerLoad?.generation == generation { tokenizerLoad = nil }
            if tokenizerGeneration == generation { cachedTokenizer = loaded }
            return loaded
        } catch {
            if tokenizerLoad?.generation == generation { tokenizerLoad = nil }
            throw error
        }
    }

    public func tokenize(_ texts: [String], task: EmbeddingTask = .raw) async throws -> [[Int]] {
        guard !texts.isEmpty else { throw EmbeddingError.invalid("Empty batch") }
        let tokenizer = try await requireTokenizer()
        let rows = texts.map { tokenizer.encode(text:task.format($0),addSpecialTokens:true) }
        guard rows.allSatisfy({ !$0.isEmpty && $0.count <= 8192 }) else { throw EmbeddingError.invalid("Text exceeds 8192 tokens; chunk explicitly") }
        return rows
    }
    public func encode(_ texts: [String], task: EmbeddingTask = .raw, dimensions: Int = 768) async throws -> [[Float]] {
        let rows = try await tokenize(texts,task:task)
        let length = rows.map(\.count).max()!
        let ids = rows.map { $0 + Array(repeating:0,count:length-$0.count) }
        let mask = rows.map { Array(repeating:1,count:$0.count) + Array(repeating:0,count:length-$0.count) }
        return try encodeTokens(ids:ids,mask:mask,dimensions:dimensions)
    }
    public func encodeTokens(ids: [[Int]], mask: [[Int]], dimensions: Int = 768) throws -> [[Float]] {
        let values = try model.encode(ids:ids,mask:mask,dimensions:dimensions).embeddings.asArray(Float.self)
        guard values.allSatisfy(\.isFinite) else { throw EmbeddingError.invalid("Non-finite embedding") }
        return stride(from:0,to:values.count,by:dimensions).map { Array(values[$0..<$0+dimensions]) }
    }
    public func weightFormat() -> String { model.weightFormat }
    public func memory() -> [String:Int] { ["mlx_active_bytes":Memory.activeMemory,"mlx_peak_bytes":Memory.peakMemory,"mlx_cache_bytes":Memory.cacheMemory] }
    public func enableVision(directory: URL) throws {
        vision = try VisionModel(directory:directory,float32:model.dtype == .float32)
    }
    public func imageTokenIDs(softTokenCount: Int) async throws -> [Int] {
        guard (1...280).contains(softTokenCount) else { throw EmbeddingError.invalid("Image soft-token count must be 1...280") }
        if let cached = imageTokenCache[softTokenCount] { return cached }
        let ids: [Int]
        if let mediaTokens {
            var sequence: [Int] = []
            sequence.reserveCapacity(softTokenCount + 4)
            sequence.append(mediaTokens.bos)
            sequence.append(mediaTokens.imageStart)
            sequence.append(contentsOf: repeatElement(mediaTokens.imagePatch, count: softTokenCount))
            sequence.append(mediaTokens.imageEnd)
            sequence.append(mediaTokens.eos)
            ids = sequence
        } else {
            let tokenizer = try await requireTokenizer()
            let text = "<|image>" + String(repeating:"<|image|>",count:softTokenCount) + "<image|>"
            ids = tokenizer.encode(text:text,addSpecialTokens:true)
        }
        imageTokenCache[softTokenCount] = ids
        return ids
    }
    public func encodeImage(_ image: PreparedImage, dimensions: Int = 768) async throws -> [Float] {
        guard let vision else { throw EmbeddingError.invalid("Load vision weights with enableVision first") }
        guard [128,256,512,768].contains(dimensions) else { throw EmbeddingError.invalid("Unsupported embedding dimensions") }
        let ids = try await imageTokenIDs(softTokenCount:image.softTokenCount)
        let features = vision.encode(image)
        let vector = try model.encode(ids:[ids],mask:[Array(repeating:1,count:ids.count)],dimensions:dimensions,imageFeatures:features).embeddings.asArray(Float.self)
        guard vector.allSatisfy(\.isFinite) else { throw EmbeddingError.invalid("Non-finite image embedding") }
        return vector
    }
    public func encodeImage(url: URL, maxSoftTokens: Int = 280, dimensions: Int = 768) async throws -> [Float] {
        try await encodeImage(ImageProcessor.prepare(RGBImage.load(url),maxSoftTokens:maxSoftTokens),dimensions:dimensions)
    }
    public func disableVision() { vision=nil; Memory.clearCache() }
    public func enableAudio(directory: URL) throws { audio=try AudioModel(directory:directory,float32:model.dtype == .float32) }
    public func disableAudio() { audio=nil; Memory.clearCache() }
    public func audioTokenIDs(softTokenCount:Int) async throws -> [Int] {
        guard (1...750).contains(softTokenCount) else { throw EmbeddingError.invalid("Audio soft-token count must be 1...750") }
        if let mediaTokens, let start = mediaTokens.audioStart, let patch = mediaTokens.audioPatch, let end = mediaTokens.audioEnd {
            var sequence: [Int] = []
            sequence.reserveCapacity(softTokenCount + 4)
            sequence.append(mediaTokens.bos)
            sequence.append(start)
            sequence.append(contentsOf: repeatElement(patch, count: softTokenCount))
            sequence.append(end)
            sequence.append(mediaTokens.eos)
            return sequence
        }
        let tokenizer = try await requireTokenizer()
        return tokenizer.encode(text:"<|audio>"+String(repeating:"<|audio|>",count:softTokenCount)+"<audio|>",addSpecialTokens:true)
    }
    public func encodeAudio(_ prepared:PreparedAudio,dimensions:Int = 768) async throws -> [Float] {
        guard let audio else { throw EmbeddingError.invalid("Load audio weights with enableAudio first") }
        guard [128,256,512,768].contains(dimensions) else { throw EmbeddingError.invalid("Unsupported embedding dimensions") }
        let ids=try await audioTokenIDs(softTokenCount:prepared.softTokenCount)
        let vector=try model.encode(ids:[ids],mask:[Array(repeating:1,count:ids.count)],dimensions:dimensions,imageFeatures:audio.encode(prepared),mediaTokenID:258881).embeddings.asArray(Float.self)
        guard vector.allSatisfy(\.isFinite) else { throw EmbeddingError.invalid("Non-finite audio embedding") }
        return vector
    }
    public func encodeAudio(url:URL,dimensions:Int = 768) async throws -> [Float] {
        try await encodeAudio(AudioProcessor.prepare(samples:AudioProcessor.loadWAV(url)),dimensions:dimensions)
    }
}
