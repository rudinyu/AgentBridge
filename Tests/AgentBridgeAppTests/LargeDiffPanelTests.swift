import AgentBridgeCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentBridgeApp

private func changedFile(_ path: String, lines: Int = 5, isBinary: Bool = false, tag: String = "") -> ChangeFileDiff {
    let text = (1...lines).map { "+    let value\($0)\(tag) = compute(\($0))\n" }.joined()
    return ChangeFileDiff(
        path: path, status: .added,
        patch: isBinary ? "" : "--- /dev/null\n+++ b/\(path)\n@@ -0,0 +1,\(lines) @@\n" + text, isBinary: isBinary
    )
}

private func makeDiff(_ files: [ChangeFileDiff]) -> WorkspaceChangeDiff {
    WorkspaceChangeDiff(baseCommit: "base", files: files, patch: Data(files.map { $0.path + $0.patch }.joined().utf8))
}

/// `count` files named f000, f001 and so on.
private func makeDiff(_ count: Int, lines: Int = 5, tag: String = "") -> WorkspaceChangeDiff {
    makeDiff((0..<count).map { changedFile(fileName($0), lines: lines, tag: tag) })
}

private func fileName(_ index: Int) -> String { String(format: "f%03d", index) }

/// Which files' diffs are expanded, without a window.
@MainActor
final class DiffFileExpansionTests: XCTestCase {
    private let limit = DiffFileExpansion.fileLimit

    private func expansion(for diff: WorkspaceChangeDiff, needed: Set<String> = []) -> DiffFileExpansion {
        var expansion = DiffFileExpansion()
        expansion.update(for: diff, needed: needed)
        return expansion
    }

    func testASmallDiffIsExpandedInFull() {
        let diff = makeDiff(limit)
        XCTAssertEqual(expansion(for: diff).collapsedPaths(in: diff, needed: []), [])
    }

    func testOnlyTheFirstFilesOfALongListAreExpanded() {
        let diff = makeDiff(limit + 5)
        XCTAssertEqual(expansion(for: diff).collapsedPaths(in: diff, needed: []), (limit..<limit + 5).map(fileName))
    }

    func testTheLinesAreLimitedTooButTheFirstFileIsAlwaysExpanded() {
        // Three header lines each.
        let half = DiffFileExpansion.lineLimit / 2 - 3
        XCTAssertEqual(expansion(for: makeDiff(4, lines: half)).paths, [fileName(0), fileName(1)])
        XCTAssertEqual(expansion(for: makeDiff(4, lines: half + 1)).paths, [fileName(0)])
        XCTAssertEqual(expansion(for: makeDiff(4, lines: DiffFileExpansion.lineLimit * 2)).paths, [fileName(0)])
    }

    func testFilesWithoutADiffToShowAreNeitherCountedNorCollapsed() {
        let diff = makeDiff((0..<30).map { changedFile("a\(fileName($0))", isBinary: true) } + makeDiff(limit + 1).files)
        XCTAssertEqual(expansion(for: diff).collapsedPaths(in: diff, needed: []), [fileName(limit)])
    }

    func testAFileWithACommentIsExpandedBeyondTheLimitAndStaysSo() {
        let diff = makeDiff(limit + 5), commented = fileName(limit + 3)
        // Before the next refresh, a comment that just came in counts at once.
        XCTAssertFalse(expansion(for: diff).collapsedPaths(in: diff, needed: [commented]).contains(commented))
        // Deleting it does not collapse the file under the user's eyes.
        var expansion = expansion(for: diff, needed: [commented, "gone"])
        expansion.update(for: diff, needed: [])
        XCTAssertEqual(expansion.collapsedPaths(in: diff, needed: []), [fileName(limit), fileName(limit + 1), fileName(limit + 2), fileName(limit + 4)])
        XCTAssertFalse(expansion.paths.contains("gone"))
    }

