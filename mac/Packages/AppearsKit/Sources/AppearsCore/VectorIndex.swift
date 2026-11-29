import Accelerate
import Foundation

/// Every unit's vector in memory, searched by brute force.
///
/// Vectors are stored in separate fixed-cap float16 slabs per `UnitKind`, so an image search
/// never touches text vectors and appending after a large startup load never triggers 2× array
/// doubling. Searches take a shared read lock, convert L2-sized float16 tiles with Accelerate's
/// NEON `vImageConvert_Planar16FtoPlanarF`, and multiply with AMX-accelerated `vDSP_mmul` across
/// cores using one reusable scratch tile per worker.
public final class VectorIndex: @unchecked Sendable {
    public let dimension: Int

    /// Rows per contiguous slab (exact multiple of `tileRows`, ~24 MiB per full 768-d slab).
    static let slabRows = 16_384

    private struct Bucket: Sendable {
        var ids: [Int64] = []
        var slabs: [[Float16]] = []

        mutating func reserveIDs(_ count: Int) {
            if count > ids.capacity { ids.reserveCapacity(count) }
        }

        mutating func append(id: Int64, halves: UnsafeBufferPointer<Float16>, dimension: Int, expectedTotalRows: Int? = nil) {
            let row = ids.count
            let slabIndex = row / VectorIndex.slabRows
            let slabCapacityElements = VectorIndex.slabRows * dimension
            if slabIndex == slabs.count {
                var slab: [Float16] = []
                if let expectedTotalRows {
                    let remaining = max(1, expectedTotalRows - slabIndex * VectorIndex.slabRows)
                    slab.reserveCapacity(min(VectorIndex.slabRows, remaining) * dimension)
                } else {
                    slab.reserveCapacity(min(VectorIndex.slabRows, 64) * dimension)
                }
                slabs.append(slab)
            }
            // Cap capacity growth at one slab so appending past startup never doubles a multi-GB buffer.
            if slabs[slabIndex].count + dimension > slabs[slabIndex].capacity {
                let currentRows = slabs[slabIndex].count / dimension
                let targetRows = min(VectorIndex.slabRows, max(64, max(currentRows + 1, currentRows * 2)))
                slabs[slabIndex].reserveCapacity(min(slabCapacityElements, targetRows * dimension))
            }
            slabs[slabIndex].append(contentsOf: halves)
            ids.append(id)
        }

        mutating func replace(row: Int, with halves: UnsafeBufferPointer<Float16>, dimension: Int) {
            let slabIndex = row / VectorIndex.slabRows
            let localOffset = (row % VectorIndex.slabRows) * dimension
            guard let source = halves.baseAddress else { return }
            slabs[slabIndex].withUnsafeMutableBufferPointer { dst in
                guard let base = dst.baseAddress else { return }
                base.advanced(by: localOffset).update(from: source, count: dimension)
            }
        }

        mutating func moveLastRow(to row: Int, dimension: Int) -> Int64? {
            let last = ids.count - 1
            let lastSlab = last / VectorIndex.slabRows
            let movedID: Int64?
            if row != last {
                let id = ids[last]
                ids[row] = id
                movedID = id
                let dstSlab = row / VectorIndex.slabRows
                let srcOffset = (last % VectorIndex.slabRows) * dimension
                let dstOffset = (row % VectorIndex.slabRows) * dimension
                if dstSlab == lastSlab {
                    slabs[dstSlab].withUnsafeMutableBufferPointer { buf in
                        guard let base = buf.baseAddress else { return }
                        base.advanced(by: dstOffset).update(from: base.advanced(by: srcOffset), count: dimension)
                    }
                } else {
                    slabs[lastSlab].withUnsafeBufferPointer { src in
                        slabs[dstSlab].withUnsafeMutableBufferPointer { dst in
                            guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                            dstBase.advanced(by: dstOffset).update(from: srcBase.advanced(by: srcOffset), count: dimension)
                        }
                    }
                }
            } else {
                movedID = nil
            }
            ids.removeLast()
            slabs[lastSlab].removeLast(dimension)
            if slabs[lastSlab].isEmpty {
                slabs.removeLast()
            }
            return movedID
        }

