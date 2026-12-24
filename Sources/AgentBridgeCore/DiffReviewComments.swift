import Darwin
import Foundation

/// One line of a file's patch, as Git wrote it.
public struct DiffLine: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case fileHeader
        case hunkHeader
        case context
        case added
        case removed
        /// Git's "\ No newline at end of file" marker.
        case noNewlineMarker
        /// Text where the hunk header promised something else. It is shown, never commented on.
        case malformed
    }

    public let kind: Kind
    public let oldNumber: Int?
    public let newNumber: Int?
    /// The line without its `+`, `-` or space marker and without its line ending.
    public let text: String
    /// The line ended in CRLF, so a change of line endings alone is still a change.
    public let endsWithCarriageReturn: Bool

    public init(kind: Kind, oldNumber: Int? = nil, newNumber: Int? = nil, text: String, endsWithCarriageReturn: Bool = false) {
        self.kind = kind
        self.oldNumber = oldNumber
        self.newNumber = newNumber
        self.text = text
        self.endsWithCarriageReturn = endsWithCarriageReturn
    }

    public var canBeCommented: Bool { kind == .context || kind == .added || kind == .removed }

    /// Compares bytes: `String ==` also accepts text that only looks the same,
    /// such as "é" written with one or two code points.
    public static func == (left: DiffLine, right: DiffLine) -> Bool {
        left.oldNumber == right.oldNumber
            && left.newNumber == right.newNumber
            && left.kind == right.kind
            && left.endsWithCarriageReturn == right.endsWithCarriageReturn
            && left.text.hasSameBytes(as: right.text)
    }

    /// The line as it is in the patch, without its line ending.
    var patchText: String {
        switch kind {
        case .added: "+" + text
        case .removed: "-" + text
        case .context: " " + text
        case .fileHeader, .hunkHeader, .noNewlineMarker, .malformed: text
        }
    }
}

extension String {
    func hasSameBytes(as other: String) -> Bool {
        guard utf8.count == other.utf8.count else { return false }
        let fast = utf8.withContiguousStorageIfAvailable { left in
            other.utf8.withContiguousStorageIfAvailable { right in
                left.baseAddress == right.baseAddress || left.isEmpty
                    || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
            }
        }
        if let fast, let same = fast { return same }
        return utf8.elementsEqual(other.utf8)
    }
}

/// Which diff lines a text selection covers, or why they cannot be commented on.
public enum DiffLineSelection: Equatable, Sendable {
    /// Indices into `DiffPatch.lines`, all in one hunk.
    case lines(ClosedRange<Int>)
    case nothingSelected
    /// Only file headers, hunk headers or markers.
    case onlyHeaders
    case crossesHunks
    case tooLong
}

/// A file's patch split into lines once, so the views only look things up.
///
/// The hunk header counts say which lines belong to a hunk. A removed line that
/// starts with "-- " looks like a file header, and only the counts tell them apart.
public final class DiffPatch: Sendable {
    /// A comment keeps the lines it quotes, so their number and size are bounded.
    public static let maximumCommentLines = 500
    public static let maximumCommentBytes = 64 * 1_024

    public let path: String
    public let text: String
    public let lines: [DiffLine]
    /// The lines under each hunk header, without the header.
    public let hunks: [Range<Int>]
    /// The UTF-16 offset in `text` where each line starts, then the length of `text`.
    public let lineOffsets: [Int]
    /// An upper bound of how many character cells the widest line takes.
    public let maximumColumns: Int
    public static let tabColumns = 4

    public convenience init(file: ChangeFileDiff) {
        self.init(path: file.path, text: file.patch)
    }

    public init(path: String, text: String) {
        self.path = path
        self.text = text
        var parser = Parser()
        var copy = text
        copy.withUTF8 { parser.parse($0) }
        lines = parser.lines
        hunks = parser.hunks
        lineOffsets = parser.offsets
        maximumColumns = parser.maximumColumns
    }

    /// Whether this is the parsed form of `file`, so it need not be parsed again.
    public func represents(_ file: ChangeFileDiff) -> Bool {
        path == file.path && text.hasSameBytes(as: file.patch)
    }

    // MARK: Text offsets

