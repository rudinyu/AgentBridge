import AgentBridgeCore
import AppKit
import XCTest
@testable import AgentBridgeApp

/// The unsent change request and diff comments: one draft per session, kept
/// across restarts, and turned into request text only when the user asks.
@MainActor
final class ReviewDraftModelTests: XCTestCase {
    private struct Timeout: Error {}

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while try !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func record() -> SessionRecord {
        let id = UUID()
        return SessionRecord(
            id: id,
            provider: .codex,
            sourceRepositoryPath: "/tmp/source",
            workspacePath: "/tmp/\(id.uuidString)",
            snapshotCommit: String(repeating: "a", count: 40),
            sourceWasDirty: false,
            policy: SessionPolicy(accessMode: .isolatedChanges)
        )
    }

    private func diff(_ files: [(String, String)]) -> WorkspaceChangeDiff {
        WorkspaceChangeDiff(
            baseCommit: "base",
            files: files.map { ChangeFileDiff(path: $0.0, status: .modified, patch: "--- a\n+++ b\n" + $0.1, isBinary: false) },
            patch: Data(files.map(\.1).joined().utf8)
        )
    }

    private let body = "@@ -1,2 +1,2 @@\n a\n-b\n+c\n"

    private func makeModel(_ sessions: [SessionRecord], saveDelay: UInt64 = 0) throws -> AppModel {
        let model = try makeTestAppModel(sessions: sessions)
        model.changes.drafts.saveDelayNanoseconds = saveDelay
        return model
    }

    private func addComment(_ text: String, _ lines: ClosedRange<Int>, _ diff: WorkspaceChangeDiff, _ model: AppModel, _ id: UUID) {
        let drafts = model.changes.drafts
        XCTAssertTrue(drafts.beginComment(sessionID: id, patch: drafts.patch(for: diff.files[0]), lines: lines))
        drafts.draft(for: id).editorText = text
        drafts.saveComment(sessionID: id)
    }

    private func saved(_ model: AppModel, _ id: UUID) throws -> ReviewDraft {
        try XCTUnwrap(model.service).reviewDraft(sessionID: id).draft
    }

    /// A second window over the same store.
    private func reopen(_ model: AppModel) throws -> AppModel {
        let store = try XCTUnwrap(model.service?.store)
        let other = AppModel(store: store, service: try BridgeService(store: store))
        other.changes.drafts.saveDelayNanoseconds = 0
        other.refresh()
        return other
    }

    // MARK: Per session

    func testRequestTextAndCommentsBelongToOneSession() throws {
        let a = record(), b = record()
        let model = try makeModel([a, b])
        let drafts = model.changes.drafts
        let shown = diff([("x.txt", body)])
        drafts.draft(for: a.id).requestText = "Only for A"
        addComment("About A", 4...4, shown, model, a.id)
        XCTAssertEqual(drafts.draft(for: b.id).requestText, "")
        XCTAssertEqual(drafts.draft(for: b.id).comments, [])
        XCTAssertEqual(drafts.draft(for: a.id).comments.map(\.text), ["About A"])
    }

    func testDraftingAPlanUsesTheSelectedSessionsRequest() throws {
        let a = record(), b = record()
        let model = try makeModel([a, b])
        model.changes.drafts.draft(for: a.id).requestText = "Only for A"
        model.selectedSessionID = b.id
        model.settings.usageMode = .subscription
        model.draftChangePlan()
        XCTAssertEqual(model.errorMessage, "Describe what should change before drafting a plan.")
        XCTAssertFalse(model.isRunning)
    }

    func testTheExplanationGoesToTheSessionItExplainsAndAsksOnlyThere() throws {
        let a = record(), b = record()
        let model = try makeModel([a, b])
        let drafts = model.changes.drafts
        model.selectedSessionID = a.id
        drafts.draft(for: a.id).requestText = "Mine A"
        drafts.draft(for: b.id).requestText = "Mine B"
        model.localHelper.failureExplanation = LocalHelperFill.Answer(sessionID: a.id, key: "k", text: "It failed because.")

        model.localHelper.useExplanationAsChangeRequest()
        XCTAssertTrue(model.localHelper.confirmReplacingChangeRequest)
        // The question lapses with a session switch, and a late answer changes nothing.
        model.selectedSessionID = b.id
        model.localHelper.copyExplanationIntoChangeRequest()
        XCTAssertEqual(drafts.draft(for: a.id).requestText, "Mine A")
        XCTAssertEqual(drafts.draft(for: b.id).requestText, "Mine B")

        model.selectedSessionID = a.id
        model.localHelper.useExplanationAsChangeRequest()
        model.selectedSessionDidChange()
        XCTAssertFalse(model.localHelper.confirmReplacingChangeRequest)

        model.localHelper.useExplanationAsChangeRequest()
        model.localHelper.copyExplanationIntoChangeRequest()
        XCTAssertEqual(drafts.draft(for: a.id).requestText, "It failed because.")
        XCTAssertEqual(drafts.draft(for: b.id).requestText, "Mine B")
    }

