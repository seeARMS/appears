import CoreServices
import Foundation

/// What to index. By default: everything sensible in your home folder, plus Notes and Messages with local photos.
/// `includes` and `excludes` are for people who want control.
public struct SourceSettings: Sendable, Codable, Equatable {
    /// Extra folders, outside home or inside something the default rules skip (a git repo).
    public var includes: [String]
    /// Folders never indexed. Excluding one removes what's already indexed under it.
    public var excludes: [String]
    public var excludedKinds: Set<ItemKind>
    public var notes: Bool
    public var messages: Bool
    /// Demo mode: index this folder as if it were the home folder (the app's `-demo` argument).
    public var homeOverride: String?

    public init(includes: [String] = [], excludes: [String] = [], excludedKinds: Set<ItemKind> = [], notes: Bool = true, messages: Bool = true, homeOverride: String? = nil) {
        self.includes = includes
        self.excludes = excludes
        self.excludedKinds = excludedKinds
        self.notes = notes
        self.messages = messages
        self.homeOverride = homeOverride
    }

    // Keep existing Include/Exclude lists when upgrading preferences written before Messages.
    private enum CodingKeys: String, CodingKey { case includes, excludes, excludedKinds, notes, messages, homeOverride }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        includes = try values.decodeIfPresent([String].self, forKey: .includes) ?? []
        excludes = try values.decodeIfPresent([String].self, forKey: .excludes) ?? []
        excludedKinds = try values.decodeIfPresent(Set<ItemKind>.self, forKey: .excludedKinds) ?? []
        notes = try values.decodeIfPresent(Bool.self, forKey: .notes) ?? true
        messages = try values.decodeIfPresent(Bool.self, forKey: .messages) ?? true
        homeOverride = try values.decodeIfPresent(String.self, forKey: .homeOverride)
    }
}

/// A filesystem read that was skipped. Kept in memory for Sources, never logged publicly.
public struct FileScanIssue: Error, Sendable, Codable, Equatable {
    public var path: String
    public var permissionDenied: Bool

    init(path: String, error: any Error) {
        self.path = path
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        permissionDenied = (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoPermission.rawValue)
            || [error, underlying].compactMap { $0 }.contains {
                $0.domain == NSPOSIXErrorDomain && ($0.code == Int(EACCES) || $0.code == Int(EPERM))
            }
    }

    func contains(_ candidate: String) -> Bool {
        candidate == path || candidate.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }
}

struct FileScanResult: Sendable {
    var items: [Item]
    var issues: [FileScanIssue] = []
}

/// Finds the files worth indexing under the home folder and the included folders.
public struct FileScanner: Sendable {
    public let settings: SourceSettings
    public let home: String

    public init(settings: SourceSettings, home: String? = nil) {
        self.settings = settings
        self.home = home ?? settings.homeOverride ?? FileScanner.realHome
    }

    /// The user's real home folder. In the sandboxed engine `NSHomeDirectory()` is the
    /// container, so ask the password database instead.
    public static var realHome: String {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }

    public var roots: [String] {
        var roots = [home]
        for include in settings.includes where !roots.contains(include) { roots.append(include) }
        return roots
    }

    /// Folder names skipped anywhere: system and app data, code and build output, caches.
    static let skippedNames: Set<String> = [
        "Library", "Applications", "Music", "Movies", "node_modules", "bower_components", "DerivedData",
        "build", "Build", "dist", "target", "out", "venv", "env", "__pycache__", "site-packages", "Pods",
        "Carthage", "vendor", "go", "Caches", "cache", "tmp", "temp", "Logs", "logs",
        // More package managers and build systems.
        "jspm_packages", "elm-stuff", "_build", "deps", "obj", "bin", "third_party", "third-party",
        "coverage", "htmlcov", "__MACOSX", "bazel-out", "cmake-build-debug", "cmake-build-release",
    ]

    /// Boilerplate that ships with software, never something you wrote.
    static let skippedFileStems: Set<String> = [
        "license", "licence", "copying", "notice", "notices", "changelog", "changes", "history",
        "authors", "contributors", "third_party_notices", "thirdpartynotices", "code_of_conduct",
        "security", "contributing", "patents",
    ]

    /// Folders directly under home that hold app data rather than your files.
    static let skippedHomeChildren: Set<String> = ["Library", "Applications", "Public", "Music", "Movies"]

    /// Folders (relative to home) where coding agents keep their workspaces: thousands of
    /// generated notes and transcripts, not things you made. Include one to index it.
    static let skippedHomePaths: [String] = ["conductor", "Documents/Codex", "Documents/Claude", "Documents/Cursor"]

    /// Plain-text formats, for spotting data dumps.
    static let plainTextExtensions: Set<String> = ["txt", "md", "markdown", "html", "htm"]