    /// The line holding the UTF-16 offset, or nil if there are no lines. An offset
    /// past the end belongs to the last line.
    public func lineIndex(atUTF16Offset offset: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineOffsets[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The UTF-16 offsets of whole lines, with the last one's line ending.
    public func utf16Range(ofLines range: ClosedRange<Int>) -> Range<Int>? {
        guard range.lowerBound >= 0, range.upperBound < lines.count else { return nil }
        return lineOffsets[range.lowerBound]..<lineOffsets[range.upperBound + 1]
    }

    /// The lines a text selection stands for. A selection that ends at the very
    /// start of a line does not include that line. Headers around the selected
    /// lines of one hunk are left out.
    public func selection(utf16Range: Range<Int>) -> DiffLineSelection {
        guard !utf16Range.isEmpty,
              let first = lineIndex(atUTF16Offset: utf16Range.lowerBound),
              let last = lineIndex(atUTF16Offset: utf16Range.upperBound - 1) else { return .nothingSelected }
        var found: ClosedRange<Int>?
        for hunk in hunks where hunk.lowerBound <= last && hunk.upperBound > first {
            let part = max(first, hunk.lowerBound)..<min(last + 1, hunk.upperBound)
            guard let start = part.first(where: { lines[$0].canBeCommented }),
                  let end = part.last(where: { lines[$0].canBeCommented }) else { continue }
            guard found == nil else { return .crossesHunks }
            found = start...end
        }
        guard let found else { return .onlyHeaders }
        guard found.count <= Self.maximumCommentLines,
              lines[found].reduce(0, { $0 + $1.text.utf8.count }) <= Self.maximumCommentBytes else { return .tooLong }
        return .lines(found)
    }

    // MARK: Anchors

    /// Where exactly these lines are now: the same kinds, numbers and text, in
    /// one hunk. Line numbers appear once in a patch, so there is at most one
    /// place, and nothing is guessed when it is gone.
    public func position(of quoted: [DiffLine]) -> ClosedRange<Int>? {
        guard let first = quoted.first, first.canBeCommented else { return nil }
        for hunk in hunks where hunk.count >= quoted.count {
            guard let start = hunk.first(where: { lines[$0] == first }) else { continue }
            guard start + quoted.count <= hunk.upperBound,
                  lines[start..<(start + quoted.count)].elementsEqual(quoted) else { return nil }
            return start...(start + quoted.count - 1)
        }
        return nil
    }

    // MARK: Parser

    private struct Parser {
        var lines: [DiffLine] = []
        var hunks: [Range<Int>] = []
        var offsets: [Int] = []
        var maximumColumns = 0
        private var hunkStart: Int?
        private var oldNumber = 0
        private var newNumber = 0
        private var oldLeft = 0
        private var newLeft = 0

        mutating func parse(_ bytes: UnsafeBufferPointer<UInt8>) {
            var start = 0
            var offset = 0
            while start < bytes.count {
                var end = start
                var units = 0
                var columns = 0
                while end < bytes.count, bytes[end] != 0x0A {
                    let byte = bytes[end]
                    if byte < 0x80 {
                        units += 1
                        columns += byte == 0x09 ? DiffPatch.tabColumns : 1
                    } else if byte >= 0xC0 {
                        // A code point past U+FFFF takes two UTF-16 units; East
                        // Asian text and emoji take up to two cells.
                        units += byte >= 0xF0 ? 2 : 1
                        columns += 2
                    }
                    end += 1
                }
                offsets.append(offset)
                maximumColumns = max(maximumColumns, columns)
                let endsWithReturn = end > start && end < bytes.count && bytes[end - 1] == 0x0D
                add(UnsafeBufferPointer(rebasing: bytes[start..<(endsWithReturn ? end - 1 : end)]), endsWithReturn: endsWithReturn)
                offset += units + (end < bytes.count ? 1 : 0)
                start = end + 1
            }
            offsets.append(offset)
            closeHunk()
        }

        private mutating func add(_ bytes: UnsafeBufferPointer<UInt8>, endsWithReturn: Bool) {
            func line(_ kind: DiffLine.Kind, old: Int? = nil, new: Int? = nil, dropMarker: Bool = false) -> DiffLine {
                let body = dropMarker ? UnsafeBufferPointer(rebasing: bytes.dropFirst()) : bytes
                return DiffLine(kind: kind, oldNumber: old, newNumber: new, text: String(decoding: body, as: UTF8.self), endsWithCarriageReturn: endsWithReturn)
            }
            let marker = bytes.first
            if hunkStart != nil {
                if marker == UInt8(ascii: "\\") {
                    lines.append(line(.noNewlineMarker))
                    return
                }
                switch marker {
                // `diff.suppressBlankEmpty` drops the space of an empty context line.
                case UInt8(ascii: " ") where oldLeft > 0 && newLeft > 0, nil where oldLeft > 0 && newLeft > 0:
                    lines.append(line(.context, old: oldNumber, new: newNumber, dropMarker: marker != nil))
                    oldNumber += 1; oldLeft -= 1
                    newNumber += 1; newLeft -= 1
                    return
                case UInt8(ascii: "-") where oldLeft > 0:
                    lines.append(line(.removed, old: oldNumber, dropMarker: true))
                    oldNumber += 1; oldLeft -= 1
                    return
                case UInt8(ascii: "+") where newLeft > 0:
                    lines.append(line(.added, new: newNumber, dropMarker: true))
                    newNumber += 1; newLeft -= 1
                    return
                default:
                    closeHunk()
                }
            }
            if let header = Self.hunkHeader(bytes) {
                lines.append(line(.hunkHeader))
                (oldNumber, oldLeft, newNumber, newLeft) = header
                hunkStart = lines.count
            } else {
                // One file's patch has its headers before the first hunk only.
                lines.append(line(hunks.isEmpty ? .fileHeader : .malformed))
            }
        }

        private mutating func closeHunk() {
            if let hunkStart, hunkStart < lines.count { hunks.append(hunkStart..<lines.count) }
            hunkStart = nil
        }

        /// Reads `@@ -a,b +c,d @@`, where an omitted count is 1.
        private static func hunkHeader(_ bytes: UnsafeBufferPointer<UInt8>) -> (Int, Int, Int, Int)? {
            var index = 0
            func skip(_ expected: String) -> Bool {
                for byte in expected.utf8 {
                    guard index < bytes.count, bytes[index] == byte else { return false }
                    index += 1
                }
                return true
            }
            func number() -> Int? {
                let start = index
                var value = 0
                while index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                    // Ten digits cover any real file and cannot overflow.
                    guard index - start < 10 else { return nil }
                    value = value * 10 + Int(bytes[index] - 0x30)
                    index += 1
                }
                return index > start ? value : nil
            }
            func pair() -> (Int, Int)? {
                guard let start = number() else { return nil }
                guard index < bytes.count, bytes[index] == UInt8(ascii: ",") else { return (start, 1) }
                index += 1
                return number().map { (start, $0) }
            }
            guard skip("@@ -"), let old = pair(), skip(" +"), let new = pair(), skip(" @@") else { return nil }
            return (old.0, old.1, new.0, new.1)
        }
    }
}

/// A line reference: the new line numbers, or the old ones when every line was removed.
public struct DiffLineReference: Equatable, Sendable {
    public let isRemovedOnly: Bool
    public let first: Int
    public let last: Int

