import AppearsMessages
import CoreGraphics
import Foundation
import GRDB
import Testing
@testable import AppearsCore

@Suite struct QualityStage2Tests {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "appears-stage2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeCGImage(width: Int, height: Int) throws -> CGImage {
        let pixels = Data(repeating: 127, count: width * height * 4)
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private func noteProto(_ text: String) -> Data {
        func field(_ number: UInt8, _ payload: [UInt8]) -> [UInt8] {
            var out: [UInt8] = [number << 3 | 2]
            var n = payload.count
            while n >= 0x80 {
                out.append(UInt8((n & 0x7f) | 0x80))
                n >>= 7
            }
            out.append(UInt8(n))
            out.append(contentsOf: payload)
            return out
        }
        let body = Array(text.utf8)
        return Data(field(2, [0x08, 0x01] + field(3, [0x08, 0x00] + field(2, body))))
    }

    @Test func chatIDColumnMigrationBackfillsAndUsesIndex() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "index.sqlite")
        let store = try IndexStore(url: url)
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        for i: Int64 in 1...10 {
            let chatID: Int64 = i <= 5 ? 77 : 88
            let item = Item(
                source: .messages, path: "messages:\(i)", kind: .message, title: "Chat \(chatID)",
                size: 20, created: date.addingTimeInterval(Double(i * 60)),
                modified: date.addingTimeInterval(Double(i * 60)), lastUsed: nil,
                message: MessageReference(rowID: i, guid: "guid-\(i)", chatID: chatID, conversationURL: nil)
            )
            let (id, _) = try store.record(item, signature: "sig-\(i)")
            _ = try store.replaceUnits(itemID: id, title: item.title, units: [
                (AppearsCore.Unit(kind: .text, locator: .whole, text: "Cedar Point invoice update \(i)"), [1, 0, 0]),
            ])
        }

        // Verify messageNeighbours range-scans item_message_chat_modified on (chat_id, modified).
        let dbQueue = try DatabaseQueue(path: url.path)
        let neighbourPlan = try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                EXPLAIN QUERY PLAN
                SELECT item.id FROM item JOIN unit ON unit.item_id = item.id
                WHERE item.source = 'messages' AND item.kind = 'message' AND item.never_show = 0
                  AND item.chat_id = 77 AND item.modified BETWEEN 1700000000 AND 1700086400 AND unit.kind = 0
                ORDER BY abs(item.modified - 1700000300) LIMIT 40
                """).compactMap { $0["detail"] as String? }.joined(separator: "\n")
        }
        #expect(neighbourPlan.contains("item_message_chat_modified (chat_id=? AND modified>? AND modified<?)"),
                "Expected item_message_chat_modified range scan in plan:\n\(neighbourPlan)")

        // Verify queries still return exact scoped results and neighbours.
        let scoped = try store.messageHits("\"cedar\"", chatIDs: [77], limit: 10, newestFirst: true)
        #expect(scoped.count == 5)
        let anchor = try #require(try store.item(path: "messages:3"))
        let neighbours = try store.messageNeighbours(of: anchor)
        #expect(neighbours.allSatisfy { $0.0.message?.chatID == 77 })
        #expect(neighbours.count == 5)

        // Verify v8-chat-id migration backfills chat_id on a legacy pre-v8 database that lacked the column,
        // and v9-extractor-refresh selectively re-queues only rows affected by the relaxed Stage 2 thresholds.
        let legacyURL = folder.appending(path: "legacy.sqlite")
        _ = try IndexStore(url: legacyURL)
        let legacyQueue = try DatabaseQueue(path: legacyURL.path)
        try legacyQueue.write { db in
            try db.execute(sql: """
                DROP INDEX IF EXISTS item_message_chat_created;
                DROP INDEX IF EXISTS item_message_chat_modified;
                ALTER TABLE item DROP COLUMN chat_id;
                DELETE FROM grdb_migrations WHERE identifier IN ('v8-chat-id', 'v9-extractor-refresh');
                """)
            let refJSON = try JSONEncoder().encode(MessageReference(rowID: 99, guid: "legacy-guid", chatID: 4242, conversationURL: nil))
            try db.execute(
                sql: """
                INSERT INTO item (source, path, kind, title, size, created, modified, metadata_only, signature, state, never_show, message)
                VALUES ('messages', 'messages:99', 'message', 'Legacy Chat', 16, 1700000100, 1700000100, 0, 'legacy-sig', 1, 0, ?)
                """,
                arguments: [refJSON]
            )
            let itemID = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO unit (item_id, kind, locator, text, vector) VALUES (?, 0, 'whole', 'Legacy backfilled cedar notice', ?)",
                arguments: [itemID, Data([0, 0, 0, 0])]
            )
            let unitID = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO unit_fts (rowid, text, title) VALUES (?, 'Legacy backfilled cedar notice', 'Legacy Chat')",
                arguments: [unitID]
            )

            // Seed pre-upgrade files to verify v9-extractor-refresh selectivity:
            // 1. Failed cropped screenshot (state=2) -> re-queued (state=0)
            try db.execute(sql: "INSERT INTO item (source, path, kind, title, size, created, modified, metadata_only, signature, state) VALUES ('file', '/demo/crop.png', 'image', 'crop.png', 100, 1, 1, 0, 's1', 2)")
            // 2. Indexed photo with 18-char OCR on image unit and no text unit -> re-queued (state=0)
            try db.execute(sql: "INSERT INTO item (source, path, kind, title, size, created, modified, metadata_only, signature, state) VALUES ('file', '/demo/wifi.jpg', 'image', 'wifi.jpg', 100, 1, 1, 0, 's2', 1)")
            let wifiID = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO unit (item_id, kind, locator, text, vector) VALUES (?, 1, 'whole', 'WiFi: trout-meadow', ?)", arguments: [wifiID, Data([0, 0, 0, 0])])
            // 3. Indexed sunset photo with empty OCR -> stays indexed (state=1)
            try db.execute(sql: "INSERT INTO item (source, path, kind, title, size, created, modified, metadata_only, signature, state) VALUES ('file', '/demo/sunset.jpg', 'image', 'sunset.jpg', 100, 1, 1, 0, 's3', 1)")
            let sunsetID = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO unit (item_id, kind, locator, text, vector) VALUES (?, 1, 'whole', '', ?)", arguments: [sunsetID, Data([0, 0, 0, 0])])
            // 4. Metadata-only fallback receipt (locator='whole') -> re-queued (state=0)
            try db.execute(sql: "INSERT INTO item (source, path, kind, title, size, created, modified, metadata_only, signature, state) VALUES ('file', '/demo/receipt.txt', 'document', 'receipt.txt', 100, 1, 1, 0, 's4', 1)")
            let receiptID = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO unit (item_id, kind, locator, text, vector) VALUES (?, 0, 'whole', 'receipt.txt in demo', ?)", arguments: [receiptID, Data([0, 0, 0, 0])])
            // 5. Normal chunked document (locator='chunk:0') -> stays indexed (state=1)
            try db.execute(sql: "INSERT INTO item (source, path, kind, title, size, created, modified, metadata_only, signature, state) VALUES ('file', '/demo/notes.md', 'document', 'notes.md', 100, 1, 1, 0, 's5', 1)")
            let notesID = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO unit (item_id, kind, locator, text, vector) VALUES (?, 0, 'chunk:0', 'Normal prose document', ?)", arguments: [notesID, Data([0, 0, 0, 0])])
        }
        let migrated = try IndexStore(url: legacyURL)
        let backfilledChatID: Int64? = try legacyQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT chat_id FROM item WHERE path = 'messages:99'")
        }
        #expect(backfilledChatID == 4242)
        let migratedHits = try migrated.messageHits("\"backfilled\"", chatIDs: [4242], limit: 5, newestFirst: true)
        #expect(migratedHits.count == 1)

        let states: [String: Int] = try legacyQueue.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT path, state FROM item WHERE source = 'file'").map {
                ($0["path"] as String, $0["state"] as Int)
            })
        }
        #expect(states["/demo/crop.png"] == 0)
        #expect(states["/demo/wifi.jpg"] == 0)
        #expect(states["/demo/receipt.txt"] == 0)
        #expect(states["/demo/sunset.jpg"] == 1)
        #expect(states["/demo/notes.md"] == 1)
    }

    @Test func topIDFQueryExcludesConversationalFillersAndAbsentTerms() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try IndexStore(url: folder.appending(path: "index.sqlite"))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<20 {
            let item = Item(source: .messages, path: "messages:\(i)", kind: .message, title: "Chat",
                            size: 10, created: date, modified: date, lastUsed: nil)
            let (id, _) = try store.record(item, signature: "s\(i)")
            let text = i == 0 ? "Just like not get cedar point bill waived" : "Just like not get back time sure okay"
            _ = try store.replaceUnits(itemID: id, title: "Chat", units: [(AppearsCore.Unit(kind: .text, locator: .whole, text: text), [1, 0])])
        }
        // Include 6+ terms absent from the index (df == 0); they must not crowd out indexed terms.
        let lexical = try LexicalTerms("alphaone betatwo gammathree deltafour epsilonfive zetasix just like not cedar bill", store: store)
        #expect(lexical.terms.contains("not"))
        #expect(!lexical.topIDFQuery.contains("\"just\""))
        #expect(!lexical.topIDFQuery.contains("\"like\""))
        #expect(!lexical.topIDFQuery.contains("\"not\""))
        #expect(!lexical.topIDFQuery.contains("\"alphaone\""))
        #expect(lexical.topIDFQuery.contains("\"cedar\""))
        #expect(lexical.topIDFQuery.contains("\"bill\""))
    }

    @Test func queryBuilderCleanPreservesForwardedVisibleTextButNotEmptyReplyCompose() {
        // Substantive new reply still drops the quoted thread underneath.
        let reply = "Sounds good, Thursday works.\n\nOn Mon, Oct 13, 2026 at 9:14 AM Dana Ruiz wrote:\n> Can we meet?"
        #expect(QueryBuilder.clean(reply) == "Sounds good, Thursday works.")

        // Both a short reply ("Thanks!") AND a completely blank reply compose box above an
        // "On ... wrote:" block must drop the quoted thread so old email never becomes active draft text.
        let shortReply = "Thanks!\n\nOn Mon, Oct 13, 2026 at 9:14 AM Dana Ruiz wrote:\n> Can you resend the permit?"
        #expect(QueryBuilder.clean(shortReply) == "Thanks!")
        #expect(!RetrievalPlan(ContextSnapshot(appName: "Mail", focusedText: shortReply)).hasActiveText)

        let blankReply = "\n\nOn Mon, Oct 13, 2026 at 9:14 AM Dana Ruiz wrote:\n> Can you resend the permit?"
        #expect(QueryBuilder.clean(blankReply).isEmpty)
        #expect(!RetrievalPlan(ContextSnapshot(appName: "Mail", focusedText: blankReply)).hasActiveText)

        // Forwarded email in visible reading text (allowQuotedFallback: true) reads the unquoted body.
        let forwarded = """
        ---------- Forwarded message ---------
        > Please bring the kitchen remodel permit to Thursday's inspection.
        > Permit number BLD-2024-0457.
        --
        Signature ignored
        """
        let cleaned = QueryBuilder.clean(forwarded, allowQuotedFallback: true)
        #expect(cleaned.contains("kitchen remodel permit"))
        #expect(cleaned.contains("BLD-2024-0457"))
        #expect(!cleaned.contains("Forwarded message"))
        #expect(!cleaned.contains("Signature ignored"))
        #expect(!cleaned.contains(">"))
    }

    @Test func queryBuilderCleanTitleStripsChromeProfilesAndCommonApps() {
        #expect(QueryBuilder.cleanTitle("Re: Kitchen quote - Google Chrome - Personal", app: "Google Chrome") == "Re: Kitchen quote")
        #expect(QueryBuilder.cleanTitle("Docs - Google Chrome - Work", app: "Google Chrome") == "Docs")
        #expect(QueryBuilder.cleanTitle("Travel Itinerary — Arc", app: "Arc") == "Travel Itinerary")
        #expect(QueryBuilder.cleanTitle("Insurance Portal - Brave", app: "Brave") == "Insurance Portal")
        #expect(QueryBuilder.cleanTitle("general | Slack", app: "Slack") == "general")
        #expect(QueryBuilder.cleanTitle("Q3 Roadmap – Notion", app: "Notion") == "Q3 Roadmap")
        #expect(QueryBuilder.cleanTitle("Billing - Microsoft Edge", app: "Microsoft Edge") == "Billing")
    }

    @Test func queryBuilderIdentifiersFindsLowercasePrefixesAndBookingCodes() {
        let ids = QueryBuilder.identifiers(in: "Check inv-4821, ref#9012, confirmation X7K9M2, booking AB49CD in 2025 for Q3.")
        #expect(ids.contains("inv-4821"))
        #expect(ids.contains("ref#9012"))
        #expect(ids.contains("X7K9M2"))
        #expect(ids.contains("AB49CD"))
        #expect(!ids.contains("2025"))
        #expect(!ids.contains("Q3"))
    }

    @Test func chatDatabasePrefersAttributedBodyForEditedMessages() throws {
        let fixture = try MessageFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let sent = fixture.old.addingTimeInterval(3_600)
        let edited = sent.addingTimeInterval(120)
        let updatedBody = MessageFixture.body("We only owe $845 after the waiver.")
        try fixture.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO message (ROWID, guid, text, attributedBody, handle_id, is_from_me, date, date_edited, service)
                VALUES (777, 'edited-msg', 'Stale pre-edit text', ?, 1, 0, ?, ?, 'iMessage')
                """,
                arguments: [updatedBody, AppleDate.chatDBValue(from: sent), AppleDate.chatDBValue(from: edited)]
            )
            try db.execute(
                sql: "INSERT INTO chat_message_join VALUES (1, 777, ?)",
                arguments: [AppleDate.chatDBValue(from: sent)]
            )
        }
        let message = try #require(try ChatDatabase(url: fixture.url).message(rowID: 777))
        #expect(message.text == "We only owe $845 after the waiver.")
        #expect(message.editedAt != nil)
    }

    @Test func notesReaderExcludesRecentlyDeletedFolder() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let dbURL = folder.appending(path: "NoteStore.sqlite")
        let queue = try DatabaseQueue(path: dbURL.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE ZICCLOUDSYNCINGOBJECT (
                    Z_PK INTEGER PRIMARY KEY,
                    ZIDENTIFIER TEXT,
                    ZTITLE1 TEXT,
                    ZTITLE2 TEXT,
                    ZFOLDER INTEGER,
                    ZFOLDERTYPE INTEGER,
                    ZMODIFICATIONDATE1 REAL,
                    ZCREATIONDATE3 REAL,
                    ZISPASSWORDPROTECTED INTEGER DEFAULT 0,
                    ZMARKEDFORDELETION INTEGER DEFAULT 0
                );
                CREATE TABLE ZICNOTEDATA (
                    Z_PK INTEGER PRIMARY KEY,
                    ZNOTE INTEGER,
                    ZDATA BLOB
                );
                """)
            // Folders: 1 = normal, 2 = trash by ZFOLDERTYPE=1, 3 = trash by ZTITLE2='Recently Deleted'
            try db.execute(sql: "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, ZTITLE2, ZFOLDERTYPE) VALUES (1, 'Notes', 0)")
            try db.execute(sql: "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, ZTITLE2, ZFOLDERTYPE) VALUES (2, 'Trash', 1)")
            try db.execute(sql: "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, ZTITLE2, ZFOLDERTYPE) VALUES (3, 'Recently Deleted', 0)")

            let entries: [(Int, String, String, Int?)] = [
                (10, "note-active", "Active Note", 1),
                (11, "note-unfiled", "Unfiled Note", nil),
                (12, "note-trash-type", "Deleted By Type", 2),
                (13, "note-trash-name", "Deleted By Name", 3),
            ]
            for (pk, id, title, folderPK) in entries {
                try db.execute(
                    sql: "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, ZIDENTIFIER, ZTITLE1, ZFOLDER, ZMODIFICATIONDATE1, ZCREATIONDATE3) VALUES (?, ?, ?, ?, 100, 100)",
                    arguments: [pk, id, title, folderPK]
                )
                try db.execute(
                    sql: "INSERT INTO ZICNOTEDATA (ZNOTE, ZDATA) VALUES (?, ?)",
                    arguments: [pk, noteProto("Body for \(title)")]
                )
            }
        }

        let metaIDs = Set(try NotesReader.readMetadata(from: dbURL).map(\.identifier))
        #expect(metaIDs == ["note-active", "note-unfiled"])

        let allIDs = Set(try NotesReader.read(from: dbURL).map(\.identifier))
        #expect(allIDs == ["note-active", "note-unfiled"])

        let targetedIDs = Set(try NotesReader.read(identifiers: ["note-active", "note-trash-type", "note-trash-name"], from: dbURL).map(\.identifier))
        #expect(targetedIDs == ["note-active"])
    }

    @Test func extractorAcceptsCroppedScreenshotsAndItemizedReceipts() throws {
        // Cropped confirmation/password banner (200x56) is worth indexing; tiny 64x64 icon is not.
        #expect(Extractor.isWorthIndexing(try makeCGImage(width: 200, height: 56)))
        #expect(!Extractor.isWorthIndexing(try makeCGImage(width: 64, height: 64)))
        #expect(!Extractor.isWorthIndexing(try makeCGImage(width: 150, height: 100)))

        // Itemized receipt (~42% letters) is NOT dropped as data, whereas numeric CSV still is.
        let receipt = String(repeating: "03/14 SKU-4821 Quartz Tile 12x24 $145.00\n", count: 8)
        #expect(!Extractor.looksLikeData(receipt))
        let csv = String(repeating: "2024-01-02,131.2,133.9,130.1,132.5,10293\n", count: 40)
        #expect(Extractor.looksLikeData(csv))
    }

    @Test func passageRevalidationToleratesSubMillisecondDateDriftButRejectsRealEdits() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(PassageSelector.datesMatch(base, base.addingTimeInterval(5e-7)))
        #expect(PassageSelector.datesMatch(base, base.addingTimeInterval(-5e-6)))
        #expect(!PassageSelector.datesMatch(base, base.addingTimeInterval(1.0)))

        let fixture = try MessageFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let store = try IndexStore(url: fixture.folder.appending(path: "reval/index.sqlite"))
        let reader = MessagesReader(url: fixture.url)
        let message = try #require(try reader.database.message(rowID: 3))
        var entry = try #require(reader.entries(for: message, chat: nil, settings: SourceSettings()).first { $0.item.kind == .image })
        // Simulate sub-microsecond SQLite float64 epoch round-trip drift.
        entry.item.modified = entry.item.modified.addingTimeInterval(4e-7)
        let (id, _) = try store.record(entry.item, signature: entry.signature)
        _ = try store.replaceUnits(itemID: id, title: entry.item.title, units: [
            (AppearsCore.Unit(kind: .text, locator: .whole, text: "Door code 4417"), [1, 0, 0]),
        ])
        let storedItem = try #require(try store.item(path: entry.item.path))
        let storedUnit = try #require(try store.units(itemID: id).first?.unit)
        let suggestion = Suggestion(item: storedItem, unit: storedUnit, reason: "Related", snippet: "Door code 4417",
                                    score: 1, confidence: 0.9, features: Features(cosine: 0.9, daysSinceTouched: 1))

        let kept = try PassageSelector.revalidate([suggestion], store: store, messages: reader, excluded: [])
        #expect(kept.count == 1)

        // A real 1-second edit still invalidates the photo.
        var editedItem = storedItem
        editedItem.modified = storedItem.modified.addingTimeInterval(1.0)
        let editedSuggestion = Suggestion(item: editedItem, unit: storedUnit, reason: "Related", snippet: "Door code 4417",
                                          score: 1, confidence: 0.9, features: Features(cosine: 0.9, daysSinceTouched: 1))
        let dropped = try PassageSelector.revalidate([editedSuggestion], store: store, messages: reader, excluded: [])
        #expect(dropped.isEmpty)
    }

    @Test func discussionLinkRejectsBareSingleDigits() {
        #expect(DiscussionLink.references("Be there in 5 mins with 2 chairs").isEmpty)
        #expect(DiscussionLink.references("Cost was $5 and balance $85; order AB-123") == ["5", "85", "ab-123"])
        #expect(DiscussionLink.references("Version 3.5 or 42 units") == ["3.5", "42"])
    }

    @Test func matchedLineFindIsThreadSafeUnderConcurrentLoad() async {
        let question = Question(kinds: [.date, .phone, .address], words: ["service", "date", "phone"])
        let sample = "Eastshore Honda\nService date: August 14, 2023\nPhone: (415) 555-0142\nAddress: 2214 Alcatraz Ave, Oakland CA 94609"
        await withTaskGroup(of: String?.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    MatchedLine.find(in: sample, for: question, terms: ["honda"])?.text
                }
            }
            var count = 0
            for await line in group {
                #expect(line?.contains("August 14, 2023") == true)
                count += 1
            }
            #expect(count == 32)
        }
    }

    @Test func suggestionEvidencePrefersResolvedEvidenceTextAndFlagsLiveMessageBodies() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let item = Item(id: 1, source: .messages, path: "messages:1", kind: .message, title: "+14155550142",
                        size: 20, created: date, modified: date, lastUsed: nil)
        let unit = AppearsCore.Unit(id: 1, itemID: 1, kind: .text, locator: .whole, text: "+14155550142: Meet at 2pm")
        let indexedEvidence = PassageEvidence(text: "+14155550142: Meet at 2pm", sources: [
            .init(itemID: 1, unitID: 1, message: nil, modified: date, utf16Location: 0, utf16Length: 25),
        ], cosine: 0.9)
        #expect(!indexedEvidence.hasLiveMessageBody)
        let liveEvidence = PassageEvidence(text: "+14155550142: call this number", sources: [
            .init(itemID: 1, unitID: 1, message: MessageReference(rowID: 1, guid: "g", chatID: 1, conversationURL: nil),
                  modified: date, utf16Location: 0, utf16Length: 30),
        ], cosine: 0.9)
        #expect(liveEvidence.hasLiveMessageBody)
        let suggestion = Suggestion(item: item, unit: unit, reason: "Related · from Nov 2026", snippet: unit.text,
                                    score: 0.9, confidence: 0.9, features: Features(cosine: 0.9, daysSinceTouched: 1),
                                    evidence: indexedEvidence)
        let rendered = SuggestionEvidence(suggestion, terms: ["2pm"], evidenceText: "Dana Ruiz: Meet at 2pm")
        let full = rendered.segments.map(\.text).joined()
        #expect(full == "Dana Ruiz: Meet at 2pm")
        #expect(!full.contains("+14155550142"))
    }

    @Test func contextFingerprintIgnoresTimedTailJitterButDetectsDraftEdits() {
        let head = String(repeating: "Header line. ", count: 40)
        let a = ContextSnapshot(bundleID: "com.apple.MobileSMS", windowTitle: "Sam",
                                focusedText: "Draft start.", visibleText: head + "Tail cutoff A")
        let b = ContextSnapshot(bundleID: "com.apple.MobileSMS", windowTitle: "Sam",
                                focusedText: "Draft start.", visibleText: head + "Tail cutoff B")
        let edited = ContextSnapshot(bundleID: "com.apple.MobileSMS", windowTitle: "Sam",
                                     focusedText: "Draft start. New edit.", visibleText: head + "Tail cutoff A")
        #expect(a.fingerprint(salt: "salt") == b.fingerprint(salt: "salt"))
        #expect(a.fingerprint(salt: "salt") != edited.fingerprint(salt: "salt"))
    }

    @Test func decisionFramingIncludesVisibleContextOnlyForRecallIntentAndLabelsOtherConversations() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func candidate(_ id: Int64, chatID: Int64) -> Suggestion {
            let item = Item(
                id: id, source: .messages, path: "messages:\(id)", kind: .message, title: "Morgan Hale",
                size: 20, created: date, modified: date, lastUsed: nil,
                message: MessageReference(rowID: id, guid: "g-\(id)", chatID: chatID, conversationURL: nil)
            )
            let unit = AppearsCore.Unit(id: id, itemID: id, kind: .text, locator: .whole, text: "Message \(id)")
            return Suggestion(item: item, unit: unit, reason: "Related", snippet: unit.text,
                              score: 1, confidence: 0, features: Features(cosine: 0.8, daysSinceTouched: 1))
        }

        // Recall-intent draft includes recent visible context; open vs other chats are both labeled.
        let recallCtx = ContextSnapshot(appName: "Messages", windowTitle: "Sam",
                                        focusedText: "There is, what was the password again?",
                                        visibleText: "Sam: made it up to the cabin! is there wifi?")
        let recallPlan = RetrievalPlan(recallCtx)
        let recallQuery = QueryBuilder.build(recallPlan.primary)
        let recallReq = DecisionFraming.request(recallCtx, plan: recallPlan, query: recallQuery,
                                                candidates: [candidate(1, chatID: 10), candidate(2, chatID: 20)],
                                                openConversations: [10])
        #expect(recallReq.record.contains("made it up to the cabin"))
        #expect(recallReq.options[0].description.contains("in the open conversation"))
        #expect(recallReq.options[1].description.contains("in another conversation"))

        // Explicit selection never includes visible window text even if the selection has recall phrasing.
        let selCtx = ContextSnapshot(appName: "Messages", windowTitle: "Sam",
                                     selection: "what was the password again?",
                                     visibleText: "Sam: made it up to the cabin! is there wifi?")
        let selPlan = RetrievalPlan(selCtx)
        let selQuery = QueryBuilder.build(selPlan.primary)
        let selReq = DecisionFraming.request(selCtx, plan: selPlan, query: selQuery,
                                             candidates: [candidate(1, chatID: 10)], openConversations: [10])
        #expect(!selReq.record.contains("made it up to the cabin"))
    }

    /// Semantic-only embedder with passage refinement ENABLED where the contextual query
    /// (containing "ergonomic workstation") maps to axis [0, 1, 0], the generic primary draft
    /// maps to [1, 0, 0], and the target doc shares zero lexical tokens with title/visible/draft
    /// so FTS cannot rescue it and only contextual shortlist reservation + passage refinement finds it.
    private struct ContextualSemanticEmbedder: Embedder {
        let modelID = "contextual-semantic-test"
        let dimension = 3
        let supportsImages = false

        func embed(queries: [String]) async throws -> [[Float]] {
            queries.map { $0.contains("ergonomic workstation") ? [0, 1, 0] : [1, 0, 0] }
        }
        func embed(documents: [EmbeddingDocument]) async throws -> [[Float]] {
            documents.map { $0.text.contains("FW-88310") ? [0, 1, 0] : [1, 0, 0] }
        }
        func embed(images: [CGImage]) async throws -> [[Float]] { [] }
    }

    @Test func contextualDenseDiscoverySurvivesFullShortlistAndPassageRefinement() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try IndexStore(url: folder.appending(path: "index.sqlite"))
        let embedder = ContextualSemanticEmbedder()
        let vectors = VectorIndex(dimension: embedder.dimension)
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        // Seed 60 primary-matching filler docs (> 48 shortlist cap) plus 1 target doc with zero lexical overlap
        // and zero primary cosine (orthogonal [0, 1, 0] vs [1, 0, 0]).
        let files: [(String, String)] = [("order.txt", "Confirmation FW-88310 oak tabletop motor unit")] + (1...60).map {
            ("filler-\($0).txt", "Sure let me double check what we agreed on regarding project alpha \($0)")
        }
        for (name, text) in files {
            let item = Item(source: .file, path: folder.appending(path: name).path, kind: .document, title: name,
                            size: Int64(text.count), created: date, modified: date, lastUsed: nil)
            let (id, _) = try store.record(item, signature: name)
            let vec = try await embedder.embed(documents: [EmbeddingDocument(title: name, text: text)])[0]
            let added = try store.replaceUnits(itemID: id, title: name, units: [(AppearsCore.Unit(kind: .text, locator: .whole, text: text), vec)]).added
            for unit in added { vectors.upsert(id: unit.id, kind: .text, vector: vec) }
        }

        let decider = ScriptedDecider.picking("FW-88310", probability: 0.92)
        let recall = Recall(store: store, vectors: vectors, embedder: embedder, decider: decider)
        let ctx = ContextSnapshot(
            appName: "Mail",
            windowTitle: "Re: ergonomic workstation replacement - Google Chrome - Personal",
            focusedText: "Sure, let me double check what we agreed on.",
            visibleText: "Support: Please reply about your ergonomic workstation claim."
        )
        let response = try await recall.run(RecallRequest(context: ctx, trigger: .ambient, limit: 5))
        #expect(response.suggestions.first?.item.title == "order.txt")
        #expect(response.suggestions.first?.confidence == 0.92)
    }
}
