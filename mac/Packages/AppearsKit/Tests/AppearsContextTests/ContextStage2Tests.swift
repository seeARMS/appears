import AppearsMessages
import Foundation
import Testing
@testable import AppearsContext

@Suite struct ContextStage2Tests {
    private let dana = MessageContacts.Person(id: "dana", name: "Dana Ruiz", addresses: ["(415) 555-0142", "dana@example.test"])
    private let joan = MessageContacts.Person(id: "joan", name: "Joan Lee", addresses: ["+14155550143"])

    @Test func sliceAroundCaretCapturesTailAndMiddleOfLargeDocument() {
        let prefix = String(repeating: "A", count: 12_000)
        let tail = "The final sentence at the bottom of a long note about the cabin wifi."
        let full = prefix + tail

        // Caret at the very end captures the tail within the 1,500-char default budget so it
        // fits inside both QueryBuilder.denseBudget (2,000) and DecisionFraming's active clip (1,500).
        let endSlice = ContextReader.sliceAroundCaret(full, caretUTF16: (full as NSString).length, budget: 1_500)
        #expect(endSlice.count <= 1_500)
        #expect(endSlice.contains("cabin wifi"))

        // Caret in the middle captures surrounding text on both sides.
        let middleMarker = "MARKER_IN_THE_MIDDLE"
        let doc = String(repeating: "X", count: 10_000) + middleMarker + String(repeating: "Y", count: 10_000)
        let caret = 10_000 + (middleMarker as NSString).length / 2
        let midSlice = ContextReader.sliceAroundCaret(doc, caretUTF16: caret, budget: 2_000)
        #expect(midSlice.count <= 2_000)
        #expect(midSlice.contains(middleMarker))
    }

    @Test func messageContactsMatchesFormattedPhonesUnnamedGroupsAndIdentifierFallback() {
        let oneOnOne = Chat(
            rowID: 12, guid: "chat-dana", identifier: "+14155550142", displayName: nil, service: "iMessage", style: 45,
            participants: [Handle(rowID: 1, address: "+14155550142", service: "iMessage")]
        )
        let unnamedGroup = Chat(
            rowID: 20, guid: "chat-group", identifier: "chat999", displayName: nil, service: "iMessage", style: 43,
            participants: [
                Handle(rowID: 1, address: "+14155550142", service: "iMessage"),
                Handle(rowID: 2, address: "+14155550143", service: "iMessage"),
            ]
        )
        // A 1:1 chat whose chat_handle_join is empty falls back to chat.identifier.
        let identifierOnly = Chat(
            rowID: 30, guid: "chat-id-only", identifier: "+14155550199", displayName: nil, service: "SMS", style: 45,
            participants: []
        )
        let directory = MessageContacts(people: [dana, joan], chats: [oneOnOne, unnamedGroup, identifierOnly])

        // Formatted phone title matches canonical key.
        #expect(directory.chatIDs(forWindowTitle: "(415) 555-0142") == [12])
        // "To:" prefix stripped.
        #expect(directory.chatIDs(forWindowTitle: "To: Dana Ruiz") == [12])
        // Unnamed group matches regardless of participant order or "&" separator.
        #expect(directory.chatIDs(forWindowTitle: "Dana Ruiz, Joan Lee") == [20])
        #expect(directory.chatIDs(forWindowTitle: "Joan Lee & Dana Ruiz") == [20])
        // Identifier fallback when participants list is empty.
        #expect(directory.chatIDs(forWindowTitle: "(415) 555-0199") == [30])
        // Bare app name and ambiguous first name stay empty.
        #expect(directory.chatIDs(forWindowTitle: "Messages").isEmpty)
        #expect(directory.chatIDs(forWindowTitle: "Dana").isEmpty)
    }
}