    public init?(lines: [DiffLine]) {
        let new = lines.compactMap(\.newNumber)
        let numbers = new.isEmpty ? lines.compactMap(\.oldNumber) : new
        guard let first = numbers.first, let last = numbers.last else { return nil }
        isRemovedOnly = new.isEmpty
        self.first = first
        self.last = last
    }

    /// "12" or "12-14".
    public var numbers: String { first == last ? String(first) : "\(first)-\(last)" }
}

/// A user's comment on consecutive lines of one hunk. It keeps the lines it is
/// about, so it can tell whether the present diff still has them.
public struct DiffReviewComment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let path: String
    public let lines: [DiffLine]
    public var text: String
    /// Counts up per session, so comments on the same lines keep the order they were written in.
    public let order: Int

    public init(id: UUID = UUID(), path: String, lines: [DiffLine], text: String, order: Int) {
        self.id = id
        self.path = path
        self.lines = lines
        self.text = text
        self.order = order
    }

    public var reference: DiffLineReference? { DiffLineReference(lines: lines) }

    /// The quoted lines as in the patch.
    public var quotedPatchLines: [String] { lines.map(\.patchText) }

    /// Where the comment's lines are in the present diff, or nil when it is outdated.
    public func position(in patches: [DiffPatch]) -> ClosedRange<Int>? {
        patches.first { $0.path == path }?.position(of: lines)
    }
}

