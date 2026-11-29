import CoreGraphics
import Foundation
import GRDB
import Testing
@testable import AppearsCore

private actor Stage1Signal {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

private actor TrackingDecider: Decider {
    nonisolated let modelID = "tracking-decider"
    var calls = 0
    var active = 0
    var maxConcurrent = 0
    let blockFirst: Bool
    let started = Stage1Signal()
    let finish = Stage1Signal()

    init(blockFirst: Bool = false) { self.blockFirst = blockFirst }

    func decide(_ request: DecisionRequest) async throws -> [Double] {
        calls += 1
        active += 1
        maxConcurrent = max(maxConcurrent, active)
        defer { active -= 1 }
        if blockFirst && calls == 1 {
            await started.open()
            await finish.wait()
        }
        // Assign high probability to option 0 ("A"), small remainder to others.
        guard !request.options.isEmpty else { return [] }
        if request.options.count == 1 { return [1.0] }
        let rest = 0.08 / Double(request.options.count - 1)
        return [0.92] + Array(repeating: rest, count: request.options.count - 1)
    }
}

private actor ConcurrencyTrackingEmbedder: Embedder {
    nonisolated let modelID = "concurrency-fixture"
    nonisolated let dimension = 4
    nonisolated let supportsImages = false
    let started = Stage1Signal()
    let finish = Stage1Signal()
    let blockDocuments: Bool
    var queries: [String] = []
    var active = 0
    var maxConcurrent = 0

    init(blockDocuments: Bool = false) { self.blockDocuments = blockDocuments }

    func embed(queries: [String]) async throws -> [[Float]] {
        active += 1
        maxConcurrent = max(maxConcurrent, active)
        defer { active -= 1 }
        self.queries += queries
        return queries.map { _ in [1, 0, 0, 0] }
    }

    func embed(documents: [EmbeddingDocument]) async throws -> [[Float]] {
        active += 1
        maxConcurrent = max(maxConcurrent, active)
        defer { active -= 1 }
        if blockDocuments {
            await started.open()
            await finish.wait()
        }
        return documents.map { _ in [1, 0, 0, 0] }
    }

    func embed(passages: [EmbeddingDocument]) async throws -> [[Float]] {
        active += 1
        maxConcurrent = max(maxConcurrent, active)
        defer { active -= 1 }
        return passages.map { _ in [1, 0, 0, 0] }
    }

    func embed(images: [CGImage]) async throws -> [[Float]] { [] }
}

@Suite struct PerformanceStage1Tests {
    @Test func indexStorePrefixAndMessageQueriesUseIndexesAndMatchExactBoundaries() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "appears-stage1-sql-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "index.sqlite")
        let store = try IndexStore(url: url)

        let now = Date()
        let msg42Path = MessagesReader.path(42)
        let msg42Photo = msg42Path + ":photo:abc"
        let msg420Path = MessagesReader.path(420)
        let msg42Boundary = msg42Path + ":photo;nope"
        let items = [
            Item(source: .file, path: "/tmp/proj/a.txt", kind: .document, title: "a", size: 10, created: now, modified: now, lastUsed: nil),
            Item(source: .file, path: "/tmp/proj/sub/b.txt", kind: .document, title: "b", size: 10, created: now, modified: now, lastUsed: nil),
            // Lexicographically right after '/' ('0' is ASCII 48, '/' is 47); must NOT match under /tmp/proj.
            Item(source: .file, path: "/tmp/proj0/c.txt", kind: .document, title: "c", size: 10, created: now, modified: now, lastUsed: nil),
            Item(source: .messages, path: msg42Path, kind: .message, title: "Chat 1", size: 20, created: now, modified: now, lastUsed: nil),
            Item(source: .messages, path: msg42Photo, kind: .image, title: "Photo", size: 20, created: now, modified: now, lastUsed: nil),
            // Must NOT match rowID 42!
            Item(source: .messages, path: msg420Path, kind: .message, title: "Chat 1 other", size: 20, created: now, modified: now, lastUsed: nil),
            Item(source: .messages, path: msg42Boundary, kind: .image, title: "Boundary", size: 20, created: now, modified: now, lastUsed: nil),
        ]
        try store.recordBatch(items.map { ($0, "sig-\($0.path)") })

        // Mark all messages as indexed via replaceUnitsBatch first so we can verify markMessagesPending selectively flips only rowID 42.
        let pendingMessages = try store.pending(limit: 20).filter { $0.source == .messages }
        #expect(pendingMessages.count == 4)
        let messageEntries: [(itemID: Int64, path: String, title: String, units: [(unit: AppearsCore.Unit, vector: [Float])], signature: String?)] =
            pendingMessages.map { item in
                (
                    itemID: item.id,
                    path: item.path,
                    title: item.title,
                    units: [(
                        unit: AppearsCore.Unit(itemID: item.id, kind: .text, locator: .chunk(0), text: "Quote from Ruiz & Daughters (\(item.path))"),
                        vector: [Float(1), 0, 0, 0]
                    )],
                    signature: nil
                )
            }
        let replaced = try store.replaceUnitsBatch(messageEntries)
        #expect(replaced.count == messageEntries.count)

        let underProj = try store.itemIDs(under: ["/tmp/proj"])
        #expect(underProj.count == 2)

        let msg42 = try store.messageRecords(rowID: 42)
        #expect(Set(msg42.keys) == [msg42Path, msg42Photo])

        // Mark only rowID 42 pending; rowID 420 and boundary item must stay indexed.
        try store.markMessagesPending(rowIDs: [42])
        let pendingPaths = Set(try store.pending(limit: 20).map(\.path))
        #expect(pendingPaths.contains(msg42Path))
        #expect(pendingPaths.contains(msg42Photo))
        #expect(!pendingPaths.contains(msg420Path))
        #expect(!pendingPaths.contains(msg42Boundary))

        // Batch textUnits(paths:) lookup returns matching text units without vector blobs.
        let fetched = try store.textUnits(paths: [msg42Path, MessagesReader.path(999)])
        #expect(fetched.count == 1)
        #expect(fetched[msg42Path]?.unit.text == "Quote from Ruiz & Daughters (\(msg42Path))")

        // Verify EXPLAIN QUERY PLAN uses index seeks (no full-table SCAN item) on the hot queries.
        let pool = try DatabasePool(path: url.path)
        try pool.read { db in
            func plan(_ sql: String, arguments: StatementArguments = []) throws -> String {
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments)
                    .map { ($0["detail"] as String?) ?? "" }
                    .joined(separator: " | ")
            }
            let prefixPlan = try plan("SELECT id FROM item WHERE path >= ? AND path < ?",
                                      arguments: ["/tmp/proj/", "/tmp/proj0"])
            #expect(prefixPlan.contains("SEARCH item USING") && !prefixPlan.contains("SCAN item"))

            let msgPlan = try plan("""
                SELECT id, path, signature FROM item WHERE source = 'messages' AND path = ?
                UNION ALL
                SELECT id, path, signature FROM item WHERE source = 'messages' AND path >= ? AND path < ?
                """, arguments: [msg42Path, msg42Path + ":photo:", msg42Path + ":photo;"])
            #expect(msgPlan.contains("SEARCH item USING") && !msgPlan.contains("SCAN item"))

            let neverShowPlan = try plan("SELECT id FROM item WHERE never_show = 1")
            #expect(neverShowPlan.contains("USING COVERING INDEX item_never_show"))
        }
    }

    @Test func mergeIntervalsCoalescesOverlappingMessageWindows() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        let dates = [
            t0,
            t0.addingTimeInterval(600),   // overlaps with t0 ± 1800
            t0.addingTimeInterval(1500),  // extends first window to t0 + 3300
            t0.addingTimeInterval(10_000), // separate window
        ]
        let merged = Indexer.mergeIntervals(dates, radius: 1_800)
        #expect(merged.count == 2)
        #expect(merged[0].start == t0.addingTimeInterval(-1_800))
        #expect(merged[0].end == t0.addingTimeInterval(1500 + 1_800))
        #expect(merged[1].start == t0.addingTimeInterval(10_000 - 1_800))
        #expect(merged[1].end == t0.addingTimeInterval(10_000 + 1_800))
    }

    @Test func vectorIndexBucketsTiledSearchBulkLoadAndVectorLookup() {
        let dim = 16
        let index = VectorIndex(dimension: dim)

        func basis(_ axis: Int) -> [Float] {
            var v = [Float](repeating: 0, count: dim)
            v[axis % dim] = 1
            return v
        }

        // Insert > 600 text vectors (crosses the 512-row tile boundary) plus 50 image vectors.
        index.loadBulk(textCapacity: 620, imageCapacity: 50) { append in
            for i in 1...620 {
                let axis = i == 575 ? 0 : (1 + (i % (dim - 1)))
                let halfs = basis(axis).map(Float16.init)
                halfs.withUnsafeBufferPointer { append(Int64(i), .text, $0) }
            }
            for i in 1...50 {
                let axis = i == 25 ? 0 : (1 + (i % (dim - 1)))
                let halfs = basis(axis).map(Float16.init)
                halfs.withUnsafeBufferPointer { append(Int64(1000 + i), .image, $0) }
            }
        }
        #expect(index.count == 670)

        let query = basis(0)
        let textHits = index.search(query, kind: .text, limit: 5)
        #expect(textHits.first?.id == 575)
        #expect(textHits.allSatisfy { $0.id <= 620 })

        let imageHits = index.search(query, kind: .image, limit: 5)
        #expect(imageHits.first?.id == 1025)
        #expect(imageHits.allSatisfy { $0.id > 1000 })

        let vectors = index.vectors(for: [575, 1025, 99_999])
        #expect(vectors.count == 2)
        #expect(vectors[575]?.first == 1)
        #expect(vectors[1025]?.first == 1)

        // Removing and migrating kind across buckets keeps lookups consistent.
        index.remove(ids: [575])
        #expect(index.count == 669)
        #expect(index.vectors(for: [575]).isEmpty)
        index.upsert(id: 1025, kind: .text, vector: basis(0))
        #expect(index.search(query, kind: .text, limit: 1).first?.id == 1025)
        #expect(index.search(query, kind: .image, limit: 1).first?.id != 1025)
    }

    @Test func vectorIndexSlabsAvoidDoublingAndSupportCrossSlabOps() {
        let dim = 8
        let slabRows = VectorIndex.slabRows
        let initialCount = slabRows * 2 + 100
        let index = VectorIndex(dimension: dim)

        func basis(_ axis: Int) -> [Float] {
            var v = [Float](repeating: 0, count: dim)
            v[axis % dim] = 1
            return v
        }

        let target0: Int64 = 42
        let target1: Int64 = Int64(slabRows + 500)
        let target2: Int64 = Int64(slabRows * 2 + 50)

        index.loadBulk(textCapacity: initialCount, imageCapacity: 0) { append in
            for i in 1...initialCount {
                let id = Int64(i)
                let axis: Int
                if id == target0 { axis = 0 }
                else if id == target1 { axis = 1 }
                else if id == target2 { axis = 2 }
                else { axis = 3 + (i % (dim - 3)) }
                let halves = basis(axis).map(Float16.init)
                halves.withUnsafeBufferPointer { append(id, .text, $0) }
            }
        }
        #expect(index.count == initialCount)
        #expect(index.slabCount == 3)
        let allocatedAfterBulk = index.allocatedVectorElements
        #expect(allocatedAfterBulk >= initialCount * dim)

        // Appending past a full bulk load must grow only the trailing slab, never doubling prior slabs.
        for offset in 1...200 {
            let id = Int64(initialCount + offset)
            index.upsert(id: id, kind: .text, vector: basis(4))
        }
        #expect(index.count == initialCount + 200)
        #expect(index.slabCount == 3)
        let maxExpectedAllocated = (initialCount + 200 + slabRows) * dim
        #expect(index.allocatedVectorElements <= maxExpectedAllocated)
        // Confirm we did not double the first two full slabs.
        #expect(index.allocatedVectorElements < allocatedAfterBulk + slabRows * dim)

        // Cross-slab search and vector lookup find targets in every slab.
        #expect(index.search(basis(0), kind: .text, limit: 1).first?.id == target0)
        #expect(index.search(basis(1), kind: .text, limit: 1).first?.id == target1)
        #expect(index.search(basis(2), kind: .text, limit: 1).first?.id == target2)
        let fetched = index.vectors(for: [target0, target1, target2])
        #expect(fetched[target0]?[0] == 1)
        #expect(fetched[target1]?[1] == 1)
        #expect(fetched[target2]?[2] == 1)

        // Updating in place across slab 0 and swap-removing across slab 2 -> slab 0 preserves integrity
        // and frees the trailing slab once emptied.
        index.upsert(id: target0, kind: .text, vector: basis(1))
        #expect(index.vectors(for: [target0])[target0]?[1] == 1)

        // Delete target0 (in slab 0) — moves the last row from slab 2 into slab 0 — then drain slab 2.
        var toRemove: [Int64] = [target0]
        for id in Int64(slabRows * 2 + 1)...Int64(initialCount + 199) {
            toRemove.append(id)
        }
        index.remove(ids: toRemove)
        #expect(index.count == slabRows * 2)
        #expect(index.slabCount == 2)
        // The last row (initialCount + 200) moved into slab 0 and must still be readable.
        #expect(index.vectors(for: [Int64(initialCount + 200)])[Int64(initialCount + 200)]?[4] == 1)
        #expect(index.search(basis(1), kind: .text, limit: 1).first?.id == target1)
    }

    @Test func typedSearchSkipsDeciderWhileRelatedUsesDeciderAndSupportsCancellation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "appears-stage1-engine-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let embedder = ConcurrencyTrackingEmbedder(blockDocuments: true)
        let decider = TrackingDecider()
        let engine = try Engine(folder: folder, embedder: embedder, settings: SourceSettings(notes: false, messages: false), decider: decider)
        let scheduled = try #require(engine.embedder as? ScheduledEmbedder)

        // Seed one indexed document directly so both search and related have a candidate.
        let now = Date()
        let item = Item(source: .file, path: folder.appending(path: "kitchen.txt").path, kind: .document,
                        title: "Kitchen quote", size: 42, created: now, modified: now, lastUsed: nil)
        let recorded = try engine.store.record(item, signature: "sig-kitchen")
        let replaced = try engine.store.replaceUnits(itemID: recorded.id, title: item.title, units: [
            (
                unit: AppearsCore.Unit(itemID: recorded.id, kind: .text, locator: .chunk(0), text: "Kitchen remodel quote from Ruiz & Daughters for moving the outlet."),
                vector: [Float(1), 0, 0, 0]
            )
        ])
        engine.vectors.upsert(id: try #require(replaced.added.first?.id), kind: .text, vector: [1, 0, 0, 0])

        // 1. Typed search must NOT invoke the 4B decider.
        let searchData = try await engine.handle(.search, payload: JSONEncoder().encode(SearchRequest(text: "kitchen remodel quote")))
        let searchResponse = try JSONDecoder().decode(RecallResponse.self, from: searchData)
        #expect(!searchResponse.suggestions.isEmpty)
        #expect(await decider.calls == 0)

        // 2. Related lookup DOES invoke the decider (wrapped in ScheduledDecider).
        let context = ContextSnapshot(appName: "Mail", bundleID: "com.apple.mail", windowTitle: "Kitchen quote",
                                      focusedText: "Can you confirm the Ruiz & Daughters kitchen remodel quote covers moving the outlet?")
        let relatedData = try await engine.handle(.related, payload: JSONEncoder().encode(RecallRequest(context: context, trigger: .pull)))
        let relatedResponse = try JSONDecoder().decode(RecallResponse.self, from: relatedData)
        #expect(!relatedResponse.suggestions.isEmpty)
        #expect(await decider.calls == 1)
        #expect(relatedResponse.suggestions.first?.decided == true)

        // 3. Cancelling a queued .related lookup via .cancelRelated drops it before embedding runs.
        let blockingDoc = Task { try await engine.embedder.embed(documents: [EmbeddingDocument(title: "Block", text: "Hold GPU slot")]) }
        await embedder.started.wait()
        let session = UUID()
        let token = SearchToken(session: session, revision: 1)
        let queued = Task {
            try await engine.handle(.related, payload: JSONEncoder().encode(RecallRequest(context: context, trigger: .ambient, token: token)))
        }
        // Wait until the ambient lookup is queued behind the blocked indexing slot.
        for _ in 0..<200 {
            if await scheduled.scheduler.waiting == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await scheduled.scheduler.waiting == 1)
        _ = try await engine.handle(.cancelRelated, payload: JSONEncoder().encode(token))
        do {
            _ = try await queued.value
            Issue.record("A cancelled related lookup should not complete")
        } catch {
            #expect(error is CancellationError)
        }
        await embedder.finish.open()
        _ = try await blockingDoc.value
    }

    @Test func scheduledDeciderSerializesAgainstEmbedderOnSharedScheduler() async throws {
        let base = ConcurrencyTrackingEmbedder(blockDocuments: true)
        let embedder = ScheduledEmbedder(base)
        let scheduler = embedder.scheduler
        let deciderBase = TrackingDecider()
        let decider = ScheduledDecider(deciderBase, scheduler: scheduler)

        let docTask = Task { try await embedder.embed(documents: [EmbeddingDocument(title: "Hold", text: "Hold slot")]) }
        await base.started.wait()

        let decideTask = Task {
            try await decider.decide(
                DecisionRequest(
                    record: "Test question?",
                    question: "Which option answers?",
                    options: [
                        DecisionOption(name: "Doc", description: "Test"),
                        DecisionOption(name: "None", description: "None of these"),
                    ]
                )
            )
        }
        for _ in 0..<200 {
            if await scheduler.waiting == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await scheduler.waiting == 1)
        #expect(await deciderBase.calls == 0, "Decider must wait for active embedder GPU work to finish")

        await base.finish.open()
        _ = try await docTask.value
        let decisions = try await decideTask.value
        #expect(decisions.count == 2)
        #expect(await deciderBase.calls == 1)
    }

    @Test func boundedTextDecodingHandlesSplitMultibyteUTF8UTF16AndLatin1WithinReadCap() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "appears-stage1-text-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let cap = 128 << 10

        // 1. UTF-8 file where a 4-byte emoji straddles the exact 128 KB read boundary.
        let utf8URL = folder.appending(path: "split-utf8.txt")
        var utf8Data = Data(repeating: UInt8(ascii: "a"), count: cap - 2)
        utf8Data.append(contentsOf: "🌿".utf8) // 4 bytes: straddles cap - 2 ..< cap + 2
        utf8Data.append(contentsOf: "TAIL_MARKER_PAST_CAP".utf8)
        try utf8Data.write(to: utf8URL)
        let utf8Decoded = try #require(Extractor.readText(utf8URL))
        #expect(utf8Decoded.count == cap - 2)
        #expect(!utf8Decoded.contains("\u{FFFD}"))
        #expect(!utf8Decoded.contains("TAIL_MARKER_PAST_CAP"))

        // 2. UTF-16 LE file with BOM exceeding 128 KB (does not fall back to reading the whole file).
        let utf16URL = folder.appending(path: "large-utf16.txt")
        let utf16Body = "Kitchen quote header\n" + String(repeating: "x", count: cap) + "\nTAIL_MARKER_PAST_CAP"
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(try #require(utf16Body.data(using: .utf16LittleEndian)))
        try utf16Data.write(to: utf16URL)
        let utf16Decoded = try #require(Extractor.readText(utf16URL))
        #expect(utf16Decoded.hasPrefix("Kitchen quote header\n"))
        #expect(!utf16Decoded.contains("TAIL_MARKER_PAST_CAP"))

        // 3. ISO Latin-1 file with non-UTF-8 bytes exceeding 128 KB.
        let latin1URL = folder.appending(path: "large-latin1.txt")
        let latin1Body = "Caf\u{00E9} menu\n" + String(repeating: "b", count: cap) + "\nTAIL_MARKER_PAST_CAP"
        try #require(latin1Body.data(using: .isoLatin1)).write(to: latin1URL)
        let latin1Decoded = try #require(Extractor.readText(latin1URL))
        #expect(latin1Decoded.hasPrefix("Café menu\n"))
        #expect(!latin1Decoded.contains("TAIL_MARKER_PAST_CAP"))
    }
}