    func testAnEmptyFieldOfTheExplainedSessionIsFilledEvenWhenAnotherIsSelected() throws {
        let a = record(), b = record()
        let model = try makeModel([a, b])
        model.selectedSessionID = b.id
        model.localHelper.failureExplanation = LocalHelperFill.Answer(sessionID: a.id, key: "k", text: "Because.")
        model.localHelper.useExplanationAsChangeRequest()
        XCTAssertEqual(model.changes.drafts.draft(for: a.id).requestText, "Because.")
        XCTAssertEqual(model.changes.drafts.draft(for: b.id).requestText, "")
    }

    func testTheDiffOfAnotherSessionIsNotOfferedForComments() throws {
        let a = record(), b = record()
        let model = try makeModel([a, b])
        model.changes.showChangeDiff(diff([("x.txt", body)]), for: a.id)
        XCTAssertNotNil(model.changes.changeDiff(for: a.id))
        XCTAssertNil(model.changes.changeDiff(for: b.id))
        model.selectedSessionID = b.id
        model.selectedSessionDidChange()
        XCTAssertNil(model.changes.changeDiff(for: a.id))
    }

    // MARK: Comments

    func testAnEmptyCommentCannotBeSaved() throws {
        let a = record()
        let model = try makeModel([a])
        let drafts = model.changes.drafts
        let shown = diff([("x.txt", body)])
        drafts.beginComment(sessionID: a.id, patch: drafts.patch(for: shown.files[0]), lines: 4...4)
        drafts.draft(for: a.id).editorText = " \n"
        XCTAssertFalse(drafts.canSaveComment(in: drafts.draft(for: a.id)))
        drafts.saveComment(sessionID: a.id)
        XCTAssertEqual(drafts.draft(for: a.id).comments, [])
        XCTAssertNotNil(drafts.draft(for: a.id).editor)
    }

    func testAnOpenCommentWithTextIsNotReplacedByAnother() throws {
        let a = record()
        let model = try makeModel([a])
        let drafts = model.changes.drafts
        let shown = diff([("x.txt", body)])
        addComment("Saved", 3...3, shown, model, a.id)
        let draft = drafts.draft(for: a.id)
        let patch = drafts.patch(for: shown.files[0])
        XCTAssertTrue(drafts.beginComment(sessionID: a.id, patch: patch, lines: 4...4))
        // Nothing typed yet, so another place may take over.
        XCTAssertTrue(drafts.beginComment(sessionID: a.id, patch: patch, lines: 5...5))
        draft.editorText = "Half a thought"
        XCTAssertFalse(drafts.beginComment(sessionID: a.id, patch: patch, lines: 4...4))
        XCTAssertFalse(drafts.beginEditing(sessionID: a.id, commentID: draft.comments[0].id))
        XCTAssertEqual(draft.editorText, "Half a thought")
        XCTAssertEqual(draft.editor?.lines, [patch.lines[5]])
        XCTAssertEqual(draft.notice, .finishOpenComment)
    }

    func testEditingAndDeletingComments() throws {
        let a = record()
        let model = try makeModel([a])
        let drafts = model.changes.drafts
        let shown = diff([("x.txt", body)])
        addComment("One", 3...3, shown, model, a.id)
        addComment("Two", 4...5, shown, model, a.id)
        let draft = drafts.draft(for: a.id)
        drafts.beginEditing(sessionID: a.id, commentID: draft.comments[0].id)
        XCTAssertEqual(draft.editorText, "One")
        draft.editorText = "One, edited"
        drafts.saveComment(sessionID: a.id)
        XCTAssertEqual(draft.comments.map(\.text), ["One, edited", "Two"])
        drafts.deleteComment(sessionID: a.id, commentID: draft.comments[0].id)
        XCTAssertEqual(draft.comments.map(\.text), ["Two"])
        drafts.deleteAllComments(sessionID: a.id)
        XCTAssertEqual(draft.comments, [])
    }