        var allocatedVectorElements: Int {
            slabs.reduce(0) { $0 + $1.capacity }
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

    /// Total `Float16` element capacity currently allocated across all vector slabs. For tests.
    var allocatedVectorElements: Int {
        lock.read { text.allocatedVectorElements + image.allocatedVectorElements }
    }

    /// Number of allocated vector slabs across both kinds. For tests.
    var slabCount: Int {
        lock.read { text.slabs.count + image.slabs.count }
    }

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

    /// Loads many vectors under one write lock with pre-reserved slabs and zero per-row allocations.
    func loadBulk(textCapacity: Int, imageCapacity: Int, _ body: ((Int64, UnitKind, UnsafeBufferPointer<Float16>) -> Void) throws -> Void) rethrows {
        try lock.write {
            if textCapacity > text.ids.count { text.reserveIDs(textCapacity + min(textCapacity, Self.slabRows)) }
            if imageCapacity > image.ids.count { image.reserveIDs(imageCapacity + min(imageCapacity, Self.slabRows)) }
            locations.reserveCapacity(max(locations.count, textCapacity + imageCapacity))
            try body { id, kind, halves in
                guard halves.count == dimension else { return }
                let expected = kind == .text ? textCapacity : imageCapacity
                upsertUnlocked(id: id, kind: kind, halves: halves, expectedTotalRows: expected)
            }
        }
    }

    private func upsertUnlocked(id: Int64, kind: UnitKind, halves: UnsafeBufferPointer<Float16>, expectedTotalRows: Int? = nil) {
        if let existing = locations[id] {
            if existing.kind == kind {
                switch kind {
                case .text: text.replace(row: existing.row, with: halves, dimension: dimension)
                case .image: image.replace(row: existing.row, with: halves, dimension: dimension)
                }
                return
            }
            removeUnlocked(id: id)
        }
        switch kind {
        case .text:
            locations[id] = (.text, text.ids.count)
            text.append(id: id, halves: halves, dimension: dimension, expectedTotalRows: expectedTotalRows)
        case .image:
            locations[id] = (.image, image.ids.count)
            image.append(id: id, halves: halves, dimension: dimension, expectedTotalRows: expectedTotalRows)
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
        case .text:
            if let movedID = text.moveLastRow(to: location.row, dimension: dimension) {
                locations[movedID] = (.text, location.row)
            }
        case .image:
            if let movedID = image.moveLastRow(to: location.row, dimension: dimension) {
                locations[movedID] = (.image, location.row)
            }
        }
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
                let slabIndex = location.row / Self.slabRows
                let localOffset = (location.row % Self.slabRows) * dim
                var floats = [Float](repeating: 0, count: dim)
                switch location.kind {
                case .text:
                    Self.convertRow(from: text.slabs[slabIndex], offset: localOffset, count: dim, into: &floats)
                case .image:
                    Self.convertRow(from: image.slabs[slabIndex], offset: localOffset, count: dim, into: &floats)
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

        let slabs = bucket.slabs
        let slabRows = Self.slabRows
        query.withUnsafeBufferPointer { queryPtr in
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
                            let slabIndex = row / slabRows
                            let slabStartRow = slabIndex * slabRows
                            let slabEnd = min(endRow, slabStartRow + slabRows)
                            slabs[slabIndex].withUnsafeBufferPointer { slabBuf in
                                guard let slabBase = slabBuf.baseAddress else { return }
                                while row < slabEnd {
                                    let localRow = row - slabStartRow
                                    let count = min(tileRows, slabEnd - row)
                                    let elementCount = count * dimension
                                    var srcImage = vImage_Buffer(
                                        data: UnsafeMutableRawPointer(mutating: slabBase.advanced(by: localRow * dimension)),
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
                    }
                }
                partials.set(worker, top)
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
