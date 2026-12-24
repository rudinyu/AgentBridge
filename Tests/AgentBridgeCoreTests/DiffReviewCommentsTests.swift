import AgentBridgeCore
import XCTest

final class DiffReviewCommentsTests: XCTestCase {
    private typealias Kind = DiffLine.Kind

    private func patch(_ body: String, path: String = "a.txt") -> DiffPatch {
        DiffPatch(path: path, text: "diff --git a/\(path) b/\(path)\nindex 1..2 100644\n--- a/\(path)\n+++ b/\(path)\n" + body)
    }

    private func kinds(_ patch: DiffPatch) -> [Kind] { patch.lines.map(\.kind) }

    /// The UTF-16 offsets of `text`'s first occurrence.
    private func range(of text: String, in patch: DiffPatch) throws -> Range<Int> {
        let range = (patch.text as NSString).range(of: text)
        return try XCTUnwrap(Range(range), "\(text) is not in the patch.")
    }

    // MARK: Parser

    func testLinesHaveKindsNumbersAndTextWithoutMarkers() {
        let parsed = patch("@@ -10,3 +20,4 @@ func f() {\n a\n-b\n+c\n+d\n e\n")
        XCTAssertEqual(kinds(parsed), [.fileHeader, .fileHeader, .fileHeader, .fileHeader, .hunkHeader, .context, .removed, .added, .added, .context])
        XCTAssertEqual(parsed.lines[5...].map(\.oldNumber), [10, 11, nil, nil, 12])
        XCTAssertEqual(parsed.lines[5...].map(\.newNumber), [20, nil, 21, 22, 23])
        XCTAssertEqual(parsed.lines[5...].map(\.text), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(parsed.hunks, [5..<10])
    }

    func testChangedLinesThatLookLikeFileHeadersStayInTheHunk() {
        // Removing "-- a/x" gives "--- a/x"; adding "++ b/x" gives "+++ b/x".
        let parsed = patch("@@ -1,2 +1,2 @@\n--- a/x\n+++ b/x\n same\n")
        XCTAssertEqual(kinds(parsed).suffix(3), [.removed, .added, .context])
        XCTAssertEqual(parsed.lines[5].text, "-- a/x")
        XCTAssertEqual(parsed.lines[6].text, "++ b/x")
    }

    func testAChangedLineThatLooksLikeAHunkHeaderStaysInTheHunk() {
        let parsed = patch("@@ -1,2 +1 @@\n-@@ -9 +9 @@\n @@ -9 +9 @@\n")
        XCTAssertEqual(kinds(parsed).suffix(3), [.hunkHeader, .removed, .context])
        XCTAssertEqual(parsed.hunks.count, 1)
    }

    func testOmittedCountsMeanOneLine() {
        let parsed = patch("@@ -1 +1 @@\n-old\n+new\n")
        XCTAssertEqual(kinds(parsed).suffix(2), [.removed, .added])
        XCTAssertEqual(parsed.lines[5].oldNumber, 1)
        XCTAssertEqual(parsed.lines[6].newNumber, 1)
    }

    func testSeveralHunksKeepTheirOwnNumbers() {
        let parsed = patch("@@ -1 +1 @@\n-a\n+b\n@@ -40,2 +40,1 @@ x\n-c\n d\n")
        XCTAssertEqual(parsed.hunks, [5..<7, 8..<10])
        XCTAssertEqual(parsed.lines[8].oldNumber, 40)
        XCTAssertEqual(parsed.lines[9].oldNumber, 41)
        XCTAssertEqual(parsed.lines[9].newNumber, 40)
    }

    func testNewFilesAndTheNoNewlineMarker() {
        let parsed = patch("@@ -0,0 +1,2 @@\n+one\n+two\n\\ No newline at end of file\n")
        XCTAssertEqual(kinds(parsed).suffix(3), [.added, .added, .noNewlineMarker])
        XCTAssertFalse(parsed.lines[7].canBeCommented)
        XCTAssertEqual(parsed.hunks, [5..<8])
    }

    func testCRLFLinesAreSplitAndRemembered() {
        let parsed = patch("@@ -1,2 +1,2 @@\n-one\r\n+one\n \r\n")
        XCTAssertEqual(parsed.lines.count, 8)
        XCTAssertEqual(parsed.lines[5].text, "one")
        XCTAssertTrue(parsed.lines[5].endsWithCarriageReturn)
        XCTAssertFalse(parsed.lines[6].endsWithCarriageReturn)
        XCTAssertEqual(parsed.lines[7].text, "")
        XCTAssertTrue(parsed.lines[7].endsWithCarriageReturn)
    }

    func testATrailingNewlineAddsNoLineAndAMissingOneLosesNone() {
        XCTAssertEqual(patch("@@ -1 +1 @@\n-a\n+b\n").lines.count, 7)
        let open = patch("@@ -1 +1 @@\n-a\n+b")
        XCTAssertEqual(open.lines.count, 7)
        XCTAssertEqual(open.lines.last?.text, "b")
        XCTAssertEqual(DiffPatch(path: "a", text: "").lines, [])
        XCTAssertEqual(DiffPatch(path: "a", text: "").lineOffsets, [0])
    }

    func testEmptyContextLinesWithoutTheirSpaceStillCount() {
        let parsed = patch("@@ -1,2 +1,2 @@\n\n-a\n+b\n")
        XCTAssertEqual(kinds(parsed).suffix(3), [.context, .removed, .added])
        XCTAssertEqual(parsed.lines[6].oldNumber, 2)
    }

    func testMalformedInputIsShownButNotCommentable() {
        // The header promises fewer lines than there are, and more in the second case.
        let extra = patch("@@ -1 +1 @@\n-a\n+b\n+c\n d\n")
        XCTAssertEqual(kinds(extra).suffix(4), [.removed, .added, .malformed, .malformed])
        XCTAssertEqual(extra.lines[7].text, "+c")
        let short = patch("@@ -1,9 +1,9 @@\n a\ngarbage\n+b\n")
        XCTAssertEqual(kinds(short).suffix(3), [.context, .malformed, .malformed])
        for text in ["@@", "@@ -", "@@ -1", "@@ -1,", "@@ -99999999999999999999 +1 @@\n-a", "@@@ -1 -1 +1 @@@\n--a", "\n\n", "\\", "\r\n", "@@ -1 +1 @@"] {
            let parsed = DiffPatch(path: "a", text: text)
            XCTAssertFalse(parsed.lines.contains(where: \.canBeCommented), text)
            XCTAssertEqual(parsed.lineOffsets.last, text.utf16.count, text)
        }
    }

    func testABigPatchIsParsedQuickly() {
        let body = (0..<25_000).map { "+let value\($0) = \"some text on a line\"\n" }.joined()
        let started = Date()
        let parsed = patch("@@ -0,0 +1,25000 @@\n" + body)
        XCTAssertEqual(parsed.lines.count, 25_005)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    // MARK: Text selection

    func testASelectionInsideOneLineIsThatLine() throws {
        let parsed = patch("@@ -1,3 +1,3 @@\n first\n-second\n+third\n last\n")
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "eco", in: parsed)), .lines(6...6))
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "cond\n+th", in: parsed)), .lines(6...7))
    }

    func testASelectionThatEndsAtTheStartOfALineLeavesThatLineOut() throws {
        let parsed = patch("@@ -1,3 +1,3 @@\n first\n-second\n+third\n last\n")
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "-second\n", in: parsed)), .lines(6...6))
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "-second\n+", in: parsed)), .lines(6...7))
    }

    func testNothingSelectedAndHeadersOnly() throws {
        let parsed = patch("@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file\n")
        XCTAssertEqual(parsed.selection(utf16Range: 3..<3), .nothingSelected)
        XCTAssertEqual(parsed.selection(utf16Range: 0..<20), .onlyHeaders)
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "@@ -1", in: parsed)), .onlyHeaders)
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "No newline", in: parsed)), .onlyHeaders)
        XCTAssertEqual(DiffPatch(path: "a", text: "").selection(utf16Range: 0..<5), .nothingSelected)
    }

    func testHeadersAroundOneHunkAreLeftOutAndTwoHunksAreRefused() throws {
        let one = patch("@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file\n")
        XCTAssertEqual(one.selection(utf16Range: 0..<one.text.utf16.count), .lines(5...6))
        let two = patch("@@ -1 +1 @@\n-a\n+b\n@@ -9 +9 @@\n-c\n+d\n")
        XCTAssertEqual(two.selection(utf16Range: try range(of: "+b\n@@ -9 +9 @@\n-c", in: two)), .crossesHunks)
        // The second hunk's header alone adds nothing of that hunk.
        XCTAssertEqual(two.selection(utf16Range: try range(of: "+b\n@@ -9", in: two)), .lines(6...6))
    }

    func testAMarkerBetweenChangedLinesStaysInsideTheRange() {
        let parsed = patch("@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+a\n")
        XCTAssertEqual(parsed.selection(utf16Range: 0..<parsed.text.utf16.count), .lines(5...7))
    }

    func testOffsetsCountUTF16ForEmojiAndCJK() throws {
        let parsed = patch("@@ -1,2 +1,3 @@\n+👩‍👩‍👧 family\n+中文字\n 𝒳é\n end\n", path: "資料.txt")
        XCTAssertEqual(parsed.lineOffsets.last, parsed.text.utf16.count)
        for (index, line) in parsed.lines.enumerated() where line.canBeCommented {
            let offsets = try XCTUnwrap(parsed.utf16Range(ofLines: index...index))
            let shown = (parsed.text as NSString).substring(with: NSRange(offsets))
            XCTAssertEqual(String(shown.dropFirst().dropLast()), line.text)
        }
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "文", in: parsed)), .lines(6...6))
        XCTAssertEqual(parsed.selection(utf16Range: try range(of: "é", in: parsed)), .lines(7...7))
    }

    func testOffsetsOfCRLFEmptyAndUnterminatedLines() throws {
        let parsed = patch("@@ -0,0 +1,3 @@\n+a\r\n+\r\n+z")
        XCTAssertEqual(parsed.lineOffsets.last, parsed.text.utf16.count)
        let first = try XCTUnwrap(parsed.utf16Range(ofLines: 5...5))
        XCTAssertEqual(first.count, 4)
        XCTAssertEqual(parsed.selection(utf16Range: first), .lines(5...5))
        XCTAssertEqual(parsed.selection(utf16Range: first.lowerBound..<(first.upperBound + 1)), .lines(5...6))
        let end = parsed.text.utf16.count
        XCTAssertEqual(parsed.selection(utf16Range: (end - 1)..<end), .lines(7...7))
        XCTAssertEqual(parsed.lineIndex(atUTF16Offset: end), 7)
        XCTAssertNil(parsed.utf16Range(ofLines: 7...8))
    }

    func testAnOverlongSelectionIsRefused() {
        let count = DiffPatch.maximumCommentLines + 1
        let parsed = patch("@@ -0,0 +1,\(count) @@\n" + String(repeating: "+x\n", count: count))
        XCTAssertEqual(parsed.selection(utf16Range: 0..<parsed.text.utf16.count), .tooLong)
        let offsets = parsed.utf16Range(ofLines: 5...(4 + DiffPatch.maximumCommentLines))
        XCTAssertEqual(offsets.map(parsed.selection), .lines(5...(4 + DiffPatch.maximumCommentLines)))
        let wide = patch("@@ -0,0 +1 @@\n+" + String(repeating: "x", count: DiffPatch.maximumCommentBytes + 1) + "\n")
        XCTAssertEqual(wide.selection(utf16Range: 0..<wide.text.utf16.count), .tooLong)
    }

    // MARK: Anchors

    private func comment(_ patch: DiffPatch, _ lines: ClosedRange<Int>, _ text: String = "Fix it", order: Int = 1) -> DiffReviewComment {
        DiffReviewComment(path: patch.path, lines: Array(patch.lines[lines]), text: text, order: order)
    }

    func testACommentIsCurrentWhileItsLinesAreTheSame() {
        let before = patch("@@ -1,2 +1,2 @@\n a\n-b\n+c\n")
        let note = comment(before, 6...7)
        XCTAssertEqual(note.position(in: [before]), 6...7)
        // Another hunk below does not touch these lines.
        let more = patch("@@ -1,2 +1,2 @@\n a\n-b\n+c\n@@ -50 +50 @@\n-y\n+z\n")
        XCTAssertEqual(note.position(in: [more]), 6...7)
    }

    func testACommentIsOutdatedWhenItsTextNumbersKindOrPathChange() {
        let before = patch("@@ -1,2 +1,2 @@\n a\n-b\n+c\n")
        let note = comment(before, 6...7)
        XCTAssertNil(note.position(in: []))
        XCTAssertNil(note.position(in: [patch("@@ -1,2 +1,2 @@\n a\n-b\n+C\n")]))
        // The same text one line further down is not guessed to be the same place.
        XCTAssertNil(note.position(in: [patch("@@ -1,2 +1,3 @@\n+new\n a\n-b\n+c\n")]))
        XCTAssertNil(comment(before, 5...5).position(in: [patch("@@ -1,2 +1,1 @@\n-a\n-b\n+c\n")]))
        XCTAssertNil(note.position(in: [patch("@@ -1,2 +1,2 @@\n a\n-b\n+c\n", path: "b.txt")]))
        XCTAssertNil(note.position(in: [patch("@@ -1,2 +1,2 @@\n a\n-b\r\n+c\n")]))
        // Cut off after the first quoted line.
        XCTAssertNil(note.position(in: [patch("@@ -1,2 +1,1 @@\n a\n-b\n")]))
    }

    func testTextThatOnlyLooksTheSameIsNotTheSame() {
        let before = patch("@@ -0,0 +1 @@\n+caf\u{E9}\n")
        XCTAssertNil(comment(before, 5...5).position(in: [patch("@@ -0,0 +1 @@\n+cafe\u{301}\n")]))
    }

    // MARK: Composer

    private func block(_ outcome: DiffReviewRequestComposer.Outcome, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        guard case .ready(let block, _) = outcome else {
            XCTFail("Not ready: \(outcome)", file: file, line: line)
            throw CancellationError()
        }
        return block
    }

    func testCommentsAreComposedInFileAndLineOrder() throws {
        let first = patch("@@ -1,2 +1,2 @@\n a\n-b\n+c\n@@ -9 +9,0 @@\n-gone\n", path: "z.txt")
        let second = patch("@@ -5 +5 @@\n-x\n+y\n", path: "a.txt")
        let text = try block(DiffReviewRequestComposer.compose([
            comment(second, 5...6, "Last", order: 1),
            comment(first, 9...9, "Third", order: 2),
            comment(first, 7...7, "Second", order: 4),
            comment(first, 7...7, "First", order: 3)
        ], in: [first, second]))
        let expected = """
        1. z.txt, new line 2:
        ```diff
        +c
        ```
        Comment: First

        2. z.txt, new line 2:
        ```diff
        +c
        ```
        Comment: Second

        3. z.txt, removed line 9 (numbered as in the old version):
        ```diff
        -gone
        ```
        Comment: Third

        4. a.txt, new line 5:
        ```diff
        -x
        +y
        ```
        Comment: Last
        """
        XCTAssertTrue(text.hasSuffix(expected), text)
    }

    func testARangeOfNewLinesNamesBothEnds() throws {
        let parsed = patch("@@ -1,3 +7,3 @@\n a\n-b\n+c\n d\n")
        XCTAssertTrue(try block(DiffReviewRequestComposer.compose([comment(parsed, 5...8)], in: [parsed])).contains("a.txt, new lines 7-9:"))
        let removed = patch("@@ -3,2 +2,0 @@\n-a\n-b\n")
        XCTAssertTrue(try block(DiffReviewRequestComposer.compose([comment(removed, 5...6)], in: [removed])).contains("removed lines 3-4 (numbered as in the old version):"))
    }

    func testTheFenceIsLongerThanAnyBackticksInTheCode() throws {
        let parsed = patch("@@ -0,0 +1,2 @@\n+````swift\n+x\n")
        let text = try block(DiffReviewRequestComposer.compose([comment(parsed, 5...6)], in: [parsed]))
        XCTAssertTrue(text.contains("\n`````diff\n+````swift\n+x\n`````\n"), text)
    }

    func testOutdatedCommentsAreLeftOut() throws {
        let old = patch("@@ -1 +1 @@\n-a\n+b\n")
        let now = patch("@@ -1 +1 @@\n-a\n+B\n")
        XCTAssertEqual(DiffReviewRequestComposer.compose([comment(old, 6...6)], in: [now]), .nothingToAdd)
        let text = try block(DiffReviewRequestComposer.compose([comment(old, 6...6, "Stale"), comment(old, 5...5, "Kept", order: 2)], in: [now]))
        XCTAssertFalse(text.contains("Stale"))
        XCTAssertTrue(text.contains("Kept"))
    }

    func testControlCharactersInCodeAreShownAsText() throws {
        let parsed = patch("@@ -0,0 +1 @@\n+a\0b\u{2028}c\td\n")
        let text = try block(DiffReviewRequestComposer.compose([comment(parsed, 5...5)], in: [parsed]))
        XCTAssertTrue(text.contains("+a\\u{0}b\\u{2028}c\td"), text)
    }

    func testQuotedCodeIsShortenedBeforeAnythingElseAndSaysSo() throws {
        let parsed = patch("@@ -0,0 +1,100 @@\n" + (1...100).map { "+line number \($0)\n" }.joined())
        let note = comment(parsed, 5...104, "Every word of this comment stays.")
        guard case .ready(let full, false) = DiffReviewRequestComposer.compose([note], in: [parsed]) else { return XCTFail("fits in full") }
        let limit = full.utf8.count - 1
        guard case .ready(let text, true) = DiffReviewRequestComposer.compose([note], in: [parsed], maximumBytes: limit) else { return XCTFail("fits when shortened") }
        XCTAssertLessThanOrEqual(text.utf8.count, limit)
        XCTAssertTrue(text.contains("quoted code shortened to save space: the first "), text)
        XCTAssertTrue(text.contains("+line number 1\n"))
        XCTAssertFalse(text.contains("+line number 100\n"))
        XCTAssertTrue(text.hasSuffix("Comment: Every word of this comment stays."))
        // The room is used: well over half of the lines are still quoted.
        XCTAssertGreaterThan(text.utf8.count, limit * 3 / 4)
    }

    func testTheRequestAlwaysFitsWithTheTextAlreadyThere() {
        let parsed = patch("@@ -0,0 +1,40 @@\n" + (1...40).map { "+行 \($0) 👩‍👩‍👧 ````\n" }.joined())
        let notes = [comment(parsed, 5...20, "一"), comment(parsed, 21...44, "二", order: 2)]
        var sawShortened = false, sawOver = false
        for other in stride(from: 6_000, through: 8_000, by: 37) {
            switch DiffReviewRequestComposer.compose(notes, in: [parsed], otherBytes: other) {
            case .ready(let block, let shortened):
                sawShortened = sawShortened || shortened
                XCTAssertFalse(sawOver, "A longer text cannot make it fit again.")
                XCTAssertLessThanOrEqual(block.utf8.count + other, BridgeService.maximumChangePlanRequestBytes)
                XCTAssertTrue(block.contains("Comment: 一") && block.contains("Comment: 二"))
            case .overLimit(let excess):
                sawOver = true
                XCTAssertGreaterThan(excess, 0)
            case .nothingToAdd:
                XCTFail("Both comments are current.")
            }
        }
        XCTAssertTrue(sawShortened && sawOver)
    }

    func testACommentThatCannotFitIsReportedNotCut() {
        let parsed = patch("@@ -0,0 +1 @@\n+x\n")
        let long = comment(parsed, 5...5, String(repeating: "w", count: BridgeService.maximumChangePlanRequestBytes))
        guard case .overLimit(let excess) = DiffReviewRequestComposer.compose([long], in: [parsed]) else { return XCTFail("over the limit") }
        let shorter = comment(parsed, 5...5, String(repeating: "w", count: BridgeService.maximumChangePlanRequestBytes - excess))
        guard case .ready = DiffReviewRequestComposer.compose([shorter], in: [parsed]) else { return XCTFail("the excess is exact") }
    }

    func testAddingAgainReplacesTheBlockAndKeepsTheUsersText() {
        var text = DiffReviewRequestText.inserting("BLOCK 1", into: "Mine", replacing: nil)
        XCTAssertEqual(text, "Mine\n\nBLOCK 1")
        text += "\nand after"
        XCTAssertEqual(DiffReviewRequestText.otherBytes(in: text, previousBlock: "BLOCK 1"), "Mine\n\n\nand after".utf8.count)
        text = DiffReviewRequestText.inserting("BLOCK 2", into: text, replacing: "BLOCK 1")
        XCTAssertEqual(text, "Mine\n\nBLOCK 2\nand after")
        // Once edited, the old block is the user's text and stays.
        let edited = text.replacingOccurrences(of: "BLOCK 2", with: "BLOCK two")
        XCTAssertEqual(DiffReviewRequestText.inserting("BLOCK 3", into: edited, replacing: "BLOCK 2"), "Mine\n\nBLOCK two\nand after\n\nBLOCK 3")
        XCTAssertEqual(DiffReviewRequestText.inserting("B", into: "", replacing: nil), "B")
        XCTAssertEqual(DiffReviewRequestText.removing("B1", from: "Mine\n\nB1"), "Mine")
        XCTAssertEqual(DiffReviewRequestText.removing("B1", from: "B1\n\nafter"), "after")
        XCTAssertEqual(DiffReviewRequestText.removing("B1", from: "Mine\n\nB1\nafter"), "Mine\n\nafter")
        XCTAssertEqual(DiffReviewRequestText.removing("B1", from: "B1"), "")
        XCTAssertEqual(DiffReviewRequestText.removing("B1", from: "Mine B2\n"), "Mine B2\n")
        XCTAssertEqual(DiffReviewRequestText.removing(nil, from: "Mine\n"), "Mine\n")
    }

    func testARealGitPatchParsesToItsOwnCounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DiffReviewCommentsTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = root.appendingPathComponent("old"), new = root.appendingPathComponent("new")
        try Data("-- one\ntwo\n\nthree\n4\n5\n6\n7\n8\n9\nlast".utf8).write(to: old)
        try Data("++ one\ntwo\n\nthree\n4\n5\n6\n7\n8\n9\nlast\n".utf8).write(to: new)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["diff", "--no-index", "--unified=3", "--no-color", "--binary", old.path, new.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let parsed = DiffPatch(path: "new", text: text)
        XCTAssertEqual(parsed.hunks.count, 2)
        XCTAssertFalse(kinds(parsed).contains(.malformed))
        XCTAssertEqual(parsed.lines.filter { $0.kind == .removed }.map(\.text), ["-- one", "last"])
        XCTAssertEqual(parsed.lines.filter { $0.kind == .added }.map(\.text), ["++ one", "last"])
    }
}