/// Builds change request text from review comments. The text is for a model, so
/// it is always English.
public enum DiffReviewRequestComposer {
    public enum Outcome: Equatable, Sendable {
        case ready(block: String, quotesWereShortened: Bool)
        /// Even without any quoted code the text is this many bytes too long.
        case overLimit(excessBytes: Int)
        /// No comment is on lines the present diff still has.
        case nothingToAdd
    }

    /// - Parameters:
    ///   - patches: The present diff's text files, in the order they are shown.
    ///     Comments whose lines are gone are left out.
    ///   - otherBytes: UTF-8 bytes the request needs besides the block.
    public static func compose(
        _ comments: [DiffReviewComment],
        in patches: [DiffPatch],
        otherBytes: Int = 0,
        maximumBytes: Int = BridgeService.maximumChangePlanRequestBytes
    ) -> Outcome {
        var placed: [(file: Int, range: ClosedRange<Int>, comment: DiffReviewComment)] = []
        for comment in comments {
            guard let file = patches.firstIndex(where: { $0.path == comment.path }),
                  let range = patches[file].position(of: comment.lines) else { continue }
            placed.append((file, range, comment))
        }
        guard !placed.isEmpty else { return .nothingToAdd }
        placed.sort {
            ($0.file, $0.range.lowerBound, $0.range.upperBound, $0.comment.order)
                < ($1.file, $1.range.lowerBound, $1.range.upperBound, $1.comment.order)
        }
        let items = placed.enumerated().map { Item(number: $0.offset + 1, comment: $0.element.comment) }

        func block(quoteBytes: Int) -> (text: String, shortened: Bool) {
            let parts = items.map { $0.text(quoteBytes: quoteBytes) }
            return (([heading] + parts.map(\.text)).joined(separator: "\n\n"), parts.contains { $0.shortened })
        }
        let available = maximumBytes - otherBytes
        let full = block(quoteBytes: .max)
        if full.text.utf8.count <= available { return .ready(block: full.text, quotesWereShortened: false) }
        // The user's own words are never cut, so without quotes it must fit.
        var best = block(quoteBytes: 0)
        guard best.text.utf8.count <= available else {
            return .overLimit(excessBytes: best.text.utf8.count - available)
        }
        // Give every comment the same allowance, the largest one that fits.
        var low = 0
        var high = max(0, available)
        while low < high {
            let middle = (low + high + 1) / 2
            let candidate = block(quoteBytes: middle)
            if candidate.text.utf8.count <= available {
                best = candidate
                low = middle
            } else {
                high = middle - 1
            }
        }
        return .ready(block: best.text, quotesWereShortened: best.shortened)
    }

    // A multi-line literal, because this is prompt text and not a message the App translates.
    private static let heading = """
    Address these review comments on the current changes. Each one names the file and lines it is about and quotes the diff ("-" is a removed line, "+" an added line).
    """

    private struct Item {
        let header: String
        let quoted: [String]
        let fence: String
        let comment: String

        init(number: Int, comment: DiffReviewComment) {
            let reference = comment.reference
            let numbers = reference?.numbers ?? "?"
            let noun = reference.map { $0.first == $0.last } == true ? "line" : "lines"
            let place = reference?.isRemovedOnly == true
                ? "removed \(noun) \(numbers) (numbered as in the old version)"
                : "new \(noun) \(numbers)"
            header = "\(number). \(DiffReviewRequestComposer.visible(comment.path)), \(place):"
            quoted = comment.lines.map { DiffReviewRequestComposer.visible($0.patchText) }
            fence = DiffReviewRequestComposer.fence(for: quoted)
            self.comment = "Comment: " + comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func text(quoteBytes: Int) -> (text: String, shortened: Bool) {
            let full = fenced(quoted)
            var kept: [String] = []
            var used = 0
            for line in quoted {
                let cost = line.utf8.count + 1
                guard cost <= quoteBytes - used else {
                    // Half a line still says more than none.
                    if kept.isEmpty, quoteBytes > 8 { kept.append(DiffReviewRequestComposer.prefix(line, bytes: quoteBytes - 4) + "…") }
                    break
                }
                kept.append(line)
                used += cost
            }
            if kept == quoted { return ([header, full, comment].joined(separator: "\n"), false) }
            let note = kept.isEmpty
                ? "(quoted code left out to save space: \(quoted.count) diff line(s))"
                : "(quoted code shortened to save space: the first \(kept.count) of \(quoted.count) diff line(s))"
            let short = kept.isEmpty ? note : fenced(kept) + "\n" + note
            guard short.utf8.count < full.utf8.count else { return ([header, full, comment].joined(separator: "\n"), false) }
            return ([header, short, comment].joined(separator: "\n"), true)
        }

        private func fenced(_ lines: [String]) -> String {
            ([fence + "diff"] + lines + [fence]).joined(separator: "\n")
        }
    }