    func testMoreFilesAreShownInBoundedBatches() {
        let diff = makeDiff(2 * limit + 5)
        var expansion = expansion(for: diff)
        expansion.showMore(in: diff, needed: [])
        XCTAssertEqual(expansion.collapsedPaths(in: diff, needed: []), (2 * limit..<2 * limit + 5).map(fileName))
        expansion.showMore(in: diff, needed: [])
        XCTAssertEqual(expansion.collapsedPaths(in: diff, needed: []), [])
        // A batch of files too long for the limit still shows one.
        let long = makeDiff(3, lines: DiffFileExpansion.lineLimit + 1)
        expansion = self.expansion(for: long)
        expansion.showMore(in: long, needed: [])
        XCTAssertEqual(expansion.collapsedPaths(in: long, needed: []), [fileName(2)])
    }

    func testAnEqualOrChangedDiffKeepsWhatWasExpanded() {
        let diff = makeDiff(limit + 5), last = fileName(limit + 4)
        var expansion = expansion(for: diff)
        expansion.show(last)
        let before = expansion
        expansion.update(for: diff, needed: [])
        XCTAssertEqual(expansion, before)
        // New files at the top wait for the user, and nothing collapses.
        let changed = makeDiff([changedFile("a")] + makeDiff(limit + 5, tag: "x").files)
        expansion.update(for: changed, needed: [])
        XCTAssertEqual(expansion, before)
        // A restored file makes room for the next one.
        let fewer = makeDiff(Array(makeDiff(limit + 3).files.dropFirst()))
        expansion.update(for: fewer, needed: [])
        XCTAssertEqual(expansion.collapsedPaths(in: fewer, needed: []), [fileName(limit + 1), fileName(limit + 2)])
    }
}

/// A diff of many files in the real Changes panel.
@MainActor
final class LargeDiffPanelTests: XCTestCase {
    private struct Panel: View {
        let model: AppModel
        var body: some View {
            if let session = model.selectedSession { MainWindowView(model: model).changeWorkflowPanel(session) }
        }
    }

    private struct Fixture {
        let model: AppModel
        let id: UUID
        let other: UUID
        let window: NSWindow
        let host: NSView
        @MainActor var changes: ChangeReviewModel { model.changes }
    }

    private let limit = DiffFileExpansion.fileLimit
    private static let assistiveAppIsActive = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    /// SwiftUI has elements to read only while an assistive app is active.
    override func setUp() async throws { NSApplication.shared.accessibilitySetValue(true, forAttribute: Self.assistiveAppIsActive) }
    override func tearDown() async throws { NSApplication.shared.accessibilitySetValue(false, forAttribute: Self.assistiveAppIsActive) }

    private func makeFixture() throws -> Fixture {
        func record() -> SessionRecord {
            let id = UUID()
            return SessionRecord(
                id: id, provider: .codex, sourceRepositoryPath: "/tmp/source", workspacePath: "/tmp/\(id.uuidString)",
                snapshotCommit: String(repeating: "a", count: 40), sourceWasDirty: false, policy: SessionPolicy(accessMode: .isolatedChanges)
            )
        }
        let first = record(), second = record()
        let model = try makeTestAppModel(sessions: [first, second])
        // There is no workspace to read, so the tests show their own diffs.
        model.readChangeDiff = { _, _ in throw AgentBridgeError.sessionMismatch(AgentBridgeError.sessionBusyMessage) }
        selectSession(first.id, in: model)
        let deadline = Date().addingTimeInterval(10)
        while !model.changeDiffLoadsInFlight.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Panel(model: model))
        host.sizingOptions = []
        window.contentView = host
        settle()
        return Fixture(model: model, id: first.id, other: second.id, window: window, host: host)
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func diffs(_ fixture: Fixture) -> [DiffContainerView] { views(DiffContainerView.self, in: fixture.host) }

