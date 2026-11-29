import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Vision

/// What an item's content turns into before embedding: text chunks to embed as documents,
/// and images to embed as images. Each carries the text that goes in the full-text index.
public struct Extraction: Sendable {
    public var texts: [(locator: Locator, text: String)] = []
    public var images: [(locator: Locator, image: CGImage, text: String)] = []

    public init() {}

    public var isEmpty: Bool { texts.isEmpty && images.isEmpty }
}

public enum Extractor {
    /// About 400 tokens.
    public static let chunkCharacters = 1_600
    /// Long documents are indexed from the start (about 5,000 tokens): enough to recognize
    /// them by. Every chunk is a pass through the model, so this bounds the cost of a file.
    public static let maxChunks = 12
    static let maxPages = 24
    static let chunksPerPage = 2

    /// Reads a file's content. Returns nil if it can't be read.
    public static func extract(_ item: Item) async -> Extraction? {
        let url = URL(filePath: item.path)
        if item.metadataOnly {
            var extraction = Extraction()
            extraction.texts = [(.whole, metadataText(item))]
            return extraction
        }
        switch item.kind {
        case .document:
            guard let text = readText(url) else { return nil }
            var extraction = Extraction()
            // Numbers and punctuation (CSV, logs, exported data): index by name only.
            if looksLikeData(text) {
                extraction.texts = [(.whole, metadataText(item))]
                return extraction
            }
            extraction.texts = chunks(text).enumerated().map { (.chunk($0.offset), $0.element) }
            if extraction.texts.isEmpty { extraction.texts = [(.whole, metadataText(item))] }
            return extraction
        case .pdf:
            return await extractPDF(url, item: item)
        case .image:
            guard let image = loadImage(url), isWorthIndexing(image) else { return nil }
            let text = await recognizeText(in: image)
            var extraction = Extraction()
            extraction.images = [(.whole, image, text)]
            // Screenshots and photos with readable text (including short WiFi labels or door codes)
            // are found best when their OCR words also enter full-text and text-vector search.
            if text.count >= 12 { extraction.texts = [(.whole, String(text.prefix(chunkCharacters * 2)))] }
            return extraction
        case .note, .message:
            return nil
        }
    }

    /// A note's text as an extraction.
    public static func extract(noteText: String, title: String) -> Extraction {
        var extraction = Extraction()
        extraction.texts = chunks(noteText).enumerated().map { (.chunk($0.offset), $0.element) }
        if extraction.texts.isEmpty { extraction.texts = [(.whole, title)] }
        return extraction
    }

    /// Whether text is mostly not words: fewer than 35% of its visible characters are letters.
    /// Allows itemized receipts and invoices while still skipping numeric CSVs and hex dumps.
    static func looksLikeData(_ text: String) -> Bool {
        var letters = 0, visible = 0
        for character in text.prefix(4_000) where !character.isWhitespace {
            visible += 1
            if character.isLetter { letters += 1 }
        }
        return visible > 200 && Double(letters) / Double(visible) < 0.35
    }

    static func metadataText(_ item: Item) -> String {
        let folder = (item.folder as NSString).lastPathComponent
        return "\(item.title) in \(folder)"
    }

    // MARK: - Text

    /// Plain text / HTML read cap: 12 chunks × 1,600 chars is ~19.2 KB, so reading at most
    /// 128 KB covers tag-heavy HTML while avoiding regex passes across 2 MB files only to drop 99%.
    private static let maxTextReadBytes = 128 << 10

