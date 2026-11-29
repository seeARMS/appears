import Accelerate
import Foundation

/// Every unit's vector in memory, searched by brute force.
///
/// Vectors are stored in separate contiguous float16 buffers per `UnitKind`, so an image search
/// never touches text vectors. Searches take a shared read lock, convert L2-sized float16 tiles
/// with Accelerate's NEON `vImageConvert_Planar16FtoPlanarF`, and multiply with AMX-accelerated
/// `cblas_sgemv` across cores using one reusable scratch tile per worker.
public final class VectorIndex: @unchecked Sendable {
    public let dimension: Int

    private struct Bucket {
        var ids: [Int64] = []
        var vectors: [Float16] = []

        mutating func reserveCapacity(_ count: Int, dimension: Int) {
            ids.reserveCapacity(count)
            vectors.reserveCapacity(count * dimension)
        }
    }

    private var text = Bucket()
    private var image = Bucket()
    private var locations: [Int64: (kind: UnitKind, row: Int)] = [:]
    private let lock = RWLock()

    public init(dimension: Int) {
        self.dimension = dimension
    }

    public var count: Int { lock.read { text.ids.count + image.ids.count } }

    /// Adds or replaces a vector.
    public func upsert(id: Int64, kind: UnitKind, vector: [Float]) {
        upsert(id: id, kind: kind, halves: vector.map { Float16($0) })
    }

    public func upsert(id: Int64, kind: UnitKind, halves: [Float16]) {
        precondition(halves.count == dimension, "vector has \(halves.count) values, index expects \(dimension)")
        halves.withUnsafeBufferPointer { buffer in
            lock.write { upsertUnlocked(id: id, kind: kind, halves: buffer) }
        }
    }

    /// Loads many vectors under one write lock with pre-reserved storage and zero per-row allocations.
    func loadBulk(textCapacity: Int, imageCapacity: Int, _ body: ((Int64, UnitKind, UnsafeBufferPointer<Float16>) -> Void) throws -> Void) rethrows {
        try lock.write {
            if textCapacity > text.ids.count { text.reserveCapacity(textCapacity, dimension: dimension) }
            if imageCapacity > image.ids.count { image.reserveCapacity(imageCapacity, dimension: dimension) }
            locations.reserveCapacity(max(locations.count, textCapacity + imageCapacity))
            try body { id, kind, halves in
                guard halves.count == dimension else { return }
                upsertUnlocked(id: id, kind: kind, halves: halves)
            }
        }
    }

    private func upsertUnlocked(id: Int64, kind: UnitKind, halves: UnsafeBufferPointer<Float16>) {
        if let existing = locations[id] {
            if existing.kind == kind {
                let start = existing.row * dimension
                switch kind {
                case .text: text.vectors.replaceSubrange(start..<(start + dimension), with: halves)
                case .image: image.vectors.replaceSubrange(start..<(start + dimension), with: halves)
                }
                return
            }
            removeUnlocked(id: id)
        }
        switch kind {
        case .text:
            locations[id] = (.text, text.ids.count)
            text.ids.append(id)
            text.vectors.append(contentsOf: halves)
        case .image:
            locations[id] = (.image, image.ids.count)
            image.ids.append(id)
            image.vectors.append(contentsOf: halves)
        }
    }

    /// Removes vectors by moving the last row in each bucket into the freed slot.
    public func remove(ids: [Int64]) {
        guard !ids.isEmpty else { return }
        lock.write {
            for id in ids { removeUnlocked(id: id) }
        }
    }

    private func removeUnlocked(id: Int64) {
        guard let location = locations.removeValue(forKey: id) else { return }
        switch location.kind {
        case .text: removeRow(location.row, kind: .text, from: &text)
        case .image: removeRow(location.row, kind: .image, from: &image)
        }
    }