    /// SwiftUI's elements have the accessibility methods but not the protocol.
    private func read(_ selector: Selector, of element: NSObject) -> Any? {
        element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    /// Reading the elements is what an assistive app does.
    private func elements(in element: Any) -> [NSObject] {
        guard let element = element as? NSObject else { return [] }
        let children = read(#selector(NSAccessibilityProtocol.accessibilityChildren), of: element) as? [Any] ?? []
        return [element] + children.flatMap { elements(in: $0) }
    }

    private func texts(_ fixture: Fixture) -> [String] {
        elements(in: fixture.host).compactMap { read(#selector(NSAccessibilityProtocol.accessibilityValue), of: $0) as? String }
    }

    private func button(_ label: String, in fixture: Fixture) -> NSObject? {
        elements(in: fixture.host).first { read(#selector(NSAccessibilityProtocol.accessibilityLabel), of: $0) as? String == label }
    }

    private func press(_ label: String, in fixture: Fixture, line: UInt = #line) throws {
        _ = try XCTUnwrap(button(label, in: fixture), label, line: line).perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
        settle()
    }

    func testEveryFileIsListedAndTheCollapsedDiffsAreCountedAndShownOnRequest() throws {
        let fixture = try makeFixture(), count = limit + 25
        fixture.changes.showChangeDiff(makeDiff(count), for: fixture.id)
        settle()
        XCTAssertEqual(diffs(fixture).count, limit)
        let shown = texts(fixture)
        for index in 0..<count { XCTAssertTrue(shown.contains(fileName(index)), fileName(index)) }
        let notice = "Files whose diff is collapsed and not shown yet: 25 of \(count). Accepting or applying includes them."
        XCTAssertEqual(shown.filter { $0 == notice }.count, 2, "Above the files and beside Accept.")

        try press("Show the diff of \(fileName(count - 1))", in: fixture)
        XCTAssertEqual(diffs(fixture).last?.patch?.path, fileName(count - 1))
        XCTAssertNil(button("Show the diff of \(fileName(count - 1))", in: fixture))
        try press("Show more diffs", in: fixture)
        XCTAssertEqual(diffs(fixture).count, 2 * limit + 1)
        try press("Show more diffs", in: fixture)
        XCTAssertEqual(diffs(fixture).count, count)
        XCTAssertNil(button("Show more diffs", in: fixture))
        XCTAssertFalse(texts(fixture).contains { $0.hasPrefix("Files whose diff is collapsed") })
    }

    func testARefreshAndAnActionKeepTheDiffsThatAreDrawn() throws {
        let fixture = try makeFixture(), last = fileName(limit + 4)
        fixture.changes.showChangeDiff(makeDiff(limit + 5), for: fixture.id)
        fixture.changes.showDiff(of: last, for: fixture.id)
        settle()
        let before = diffs(fixture)
        XCTAssertEqual(before.count, limit + 1)
        before[3].select(4...5)
        fixture.changes.showChangeDiff(makeDiff(limit + 5), for: fixture.id)
        XCTAssertTrue(fixture.model.beginSessionAction(on: fixture.id))
        settle()
        fixture.model.endSessionAction(on: fixture.id)
        settle()
        let after = diffs(fixture)
        XCTAssertEqual(after.map(ObjectIdentifier.init), before.map(ObjectIdentifier.init))
        XCTAssertEqual(after[3].textView.lineSelection, .lines(4...5))
    }

    func testAnEqualDiffIsNotStoredAgain() throws {
        let fixture = try makeFixture()
        fixture.changes.showChangeDiff(makeDiff(3), for: fixture.id)
        var changed = false
        withObservationTracking { _ = fixture.changes.changeDiff(for: fixture.id) } onChange: { changed = true }
        fixture.changes.showChangeDiff(makeDiff(3), for: fixture.id)
        XCTAssertFalse(changed)
        fixture.changes.showChangeDiff(makeDiff(3, tag: "x"), for: fixture.id)
        XCTAssertTrue(changed)
        XCTAssertEqual(fixture.changes.changeDiff(for: fixture.id), makeDiff(3, tag: "x"))
    }

    func testExpandedDiffsBelongToTheirSession() throws {
        let fixture = try makeFixture(), changes = fixture.changes, count = limit + 5, last = fileName(limit + 4)
        changes.showChangeDiff(makeDiff(count), for: fixture.id)
        changes.showDiff(of: last, for: fixture.id)
        selectSession(fixture.other, in: fixture.model)
        changes.showChangeDiff(makeDiff(count), for: fixture.other)
        XCTAssertEqual(changes.collapsedDiffPaths(for: fixture.other), (limit..<count).map(fileName))
        changes.showMoreDiffs(for: fixture.other)
        // The first session's diff was cleared meanwhile, as during a run.
        selectSession(fixture.id, in: fixture.model)
        changes.showChangeDiff(makeDiff(count), for: fixture.id)
        XCTAssertEqual(changes.collapsedDiffPaths(for: fixture.id), (limit..<count - 1).map(fileName))
    }

    func testAnOpenCommentAndSavedOnesExpandTheirFiles() throws {
        let fixture = try makeFixture(), changes = fixture.changes, drafts = fixture.changes.drafts
        let diff = makeDiff(limit + 5), saved = diff.files[limit + 1], open = diff.files[limit + 3]
        XCTAssertTrue(drafts.beginComment(sessionID: fixture.id, patch: drafts.patch(for: saved), lines: 4...4))
        drafts.draft(for: fixture.id).editorText = "Saved"
        drafts.saveComment(sessionID: fixture.id)
        changes.showChangeDiff(diff, for: fixture.id)
        XCTAssertTrue(drafts.beginComment(sessionID: fixture.id, patch: drafts.patch(for: open), lines: 5...5))
        drafts.draft(for: fixture.id).editorText = "Not saved yet"
        settle()
        XCTAssertEqual(diffs(fixture).compactMap(\.patch?.path), (0..<limit).map(fileName) + [saved.path, open.path])
        XCTAssertEqual(views(CommentNSTextView.self, in: fixture.host).map(\.string), ["Not saved yet"])

        // Expanding others and a refresh leave the text alone.
        changes.showMoreDiffs(for: fixture.id)
        changes.showChangeDiff(diff, for: fixture.id)
        settle()
        XCTAssertEqual(changes.collapsedDiffPaths(for: fixture.id), [])
        XCTAssertEqual(views(CommentNSTextView.self, in: fixture.host).map(\.string), ["Not saved yet"])
        XCTAssertEqual(drafts.draft(for: fixture.id).comments.map(\.text), ["Saved"])
    }

    // MARK: Cost

    /// Seconds the main thread works until it is idle again. Other programs
    /// slow this down less than they do the clock on the wall.
    private func cost(_ action: () -> Void) -> Double {
        func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
        let start = now()
        action()
        var last = now(), quietSince = Date()
        while Date().timeIntervalSince(quietSince) < 0.4 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if now() - last > 0.01 { quietSince = Date() }
            last = now()
        }
        return last - start
    }

    /// 150 files of 200 lines took several seconds, and most of it again after
    /// every action. The same panel with everything expanded is the yardstick,
    /// so a slow machine does not fail this.
    func testOpeningALargeDiffCostsMuchLessThanDrawingAllOfIt() throws {
        let fixture = try makeFixture(), diff = makeDiff(150, lines: 200)
        _ = cost {}
        let open = cost { fixture.changes.showChangeDiff(diff, for: fixture.id) }
        XCTAssertGreaterThan(elements(in: fixture.host).count, 150)
        let refresh = cost { fixture.changes.showChangeDiff(makeDiff(150, lines: 200), for: fixture.id) }
        let action = cost { XCTAssertTrue(fixture.model.beginSessionAction(on: fixture.id)) }
        fixture.model.endSessionAction(on: fixture.id)
        // Clearing once drew every collapsed diff just to remove it.
        let clear = cost { fixture.changes.clearChangeDiff() }
        fixture.changes.showChangeDiff(diff, for: fixture.id)
        while !fixture.changes.collapsedDiffPaths(for: fixture.id).isEmpty { fixture.changes.showMoreDiffs(for: fixture.id) }
        _ = cost { fixture.changes.clearChangeDiff() }
        let everything = cost { fixture.changes.showChangeDiff(diff, for: fixture.id) }
        print(String(format: "APPLY-COST large diff: open %.2f s, equal refresh %.2f s, action %.2f s, clear %.2f s, everything expanded %.2f s", open, refresh, action, clear, everything))
        XCTAssertLessThan(open, everything * 0.7)
        XCTAssertLessThan(refresh, everything * 0.25)
        XCTAssertLessThan(action, everything * 0.4)
        XCTAssertLessThan(clear, open * 0.7)
    }
}
