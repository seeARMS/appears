import Foundation
import GRDB

/// Reads Apple Notes, read-only, from `NoteStore.sqlite` in Notes' group container. Needs
/// Full Disk Access (and, in the sandboxed engine, a read-only temporary exception).
///
/// Each note's body is a gzipped protobuf: NoteStoreProto.document (2) → note (3) → text (2).
/// Locked notes and notes marked for deletion are skipped.
public enum NotesReader {
    public struct Note: Sendable, Hashable {
        public let identifier: String
        public let title: String
        public let text: String
        public let created: Date
        public let modified: Date
    }

    public struct NoteMetadata: Sendable, Hashable {
        public let identifier: String
        public let title: String
        public let created: Date
        public let modified: Date
        public let dataLength: Int
    }

    public static var databaseURL: URL {
        URL(filePath: FileScanner.realHome)
            .appending(path: "Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
    }

    /// Whether the database can be opened (Full Disk Access granted).
    public static var isReadable: Bool {
        FileManager.default.isReadableFile(atPath: databaseURL.path)
            && (try? FileHandle(forReadingFrom: databaseURL).close()) != nil
    }

    private static func openQueue(at url: URL) throws -> DatabaseQueue {
        var config = Configuration()
        config.readonly = true
        config.label = "NoteStore"
        config.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.path, configuration: config)
    }

    private struct NoteSchema {
        let title: String
        let modified: String
        let created: String
        let join: String
        let filter: String
    }

    private static func schemaColumns(_ db: Database) throws -> NoteSchema? {
        let columns = Set(try db.columns(in: "ZICCLOUDSYNCINGOBJECT").map(\.name))
        func first(_ names: [String]) -> String? { names.first(where: columns.contains) }
        guard let title = first(["ZTITLE1", "ZTITLE"]) else { return nil }
        let modified = first(["ZMODIFICATIONDATE1", "ZMODIFICATIONDATE"]) ?? "NULL"
        let created = first(["ZCREATIONDATE3", "ZCREATIONDATE1", "ZCREATIONDATE"]) ?? "NULL"
        var filters: [String] = []
        if let locked = first(["ZISPASSWORDPROTECTED"]) {
            filters.append("AND COALESCE(n.\(locked), 0) = 0")
        }
        if let deleted = first(["ZMARKEDFORDELETION"]) {
            filters.append("AND COALESCE(n.\(deleted), 0) = 0")
        }
        var join = ""
        if columns.contains("ZFOLDER") {
            let hasFolderType = columns.contains("ZFOLDERTYPE")
            let hasFolderTitle = columns.contains("ZTITLE2")
            if hasFolderType || hasFolderTitle {
                join = "LEFT JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = n.ZFOLDER"
                if hasFolderType { filters.append("AND COALESCE(f.ZFOLDERTYPE, 0) != 1") }
                if hasFolderTitle { filters.append("AND COALESCE(f.ZTITLE2, '') != 'Recently Deleted'") }
            }
        }
        return NoteSchema(title: title, modified: modified, created: created, join: join, filter: filters.joined(separator: " "))
    }