    private func removeRow(_ row: Int, kind: UnitKind, from bucket: inout Bucket) {
        let last = bucket.ids.count - 1
        if row != last {
            let movedID = bucket.ids[last]
            bucket.ids[row] = movedID
            let from = last * dimension
            let to = row * dimension
            bucket.vectors.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                base.advanced(by: to).update(from: base.advanced(by: from), count: dimension)
            }
            locations[movedID] = (kind, row)
        }
        bucket.ids.removeLast()
        bucket.vectors.removeLast(dimension)
    }

    public func removeAll() {
        lock.write {
            text = Bucket()
            image = Bucket()
            locations.removeAll(keepingCapacity: false)
        }
    }

    /// Reads stored vectors straight from memory without touching SQLite.
    public func vectors(for ids: [Int64]) -> [Int64: [Float]] {
        guard !ids.isEmpty else { return [:] }
        return lock.read {
            var result: [Int64: [Float]] = [:]
            result.reserveCapacity(ids.count)
            let dim = dimension
            for id in ids where result[id] == nil {
                guard let location = locations[id] else { continue }
                let start = location.row * dim
                var floats = [Float](repeating: 0, count: dim)
                switch location.kind {
                case .text:
                    Self.convertRow(from: text.vectors, offset: start, count: dim, into: &floats)
                case .image:
                    Self.convertRow(from: image.vectors, offset: start, count: dim, into: &floats)
                }
                result[id] = floats
            }
            return result
        }
    }

    private static func convertRow(from source: [Float16], offset: Int, count: Int, into destination: inout [Float]) {
        source.withUnsafeBufferPointer { src in
            destination.withUnsafeMutableBufferPointer { dst in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcBase.advanced(by: offset)),
                                           height: 1, width: vImagePixelCount(count), rowBytes: count * MemoryLayout<Float16>.stride)
                var dstBuf = vImage_Buffer(data: UnsafeMutableRawPointer(dstBase),
                                           height: 1, width: vImagePixelCount(count), rowBytes: count * MemoryLayout<Float>.stride)
                vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
            }
        }
    }

    public struct Hit: Sendable, Hashable {
        public let id: Int64
        public let score: Float
    }

    /// The `limit` most similar vectors of one kind, best first.
    public func search(_ query: [Float], kind: UnitKind, limit: Int) -> [Hit] {
        precondition(query.count == dimension)
        guard limit > 0 else { return [] }
        return lock.read {
            switch kind {
            case .text: return searchBucket(text, query: query, limit: limit)
            case .image: return searchBucket(image, query: query, limit: limit)
            }
        }
    }

    private func searchBucket(_ bucket: Bucket, query: [Float], limit: Int) -> [Hit] {
        let rowCount = bucket.ids.count
        guard rowCount > 0 else { return [] }
        let tileRows = 512
        let dimension = self.dimension
        let maxWorkers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, (rowCount + tileRows - 1) / tileRows))
        let rowsPerWorker = (rowCount + maxWorkers - 1) / maxWorkers
        let partials = Partials(count: maxWorkers)

        bucket.vectors.withUnsafeBufferPointer { vectors in
            query.withUnsafeBufferPointer { queryPtr in
                nonisolated(unsafe) let vectorsBase = vectors.baseAddress!
                nonisolated(unsafe) let queryBase = queryPtr.baseAddress!
                DispatchQueue.concurrentPerform(iterations: maxWorkers) { worker in
                    let startRow = worker * rowsPerWorker
                    let endRow = min(rowCount, startRow + rowsPerWorker)
                    guard startRow < endRow else { return }
                    let allocRows = min(tileRows, endRow - startRow)
                    var floats = [Float](repeating: 0, count: allocRows * dimension)
                    var scores = [Float](repeating: 0, count: allocRows)
                    var top = TopK(limit: limit)
                    floats.withUnsafeMutableBufferPointer { floatBuf in
                        scores.withUnsafeMutableBufferPointer { scoreBuf in
                            let dstBase = floatBuf.baseAddress!
                            let scoreBase = scoreBuf.baseAddress!
                            var row = startRow
                            while row < endRow {
                                let count = min(tileRows, endRow - row)
                                let elementCount = count * dimension
                                var srcImage = vImage_Buffer(
                                    data: UnsafeMutableRawPointer(mutating: vectorsBase.advanced(by: row * dimension)),
                                    height: 1, width: vImagePixelCount(elementCount),
                                    rowBytes: elementCount * MemoryLayout<Float16>.stride
                                )
                                var dstImage = vImage_Buffer(
                                    data: UnsafeMutableRawPointer(dstBase),
                                    height: 1, width: vImagePixelCount(elementCount),
                                    rowBytes: elementCount * MemoryLayout<Float>.stride
                                )
                                vImageConvert_Planar16FtoPlanarF(&srcImage, &dstImage, 0)
                                // scores (count × 1) = floats (count × dimension) · query (dimension × 1)
                                vDSP_mmul(
                                    dstBase, 1,
                                    queryBase, 1,
                                    scoreBase, 1,
                                    vDSP_Length(count), 1, vDSP_Length(dimension)
                                )
                                for offset in 0..<count {
                                    top.insert(row: row + offset, score: scoreBase[offset])
                                }
                                row += count
                            }
                        }
                    }
                    partials.set(worker, top)
                }
            }
        }

        var merged = TopK(limit: limit)
        for top in partials.all {
            for entry in top.entries { merged.insert(row: entry.row, score: entry.score) }
        }
        return merged.sorted.map { Hit(id: bucket.ids[$0.row], score: $0.score) }
    }
}