    /// A fence longer than any run of backticks in the lines, so they cannot close it.
    static func fence(for lines: [String]) -> String {
        String(repeating: "`", count: max(3, (lines.map(longestBacktickRun).max() ?? 0) + 1))
    }

    private static func longestBacktickRun(_ text: String) -> Int {
        var longest = 0
        var current = 0
        for byte in text.utf8 {
            current = byte == UInt8(ascii: "`") ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }

    /// The longest prefix of whole characters within `bytes`.
    private static func prefix(_ text: String, bytes: Int) -> String {
        var result = ""
        var used = 0
        for character in text {
            used += character.utf8.count
            guard used <= bytes else { break }
            result.append(character)
        }
        return result
    }

    /// `text`, or as much of its start as fits in `bytes` with a mark that it was cut.
    static func shortened(_ text: String, bytes: Int) -> String {
        text.utf8.count <= bytes ? text : prefix(text, bytes: bytes - 3) + "…"
    }

    /// Shows control characters and other line separators as text, so quoted
    /// code or a path cannot add lines of its own and the request has no NUL.
    static func visible(_ text: String) -> String {
        func isPlain(_ scalar: Unicode.Scalar) -> Bool {
            scalar == "\t" || !(scalar.properties.generalCategory == .control
                || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator)
        }
        guard !text.unicodeScalars.allSatisfy(isPlain) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isPlain(scalar) {
                result.append(scalar)
            } else {
                result.append(contentsOf: "\\u{\(String(scalar.value, radix: 16))}".unicodeScalars)
            }
        }
        return String(result)
    }
}

/// Puts the composed block into the user's request text.
public enum DiffReviewRequestText {
    /// The text without the block added before, or nil if that block is not there
    /// word for word any more.
    private static func split(_ text: String, around block: String?) -> (before: String, after: String)? {
        guard let block, !block.isEmpty,
              let range = text.range(of: block, options: [.literal, .backwards]) else { return nil }
        return (String(text[..<range.lowerBound]), String(text[range.upperBound...]))
    }

    private static func separator(after text: String) -> String {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        return text.hasSuffix("\n\n") ? "" : text.hasSuffix("\n") ? "\n" : "\n\n"
    }

    public static func contains(_ block: String?, in text: String) -> Bool { split(text, around: block) != nil }

    /// `text` without the block added before, and without the blank lines around
    /// it. Text that no longer holds the block word for word is returned as it is.
    public static func removing(_ block: String?, from text: String) -> String {
        guard let parts = split(text, around: block) else { return text }
        var before = Substring(parts.before)
        var after = Substring(parts.after)
        while before.last?.isNewline == true { before.removeLast() }
        while after.first?.isNewline == true { after.removeFirst() }
        if before.isEmpty || after.isEmpty { return String(before + after) }
        return before + "\n\n" + after
    }

    /// Bytes of `text` that stay beside a block replacing `previousBlock` or appended.
    public static func otherBytes(in text: String, previousBlock: String?) -> Int {
        if let parts = split(text, around: previousBlock) { return parts.before.utf8.count + parts.after.utf8.count }
        return text.utf8.count + separator(after: text).utf8.count
    }

    /// `text` with `block` in place of the one added before, or after the user's text.
    public static func inserting(_ block: String, into text: String, replacing previousBlock: String?) -> String {
        if let parts = split(text, around: previousBlock) { return parts.before + block + parts.after }
        return text + separator(after: text) + block
    }
}