    func testCommentsOnChangedLinesBecomeOutdatedAndTheOpenEditorKeepsItsText() throws {
        let a = record()
        let model = try makeModel([a])
        let drafts = model.changes.drafts
        let before = diff([("x.txt", body), ("y.txt", body)])
        addComment("Stays", 4...4, before, model, a.id)
        addComment("Goes", 5...5, before, model, a.id)
        drafts.beginComment(sessionID: a.id, patch: drafts.patch(for: before.files[0]), lines: 5...5)
        let draft = drafts.draft(for: a.id)
        draft.editorText = "Unsaved"
        XCTAssertEqual(drafts.review(of: draft, in: before).placed["x.txt"]?.map(\.lines), [4...4, 5...5])
        XCTAssertEqual(drafts.review(of: draft, in: before).editorLines, 5...5)

        let after = diff([("x.txt", "@@ -1,2 +1,2 @@\n a\n-b\n+changed\n")])
        let review = drafts.review(of: draft, in: after)
        XCTAssertEqual(review.placed["x.txt"]?.map(\.comment.text), ["Stays"])
        XCTAssertEqual(review.outdated["x.txt"]?.map(\.text), ["Goes"])
        XCTAssertNil(review.editorLines)
        XCTAssertEqual(draft.editorText, "Unsaved")
    }

    func testThePatchIsParsedOncePerText() {
        let drafts = ReviewDraftModel()
        let first = drafts.patch(for: diff([("x.txt", body)]).files[0])
        XCTAssertTrue(first === drafts.patch(for: diff([("x.txt", body)]).files[0]))
        XCTAssertFalse(first === drafts.patch(for: diff([("x.txt", body + "+")]).files[0]))
    }

    // MARK: Change request

    func testAddingFillsTheRequestAndAddingAgainReplacesTheBlock() throws {
        let a = record()
        let model = try makeModel([a])
        let shown = diff([("x.txt", body)])
        let draft = model.changes.drafts.draft(for: a.id)
        model.changes.showChangeDiff(shown, for: a.id)
        draft.requestText = "My own words"
        addComment("First", 4...4, shown, model, a.id)
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertTrue(draft.requestText.hasPrefix("My own words\n\n"))
        XCTAssertEqual(draft.notice, .added)
        XCTAssertFalse(model.isRunning, "Nothing is sent or drafted.")
        XCTAssertNil(a.changePlan)

        addComment("Second", 5...5, shown, model, a.id)
        model.changes.addCommentsToRequest(sessionID: a.id)
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertEqual(draft.requestText.components(separatedBy: "Comment: First").count, 2)
        XCTAssertEqual(draft.requestText.components(separatedBy: "Comment: Second").count, 2)
        XCTAssertTrue(draft.requestText.hasPrefix("My own words\n\n"))
    }

    func testABlockAddedEarlierCanBeUpdatedOrRemovedOnceItsLinesChange() throws {
        let a = record()
        let model = try makeModel([a])
        let drafts = model.changes.drafts
        let shown = diff([("x.txt", body)])
        let draft = drafts.draft(for: a.id)
        model.changes.showChangeDiff(shown, for: a.id)
        draft.requestText = "My own words"
        addComment("Goes", 4...4, shown, model, a.id)
        addComment("Stays", 5...5, shown, model, a.id)
        XCTAssertFalse(draft.requestHoldsComments)
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertTrue(draft.requestHoldsComments)
        XCTAssertFalse(drafts.requestHoldsOlderComments(draft, in: shown))
        draft.requestText += "\n\nAnd after"
        XCTAssertFalse(drafts.requestHoldsOlderComments(draft, in: shown))

        // The request waits for the user, and says that it is older.
        let withoutFirst = diff([("x.txt", "@@ -1,2 +1,2 @@\n a\n-B\n+c\n")])
        let before = draft.requestText
        model.changes.showChangeDiff(withoutFirst, for: a.id)
        XCTAssertEqual(draft.requestText, before)
        XCTAssertTrue(drafts.requestHoldsOlderComments(draft, in: withoutFirst))
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertFalse(draft.requestText.contains("Goes"))
        XCTAssertTrue(draft.requestText.contains("Comment: Stays"))
        XCTAssertFalse(drafts.requestHoldsOlderComments(draft, in: withoutFirst))

        // With no current comment left, the block goes and the user's words stay.
        let withoutBoth = diff([("x.txt", "@@ -1,2 +1,2 @@\n a\n-B\n+C\n")])
        model.changes.showChangeDiff(withoutBoth, for: a.id)
        XCTAssertTrue(drafts.requestHoldsOlderComments(draft, in: withoutBoth))
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertEqual(draft.requestText, "My own words\n\nAnd after")
        XCTAssertEqual(draft.notice, .removed)
        XCTAssertFalse(draft.requestHoldsComments)
        XCTAssertEqual(draft.comments.count, 2)
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertEqual(draft.requestText, "My own words\n\nAnd after")
    }

