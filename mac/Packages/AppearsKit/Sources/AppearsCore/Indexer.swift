import Foundation
import AppearsMessages
import os

/// Engine logs, readable with `log stream --predicate 'subsystem == "rs.appea.appears"'`.
/// Paths are private (redacted unless the Mac allows private data); counts and timings are public.
let indexLog = Logger(subsystem: "rs.appea.appears", category: "indexer")

/// Where indexing is, for the menu bar glyph and Settings.
public struct IndexProgress: Sendable, Codable, Equatable {
    public enum Phase: String, Sendable, Codable {
        case idle, scanning, indexing, paused
    }

    public var phase: Phase = .idle
    /// Items found by the current scan so far.
    public var scanned = 0
    /// Items indexed in this run, of `total` waiting when it started.
    public var done = 0
    public var total = 0
    /// Why indexing is paused ("Low Power Mode"), if it is.
    public var pausedReason: String?

    public init() {}
}

/// Finds your files, notes and Messages, embeds them and keeps the index current.
public actor Indexer {
    public let store: IndexStore
    public let vectors: VectorIndex
    public let embedder: any Embedder
    public private(set) var settings: SourceSettings
    public private(set) var progress = IndexProgress()
    public private(set) var fileScanIssues: [FileScanIssue] = []
    /// Respect Low Power Mode and heat. The CLI turns this off.
    public var politeness = true
    private var noteCache: [String: NotesReader.Note] = [:]
    private let messagesReader: MessagesReader
    private var messageCursor: Int64?
    private var messagesCheckedAt: Date?
    private var scanningMessages = false
    private var messageHandles: [Int64: Handle] = [:]
    private var settingsRevision = 0
    private var messagesRevision = 0
    private var messageSeconds = (read: 0.0, embed: 0.0, write: 0.0)
    private var onProgress: (@Sendable (IndexProgress) -> Void)?
    private var fileScan: Task<Int, any Error>?
    private var fullScanPending = false
    private var pendingDirectories = Set<String>()
    private let fileWalk: @Sendable (FileScanner, [String]?, @Sendable (Int) -> Void) throws -> FileScanResult
    private var activeWalk: UUID?
    private let photoExtraction: (@Sendable (Item) async -> Extraction?)?
    private var photoPreparation: PhotoPreparation?

    public init(store: IndexStore, vectors: VectorIndex, embedder: any Embedder, settings: SourceSettings, messagesURL: URL? = nil,
                fileWalk: (@Sendable (FileScanner) throws -> [Item])? = nil,
                photoExtraction: (@Sendable (Item) async -> Extraction?)? = nil) {
        self.store = store
        self.vectors = vectors
        self.embedder = embedder
        self.settings = settings
        self.messagesReader = MessagesReader(url: messagesURL ?? ChatDatabase.defaultURL)
        self.photoExtraction = photoExtraction
        if let fileWalk { self.fileWalk = { scanner, _, _ in FileScanResult(items: try fileWalk(scanner)) } }
        else {
            self.fileWalk = { scanner, directories, progress in
                var items: [Item] = []
                let issues = try scanner.scan(in: directories) { item in
                    try Task.checkCancellation()
                    items.append(item)
                    if items.count % 500 == 0 { progress(items.count) }
                }
                return FileScanResult(items: items, issues: issues)
            }
        }
    }

    func watchConfiguration() -> (SourceSettings, Int) { (settings, settingsRevision) }

    public func setProgressHandler(_ handler: @escaping @Sendable (IndexProgress) -> Void) {
        onProgress = handler
    }

    public func setPoliteness(_ value: Bool) { politeness = value }

    private func report(_ change: (inout IndexProgress) -> Void) {
        change(&progress)
        onProgress?(progress)
    }

    /// Applies new settings, removing anything they now exclude.
    public func update(settings: SourceSettings) throws {
        let old = self.settings
        self.settings = settings
        fileScanIssues.removeAll()
        settingsRevision += 1
        photoPreparation?.task.cancel()
        if fileScan != nil { fullScanPending = true; pendingDirectories.removeAll() }
        var removed = try store.itemIDs(under: settings.excludes.filter { !old.excludes.contains($0) })
        if old.notes, !settings.notes { removed += try store.itemIDs(source: .notes) }
        if !settings.messages {
            removed += try store.itemIDs(source: .messages)
            messageCursor = nil
            messagesCheckedAt = nil
            messageHandles = [:]
        }
        if !settings.excludedKinds.isEmpty {
            // Cheap enough: kinds are rarely toggled.
            removed += try store.itemIDs(kinds: settings.excludedKinds)
        }
        vectors.remove(ids: try store.remove(itemIDs: removed))
    }

    // MARK: - Scanning

    /// Walks the home folder and included folders, recording new and changed files and
    /// removing ones that are gone. Returns how many files it found.
    @discardableResult
    public func scanFiles(in directories: [String]? = nil) async throws -> Int {
        // Coalesce directory changes without promoting ordinary events to a home scan.
        if let directories {
            pendingDirectories.formUnion(directories)
        } else {
            fullScanPending = true
            pendingDirectories.removeAll()
        }
        if let fileScan { return try await fileScan.value }
        let task = Task {
            defer { fileScan = nil }
            var found = 0
            repeat {
                let directories = fullScanPending ? nil : Self.minimalDirectories(pendingDirectories)
                fullScanPending = false
                pendingDirectories.removeAll()
                found = try await performFileScan(in: directories)
            } while fullScanPending || !pendingDirectories.isEmpty
            return found
        }
        fileScan = task
        return try await task.value
    }

    /// Keep an ancestor once when a burst includes both it and its descendants.
    static func minimalDirectories(_ paths: Set<String>) -> [String] {
        var result: [String] = []
        for path in paths.sorted() {
            if !result.contains(where: { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) {
                result.append(path)
            }
        }
        return result
    }

    private func performFileScan(in directories: [String]?) async throws -> Int {
        // A rescan can enter while indexing awaits the embedder. Preserve that
        // run's progress, including its scanned count and paused state.
        let showsScanProgress = progress.phase == .idle
        if showsScanProgress { report { $0.phase = .scanning; $0.scanned = 0 } }
        defer {
            if showsScanProgress, progress.phase == .scanning { report { $0.phase = .idle } }
        }
        let scanStarted = Date()
        let revision = settingsRevision
        let walkID = UUID()
        activeWalk = walkID
        defer { activeWalk = nil }
        let scanner = FileScanner(settings: settings)
        let walk = fileWalk
        let store = store
        // FileProvider metadata and directory enumeration can block for seconds. Keep
        // that work off this actor so settings, status, and indexing can still advance.
        let traversal = Task.detached(priority: .utility) {
            let known = try store.fileRecords(in: directories)
            return (known, try walk(scanner, directories) { count in
                Task { await self.reportFileWalk(count, id: walkID) }
            })
        }
        let (snapshot, result) = try await withTaskCancellationHandler {
            try await traversal.value
        } onCancel: { traversal.cancel() }
        activeWalk = nil
        guard revision == settingsRevision else { fullScanPending = true; return 0 }
        let items = result.items
        if showsScanProgress, progress.phase == .scanning { report { $0.scanned = items.count } }
        var known = snapshot
        var found = 0
        for batch in items.chunked(500) {
            try Task.checkCancellation()
            guard revision == settingsRevision else { fullScanPending = true; return found }
            var dirty: [(item: Item, signature: String)] = []
            for item in batch {
                let previous = known.removeValue(forKey: item.path)
                let signature = FileScanner.signature(item)
                var comparable = item
                comparable.id = previous?.item.id ?? item.id
                comparable.lastUsed = previous?.item.lastUsed
                // SQLite stores Unix seconds; round-trip filesystem dates the same way
                // before comparing, rather than rewriting for sub-microsecond rounding.
                comparable.created = Date(timeIntervalSince1970: item.created.timeIntervalSince1970)
                comparable.modified = Date(timeIntervalSince1970: item.modified.timeIntervalSince1970)
                if previous?.item != comparable || previous?.signature != signature {
                    dirty.append((item, signature))
                }
                found += 1
            }
            if !dirty.isEmpty { try store.recordBatch(dirty) }
            await Task.yield()
        }
        guard revision == settingsRevision else { fullScanPending = true; return found }
        // An inaccessible subtree is unknown, not deleted. Keep its existing items and
        // vectors while still reconciling removals everywhere the walk succeeded.
        let gone = known.values.filter { record in !result.issues.contains { $0.contains(record.item.path) } }
        let removed = try store.remove(itemIDs: gone.map { $0.item.id })
        vectors.remove(ids: removed)
        try store.didCheck(.file)
        if let directories {
            fileScanIssues.removeAll { issue in directories.contains { issue.path == $0 || issue.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } }
        } else { fileScanIssues.removeAll() }
        for issue in result.issues {
            fileScanIssues.removeAll { $0.path == issue.path }
            fileScanIssues.append(issue)
        }
        indexLog.info("\(directories == nil ? "Full" : "Folder", privacy: .public) scan found \(found, privacy: .public) files (\(gone.count, privacy: .public) gone, \(result.issues.count, privacy: .public) paths skipped) in \(Int(Date().timeIntervalSince(scanStarted)), privacy: .public)s")
        if showsScanProgress, progress.phase == .scanning { report { $0.scanned = found } }
        return found
    }

    private func reportFileWalk(_ count: Int, id: UUID) {
        guard activeWalk == id, progress.phase == .scanning else { return }
        report { $0.scanned = count }
    }

    /// Reads Apple Notes, if they're on and readable. Returns how many notes it found.
    /// Compares metadata first so unchanged notes aren't decompressed or rewritten every 10 minutes.
    @discardableResult
    public func scanNotes() throws -> Int {
        guard settings.notes, settings.homeOverride == nil, NotesReader.isReadable else { return 0 }
        let metadata = try NotesReader.readMetadata()
        var known = try store.noteRecords()
        var changedIDs = Set<String>()
        for meta in metadata {
            let path = "notes:\(meta.identifier)"
            let existing = known.removeValue(forKey: path)
            let modifiedChanged = existing.map { Int($0.modified.timeIntervalSince1970) != Int(meta.modified.timeIntervalSince1970) } ?? true
            if existing == nil || existing?.title != meta.title || modifiedChanged {
                changedIDs.insert(meta.identifier)
            }
        }
        noteCache = [:]
        if !changedIDs.isEmpty {
            let changed = try NotesReader.read(identifiers: changedIDs)
            var dirty: [(item: Item, signature: String)] = []
            dirty.reserveCapacity(changed.count)
            for note in changed {
                let path = "notes:\(note.identifier)"
                noteCache[path] = note
                let item = Item(
                    source: .notes, path: path, kind: .note, title: note.title, size: Int64(note.text.utf8.count),
                    created: note.created, modified: note.modified, lastUsed: nil
                )
                dirty.append((item, FileScanner.signature(item)))
            }
            try store.recordBatch(dirty)
        }
        if !known.isEmpty {
            vectors.remove(ids: try store.remove(itemIDs: known.values.map(\.id)))
        }
        try store.didCheck(.notes)
        return metadata.count
    }

    /// Merges overlapping or adjacent time windows so neighbour lookups never query the same
    /// conversation stretch repeatedly.
    static func mergeIntervals(_ dates: [Date], radius: TimeInterval = 1_800) -> [(start: Date, end: Date)] {
        guard !dates.isEmpty else { return [] }
        let sorted = dates.sorted()
        var merged: [(start: Date, end: Date)] = []
        for date in sorted {
            let start = date.addingTimeInterval(-radius)
            let end = date.addingTimeInterval(radius)
            if let last = merged.last, start <= last.end {
                merged[merged.count - 1].end = max(last.end, end)
            } else {
                merged.append((start, end))
            }
        }
        return merged
    }

    /// A full pass reconciles deletions, unsends and photos downloaded since the last pass.
    /// Between full passes only new, edited and unsent messages are read. Text stays out of logs.
    @discardableResult
    public func scanMessages(full: Bool = true) async throws -> Int {
        guard settings.messages, settings.homeOverride == nil, !scanningMessages,
              messagesReader.isReadable else { return 0 }
        scanningMessages = true
        let showsScanProgress = progress.phase == .idle
        if showsScanProgress { report { $0.phase = .scanning; $0.scanned = 0 } }
        defer {
            scanningMessages = false
            if showsScanProgress, progress.phase == .scanning { report { $0.phase = .idle } }
        }
        let revision = settingsRevision
        let started = Date()
        let reconcile = full || messageCursor == nil
        var known = reconcile ? try store.sourceRecords(.messages) : [:]
        let hadIndex = !known.isEmpty
        let (handles, chatList) = try messagesReader.database.readSession { session in
            (try session.handles(), try session.chats())
        }
        messageHandles = handles
        let chats = Dictionary(uniqueKeysWithValues: chatList.map { ($0.rowID, $0) })
        var cursor: Int64 = reconcile ? 0 : messageCursor ?? 0
        var found = 0
        var changedAnchors: [Message] = []
        var changedChats: [Int64: [Date]] = [:]

        func process(_ messages: [Message]) throws {
            var dirty: [(item: Item, signature: String)] = []
            var toRemove: [Int64] = []
            for message in messages {
                var previous = reconcile ? [:] : try store.messageRecords(rowID: message.rowID)
                var messageChanged = false
                for entry in messagesReader.entries(for: message, chat: chats[message.chatID], settings: settings) {
                    let old = reconcile ? known.removeValue(forKey: entry.item.path) : previous.removeValue(forKey: entry.item.path)
                    if old?.signature != entry.signature {
                        dirty.append((entry.item, entry.signature))
                        if !reconcile || old != nil || hadIndex { messageChanged = true }
                    }
                    found += 1
                }
                if !reconcile, !previous.isEmpty {
                    toRemove += previous.values.map(\.id)
                    messageChanged = true
                }
                if messageChanged {
                    changedAnchors.append(message)
                }
            }
            if !dirty.isEmpty { try store.recordBatch(dirty) }
            if !toRemove.isEmpty { vectors.remove(ids: try store.remove(itemIDs: toRemove)) }
        }

        // Read in bounded sessions (5 × 500 rows per open connection) to reuse chat.db's schema
        // without holding a read transaction open across a multi-minute full scan.
        var doneReading = false
        while !doneReading {
            try Task.checkCancellation()
            guard revision == settingsRevision, settings.messages else { return found }
            let chunks: [[Message]] = try messagesReader.database.readSession { session in
                var collected: [[Message]] = []
                for _ in 0..<5 {
                    let batch = try session.messages(after: cursor, limit: 500)
                    guard !batch.isEmpty else { doneReading = true; break }
                    collected.append(batch)
                    cursor = batch.map(\.rowID).max() ?? cursor
                    if batch.count < 500 { doneReading = true; break }
                }
                return collected
            }
            for batch in chunks {
                try Task.checkCancellation()
                guard revision == settingsRevision, settings.messages else { return found }
                try process(batch)
                if showsScanProgress, progress.phase == .scanning { report { $0.scanned = found } }
                await Task.yield()
            }
        }
        if !reconcile, let checked = messagesCheckedAt {
            let edited = try messagesReader.database.messages(editedAfter: checked.addingTimeInterval(-1))
            if !edited.isEmpty {
                try process(edited)
                changedAnchors.append(contentsOf: edited)
            }
        }
        guard revision == settingsRevision, settings.messages else { return found }
        if reconcile {
            // A deleted message may also appear in neighbouring messages' stored context.
            for batch in Array(known.values.map(\.id)).chunked(500) {
                for item in try store.items(ids: Array(batch)).values {
                    if let reference = item.message { changedChats[reference.chatID, default: []].append(item.created) }
                }
            }
            if !known.isEmpty {
                vectors.remove(ids: try store.remove(itemIDs: Array(known.values.map(\.id))))
            }
        }
        for message in Dictionary(grouping: changedAnchors, by: \.rowID).values.compactMap(\.first) {
            changedChats[message.chatID, default: []].append(message.date)
        }
        if !changedChats.isEmpty {
            let pendingRowIDs: Set<Int64> = try messagesReader.database.readSession { session in
                var ids = Set<Int64>()
                for (chatID, dates) in changedChats {
                    let intervals = Self.mergeIntervals(dates, radius: 1_800)
                    ids.formUnion(try session.messageRowIDs(inChat: chatID, intervals: intervals))
                }
                return ids
            }
            try store.markMessagesPending(rowIDs: Array(pendingRowIDs))
            // Neighbour edits change photo context without changing the attachment signature.
            messagesRevision += 1
            if photoPreparation?.item.source == .messages { photoPreparation?.task.cancel() }
        }
        messageCursor = cursor
        messagesCheckedAt = started
        try store.didCheck(.messages, at: started)
        return found
    }

    /// Files that FSEvents says changed: record them, or remove them if they're gone.
    public func filesChanged(_ paths: [String]) throws {
        let scanner = FileScanner(settings: settings)
        if fileScan != nil {
            pendingDirectories.formUnion(paths.map { ($0 as NSString).deletingLastPathComponent }.filter(scanner.shouldWatchFolder))
        }
        var dataFolderCache: [String: Bool] = [:]
        var dirty: [(item: Item, signature: String)] = []
        var removed: [Int64] = []
        for path in Set(paths) {
            let item: Item?
            do { item = try scanner.readItem(at: URL(filePath: path), dataFolderCache: &dataFolderCache) }
            catch {
                let issue = (error as? FileScanIssue) ?? FileScanIssue(path: path, error: error)
                fileScanIssues.removeAll { $0.path == issue.path }
                fileScanIssues.append(issue)
                continue
            }
            fileScanIssues.removeAll { $0.path == path }
            if let item { dirty.append((item, FileScanner.signature(item))) }
            else if let existing = try store.item(path: path) {
                removed.append(existing.id)
            }
        }
        if !dirty.isEmpty { try store.recordBatch(dirty) }
        if !removed.isEmpty { vectors.remove(ids: try store.remove(itemIDs: removed)) }
    }

    // MARK: - Indexing

    /// Indexes everything waiting, in batches, until nothing is left or the task is
    /// cancelled. Returns how many items it indexed.
    @discardableResult
    public func indexPending() async throws -> Int {
        do {
            let done = try await indexWaiting()
            await discardPhotoPreparation()
            noteCache.removeAll(keepingCapacity: false)
            if let gemma = embedder as? any UnloadsVision {
                await gemma.unloadVision()
                await gemma.releaseIdleMemory()
            }
            return done
        } catch {
            // Drain even a decoder/OCR operation which takes time to observe cancellation.
            // A subsequent run must never accumulate another detached preparation task.
            await discardPhotoPreparation()
            noteCache.removeAll(keepingCapacity: false)
            throw error
        }
    }

    private func indexWaiting() async throws -> Int {
        let total = try store.counts().waiting
        guard total > 0 else { return 0 }
        report { $0.phase = .indexing; $0.done = 0; $0.total = total }
        let runStarted = Date()
        messageSeconds = (0, 0, 0)
        indexLog.info("Indexing run started: \(total, privacy: .public) waiting (priority \(Task.currentPriority.rawValue, privacy: .public))")
        var done = 0
        defer { report { $0.phase = .idle } }
        while !Task.isCancelled {
            if politeness, let reason = Self.pauseReason() {
                report { $0.phase = .paused; $0.pausedReason = reason }
                try await Task.sleep(for: .seconds(30))
                continue
            }
            if politeness, let pace = Self.pacingDelay() {
                try await Task.sleep(for: pace)
            }
            let batch = try store.pending(limit: 16)
            if batch.isEmpty { break }
            report { $0.phase = .indexing; $0.pausedReason = nil }
            var handled = Set<Int64>()
            for (offset, item) in batch.enumerated() where !handled.contains(item.id) {
                try Task.checkCancellation()
                let group = item.kind == .message
                    ? Array(batch.filter { $0.kind == .message && !handled.contains($0.id) }.prefix(8))
                    : [item]
                handled.formUnion(group.map(\.id))
                let signatures = try group.map { try store.pendingSignature(itemID: $0.id) }
                let following = batch.dropFirst(offset + 1).first
                let started = Date()
                do {
                    try await withTimeout(seconds: Self.itemTimeout) {
                        if item.kind == .message { try await self.indexMessageTexts(group) }
                        else if item.kind == .image {
                            try await self.indexPhoto(item, following: following?.kind == .image ? following : nil)
                        } else { try await self.index(item) }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // One bad file never stops the run: mark it and move on. It's retried when it changes.
                    indexLog.error("Couldn't index a \(item.kind.rawValue, privacy: .public) (\(item.size, privacy: .public) bytes): \(error.localizedDescription, privacy: .private) \(item.path, privacy: .private)")
                    for (failed, signature) in zip(group, signatures) {
                        if let signature { try? store.markFailed(itemID: failed.id, signature: signature) }
                    }
                }
                let seconds = Date().timeIntervalSince(started)
                if seconds > 10 {
                    indexLog.notice("Slow \(item.kind.rawValue, privacy: .public): \(seconds, format: .fixed(precision: 1), privacy: .public)s for \(item.size, privacy: .public) bytes \(item.path, privacy: .private)")
                }
                done += group.count
                report { $0.done = done; $0.total = max($0.total, done) }
                if done % 100 == 0 {
                    let rate = Double(done) / Date().timeIntervalSince(runStarted)
                    indexLog.info("Indexed \(done, privacy: .public) of \(total, privacy: .public) (\(rate, format: .fixed(precision: 2), privacy: .public)/s)")
                    if messageSeconds.embed > 0 {
                        let seconds = messageSeconds
                        indexLog.info("Messages time: read \(seconds.read, format: .fixed(precision: 2), privacy: .public)s, embed \(seconds.embed, format: .fixed(precision: 2), privacy: .public)s, write \(seconds.write, format: .fixed(precision: 2), privacy: .public)s")
                    }
                }
            }
        }
        try Task.checkCancellation()
        indexLog.info("Indexing run finished: \(done, privacy: .public) items in \(Int(Date().timeIntervalSince(runStarted)), privacy: .public)s")
        return done
    }

    /// Reads, embeds and stores one item. An unreadable item is marked so it isn't retried
    /// until it changes.
    func index(_ item: Item) async throws {
        guard let record = try store.indexingRecord(itemID: item.id) else { return }
        let item = record.item
        let revision = contentRevision(for: item)
        guard item.source != .messages || settings.messages else { return }
        let extraction: Extraction?
        if item.source == .messages {
            extraction = await messagesReader.extraction(for: item, handles: messageHandles)
        } else if item.source == .notes {
            if noteCache[item.path] == nil {
                let id = item.path.hasPrefix("notes:") ? String(item.path.dropFirst(6)) : item.path
                if let note = try NotesReader.read(identifiers: [id]).first {
                    noteCache[item.path] = note
                }
            }
            extraction = noteCache.removeValue(forKey: item.path).map { Extractor.extract(noteText: $0.text, title: $0.title) }
        } else {
            extraction = await Extractor.extract(item)
        }
        try await index(item, extraction: extraction, revision: revision, signature: record.signature)
    }

    private func index(_ item: Item, extraction: Extraction?, revision: ContentRevision, signature: String,
                       preparedImages: [PreparedImageEmbedding]? = nil, fileVersion: PhotoFileVersion? = nil) async throws {
        try Task.checkCancellation()
        guard revision == contentRevision(for: item), try store.pendingSignature(itemID: item.id) == signature else { return }
        if let fileVersion, try photoChanged(item, since: fileVersion, signature: signature) { return }
        guard var extraction, !extraction.isEmpty else {
            try store.markFailed(itemID: item.id, signature: signature)
            return
        }
        var units: [(unit: Unit, vector: [Float])] = []
        let title = item.source != .file ? item.title : "\(item.title) (\((item.folder as NSString).lastPathComponent))"
        let textItems = extraction.texts
        extraction.texts.removeAll(keepingCapacity: false)
        if !textItems.isEmpty {
            let documents = textItems.map { EmbeddingDocument(title: title, text: $0.text) }
            var vectors: [[Float]] = []
            for batch in documents.chunked(8) { vectors += try await embedder.embed(documents: Array(batch)) }
            for (text, vector) in zip(textItems, vectors) {
                units.append((Unit(kind: .text, locator: text.locator, text: text.text), vector))
            }
        }
        var imageItems = extraction.images.map { Optional($0) }
        extraction.images.removeAll(keepingCapacity: false)
        let imageCount = imageItems.count
        if imageCount > 0, embedder.supportsImages {
            if let preparedImages {
                for (index, prepared) in preparedImages.enumerated() where index < imageItems.count {
                    guard let entry = imageItems[index] else { continue }
                    imageItems[index] = nil
                    let vector = try await prepared.vector()
                    units.append((Unit(kind: .image, locator: entry.locator, text: entry.text), vector))
                }
            } else {
                // Release each rendered page image right after embedding instead of retaining all 24
                // scanned PDF pages across the entire item.
                for index in imageItems.indices {
                    guard let entry = imageItems[index] else { continue }
                    imageItems[index] = nil
                    guard let vector = try await embedder.embed(images: [entry.image]).first else { continue }
                    units.append((Unit(kind: .image, locator: entry.locator, text: entry.text), vector))
                }
            }
            if imageCount > 1, let gemma = embedder as? any UnloadsVision {
                await gemma.releaseIdleMemory()
            }
        } else if imageCount > 0 {
            // Without an image model, images are found by their OCR text or name.
            let entries = imageItems.compactMap { $0 }
            imageItems.removeAll(keepingCapacity: false)
            let documents = entries.map { EmbeddingDocument(title: title, text: $0.text.isEmpty ? item.title : $0.text) }
            let vectors = try await embedder.embed(documents: documents)
            for (image, vector) in zip(entries, vectors) {
                units.append((Unit(kind: .text, locator: image.locator, text: image.text), vector))
            }
        }
        if item.source == .file, let lastUsed = LastUsed.date(path: item.path) {
            try store.touch(path: item.path, at: lastUsed)
        }
        // A source can be switched off while embedding awaits the GPU. Never put it back.
        try Task.checkCancellation()
        guard revision == contentRevision(for: item), try store.pendingSignature(itemID: item.id) == signature else { return }
        if let fileVersion, try photoChanged(item, since: fileVersion, signature: signature) { return }
        try commit(item, units: units, signature: signature)
    }

    private func photoChanged(_ item: Item, since version: PhotoFileVersion, signature: String) throws -> Bool {
        let current = PhotoFileVersion(item)
        guard current != version else { return false }
        if current == nil {
            try store.markFailed(itemID: item.id, signature: signature)
        } else if item.source == .file {
            if let fresh = FileScanner(settings: settings).item(at: URL(filePath: item.path)) {
                try store.record(fresh, signature: FileScanner.signature(fresh))
            } else {
                try store.markFailed(itemID: item.id, signature: signature)
            }
        }
        // A changed, still-readable photo stays pending, even if its size and whole-second
        // scanner signature haven't changed. Read it again rather than failing that version.
        return true
    }

    private struct PreparedPhoto: Sendable {
        let extraction: Extraction?
        let images: [PreparedImageEmbedding]
        let fileVersion: PhotoFileVersion?
    }

    private struct ContentRevision: Sendable, Equatable {
        let settings: Int
        let messages: Int?
    }

    private func contentRevision(for item: Item) -> ContentRevision {
        ContentRevision(settings: settingsRevision, messages: item.source == .messages ? messagesRevision : nil)
    }

    private struct PhotoPreparation: Sendable {
        let item: Item
        let signature: String
        let revision: ContentRevision
        let task: Task<PreparedPhoto, any Error>
    }

    /// Only one following photo may be decoded, OCR'd and converted to model pixels.
    /// The detached task does no embedding model work; forwards use the shared scheduler.
    private func startPhotoPreparation(_ item: Item) throws {
        guard photoPreparation == nil, let record = try store.indexingRecord(itemID: item.id) else { return }
        let paths = [record.item.path, record.item.fileURL?.path,
                     record.item.source == .messages ? messagesReader.database.url.path : nil].compactMap { $0 }
        guard (record.item.source != .messages || settings.messages), !settings.excludedKinds.contains(.image),
              !settings.excludes.contains(where: { excluded in
                  paths.contains { $0 == excluded || $0.hasPrefix(excluded.hasSuffix("/") ? excluded : excluded + "/") }
              }) else {
            vectors.remove(ids: try store.remove(itemIDs: [item.id]))
            return
        }
        let item = record.item, reader = messagesReader, handles = messageHandles
        let embedder = embedder, extract = photoExtraction
        let task = Task.detached(priority: .medium) {
            try await withTimeout(seconds: Self.itemTimeout) {
                try Task.checkCancellation()
                let fileVersion = PhotoFileVersion(item)
                let extraction: Extraction?
                if let extract { extraction = await extract(item) }
                else if item.source == .messages { extraction = await reader.extraction(for: item, handles: handles) }
                else { extraction = await Extractor.extract(item) }
                try Task.checkCancellation()
                let images = try (embedder.supportsImages ? extraction?.images ?? [] : []).map {
                    try Task.checkCancellation()
                    return try embedder.prepare(image: $0.image)
                }
                return PreparedPhoto(extraction: extraction, images: images, fileVersion: fileVersion)
            }
        }
        photoPreparation = PhotoPreparation(item: item, signature: record.signature, revision: contentRevision(for: item), task: task)
    }

    private func indexPhoto(_ item: Item, following: Item?) async throws {
        if let preparation = photoPreparation, preparation.item.id != item.id {
            await discardPhotoPreparation()
        }
        if photoPreparation == nil { try startPhotoPreparation(item) }
        guard let preparation = photoPreparation else { return }
        let prepared: PreparedPhoto
        do {
            prepared = try await withTaskCancellationHandler {
                try await preparation.task.value
            } onCancel: { preparation.task.cancel() }
        } catch {
            photoPreparation = nil
            // Source/context changes cancel only the obsolete preparation, not the run.
            if !Task.isCancelled, preparation.revision != contentRevision(for: preparation.item) { return }
            throw error
        }
        photoPreparation = nil
        try Task.checkCancellation()
        guard preparation.revision == contentRevision(for: preparation.item),
              try store.pendingSignature(itemID: item.id) == preparation.signature else { return }
        if let following { try startPhotoPreparation(following) }
        try await index(preparation.item, extraction: prepared.extraction, revision: preparation.revision,
                        signature: preparation.signature, preparedImages: prepared.images, fileVersion: prepared.fileVersion)
    }

    private func discardPhotoPreparation() async {
        guard let preparation = photoPreparation else { return }
        preparation.task.cancel()
        _ = await preparation.task.result
        photoPreparation = nil
    }

    /// A Messages history has many small documents: send up to eight through the model at once.
    private func indexMessageTexts(_ items: [Item]) async throws {
        let revision = settingsRevision
        guard settings.messages else { return }
        let readStarted = Date()
        var prepared: [(item: Item, text: String)] = []
        let texts = try? messagesReader.texts(for: items, handles: messageHandles)
        for item in items {
            let text: String?
            if let texts { text = texts[item.id] }
            else {
                // A transient batch read failure shouldn't fail every message together.
                text = await messagesReader.extraction(for: item, handles: messageHandles)?.texts.first?.text
            }
            guard revision == settingsRevision, try store.item(path: item.path)?.id == item.id else { return }
            if let text { prepared.append((item, text)) }
            else { try store.markFailed(itemID: item.id) }
        }
        messageSeconds.read += Date().timeIntervalSince(readStarted)
        guard !prepared.isEmpty else { return }
        let embedStarted = Date()
        let embedded = try await embedder.embed(documents: prepared.map { EmbeddingDocument(title: $0.item.title, text: $0.text) })
        messageSeconds.embed += Date().timeIntervalSince(embedStarted)
        guard revision == settingsRevision else { return }
        let writeStarted = Date()
        let batchEntries = zip(prepared, embedded).map { entry, vector in
            (itemID: entry.item.id, path: entry.item.path, title: entry.item.title,
             units: [(unit: Unit(kind: .text, locator: .whole, text: entry.text), vector: vector)],
             signature: nil as String?)
        }
        let committed = try store.replaceUnitsBatch(batchEntries)
        for result in committed {
            vectors.remove(ids: result.removed)
            for (unit, vector) in zip(result.added, result.vectors) {
                vectors.upsert(id: unit.id, kind: unit.kind, vector: vector)
            }
        }
        messageSeconds.write += Date().timeIntervalSince(writeStarted)
    }

    private func commit(_ item: Item, units: [(unit: Unit, vector: [Float])], signature: String? = nil) throws {
        let (added, removed) = try store.replaceUnits(itemID: item.id, title: item.title, units: units, signature: signature)
        vectors.remove(ids: removed)
        for (unit, vector) in zip(added, units.map(\.vector)) {
            vectors.upsert(id: unit.id, kind: unit.kind, vector: vector)
        }
    }

    /// Longest one file may take before it's skipped (a hung PDF or image decoder).
    static let itemTimeout: Double = 120

    /// Low Power Mode, heat: reasons to wait before indexing more.
    static func pauseReason() -> String? {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return "Low Power Mode is on" }
        if info.thermalState == .serious || info.thermalState == .critical { return "The Mac is hot" }
        return nil
    }

    /// Gentle inter-batch yield when warming up so indexing stays smooth instead of
    /// sawtoothing into `.serious` thermal throttling.
    static func pacingDelay() -> Duration? {
        ProcessInfo.processInfo.thermalState == .fair ? .milliseconds(100) : nil
    }
}

/// Detect edits/deletions of the local photo even before a watcher has reconciled it.
private struct PhotoFileVersion: Sendable, Equatable {
    let size: Int64
    let modified: Date
    let fileID: UInt64?

    init?(_ item: Item) {
        guard !item.metadataOnly, let url = item.fileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int64, let modified = attributes[.modificationDate] as? Date else { return nil }
        self.size = size
        self.modified = modified
        fileID = attributes[.systemFileNumber] as? UInt64
    }
}

/// Embedders that can free their image model and cached GPU buffers between indexing runs.
public protocol UnloadsVision: Sendable {
    func unloadVision() async
    func releaseIdleMemory() async
}

public extension UnloadsVision {
    func releaseIdleMemory() async {}
}

struct TimeoutError: LocalizedError {
    let seconds: Double
    var errorDescription: String? { "Timed out after \(Int(seconds))s" }
}

/// Runs `work`, throwing `TimeoutError` if it takes longer than `seconds`. The work is
/// cancelled; structured concurrency waits for it to observe cancellation before returning.
func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw TimeoutError(seconds: seconds)
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
