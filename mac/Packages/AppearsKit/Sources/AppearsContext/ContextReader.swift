import AppKit
import AppearsCore
import ApplicationServices

/// What the reader saw, plus what the app needs to decide whether to use it.
public struct CapturedContext: Sendable {
    public var snapshot: ContextSnapshot
    /// A private or incognito browser window.
    public var isPrivate: Bool
    /// A browser that can't say whether its window is private (Safari).
    public var privacyUnknown: Bool
    /// The focused field is a password field.
    public var isSecure: Bool
}

/// Reads the frontmost window through the Accessibility API: its title, the document it
/// shows, the field you're typing in, the selection, and its visible text, within a time and
/// size budget. Watches for changes with an `AXObserver` on the frontmost app.
///
/// Nothing it reads is stored. It's handed to the engine in memory and dropped.
@MainActor
public final class ContextReader {
    public enum Change { case context, textEdited, navigation }
    /// Called on the main thread whenever the frontmost app, window, focus, title, text or
    /// selection changes. Callers debounce.
    public var onChange: ((Change) -> Void)?

    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    private var observedField: AXUIElement?
    private var activationToken: NSObjectProtocol?
    private var enabledManualAccessibility: Set<pid_t> = []

    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that sends the user to Privacy & Security → Accessibility.
    @discardableResult
    public static func requestTrust() -> Bool {
        let key = "AXTrustedCheckOptionPrompt"
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    public func start() {
        guard activationToken == nil else { observeFrontmost(); return }
        activationToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.observeFrontmost()
                self?.onChange?(.navigation)
            }
        }
        observeFrontmost()
    }

    public func stop() {
        if let activationToken { NSWorkspace.shared.notificationCenter.removeObserver(activationToken) }
        detach()
    }

    // MARK: - Observing

    /// App-wide notifications only for window, focus, and title changes. Value and selection
    /// changes are subscribed solely on the focused editable element so ticking clocks, video
    /// progress bars, scrollbars, and streaming output in background panes never reset dwell.
    private static let appNotifications = [
        kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXFocusedUIElementChangedNotification, kAXTitleChangedNotification,
    ]

    private static let editableRoles: Set<String> = [
        kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole,
    ]

    private func observeFrontmost() {
        guard Self.isTrusted, let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier
        guard pid != observedPID, pid != getpid() else { return }
        detach()
        observedPID = pid
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.25)
        enableManualAccessibility(element, pid: pid)
        var created: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let reader = Unmanaged<ContextReader>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated {
                let name = notification as String
                let edited = name == kAXValueChangedNotification &&
                    reader.observedField.map { CFEqual(element, $0) } == true
                let navigation = [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
                                  kAXFocusedUIElementChangedNotification].contains(name)
                if navigation {
                    reader.observeFocusedField()
                }
                reader.onChange?(edited ? .textEdited : (navigation ? .navigation : .context))
            }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.appNotifications {
            AXObserverAddNotification(created, element, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
        observeFocusedField()
    }

    /// Value and selection notifications belong only to the focused element, and value changes
    /// are only observed on editable controls (never scrollbars, progress bars, or clocks).
    private func observeFocusedField() {
        guard let observer else { return }
        let app = AXUIElementCreateApplication(observedPID)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let focused: AXUIElement? = attribute(app, kAXFocusedUIElementAttribute)
        if let focused, let observedField, CFEqual(focused, observedField) { return }
        let allFieldNotifications = [kAXValueChangedNotification, kAXSelectedTextChangedNotification]
        if let observedField {
            for name in allFieldNotifications { AXObserverRemoveNotification(observer, observedField, name as CFString) }
        }
        observedField = focused
        if let focused {
            AXUIElementSetMessagingTimeout(focused, 0.15)
            let role: String = attribute(focused, kAXRoleAttribute) ?? ""
            let subrole: String = attribute(focused, kAXSubroleAttribute) ?? ""
            guard subrole != (kAXSecureTextFieldSubrole as String) else { return }
            var valueSettable = DarwinBoolean(false)
            let webEditable = role == "AXWebArea"
                && AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &valueSettable) == .success
                && valueSettable.boolValue
            let editable = Self.editableRoles.contains(role) || webEditable
                || attribute(focused, "AXEditableAncestor") as AXUIElement? != nil
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, focused, kAXSelectedTextChangedNotification as CFString, refcon)
            if editable {
                AXObserverAddNotification(observer, focused, kAXValueChangedNotification as CFString, refcon)
            }
        }
    }

    private func detach() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        observedField = nil
        observedPID = 0
    }

    /// Electron and Chromium apps build their accessibility tree only when asked.
    private func enableManualAccessibility(_ app: AXUIElement, pid: pid_t) {
        guard !enabledManualAccessibility.contains(pid) else { return }
        enabledManualAccessibility.insert(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    // MARK: - Reading

    /// Reads the frontmost window now. Nil if nothing is readable (no permission, no window,
    /// or Appears itself is frontmost).
    public func capture(includeBrowserURL: Bool = true) -> CapturedContext? {
        guard Self.isTrusted, let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        enableManualAccessibility(element, pid: app.processIdentifier)
        let bundleID = app.bundleIdentifier ?? ""
        var snapshot = ContextSnapshot(appName: app.localizedName ?? bundleID, bundleID: bundleID)

        let window: AXUIElement? = attribute(element, kAXFocusedWindowAttribute) ?? attribute(element, kAXMainWindowAttribute)
        if let window {
            AXUIElementSetMessagingTimeout(window, 0.15)
            snapshot.windowTitle = attribute(window, kAXTitleAttribute) ?? ""
            if let document: String = attribute(window, kAXDocumentAttribute), let url = URL(string: document), url.isFileURL {
                snapshot.documentPath = url.path
            }
        }

        var isSecure = false
        let focused: AXUIElement? = attribute(element, kAXFocusedUIElementAttribute)
        if let focused {
            AXUIElementSetMessagingTimeout(focused, 0.15)
            let role: String = attribute(focused, kAXRoleAttribute) ?? ""
            let subrole: String = attribute(focused, kAXSubroleAttribute) ?? ""
            isSecure = subrole == (kAXSecureTextFieldSubrole as String)
            if !isSecure {
                snapshot.selection = String((attribute(focused, kAXSelectedTextAttribute) ?? "").prefix(4_000))
                if Self.editableRoles.contains(role) || attribute(focused, "AXEditableAncestor") as AXUIElement? != nil {
                    snapshot.focusedText = Self.readFocusedText(focused, budget: 8_000)
                }
            }
        }

        if let window, !isSecure {
            var walk = TreeWalk(bundleID: bundleID)
            walk.collect(window, focused: focused)
            snapshot.visibleText = walk.text
            snapshot.recipients = walk.recipients
            if let url = walk.url { snapshot.url = url }
            if bundleID == "com.apple.MobileSMS",
               (snapshot.windowTitle.isEmpty || snapshot.windowTitle == "Messages"),
               let header = walk.conversationHeader {
                snapshot.windowTitle = header
            }
        }

        var isPrivate = false
        var privacyUnknown = false
        if includeBrowserURL, let browser = Browsers.kind(bundleID) {
            let reading = Browsers.read(browser, bundleID: bundleID)
            if let url = reading.url { snapshot.url = url }
            isPrivate = reading.isPrivate
            privacyUnknown = reading.privacyUnknown
            if browser == .firefox, snapshot.windowTitle.contains("Private Browsing") { isPrivate = true }
        }
        if isSecure {
            snapshot.selection = ""
            snapshot.focusedText = ""
        }
        snapshot.capturedAt = Date()
        return CapturedContext(snapshot: snapshot, isPrivate: isPrivate, privacyUnknown: privacyUnknown, isSecure: isSecure)
    }

    /// Reads up to `budget` characters around the user's caret in long editors so typing near
    /// the bottom of a large note, email, or document is never truncated off.
    static func readFocusedText(_ focused: AXUIElement, budget: Int = 8_000) -> String {
        if let total: Int = attribute(focused, kAXNumberOfCharactersAttribute), total > budget,
           let selectedRange = cfRangeAttribute(focused, kAXSelectedTextRangeAttribute) {
            let caret = max(0, min(total, selectedRange.location + selectedRange.length))
            let before = min(caret, (budget * 3) / 4)
            let start = max(0, min(caret - before, total - budget))
            let length = min(budget, total - start)
            if let slice = stringForRange(focused, location: start, length: length), !slice.isEmpty {
                return slice
            }
        }
        let value: String = attribute(focused, kAXValueAttribute) ?? ""
        guard value.count > budget else { return value }
        if let selectedRange = cfRangeAttribute(focused, kAXSelectedTextRangeAttribute) {
            return sliceAroundCaret(value, caretUTF16: selectedRange.location + selectedRange.length, budget: budget)
        }
        // Without caret metadata, keep the opening header and the trailing text where edits usually occur.
        let headCount = budget / 5
        let tailCount = budget - headCount - 1
        return String(value.prefix(headCount)) + "\n" + String(value.suffix(tailCount))
    }

    /// Pure helper for slicing a long string around a UTF-16 caret offset (unit-tested directly).
    nonisolated static func sliceAroundCaret(_ text: String, caretUTF16: Int, budget: Int) -> String {
        guard text.count > budget, budget > 0 else { return text }
        let ns = text as NSString
        let total = ns.length
        let caret = max(0, min(total, caretUTF16))
        let before = min(caret, (budget * 3) / 4)
        let start = max(0, min(caret - before, total - budget))
        let length = min(budget, total - start)
        let raw = ns.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: length))
        return ns.substring(with: raw)
    }

    /// The frontmost window's document, cheaply: for marking files you have open as recently used.
    public func frontmostDocumentPath() -> String? {
        guard Self.isTrusted, let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.1)
        guard let window: AXUIElement = attribute(element, kAXFocusedWindowAttribute),
              let document: String = attribute(window, kAXDocumentAttribute),
              let url = URL(string: document), url.isFileURL else { return nil }
        return url.path
    }
}