    func testAnOverLimitRequestAddsNothingAndSaysSo() throws {
        let a = record()
        let model = try makeModel([a])
        let shown = diff([("x.txt", body)])
        model.changes.showChangeDiff(shown, for: a.id)
        let draft = model.changes.drafts.draft(for: a.id)
        draft.requestText = String(repeating: "x", count: BridgeService.maximumChangePlanRequestBytes - 10)
        addComment("First", 4...4, shown, model, a.id)
        let before = draft.requestText
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertEqual(draft.requestText, before)
        guard case .overLimit(let excess) = draft.notice else { return XCTFail("\(String(describing: draft.notice))") }
        XCTAssertGreaterThan(excess, 0)
    }

    func testNothingIsAddedWhileThisSessionIsDrafting() throws {
        let a = record(), b = record()
        let model = try makeModel([a, b])
        let shown = diff([("x.txt", body)])
        model.changes.showChangeDiff(shown, for: a.id)
        addComment("First", 4...4, shown, model, a.id)
        model.changes.draftingSessionIDs = [a.id]
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertEqual(model.changes.drafts.draft(for: a.id).requestText, "")
        model.changes.draftingSessionIDs = [b.id]
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertNotEqual(model.changes.drafts.draft(for: a.id).requestText, "")
    }

    // MARK: Saving

    func testDraftsComeBackAfterARestartAndSendNothing() async throws {
        let a = record()
        let model = try makeModel([a])
        let shown = diff([("x.txt", body)])
        model.changes.showChangeDiff(shown, for: a.id)
        let draft = model.changes.drafts.draft(for: a.id)
        draft.requestText = "Words"
        addComment("First", 4...4, shown, model, a.id)
        model.changes.addCommentsToRequest(sessionID: a.id)
        model.changes.drafts.beginComment(sessionID: a.id, patch: model.changes.drafts.patch(for: shown.files[0]), lines: 5...5)
        draft.editorText = "Half"
        try await waitUntil { try self.saved(model, a.id).editor?.text == "Half" }

        let restarted = try reopen(model)
        let loaded = restarted.changes.drafts.draft(for: a.id)
        XCTAssertEqual(loaded.requestText, draft.requestText)
        XCTAssertEqual(loaded.comments, draft.comments)
        XCTAssertEqual(loaded.editorText, "Half")
        XCTAssertFalse(restarted.isRunning)
        XCTAssertNil(loaded.notice)
        // The block added before the restart is still replaced, not repeated.
        restarted.changes.showChangeDiff(shown, for: a.id)
        restarted.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertEqual(loaded.requestText.components(separatedBy: "Comment: First").count, 2)
        // Changed lines are found outdated on the first look.
        let changed = diff([("x.txt", "@@ -1,2 +1,2 @@\n a\n-B\n+c\n")])
        XCTAssertEqual(restarted.changes.drafts.review(of: loaded, in: changed).outdatedCount, 1)
    }

    func testTypingIsSavedAfterAPauseAndAtOnceOnASwitchOrTermination() async throws {
        let a = record(), b = record()
        let model = try makeModel([a, b], saveDelay: 60_000_000_000)
        model.selectedSessionID = a.id
        let drafts = model.changes.drafts
        drafts.draft(for: a.id).requestText = "Typed"
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(try saved(model, a.id).requestText, "", "Still waiting for a pause.")
        model.selectedSessionID = b.id
        model.selectedSessionDidChange()
        try await waitUntil { try self.saved(model, a.id).requestText == "Typed" }

        drafts.draft(for: b.id).requestText = "Last words"
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(try saved(model, b.id).requestText, "Last words")
    }

