import AppearsCore
import CoreGraphics
import Foundation
import Testing

@testable import GemmaEmbedder

/// `mac/Models/appears-model` in this checkout, made by `mac/scripts/fetch-model.sh`.
enum ModelFolder {
    static let url: URL = {
        if let path = ProcessInfo.processInfo.environment["APPEARS_MODEL"] { return URL(filePath: path) }
        var url = URL(filePath: #filePath)
        while url.path != "/" {
            url.deleteLastPathComponent()
            let candidate = url.appending(path: "mac/Models/appears-model")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return URL(filePath: "mac/Models/appears-model")
    }()

    static var exists: Bool {
        FileManager.default.fileExists(atPath: url.appending(path: "vision.safetensors").path)
    }
}

/// Vectors from Google's implementation (sentence-transformers, PyTorch, CPU float32),
/// written by `mac/scripts/reference_vectors.py`.
struct Reference: Decodable {
    struct Text: Decodable { let input: String; let vector: [Float] }
    let dimension: Int
    let texts: [Text]

    static func load() throws -> Reference {
        let url = try #require(Bundle.module.url(forResource: "reference-vectors", withExtension: "json"))
        return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
    }
}

func cosine(_ a: [Float], _ b: [Float]) -> Float {
    let dot = zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    let norms = (a.reduce(0) { $0 + $1 * $1 } * b.reduce(0) { $0 + $1 * $1 }).squareRoot()
    return dot / norms
}

@Suite(.enabled(if: ModelFolder.exists, "Run mac/scripts/fetch-model.sh first"), .serialized)
struct GemmaEmbedderTests {
    @Test func matchesReferenceText() async throws {
        let reference = try Reference.load()
        let embedder = try await GemmaEmbedder.load(from: ModelFolder.url)
        #expect(embedder.dimension == reference.dimension)
        let vectors = try await embedder.embed(formatted: reference.texts.map(\.input))
        for (vector, expected) in zip(vectors, reference.texts) {
            // bf16 weights against a float32 reference.
            #expect(cosine(vector, expected.vector) >= 0.995, "\(expected.input.prefix(60))")
        }
    }

    @Test func relatedTextIsCloser() async throws {
        let embedder = try await GemmaEmbedder.load(from: ModelFolder.url)
        let query = try await embedder.embed(queries: ["Re: kitchen remodel quote from the contractor"])[0]
        let documents = try await embedder.embed(documents: [
            EmbeddingDocument(title: "Quote", text: "Cabinets, countertops and labor for the kitchen: $18,400"),
            EmbeddingDocument(title: "Trip", text: "Our itinerary for three days hiking in Zion"),
        ])
        #expect(cosine(query, documents[0]) > cosine(query, documents[1]))
    }

    @Test func fastTokenizerKeepsAutoTokenizerUnloadedAndReleasesFallbackOnIdle() async throws {
        let embedder = try await GemmaEmbedder.load(from: ModelFolder.url, fastTokenizer: true)
        #expect(await !embedder.encoder.hasLoadedTokenizer)

        _ = try await embedder.embed(documents: [EmbeddingDocument(title: "Note", text: "Kitchen cabinets and tile")])
        #expect(await !embedder.encoder.hasLoadedTokenizer)

        // Image token IDs and image embedding must not load AutoTokenizer either.
        let fastIDs = try await embedder.encoder.imageTokenIDs(softTokenCount: 70)
        #expect(await !embedder.encoder.hasLoadedTokenizer)
        #expect(fastIDs.count == 74)

        let image = try makeTestRGBAImage()
        let vector = try await embedder.embed(images: [image])
        #expect(vector.count == 1 && vector[0].count == embedder.dimension)
        #expect(await !embedder.encoder.hasLoadedTokenizer)
        await embedder.unloadVision()

        // Concurrent fallback tokenizations share a single load, and idle cleanup releases it
        // even if unload races with an in-flight load.
        async let fallbackA = embedder.tokenize(formatted: ["literal <bos> token"])
        async let fallbackB = embedder.tokenize(formatted: ["literal <eos> token"])
        let (rowsA, rowsB) = try await (fallbackA, fallbackB)
        #expect(rowsA.count == 1 && !rowsA[0].isEmpty)
        #expect(rowsB.count == 1 && !rowsB[0].isEmpty)
        #expect(await embedder.encoder.hasLoadedTokenizer)

        // Verify the pre-parsed image token sequence matches AutoTokenizer bit-for-bit.
        let autoEncoder = try await GemmaEmbedder.load(from: ModelFolder.url, fastTokenizer: false)
        let autoIDs = try await autoEncoder.encoder.imageTokenIDs(softTokenCount: 70)
        #expect(fastIDs == autoIDs)

        await embedder.releaseIdleMemory()
        #expect(await !embedder.encoder.hasLoadedTokenizer)
    }
}

@Suite struct GemmaImagePrepTests {
    @Test func opaqueRGBCompositesAlphaOntoWhiteWithAccelerate() throws {
        let image = try makeTestRGBAImage()
        let rgb = try GemmaEmbedder.opaqueRGB(image)
        #expect(rgb.width == 2 && rgb.height == 2)
        #expect(rgb.bytes.count == 12)
        // Pixel (0,0): opaque red -> (255, 0, 0)
        #expect(Array(rgb.bytes[0..<3]) == [255, 0, 0])
        // Pixel (1,0): fully transparent -> white (255, 255, 255)
        #expect(Array(rgb.bytes[3..<6]) == [255, 255, 255])
        // Pixel (0,1): opaque green -> (0, 255, 0)
        #expect(Array(rgb.bytes[6..<9]) == [0, 255, 0])
        // Pixel (1,1): ~50% alpha blue over white -> high blue, mid red/green
        #expect(rgb.bytes[9] >= 120 && rgb.bytes[9] <= 135)
        #expect(rgb.bytes[10] >= 120 && rgb.bytes[10] <= 135)
        #expect(rgb.bytes[11] == 255)
    }
}

private func makeTestRGBAImage() throws -> CGImage {
    // Premultiplied RGBA pixels: red, transparent, green, ~50% alpha blue (0,0,128,128).
    var pixels: [UInt8] = [
        255, 0, 0, 255,
        0, 0, 0, 0,
        0, 255, 0, 255,
        0, 0, 128, 128,
    ]
    let context = try #require(CGContext(
        data: &pixels, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    return try #require(context.makeImage())
}
