import AgentBridgeCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentBridgeApp

/// Where the keyboard and the scroll position go when a diff comment is opened
/// and closed, in the real Changes panel at the height it has in the default
/// window. The change request field, whose text a stray key could replace, must
/// never get the keyboard.
@MainActor
final class DiffCommentFocusTests: XCTestCase {
    private struct Panel: View {
        let model: AppModel
        var body: some View {
            if let session = model.selectedSession { MainWindowView(model: model).changeWorkflowPanel(session) }
        }
    }

    private struct Fixture {
        let model: AppModel
        let id: UUID
        let window: NSWindow
        let host: NSView
    }

    private let request = "My whole request"

    private func file(_ path: String) -> ChangeFileDiff {
        let lines = (1...60).map { "+line \($0)\n" }.joined()
        return ChangeFileDiff(path: path, status: .added, patch: "--- /dev/null\n+++ b/\(path)\n@@ -0,0 +1,60 @@\n" + lines, isBinary: false)
    }

    private func diff(_ paths: [String]) -> WorkspaceChangeDiff {
        WorkspaceChangeDiff(baseCommit: "base", files: paths.map(file), patch: Data(paths.joined().utf8))
    }

    private func makeFixture(_ paths: [String] = ["a.txt", "b.txt"], prepare: (AppModel, UUID) -> Void = { _, _ in }) throws -> Fixture {
        let id = UUID()
        let record = SessionRecord(
            id: id, provider: .codex, sourceRepositoryPath: "/tmp/source", workspacePath: "/tmp/\(id.uuidString)",
            snapshotCommit: String(repeating: "a", count: 40), sourceWasDirty: false, policy: SessionPolicy(accessMode: .isolatedChanges)
        )
        let model = try makeTestAppModel(sessions: [record])
        // The fixture has no workspace, so let the load at start fail first.
        try wait { model.changeDiffLoadsInFlight.isEmpty }
        model.changes.drafts.draft(for: id).requestText = request
        model.changes.showChangeDiff(diff(paths), for: id)
        prepare(model, id)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 170), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Panel(model: model))
        window.contentView = host
        settle()
        return Fixture(model: model, id: id, window: window, host: host)
    }

    private struct Timeout: Error {}

    private func wait(_ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw Timeout() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// Longer than the box needs to find its place, so a late change shows.
    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    /// The part of the view inside the window. A view that does not clip can
    /// report a visible area beyond its bounds.
    private func onScreen(_ view: NSView) -> NSRect { view.visibleRect.intersection(view.bounds) }

    private func diffs(_ fixture: Fixture) -> [DiffContainerView] { views(DiffContainerView.self, in: fixture.host) }

    private func requestField(_ fixture: Fixture) throws -> NSTextView {
        try XCTUnwrap(views(AttachmentAwareTextView.self, in: fixture.host).first { $0.string == request })
    }

    private func assertEditorIsReady(_ fixture: Fixture, line: UInt = #line) throws {
        settle()
        let box = try XCTUnwrap(fixture.window.firstResponder as? CommentNSTextView, "\(String(describing: fixture.window.firstResponder))", line: line)
        let scroll = try XCTUnwrap(box.enclosingScrollView, line: line)
        XCTAssertEqual(onScreen(scroll).height, scroll.bounds.height, accuracy: 1, "The whole box is on screen.", line: line)
        box.insertText("typed", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(fixture.model.changes.drafts.draft(for: fixture.id).editorText.hasSuffix("typed"), line: line)
        XCTAssertEqual(fixture.model.changes.drafts.draft(for: fixture.id).requestText, request, line: line)
    }

    private func open(_ fixture: Fixture, file index: Int = 0) throws -> DiffContainerView {
        let container = diffs(fixture)[index]
        container.select(10...11)
        settle()
        container.textView.commentOnSelectedLines(nil)
        return container
    }

    func testOpeningACommentShowsItsBoxAndTakesTheKeyboard() throws {
        for index in 0...1 {
            let fixture = try makeFixture()
            _ = try open(fixture, file: index)
            try assertEditorIsReady(fixture)
        }
    }

    func testOpeningFromTheRequestFieldMovesTheKeyboardOutOfIt() throws {
        let fixture = try makeFixture()
        XCTAssertTrue(fixture.window.makeFirstResponder(try requestField(fixture)))
        // A selection made without the keyboard, as assistive tools do.
        let container = diffs(fixture)[0]
        container.textView.setSelectedRange(NSRange(try XCTUnwrap(container.patch?.utf16Range(ofLines: 10...10))))
        settle()
        container.textView.commentOnSelectedLines(nil)
        try assertEditorIsReady(fixture)
    }

    func testSavingCancellingOrDeletingReturnsTheKeyboardToTheDiff() throws {
        for step in 0...2 {
            let fixture = try makeFixture()
            let container = try open(fixture)
            try assertEditorIsReady(fixture)
            let drafts = fixture.model.changes.drafts
            if step == 0 {
                drafts.saveComment(sessionID: fixture.id)
            } else if step == 1 {
                drafts.cancelComment(sessionID: fixture.id)
            } else {
                drafts.saveComment(sessionID: fixture.id)
                let comment = try XCTUnwrap(drafts.draft(for: fixture.id).comments.first)
                settle()
                // Edit, then delete the comment that is open.
                XCTAssertTrue(drafts.beginEditing(sessionID: fixture.id, commentID: comment.id))
                try assertEditorIsReady(fixture)
                drafts.deleteComment(sessionID: fixture.id, commentID: comment.id)
            }
            settle()
            XCTAssertTrue(views(CommentNSTextView.self, in: fixture.host).isEmpty)
            XCTAssertTrue(fixture.window.firstResponder === container.textView, "\(step): \(String(describing: fixture.window.firstResponder))")
            XCTAssertEqual(drafts.draft(for: fixture.id).requestText, request)
        }
    }

    func testARefusedSecondCommentShowsTheOpenOne() throws {
        let fixture = try makeFixture()
        _ = try open(fixture, file: 0)
        try assertEditorIsReady(fixture)
        _ = try open(fixture, file: 1)
        XCTAssertEqual(fixture.model.changes.drafts.draft(for: fixture.id).notice, .finishOpenComment)
        XCTAssertEqual(fixture.model.changes.drafts.draft(for: fixture.id).editor?.path, "a.txt")
        try assertEditorIsReady(fixture)
    }

    func testACommentWhoseFileIsGoneIsEditedInTheBar() throws {
        let fixture = try makeFixture()
        _ = try open(fixture)
        try assertEditorIsReady(fixture)
        let drafts = fixture.model.changes.drafts
        drafts.saveComment(sessionID: fixture.id)
        fixture.model.changes.showChangeDiff(diff(["b.txt"]), for: fixture.id)
        settle()
        let comment = try XCTUnwrap(drafts.draft(for: fixture.id).comments.first)
        XCTAssertTrue(drafts.beginEditing(sessionID: fixture.id, commentID: comment.id))
        try assertEditorIsReady(fixture)
        drafts.cancelComment(sessionID: fixture.id)
        settle()
        // There is no diff to return to, and no other text gets the keyboard.
        XCTAssertFalse(fixture.window.firstResponder is NSText, "\(String(describing: fixture.window.firstResponder))")
    }

    func testAnEditorKeptFromBeforeDoesNotTakeTheKeyboard() throws {
        let fixture = try makeFixture { model, id in
            let drafts = model.changes.drafts
            drafts.beginComment(sessionID: id, patch: drafts.patch(for: self.file("a.txt")), lines: 10...10)
            XCTAssertTrue(drafts.draft(for: id).takeEditorFocusRequest())
        }
        XCTAssertEqual(views(CommentNSTextView.self, in: fixture.host).count, 1)
        XCTAssertFalse(fixture.window.firstResponder is CommentNSTextView)
    }

    func testRevealingLinesScrollsThePanelToTheDiffToo() throws {
        let fixture = try makeFixture()
        let container = diffs(fixture)[1]
        XCTAssertTrue(onScreen(container).isEmpty)
        container.reveal(50...51)
        settle()
        XCTAssertTrue(fixture.window.firstResponder === container.textView)
        XCTAssertEqual(container.textView.lineSelection, .lines(50...51))
        var shown: [Int] = []
        container.textView.enumerateLines(in: onScreen(container.textView)) { index, _ in shown.append(index) }
        XCTAssertTrue(shown.contains(50), "\(shown)")
    }

    func testTheRequestFieldNeverWaitsWithAllItsTextSelected() throws {
        let fixture = try makeFixture()
        // Making it first responder selects everything, as the window does when it opens.
        XCTAssertTrue(fixture.window.makeFirstResponder(try requestField(fixture)))
        settle()
        let editor = try XCTUnwrap(fixture.window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, request)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: (request as NSString).length, length: 0))
        // The user can still select all of it.
        editor.selectAll(nil)
        settle()
        XCTAssertEqual(editor.selectedRange().length, (request as NSString).length)
    }
}