    func testTerminationKeepsTextTypedWhileASaveIsUnderWay() throws {
        let a = record()
        let model = try makeModel([a], saveDelay: 60_000_000_000)
        let drafts = model.changes.drafts
        drafts.draft(for: a.id).requestText = "One"
        drafts.saveNow()
        // The main actor never got to hear that the first save ended.
        drafts.draft(for: a.id).requestText = "Two"
        drafts.saveNowAndWait()
        XCTAssertEqual(try saved(model, a.id).requestText, "Two")
        XCTAssertNil(drafts.draft(for: a.id).problem)
    }

    func testClearingEverythingDeletesTheFile() async throws {
        let a = record()
        let model = try makeModel([a])
        let draft = model.changes.drafts.draft(for: a.id)
        draft.requestText = "x"
        try await waitUntil { try self.saved(model, a.id).requestText == "x" }
        draft.requestText = ""
        let service = try XCTUnwrap(model.service)
        try await waitUntil { try service.reviewDraft(sessionID: a.id).revision == nil }
        // And it can be used again afterwards.
        draft.requestText = "y"
        try await waitUntil { try self.saved(model, a.id).requestText == "y" }
    }

    func testTwoWindowsNeverEraseEachOthersText() async throws {
        let a = record()
        let first = try makeModel([a])
        let second = try reopen(first)
        let one = first.changes.drafts.draft(for: a.id), two = second.changes.drafts.draft(for: a.id)
        one.requestText = "From one"
        try await waitUntil { try self.saved(first, a.id).requestText == "From one" }

        // A window with nothing newer picks it up.
        second.changes.drafts.pickUpSavedDraft(for: a.id)
        try await waitUntil { two.requestText == "From one" }
        two.requestText = "From two"
        try await waitUntil { try self.saved(first, a.id).requestText == "From two" }

        // One that did not look first is stopped and asks.
        one.requestText = "From one again"
        try await waitUntil { one.problem == .conflict }
        XCTAssertEqual(try saved(first, a.id).requestText, "From two")
        XCTAssertEqual(one.requestText, "From one again")
        one.requestText = "Still typing"
        first.changes.drafts.saveNowAndWait()
        XCTAssertEqual(try saved(first, a.id).requestText, "From two")

        first.changes.drafts.keepThisDraft(for: a.id)
        try await waitUntil { try self.saved(first, a.id).requestText == "Still typing" }
        XCTAssertNil(one.problem)

        two.requestText = "Two once more"
        try await waitUntil { two.problem == .conflict }
        second.changes.drafts.useSavedDraft(for: a.id)
        XCTAssertEqual(two.requestText, "Still typing")
        XCTAssertNil(two.problem)
    }

    func testAnUnreadableFileIsLeftAloneUntilTheUserDeletesIt() async throws {
        let a = record()
        let model = try makeModel([a])
        let store = try XCTUnwrap(model.service?.store)
        let folder = store.rootURL.appendingPathComponent("review-drafts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(a.id.uuidString.lowercased()).json")
        try Data(#"{"version":99}"#.utf8).write(to: file)
        let draft = model.changes.drafts.draft(for: a.id)
        guard case .unreadable = draft.problem else { return XCTFail("\(String(describing: draft.problem))") }
        XCTAssertEqual(draft.requestText, "")
        draft.requestText = "Kept in memory"
        model.changes.drafts.saveNowAndWait()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), #"{"version":99}"#)

        model.changes.drafts.deleteUnreadableDraft(for: a.id)
        try await waitUntil { try self.saved(model, a.id).requestText == "Kept in memory" }
        XCTAssertNil(draft.problem)
    }

    func testAFailedSaveKeepsTheTextAndTheNextChangeTriesAgain() async throws {
        let a = record()
        let model = try makeModel([a])
        let store = try XCTUnwrap(model.service?.store)
        let blocker = store.rootURL.appendingPathComponent("review-drafts")
        let draft = model.changes.drafts.draft(for: a.id)
        try Data().write(to: blocker)
        draft.requestText = "Precious"
        try await waitUntil { draft.problem != nil }
        guard case .saveFailed = draft.problem else { return XCTFail("\(String(describing: draft.problem))") }
        XCTAssertEqual(draft.requestText, "Precious")
        try FileManager.default.removeItem(at: blocker)
        draft.requestText = "Precious!"
        try await waitUntil { try self.saved(model, a.id).requestText == "Precious!" }
        try await waitUntil { draft.problem == nil }
    }

    // MARK: Removal

