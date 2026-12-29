import AgentBridgeCore
import AppKit
import Observation

/// The `@…` being typed in front of the caret.
struct FileReferenceQuery: Equatable {
    /// From the `@` to the caret, in UTF-16 units.
    var range: NSRange
    /// What follows the `@`, without an opening quote.
    var text: String

    /// How far before the caret the `@` can be.
    private static let maximumLength = 1_024

    static func atCaret(in string: NSString, selection: NSRange) -> FileReferenceQuery? {
        guard selection.length == 0, selection.location != NSNotFound, selection.location <= string.length else { return nil }
        let caret = selection.location
        var start = max(0, caret - maximumLength)
        if start > 0 { start = string.rangeOfComposedCharacterSequence(at: start).location }
        let before = Array(string.substring(with: NSRange(location: start, length: caret - start)))
        var sawSpace = false
        for index in before.indices.reversed() {
            let character = before[index]
            if character.isNewline { return nil }
            if character == "@", FileReferenceSyntax.canBegin(after: index == 0 ? nil : before[index - 1]) {
                let typed = before[(index + 1)...]
                let length = String(before[index...]).utf16.count
                let range = NSRange(location: caret - length, length: length)
                if typed.first == "\"" {
                    let path = typed.dropFirst()
                    return path.contains("\"") ? nil : FileReferenceQuery(range: range, text: String(path))
                }
                return sawSpace ? nil : FileReferenceQuery(range: range, text: String(typed))
            }
            if character.isWhitespace { sawSpace = true }
        }
        return nil
    }
}

/// A session's files, prepared once for searching as the user types.
struct ProjectFileList: Sendable {
    private struct Entry: Sendable {
        let path: String
        let folded: [UInt8]
        let nameStart: Int
    }

    private let entries: [Entry]

    init(paths: [String]) {
        entries = paths.map { path in
            let folded = Self.folded(path)
            return Entry(path: path, folded: folded, nameStart: folded.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0)
        }
    }

    /// At most `limit` paths that contain `query`, ignoring case: file names that
    /// start with it, then file names and then paths that contain it, shorter first.
    func matches(_ query: String, limit: Int = 8) -> [String] {
        let needle = Self.folded(query)
        guard !needle.isEmpty else { return entries.prefix(limit).map(\.path) }
        var best: [(rank: Int, length: Int, path: String)] = []
        for entry in entries {
            guard let rank = Self.rank(entry, needle) else { continue }
            let candidate = (rank: rank, length: entry.folded.count, path: entry.path)
            guard best.count < limit || candidate < best[best.count - 1] else { continue }
            best.insert(candidate, at: best.firstIndex { candidate < $0 } ?? best.count)
            if best.count > limit { best.removeLast() }
        }
        return best.map(\.path)
    }

    private static func rank(_ entry: Entry, _ needle: [UInt8]) -> Int? {
        guard needle.count <= entry.folded.count else { return nil }
        return entry.folded.withUnsafeBytes { path in
            needle.withUnsafeBytes { needle in
                guard let start = path.baseAddress, let wanted = needle.baseAddress,
                      memmem(start, path.count, wanted, needle.count) != nil else { return nil }
                guard let found = memmem(start + entry.nameStart, path.count - entry.nameStart, wanted, needle.count) else { return 2 }
                return UnsafeRawPointer(found) == start + entry.nameStart ? 0 : 1
            }
        }
    }

    private static func folded(_ text: String) -> [UInt8] {
        Array(text.precomposedStringWithCanonicalMapping.lowercased().utf8)
    }
}

/// The list of files offered for the `@…` in one text field. The field keeps
/// the keyboard; it passes on the keys the open list uses.
@MainActor
@Observable
final class FileReferenceCompletion {
    enum Key { case up, down, accept, close }

    private(set) var matches: [String] = []
    private(set) var selectedIndex = 0
    /// The first list is being read; typing goes on as usual meanwhile.
    private(set) var isLoading = false
    private(set) var problem: String?

    var isOpen: Bool { !matches.isEmpty }

    /// Lists the session's files. Set by the view that shows the list.
    @ObservationIgnored var loadPaths: @Sendable () async throws -> [String] = { [] }
    /// Replaces a range of the field's text, as typing would.
    @ObservationIgnored var replace: (NSRange, String) -> Void = { _, _ in }
    /// Tells VoiceOver which file is selected, as the caret stays in the text.
    @ObservationIgnored var announce: (_ path: String, _ position: Int, _ count: Int) -> Void = { _, _, _ in }

    @ObservationIgnored private var query: FileReferenceQuery?
    /// Where the `@` is whose list the user closed.
    @ObservationIgnored private var closedLocation: Int?
    @ObservationIgnored private var files: ProjectFileList?
    @ObservationIgnored private(set) var loading: Task<Void, Never>?

    /// Follows the text and the caret. Unfinished input-method text, such as
    /// Zhuyin, is not searched for and never opens the list.
    func update(text: NSString, selection: NSRange, hasMarkedText: Bool) {
        let previous = query
        query = hasMarkedText ? nil : FileReferenceQuery.atCaret(in: text, selection: selection)
        guard let query else {
            if !hasMarkedText { closedLocation = nil }
            return hide()
        }
        if closedLocation == query.range.location { return hide() }
        closedLocation = nil
        if previous?.range.location != query.range.location { reload() }
        search()
    }

    /// Handles a key while the list is open. Returns false to let the field have it.
    func handle(_ key: Key) -> Bool {
        guard isOpen else { return false }
        switch key {
        case .up: select((selectedIndex + matches.count - 1) % matches.count)
        case .down: select((selectedIndex + 1) % matches.count)
        case .accept: insert(matches[selectedIndex])
        case .close:
            closedLocation = query?.range.location
            hide()
        }
        return true
    }

    /// Puts the reference in place of what was typed after the `@`.
    func insert(_ path: String) {
        guard let query else { return }
        self.query = nil
        hide()
        replace(query.range, FileReferenceSyntax.token(for: path) + " ")
    }

    private func select(_ index: Int) {
        selectedIndex = index
        announce(matches[index], index + 1, matches.count)
    }

    private func hide() {
        if isOpen { matches = [] }
        if isLoading { isLoading = false }
        if problem != nil { problem = nil }
    }

    private func search() {
        guard let query else { return }
        guard let files else {
            if !isLoading, loading != nil { isLoading = true }
            return
        }
        let found = files.matches(query.text)
        guard found != matches else { return }
        matches = found
        if !found.isEmpty { select(0) }
    }

    /// Reads the files again each time a reference is begun, as a run may have
    /// added some. The list read before is offered until then.
    private func reload() {
        guard loading == nil else { return }
        let loadPaths = loadPaths
        loading = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                await Self.fileList(loadPaths)
            }.value
            guard let self else { return }
            loading = nil
            isLoading = false
            switch result {
            case .success(let list):
                files = list
                problem = nil
                if query != nil, closedLocation == nil { search() }
            case .failure(let error):
                if files == nil, query != nil { problem = error.localizedDescription }
            }
        }
    }

    private nonisolated static func fileList(_ loadPaths: @Sendable () async throws -> [String]) async -> Result<ProjectFileList, Error> {
        do { return .success(ProjectFileList(paths: try await loadPaths())) }
        catch { return .failure(error) }
    }
}