/// Hashable wrapper around `AXUIElement` using `CFHash`/`CFEqual` to deduplicate visited nodes.
private struct AXElementKey: Hashable {
    let element: AXUIElement
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
}

/// Collects a window's text within a node, time and character budget, prioritizing the focused
/// content pane before sidebars and skipping menus, toolbars, and secure fields.
struct TreeWalk {
    static let characterBudget = 8_000
    static let focusedPaneBudget = 6_000
    static let nodeBudget = 4_000
    static let timeBudget: TimeInterval = 0.06

    let bundleID: String
    var pieces: [String] = []
    var characters = 0
    var recipients: [String] = []
    var url: String?
    var conversationHeader: String?

    init(bundleID: String = "") { self.bundleID = bundleID }

    var text: String { pieces.joined(separator: "\n") }

    static let skippedRoles: Set<String> = ["AXMenuBar", "AXMenu", "AXToolbar", "AXScrollBar", "AXImage"]
    static let contentContainerRoles: Set<String> = ["AXWebArea", "AXScrollArea"]

    mutating func collect(_ root: AXUIElement, focused: AXUIElement? = nil) {
        let started = Date()
        var visitedCount = 0
        var visitedElements: Set<AXElementKey> = []
        var seen: Set<String> = []

        // Walk the focused content pane first so Slack/Notion/Chrome/Mail sidebars cannot
        // exhaust the 60 ms / 8,000-character budget before reaching the active document or thread.
        if let focused, let container = contentContainer(from: focused, stopAt: root) {
            walk(container, limit: Self.focusedPaneBudget, started: started,
                 visitedCount: &visitedCount, visitedElements: &visitedElements, seen: &seen)
        }
        walk(root, limit: Self.characterBudget, started: started,
             visitedCount: &visitedCount, visitedElements: &visitedElements, seen: &seen)
    }