    /// A folder with more plain-text files than this, directly inside it, is a data dump or an
    /// export (stock prices, logs, a scraped site), not notes you wrote. Its text files are skipped.
    static let dataFolderThreshold = 150

    public static let documentExtensions: Set<String> = ["txt", "md", "markdown", "rtf", "html", "htm", "docx", "doc", "odt"]
    public static let pdfExtensions: Set<String> = ["pdf"]
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "gif", "webp"]

    public static func kind(forExtension ext: String) -> ItemKind? {
        let ext = ext.lowercased()
        if documentExtensions.contains(ext) { return .document }
        if pdfExtensions.contains(ext) { return .pdf }
        if imageExtensions.contains(ext) { return .image }
        return nil
    }

    static func maxSize(_ kind: ItemKind) -> Int64 {
        switch kind {
        case .document: 10 << 20  // plain text is held to 2 MB in item(_:_:)
        case .pdf: 200 << 20
        case .image: 40 << 20
        case .note, .message: .max
        }
    }

    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .isPackageKey,
    ]

    /// Whether a path is inside an excluded folder.
    public func isExcluded(_ path: String) -> Bool {
        settings.excludes.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    private func isUnderInclude(_ path: String) -> Bool {
        settings.includes.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    /// Whether to descend into a folder.
    func shouldEnter(_ url: URL, isRoot: Bool, checkRepository: Bool = true) -> Bool {
        let path = url.path
        if isExcluded(path) { return false }
        if isRoot { return true }
        let name = url.lastPathComponent
        if name.hasPrefix(".") { return false }
        if url.deletingLastPathComponent().path == home, Self.skippedHomeChildren.contains(name) {
            return isUnderInclude(path)
        }
        if Self.skippedNames.contains(name), !isUnderInclude(path) { return false }
        if Self.skippedHomePaths.contains(where: { path == home + "/" + $0 }), !isUnderInclude(path) { return false }
        // Code checkouts are full of READMEs and docs that aren't "things you have";
        // include a repo explicitly to index it.
        if checkRepository, FileManager.default.fileExists(atPath: url.appending(path: ".git").path), !isUnderInclude(path) {
            return false
        }
        return true
    }

    /// Ignore directory noise from skipped trees, while allowing explicitly included roots.
    /// Rejects by cheap path/name rules first so FSEvents bursts in Library/node_modules/DerivedData
    /// don't hammer the filesystem with `.git` and `isPackage` syscalls.
    func shouldWatchFolder(_ path: String) -> Bool {
        guard !isExcluded(path) else { return false }
        var chain: [URL] = []
        var folder = URL(filePath: path)
        var reachedRoot = false
        while folder.path.count > 1 {
            if roots.contains(folder.path) { reachedRoot = true; break }
            if !shouldEnter(folder, isRoot: false, checkRepository: false) { return false }
            chain.append(folder)
            folder.deleteLastPathComponent()
        }
        guard reachedRoot else { return false }
        for ancestor in chain {
            if FileManager.default.fileExists(atPath: ancestor.appending(path: ".git").path), !isUnderInclude(ancestor.path) {
                return false
            }
            if (try? ancestor.resourceValues(forKeys: [.isPackageKey]).isPackage) == true { return false }
        }
        return true
    }

    /// Walks every root, or just the changed directories, with the same skip rules.
    @discardableResult
    public func scan(in directories: [String]? = nil, _ found: (Item) throws -> Void) throws -> [FileScanIssue] {
        var issues: [FileScanIssue] = []
        for root in directories ?? roots {
            try Task.checkCancellation()
            let rootURL = URL(filePath: root)
            guard shouldWatchFolder(root) else { continue }
            try walk(rootURL, preserveMissing: roots.contains(root), issues: &issues, found)
        }
        return issues
    }

    private func walk(_ folder: URL, preserveMissing: Bool = false, issues: inout [FileScanIssue], _ found: (Item) throws -> Void) throws {
        try Task.checkCancellation()
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: Self.keys, options: [.skipsHiddenFiles]
            )
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // A missing configured root may be an unplugged drive. Removing an Include
            // confirms removal; a missing descendant still reconciles as a deletion.
            if preserveMissing { issues.append(FileScanIssue(path: folder.path, error: error)) }
            return
        } catch {
            issues.append(FileScanIssue(path: folder.path, error: error))
            return
        }
        let skipText = isDataFolder(folder, children: children)
        for child in children {
            try Task.checkCancellation()
            // Reject excluded and generated trees before asking for their metadata.
            guard shouldEnter(child, isRoot: false, checkRepository: false) else { continue }
            let values: URLResourceValues
            do { values = try child.resourceValues(forKeys: Set(Self.keys)) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { continue }
            catch {
                issues.append(FileScanIssue(path: child.path, error: error))
                continue
            }
            if values.isDirectory == true {
                // Bundles (apps, Photos libraries, .rtfd, Pages documents) are skipped whole.
                if values.isPackage == true { continue }
                if shouldEnter(child, isRoot: false) { try walk(child, issues: &issues, found) }
            } else if values.isRegularFile == true, let item = item(child, values) {
                if skipText, Self.plainTextExtensions.contains(child.pathExtension.lowercased()) { continue }
                try found(item)
            }
        }
    }

    /// The item for one file, or nil if it isn't indexable.
    public func item(at url: URL) -> Item? {
        try? readItem(at: url)
    }

    /// Unlike `item(at:)`, distinguishes an unreadable path from a deleted or skipped one.
    /// Pass `dataFolderCache` across a batch of changed files to avoid enumerating the same parent
    /// directory once per file.
    func readItem(at url: URL, dataFolderCache: inout [String: Bool]) throws -> Item? {
        // File events include every compiler output and app data file. Reject paths we
        // would skip before asking FileProvider and the filesystem for their metadata.
        guard let kind = Self.kind(forExtension: url.pathExtension),
              !settings.excludedKinds.contains(kind), !isExcluded(url.path) else { return nil }
        var folder = url.deletingLastPathComponent()
        let parent = folder
        while folder.path.count > 1 {
            if roots.contains(folder.path) {
                if Self.plainTextExtensions.contains(url.pathExtension.lowercased()) {
                    let isData: Bool
                    if let cached = dataFolderCache[parent.path] {
                        isData = cached
                    } else if let siblings = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        isData = isDataFolder(parent, children: siblings)
                        dataFolderCache[parent.path] = isData
                    } else {
                        isData = false
                    }
                    if isData { return nil }
                }
                let values: URLResourceValues
                do { values = try url.resourceValues(forKeys: Set(Self.keys)) }
                catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    // A missing file is a deletion only if its configured root is still
                    // available. Otherwise an unplugged drive could lose its saved index.
                    guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                        throw FileScanIssue(path: folder.path, error: error)
                    }
                    return nil
                }
                guard values.isRegularFile == true else { return nil }
                return item(url, values)
            }
            if !shouldEnter(folder, isRoot: false) { return nil }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    func readItem(at url: URL) throws -> Item? {
        var cache: [String: Bool] = [:]
        return try readItem(at: url, dataFolderCache: &cache)
    }

    /// Whether a folder is a data dump: lots of plain-text files side by side.
    func isDataFolder(_ folder: URL, children: [URL]) -> Bool {
        guard !isUnderInclude(folder.path) else { return false }
        var count = 0
        for child in children where Self.plainTextExtensions.contains(child.pathExtension.lowercased()) {
            count += 1
            if count > Self.dataFolderThreshold { return true }
        }
        return false
    }

    private func item(_ url: URL, _ values: URLResourceValues) -> Item? {
        guard let kind = Self.kind(forExtension: url.pathExtension), !settings.excludedKinds.contains(kind) else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        if Self.skippedFileStems.contains(stem) || stem.hasPrefix("license") || stem.hasPrefix("changelog") { return nil }
        let size = Int64(values.fileSize ?? 0)
        guard size > 0, size <= Self.maxSize(kind) else { return nil }
        // Multi-megabyte plain text is a log or an export, not something you wrote.
        if Self.plainTextExtensions.contains(url.pathExtension.lowercased()), size > 2 << 20 { return nil }
        if isExcluded(url.path) { return nil }
        // An iCloud file that isn't on this Mac: reading it would download it.
        let notDownloaded = values.isUbiquitousItem == true
            && values.ubiquitousItemDownloadingStatus != nil
            && values.ubiquitousItemDownloadingStatus != .current
        return Item(
            source: .file, path: url.path, kind: kind, title: url.lastPathComponent, size: size,
            created: values.creationDate ?? .distantPast, modified: values.contentModificationDate ?? .distantPast,
            lastUsed: nil, metadataOnly: notDownloaded
        )
    }

    /// Size and modification date, so a changed file is re-indexed.
    public static func signature(_ item: Item) -> String {
        "\(item.size)-\(Int(item.modified.timeIntervalSince1970))-\(item.metadataOnly ? 1 : 0)"
    }
}

/// Spotlight's record of when you last opened a file.
public enum LastUsed {
    public static func date(path: String) -> Date? {
        guard let item = MDItemCreate(nil, path as CFString),
              let value = MDItemCopyAttribute(item, kMDItemLastUsedDate) else { return nil }
        return value as? Date
    }
}