/// Reader-writer lock so concurrent searches never serialize behind one another.
private final class RWLock: @unchecked Sendable {
    private var lock = pthread_rwlock_t()

    init() { pthread_rwlock_init(&lock, nil) }
    deinit { pthread_rwlock_destroy(&lock) }

    func read<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_rdlock(&lock)
        defer { pthread_rwlock_unlock(&lock) }
        return try body()
    }

    func write<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_wrlock(&lock)
        defer { pthread_rwlock_unlock(&lock) }
        return try body()
    }
}

/// Per-chunk results written from concurrent workers, each to its own slot.
private final class Partials: @unchecked Sendable {
    private var slots: [TopK?]
    private let lock = NSLock()

    init(count: Int) { slots = Array(repeating: nil, count: count) }

    func set(_ index: Int, _ top: TopK) {
        lock.lock()
        slots[index] = top
        lock.unlock()
    }

    var all: [TopK] { slots.compactMap { $0 } }
}

/// Keeps the highest-scoring `limit` rows seen, in a min-heap.
struct TopK {
    struct Entry { let row: Int; let score: Float }
    let limit: Int
    private(set) var entries: [Entry] = []

    init(limit: Int) {
        self.limit = limit
        entries.reserveCapacity(limit)
    }

    mutating func insert(row: Int, score: Float) {
        if entries.count < limit {
            entries.append(Entry(row: row, score: score))
            siftUp(entries.count - 1)
        } else if let smallest = entries.first, score > smallest.score {
            entries[0] = Entry(row: row, score: score)
            siftDown(0)
        }
    }

    var sorted: [Entry] { entries.sorted { $0.score > $1.score } }

    private mutating func siftUp(_ index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard entries[child].score < entries[parent].score else { return }
            entries.swapAt(child, parent)
            child = parent
        }
    }

    private mutating func siftDown(_ index: Int) {
        var parent = index
        while true {
            let left = 2 * parent + 1
            let right = left + 1
            var smallest = parent
            if left < entries.count, entries[left].score < entries[smallest].score { smallest = left }
            if right < entries.count, entries[right].score < entries[smallest].score { smallest = right }
            guard smallest != parent else { return }
            entries.swapAt(parent, smallest)
            parent = smallest
        }
    }
}