    private func contentContainer(from focused: AXUIElement, stopAt root: AXUIElement) -> AXUIElement? {
        var cursor: AXUIElement? = focused
        var candidate: AXUIElement?
        for _ in 0..<12 {
            guard let current = cursor, !CFEqual(current, root) else { break }
            AXUIElementSetMessagingTimeout(current, 0.05)
            let role: String = attribute(current, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { return current }
            if Self.contentContainerRoles.contains(role), candidate == nil { candidate = current }
            cursor = attribute(current, kAXParentAttribute)
        }
        return candidate
    }

    private mutating func walk(_ start: AXUIElement, limit: Int, started: Date,
                               visitedCount: inout Int, visitedElements: inout Set<AXElementKey>,
                               seen: inout Set<String>) {
        var queue: [AXUIElement] = [start]
        var cursor = 0
        while cursor < queue.count, visitedCount < Self.nodeBudget, characters < limit {
            if Date().timeIntervalSince(started) > Self.timeBudget { break }
            let element = queue[cursor]
            cursor += 1
            guard visitedElements.insert(AXElementKey(element: element)).inserted else { continue }
            visitedCount += 1
            // Bound every AX IPC on this element before reading any attribute so a stalled
            // descendant cannot block synchronous main-actor capture past the time budget.
            AXUIElementSetMessagingTimeout(element, 0.05)
            let role: String = attribute(element, kAXRoleAttribute) ?? ""
            if Self.skippedRoles.contains(role) { continue }
            let subrole: String = attribute(element, kAXSubroleAttribute) ?? ""
            // Never read or descend into secure password fields (AXSecureTextField is a subrole).
            if subrole == (kAXSecureTextFieldSubrole as String) { continue }

            if role == "AXWebArea", url == nil, let link: URL = attribute(element, kAXURLAttribute) {
                url = link.absoluteString
            }
            if role == kAXStaticTextRole as String || role == kAXTextAreaRole as String || role == "AXHeading" {
                let value: String? = attribute(element, kAXValueAttribute)
                    ?? attribute(element, kAXTitleAttribute)
                    ?? attribute(element, kAXDescriptionAttribute)
                if let value { add(value, limit: limit, seen: &seen) }
            }
            if role == kAXTextFieldRole as String || role == "AXTokenField" {
                let label: String = (attribute(element, kAXDescriptionAttribute) ?? attribute(element, kAXTitleAttribute) ?? "").lowercased()
                let value: String = attribute(element, kAXValueAttribute) ?? ""
                if ["to:", "to", "cc:", "cc"].contains(label) {
                    let parsed = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    recipients += parsed
                    if bundleID == "com.apple.MobileSMS", conversationHeader == nil, !parsed.isEmpty {
                        conversationHeader = parsed.joined(separator: ", ")
                    }
                } else if subrole != (kAXSearchFieldSubrole as String), value.count >= 3 {
                    // Collect readable non-secure fields such as Mail Subject lines and issue titles.
                    add(value, limit: limit, seen: &seen)
                }
            }
            if bundleID == "com.apple.MobileSMS" {
                let desc: String = attribute(element, kAXDescriptionAttribute) ?? ""
                if conversationHeader == nil {
                    if desc.hasPrefix("Conversation with ") {
                        let name = String(desc.dropFirst("Conversation with ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty { conversationHeader = name }
                    } else if role == "AXHeading" || role == kAXButtonRole as String,
                              let title: String = attribute(element, kAXTitleAttribute),
                              desc.localizedCaseInsensitiveContains("recipient") || desc.localizedCaseInsensitiveContains("conversation") {
                        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty, trimmed != "Messages" { conversationHeader = trimmed }
                    }
                }
                // Modern Apple Messages puts bubble text in AXDescription on AXGroup / AXCell elements.
                if (role == kAXGroupRole as String || role == "AXCell"), desc.count >= 8,
                   !desc.hasPrefix("Conversation with ") {
                    add(desc, limit: limit, seen: &seen)
                }
            }
            // Fall back to kAXChildrenAttribute when kAXVisibleChildrenAttribute is nil OR empty.
            let visible: [AXUIElement]? = attribute(element, kAXVisibleChildrenAttribute)
            let children: [AXUIElement] = (visible?.isEmpty == false ? visible : nil)
                ?? attribute(element, kAXChildrenAttribute) ?? []
            queue.append(contentsOf: children.prefix(200))
        }
    }

    private mutating func add(_ value: String, limit: Int, seen: inout Set<String>) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !seen.contains(trimmed) else { return }
        seen.insert(trimmed)
        let room = limit - characters
        guard room > 0 else { return }
        let piece = String(trimmed.prefix(room))
        pieces.append(piece)
        characters += piece.count + 1
    }
}

/// Reads an accessibility attribute as a Swift type.
func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return nil }
    if T.self == AXUIElement.self, CFGetTypeID(value) == AXUIElementGetTypeID() { return (value as! T) }
    if T.self == [AXUIElement].self { return value as? [AXUIElement] as? T }
    if T.self == URL.self { return (value as? URL) as? T ?? (value as? String).flatMap(URL.init(string:)) as? T }
    return value as? T
}

private func cfRangeAttribute(_ element: AXUIElement, _ name: String) -> CFRange? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
          let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    let axValue = raw as! AXValue
    guard AXValueGetType(axValue) == .cfRange else { return nil }
    var range = CFRange()
    return AXValueGetValue(axValue, .cfRange, &range) ? range : nil
}

private func stringForRange(_ element: AXUIElement, location: Int, length: Int) -> String? {
    var range = CFRange(location: location, length: length)
    guard let axRange = AXValueCreate(.cfRange, &range) else { return nil }
    var raw: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(
        element, kAXStringForRangeParameterizedAttribute as CFString, axRange, &raw
    ) == .success else { return nil }
    return raw as? String
}