    func testRemovingASessionDropsItsDraftAndAWaitingSave() async throws {
        let model = try makeTestAppModel()
        model.changes.drafts.saveDelayNanoseconds = 60_000_000_000
        let single = try await makeWorkspaceSession(model), bulk = try await makeWorkspaceSession(model)
        for session in [single, bulk] {
            model.changes.drafts.draft(for: session.id).requestText = "Saved"
            model.changes.drafts.saveNowAndWait()
            model.changes.drafts.draft(for: session.id).requestText = "Waiting to be saved"
        }
        model.reviewSessionRemoval(single.id)
        try await waitUntil { model.sessionRemovalPreview != nil }
        model.confirmSessionRemoval()
        try await waitUntil { !model.isRemovingSession }

        model.setSelectingSessions(true)
        model.selectAllShownSessions()
        model.reviewBulkSessionRemoval()
        try await waitUntil { model.bulkSessionRemovalReview != nil && !model.isRemovingSession }
        model.confirmBulkSessionRemoval()
        try await waitUntil { !model.isRemovingSession }

        XCTAssertNil(model.errorMessage)
        model.changes.drafts.saveNowAndWait()
        let folder = try XCTUnwrap(model.service?.store).rootURL.appendingPathComponent("review-drafts")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [".lock"])
        XCTAssertEqual(model.changes.drafts.draft(for: single.id).requestText, "")
        XCTAssertEqual(model.changes.drafts.draft(for: bulk.id).requestText, "")
    }

    private func makeWorkspaceSession(_ model: AppModel) async throws -> SessionRecord {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReviewDraftModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])
        let session = try await XCTUnwrap(model.service).createSession(sourcePath: source.path, provider: .codex, accessMode: .isolatedChanges)
        model.refresh()
        return session
    }

    // MARK: Text view

    func testTheTextViewKeepsSelectionAndScrollUntilThePatchChanges() throws {
        let text = "--- a\n+++ b\n@@ -0,0 +1,2000 @@\n" + (1...2000).map { "+line \($0)\n" }.joined()
        let patch = DiffPatch(path: "x", text: text)
        let view = DiffContainerView(inset: NSSize(width: 4, height: 4))
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        view.show(patch)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.textView.string, text)
        view.reveal(1_000...1_002)
        XCTAssertEqual(view.textView.lineSelection, .lines(1_000...1_002))
        XCTAssertGreaterThan(view.scrollView.contentView.bounds.minY, 1_000)
        // The lines on screen are found from their place, and only those.
        var shown: [Int] = []
        view.textView.enumerateLines(in: view.scrollView.contentView.bounds) { index, _ in shown.append(index) }
        XCTAssertTrue(shown.contains(1_000), "\(shown)")
        XCTAssertLessThan(shown.count, 60)
        let deadline = Date().addingTimeInterval(10)
        // Copying gives the diff text without line numbers.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ReviewDraftModelTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let types = view.textView.writablePasteboardTypes
        pasteboard.declareTypes(types, owner: nil)
        XCTAssertTrue(view.textView.writeSelection(to: pasteboard, types: types))
        XCTAssertEqual(pasteboard.string(forType: .string), "+line 998\n+line 999\n+line 1000\n")
        // The rest is laid out bit by bit, without moving what is on screen.
        while view.textView.frame.height < CGFloat(patch.lines.count) * DiffTextView.lineHeight, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertGreaterThanOrEqual(view.textView.frame.height, CGFloat(patch.lines.count) * DiffTextView.lineHeight)
        var later: [Int] = []
        view.textView.enumerateLines(in: view.scrollView.contentView.bounds) { index, _ in later.append(index) }
        XCTAssertEqual(later, shown)
        view.show(DiffPatch(path: "x", text: text + "\n"))
        XCTAssertEqual(view.textView.lineSelection, .nothingSelected)
    }

    func testEveryNoteOfTheReviewIsTranslated() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentBridgeApp/DiffReviewViews.swift")
        let source = try String(contentsOf: sources, encoding: .utf8)
        // `note(...)` and `warning(...)` take the text as a variable, which the label scanner cannot follow.
        let pattern = try NSRegularExpression(pattern: #"\b(?:note|warning)\("([^"]+)""#)
        let notes = pattern.matches(in: source, range: NSRange(source.startIndex..., in: source))
            .compactMap { Range($0.range(at: 1), in: source).map { String(source[$0]) } }
        XCTAssertGreaterThan(notes.count, 4)
        for note in notes { XCTAssertNotEqual(AppLocalization.display(note, language: .traditionalChinese), note) }
    }
}