    /// Lightweight metadata scan without loading or gunzipping note blobs.
    public static func readMetadata(from url: URL = databaseURL) throws -> [NoteMetadata] {
        let queue = try openQueue(at: url)
        return try queue.read { db in
            guard let s = try schemaColumns(db) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT n.ZIDENTIFIER AS identifier, n.\(s.title) AS title, n.\(s.modified) AS modified,
                       n.\(s.created) AS created, length(d.ZDATA) AS data_length
                FROM ZICCLOUDSYNCINGOBJECT n JOIN ZICNOTEDATA d ON d.ZNOTE = n.Z_PK \(s.join)
                WHERE n.\(s.title) IS NOT NULL AND d.ZDATA IS NOT NULL \(s.filter)
                """)
            let reference = Date(timeIntervalSinceReferenceDate: 0)
            return rows.compactMap { row -> NoteMetadata? in
                guard let identifier = row["identifier"] as String? else { return nil }
                return NoteMetadata(
                    identifier: identifier,
                    title: row["title"] ?? "Untitled",
                    created: (row["created"] as Double?).map { Date(timeIntervalSinceReferenceDate: $0) } ?? reference,
                    modified: (row["modified"] as Double?).map { Date(timeIntervalSinceReferenceDate: $0) } ?? reference,
                    dataLength: row["data_length"] ?? 0
                )
            }
        }
    }

    /// Reads and decompresses only the requested note identifiers.
    public static func read(identifiers: Set<String>, from url: URL = databaseURL) throws -> [Note] {
        guard !identifiers.isEmpty else { return [] }
        let queue = try openQueue(at: url)
        return try queue.read { db in
            guard let s = try schemaColumns(db) else { return [] }
            let reference = Date(timeIntervalSinceReferenceDate: 0)
            var notes: [Note] = []
            for chunk in Array(identifiers).chunked(400) {
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT n.ZIDENTIFIER AS identifier, n.\(s.title) AS title, n.\(s.modified) AS modified,
                           n.\(s.created) AS created, d.ZDATA AS data
                    FROM ZICCLOUDSYNCINGOBJECT n JOIN ZICNOTEDATA d ON d.ZNOTE = n.Z_PK \(s.join)
                    WHERE n.ZIDENTIFIER IN (\(marks))
                      AND n.\(s.title) IS NOT NULL AND d.ZDATA IS NOT NULL \(s.filter)
                    """, arguments: StatementArguments(Array(chunk)))
                for row in rows {
                    guard let identifier = row["identifier"] as String?, let data = row["data"] as Data?,
                          let text = noteText(data) else { continue }
                    notes.append(Note(
                        identifier: identifier, title: row["title"] ?? "Untitled", text: text,
                        created: (row["created"] as Double?).map { Date(timeIntervalSinceReferenceDate: $0) } ?? reference,
                        modified: (row["modified"] as Double?).map { Date(timeIntervalSinceReferenceDate: $0) } ?? reference
                    ))
                }
            }
            return notes
        }
    }

    public static func read(from url: URL = databaseURL) throws -> [Note] {
        let queue = try openQueue(at: url)
        return try queue.read { db in
            guard let s = try schemaColumns(db) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT n.ZIDENTIFIER AS identifier, n.\(s.title) AS title, n.\(s.modified) AS modified,
                       n.\(s.created) AS created, d.ZDATA AS data
                FROM ZICCLOUDSYNCINGOBJECT n JOIN ZICNOTEDATA d ON d.ZNOTE = n.Z_PK \(s.join)
                WHERE n.\(s.title) IS NOT NULL AND d.ZDATA IS NOT NULL \(s.filter)
                """)
            return rows.compactMap { row -> Note? in
                guard let identifier = row["identifier"] as String?, let data = row["data"] as Data?,
                      let text = noteText(data) else { return nil }
                let reference = Date(timeIntervalSinceReferenceDate: 0)
                return Note(
                    identifier: identifier, title: row["title"] ?? "Untitled", text: text,
                    created: (row["created"] as Double?).map { Date(timeIntervalSinceReferenceDate: $0) } ?? reference,
                    modified: (row["modified"] as Double?).map { Date(timeIntervalSinceReferenceDate: $0) } ?? reference
                )
            }
        }
    }

    /// The plain text of a note body (gzipped protobuf).
    public static func noteText(_ data: Data) -> String? {
        guard let raw = gunzip(data) ?? (data.first == 0x08 || data.first == 0x12 ? data : nil),
              let document = Protobuf.field(2, in: raw),
              let note = Protobuf.field(3, in: document),
              let text = Protobuf.field(2, in: note) else { return nil }
        return String(data: text, encoding: .utf8)?
            .replacingOccurrences(of: "\u{FFFC}", with: "")  // attachment placeholders
    }

    /// Decompresses gzip with Foundation's raw-DEFLATE decoder, after skipping the header.
    public static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0, bytes.count > index + 2 {  // FEXTRA
            index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
        }
        if flags & 0x08 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }  // FNAME
        if flags & 0x10 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }  // FCOMMENT
        if flags & 0x02 != 0 { index += 2 }  // FHCRC
        guard index < bytes.count - 8 else { return nil }
        let deflated = Data(bytes[index..<(bytes.count - 8)])
        return try? (deflated as NSData).decompressed(using: .zlib) as Data
    }
}

/// Just enough protobuf to walk to a length-delimited field.
enum Protobuf {
    /// The first length-delimited field with this number at the top level of `data`.
    static func field(_ number: Int, in data: Data) -> Data? {
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            guard let key = varint(bytes, &index) else { return nil }
            let fieldNumber = Int(key >> 3)
            switch key & 7 {
            case 0: guard varint(bytes, &index) != nil else { return nil }
            case 1: index += 8
            case 5: index += 4
            case 2:
                guard let length = varint(bytes, &index), index + Int(length) <= bytes.count else { return nil }
                if fieldNumber == number { return Data(bytes[index..<(index + Int(length))]) }
                index += Int(length)
            default: return nil
            }
        }
        return nil
    }

    static func varint(_ bytes: [UInt8], _ index: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count, shift < 64 {
            let byte = bytes[index]
            index += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }
}