    private static func readBoundedData(_ url: URL, limit: Int = maxTextReadBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: limit)
    }

    /// Drops an incomplete trailing UTF-8 multibyte sequence when a file was truncated at `maxTextReadBytes`.
    private static func trimIncompleteUTF8Tail(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        let start = max(0, data.count - 4)
        for index in stride(from: data.count - 1, through: start, by: -1) {
            let byte = data[index]
            if byte & 0x80 == 0 { return data } // ASCII ends cleanly
            if byte & 0xC0 == 0xC0 { // Leading byte of a multibyte scalar
                let expected: Int
                if byte & 0xE0 == 0xC0 { expected = 2 }
                else if byte & 0xF0 == 0xE0 { expected = 3 }
                else if byte & 0xF8 == 0xF0 { expected = 4 }
                else { return data }
                let remaining = data.count - index
                return remaining < expected ? data.prefix(index) : data
            }
        }
        return data
    }

    /// Decodes bounded bytes without ever falling back to reading the entire file from disk.
    static func decodeBoundedText(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        // Handle UTF-16 BOMs first so odd-byte truncation at the read cap still decodes cleanly.
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.index(after: data.startIndex)]
            if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                let evenCount = data.count & ~1
                let slice = data.prefix(evenCount)
                let encoding: String.Encoding = (b0 == 0xFF) ? .utf16LittleEndian : .utf16BigEndian
                if let text = String(data: slice, encoding: encoding) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
                // Drop a trailing unpaired surrogate code unit if the 128 KB cut split a surrogate pair.
                if evenCount >= 4, let text = String(data: data.prefix(evenCount - 2), encoding: encoding) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
            }
        }
        let utf8Slice = trimIncompleteUTF8Tail(data)
        if let text = String(data: utf8Slice, encoding: .utf8) {
            return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        }
        var converted: NSString?
        let detected = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &converted, usedLossyConversion: nil)
        if detected != 0, let converted {
            return converted as String
        }
        return String(decoding: utf8Slice, as: UTF8.self)
    }

    static func readText(_ url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "txt", "md", "markdown":
            guard let data = readBoundedData(url) else { return nil }
            return decodeBoundedText(data)
        case "html", "htm":
            guard let data = readBoundedData(url) else { return nil }
            return stripHTML(decodeBoundedText(data))
        case "rtf":
            return try? NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil).string
        case "docx":
            return try? NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
        case "doc":
            return try? NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.docFormat], documentAttributes: nil).string
        case "odt":
            return try? NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.openDocument], documentAttributes: nil).string
        default:
            return nil
        }
    }

    /// Text without tags, scripts or styles. (NSAttributedString's HTML reader needs the main
    /// thread and WebKit; this doesn't.)
    static func stripHTML(_ html: String) -> String {
        var text = html
        for pattern in ["(?is)<script.*?</script>", "(?is)<style.*?</style>", "(?s)<!--.*?-->", "<[^>]+>"] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        for (entity, character) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        return text
    }

    /// Splits text at paragraph (then sentence) boundaries into chunks of about
    /// `chunkCharacters`, dropping empty ones.
    public static func chunks(_ text: String, size: Int = chunkCharacters, limit: Int = maxChunks) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "[ \t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        var chunks: [String] = []
        var current = ""
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 3 { chunks.append(trimmed) }
            current = ""
        }
        for paragraph in normalized.components(separatedBy: "\n\n") {
            if chunks.count >= limit { break }
            if current.count + paragraph.count + 2 <= size {
                current += (current.isEmpty ? "" : "\n\n") + paragraph
                continue
            }
            flush()
            if paragraph.count <= size {
                current = paragraph
            } else {
                // One long paragraph: cut at sentence ends, or hard at the size.
                var rest = Substring(paragraph)
                while !rest.isEmpty, chunks.count < limit {
                    var cut = rest.index(rest.startIndex, offsetBy: min(size, rest.count))
                    if cut < rest.endIndex, let period = rest[..<cut].lastIndex(where: { ".!?\n".contains($0) }),
                       rest.distance(from: rest.startIndex, to: period) > size / 2 {
                        cut = rest.index(after: period)
                    }
                    current = String(rest[..<cut])
                    flush()
                    rest = rest[cut...]
                }
            }
        }
        if chunks.count < limit { flush() }
        return Array(chunks.prefix(limit))
    }

    // MARK: - PDF

    static func extractPDF(_ url: URL, item: Item) async -> Extraction? {
        guard !Task.isCancelled else { return nil }
        guard let document = autoreleasepool(invoking: { PDFDocument(url: url) }), !document.isLocked else { return nil }
        var extraction = Extraction()
        let pageCount = min(document.pageCount, maxPages)
        for index in 0..<pageCount {
            if Task.isCancelled { return nil }
            let number = index + 1
            // Drain PDFKit / NSImage autoreleased temporaries on each page so cooperative threads
            // don't retain multi-megabyte page buffers across a 24-page scan.
            let pageContent: (text: String, image: CGImage?)? = autoreleasepool {
                guard let page = document.page(at: index) else { return nil }
                let text = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.count >= 200 { return (text, nil) }
                return (text, render(page))
            }
            guard let pageContent else { continue }
            if pageContent.text.count >= 200 {
                for chunk in chunks(pageContent.text, limit: chunksPerPage) { extraction.texts.append((.page(number), chunk)) }
            } else if let image = pageContent.image {
                // A scan, or a page that's mostly a picture.
                let ocr = await recognizeText(in: image)
                if Task.isCancelled { return nil }
                extraction.images.append((.page(number), image, ocr.isEmpty ? pageContent.text : ocr))
                if ocr.count >= 12 { extraction.texts.append((.page(number), ocr)) }
            }
        }
        if extraction.isEmpty { extraction.texts = [(.whole, metadataText(item))] }
        return extraction
    }

    static func render(_ page: PDFPage, maxPixels: CGFloat = 1024) -> CGImage? {
        autoreleasepool {
            let bounds = page.bounds(for: .mediaBox)
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            let scale = maxPixels / max(bounds.width, bounds.height)
            let size = NSSize(width: bounds.width * scale, height: bounds.height * scale)
            let image = page.thumbnail(of: size, for: .mediaBox)
            return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }

    // MARK: - Images

    /// Decodes an image scaled so its longest side is at most `maxPixels`, EXIF orientation applied.
    public static func loadImage(_ url: URL, maxPixels: Int = 1024) -> CGImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }

    /// Icons, emoji and tiny UI assets aren't worth indexing, while cropped confirmation or
    /// password banners (e.g. 240×56) still carry useful text.
    static func isWorthIndexing(_ image: CGImage) -> Bool {
        max(image.width, image.height) >= 160 && min(image.width, image.height) >= 48
    }

    /// The text in an image, one line per recognized line, with Vision's on-device OCR.
    public static func recognizeText(in image: CGImage) async -> String {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        guard let observations = try? await request.perform(on: image) else { return "" }
        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
