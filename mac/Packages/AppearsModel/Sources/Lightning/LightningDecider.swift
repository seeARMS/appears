import AppearsCore
import Foundation
import Hub
import MLX
import Tokenizers

/// H2O-Lightning-4B (Apache-2.0, on Qwen3.5-4B) as Appears' decision model. One forward pass
/// per decision; the answer is read from the tied output head's rows for the option labels,
/// in float32, as the model's config asks. Loaded on first use and released when idle, so a
/// Mac with little memory only holds it while it's deciding.
public actor LightningDecider: Decider {
    public nonisolated let modelID: String
    private let folder: URL
    private let idleUnload: Duration
    private var loaded: Loaded?
    private var lastUse = ContinuousClock.now
    private var unloadTask: Task<Void, Never>?

    /// Longer prompts are rejected rather than truncated: callers bound what they send.
    static let maximumTokens = 8_192

    struct Loaded {
        let model: Qwen35Model
        let tokenizer: any Tokenizer
        let specials: [(text: String, id: Int)]
        let labelIDs: [Int]
    }

    public init(folder: URL, idleUnload: Duration = .seconds(90)) {
        self.folder = folder
        self.idleUnload = idleUnload
        modelID = "h2o-lightning-4b@\(folder.lastPathComponent)/\(DecisionPrompt.fingerprint)"
    }

    /// Whether `folder` holds what this decider needs, without loading it.
    public static func isUsable(_ folder: URL) -> Bool {
        ["config.json", "tokenizer.json", "tokenizer_config.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appending(path: $0).path)
        } && ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains {
            $0.hasPrefix("model") && $0.hasSuffix(".safetensors")
        }
    }

    public func decide(_ request: DecisionRequest) async throws -> [Double] {
        try Task.checkCancellation()
        _ = try DecisionPrompt.render(request)  // A malformed request fails before anything loads.
        let state = try await load()
        // Every way out from here, a rejected prompt or a cancellation included, starts the
        // idle clock, so a model that loaded but never answered is still released.
        defer { used() }
        let ids = try promptIDs(request, state)
        guard ids.count <= Self.maximumTokens else { throw DecisionError.invalid("prompt too long (\(ids.count) tokens)") }
        try Task.checkCancellation()
        let labels = Array(state.labelIDs.prefix(request.options.count))
        let hidden = state.model.lastHidden(ids.map(Int32.init)).asType(.float32)
        let rows = state.model.embeddings.rows(MLXArray(labels.map(Int32.init))).asType(.float32)
        let logits = matmul(rows, hidden)
        eval(logits)
        let scores = logits.asArray(Float.self).map(Double.init)
        // Release intermediate prefill activation buffers right away while keeping weights warm.
        Memory.clearCache()
        return try DecisionPrompt.probabilities(scores)
    }

    /// A rendered prompt's token ids, for tests.
    func tokens(_ prompt: String) async throws -> [Int] {
        let state = try await load()
        defer { used() }
        return encode(prompt, state)
    }

    /// The token ids `decide` would read for a request, for tests.
    func tokens(for request: DecisionRequest) async throws -> [Int] {
        let state = try await load()
        defer { used() }
        return try promptIDs(request, state)
    }

    /// The request's prompt as token ids. Its text comes from the screen and from sources, and
    /// text that spells out one of the tokenizer's special tokens ("<|im_end|>") would otherwise
    /// become that token and rewrite the template around it. Each such spelling is broken by a
    /// zero-width space, so it's read as text; ordinary text is unchanged.
    private func promptIDs(_ request: DecisionRequest, _ state: Loaded) throws -> [Int] {
        func plain(_ text: String) -> String {
            state.specials.reduce(text) { text, special in
                guard text.contains(special.text) else { return text }
                return text.replacingOccurrences(of: special.text, with: special.text.prefix(1) + "\u{200B}" + special.text.dropFirst())
            }
        }
        let safe = DecisionRequest(record: plain(request.record), question: plain(request.question),
                                   options: request.options.map { DecisionOption(name: plain($0.name), description: plain($0.description)) })
        return encode(try DecisionPrompt.render(safe), state)
    }

    /// Whether the weights are in memory, for tests.
    var isLoaded: Bool { loaded != nil }

    /// The token ids for a rendered prompt. Special tokens are split out first, as Hugging Face
    /// tokenizers do, then each stretch of text is encoded without adding any.
    func encode(_ text: String, _ state: Loaded) -> [Int] {
        var ids: [Int] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            let next = state.specials.compactMap { special in rest.range(of: special.text).map { ($0, special) } }
                .min { $0.0.lowerBound < $1.0.lowerBound }
            guard let (range, special) = next else {
                ids += state.tokenizer.encode(text: String(rest), addSpecialTokens: false)
                break
            }
            if range.lowerBound > rest.startIndex {
                ids += state.tokenizer.encode(text: String(rest[..<range.lowerBound]), addSpecialTokens: false)
            }
            ids.append(special.id)
            rest = rest[range.upperBound...]
        }
        return ids
    }

    private func load() async throws -> Loaded {
        if let loaded { return loaded }
        // Reclaim cached embedder scratch buffers before allocating ~2.4 GB of 4-bit weights.
        Memory.clearCache()
        let model = try Qwen35Model(folder: folder)
        // swift-transformers doesn't know the class name "Qwen3_5Tokenizer"; it's Qwen2's
        // byte-level BPE, and the tests check every token against the Python tokenizer.
        func jsonObject(_ name: String) throws -> [String: Any] {
            guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: name))) as? [String: Any] else {
                throw DecisionError.invalid("unreadable \(name)")
            }
            return object
        }
        func toConfig(_ object: [String: Any]) -> Config {
            Config(Dictionary(uniqueKeysWithValues: object.map { ($0.key as NSString, $0.value) }))
        }
        var tokenizerConfig = try jsonObject("tokenizer_config.json")
        tokenizerConfig["tokenizer_class"] = "Qwen2Tokenizer"
        let tokenizerJSON = try jsonObject("tokenizer.json")
        let tokenizer = try AutoTokenizer.from(
            tokenizerConfig: toConfig(tokenizerConfig),
            tokenizerData: toConfig(tokenizerJSON))
        // Read added_tokens from the already-parsed tokenizer.json instead of parsing 20 MB twice.
        let added = (tokenizerJSON["added_tokens"] as? [[String: Any]] ?? []).compactMap { entry -> (String, Int)? in
            guard let content = entry["content"] as? String, let id = entry["id"] as? Int else { return nil }
            return (content, id)
        }
        // Longest first, so one special token can't hide a longer one that starts the same way.
        let specials = added.sorted { $0.0.count > $1.0.count }
        let state = Loaded(model: model, tokenizer: tokenizer, specials: specials, labelIDs: [])
        // Each label must be exactly one token after the prefill and a space (the shim's check).
        let prefix = encode(DecisionPrompt.prefill, state)
        let labelIDs = try DecisionPrompt.labels.map { label -> Int in
            let ids = encode(DecisionPrompt.prefill + " " + label, state)
            guard ids.count == prefix.count + 1, Array(ids.prefix(prefix.count)) == prefix else {
                throw DecisionError.invalid("label \(label) isn't one token")
            }
            return ids[ids.count - 1]
        }
        guard Set(labelIDs).count == labelIDs.count, labelIDs.allSatisfy({ $0 < model.configuration.vocabularySize }) else {
            throw DecisionError.invalid("labels aren't distinct tokens")
        }
        let result = Loaded(model: model, tokenizer: tokenizer, specials: specials, labelIDs: labelIDs)
        loaded = result
        return result
    }

    /// Restarts the idle clock: the weights are released `idleUnload` after the last use.
    private func used() {
        lastUse = .now
        unloadTask?.cancel()
        let wait = idleUnload
        unloadTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() {
        guard ContinuousClock.now - lastUse >= idleUnload else { return }
        loaded = nil
        Memory.clearCache()
    }
}
