import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// The sheet that updates an open pull request: nothing runs before its button,
/// and everything it reports stays with the session it was opened for.
@MainActor
final class PullRequestUpdateModelTests: XCTestCase {
    private struct Timeout: Error {}

    /// Answers each preview and update when the test chooses.
    @MainActor
    private final class Calls {
        var previews: [(sessionID: UUID, answer: CheckedContinuation<PullRequestUpdatePreview, Error>)] = []
        var updates: [(sessionID: UUID, request: PullRequestUpdateRequest, answer: CheckedContinuation<PullRequestOutcome, Error>)] = []

        func attach(to model: PullRequestUpdateModel) {
            model.readPreview = { _, id in try await withCheckedThrowingContinuation { self.previews.append((id, $0)) } }
            model.runUpdate = { _, id, request, _ in try await withCheckedThrowingContinuation { self.updates.append((id, request, $0)) } }
        }
    }

    private nonisolated static let url = "https://github.com/example/repo/pull/1"
    private let diff = WorkspaceChangeDiff(
        baseCommit: String(repeating: "a", count: 40),
        files: [ChangeFileDiff(path: "a.txt", status: .modified, patch: "+fixed\n", isBinary: false)], patch: Data("+fixed\n".utf8)
    )

    /// The sheet's model does not keep its owner alive.
    private var appModel: AppModel?

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func record() -> SessionRecord {
        let id = UUID()
        var session = SessionRecord(
            id: id, provider: .codex, sourceRepositoryPath: "/tmp/source", workspacePath: "/tmp/\(id.uuidString)",
            snapshotCommit: String(repeating: "a", count: 40), sourceWasDirty: false,
            policy: SessionPolicy(accessMode: .isolatedChanges, workspaceReadOnly: false)
        )
        session.appliedBranchName = "topic"
        session.appliedCommit = "c1"
        session.appliedDiffDigest = "first"
        session.pushedRemote = "origin"
        session.pushedCommit = "c1"
        session.pullRequestURL = Self.url
        session.lastChangeRunAt = Date(timeIntervalSince1970: 1_000)
        session.verificationPassed = true
        session.verificationDiffDigest = diff.digest
        session.verificationCompletedAt = Date(timeIntervalSince1970: 2_000)
        return session
    }

    private func preview(_ id: UUID, digest: String? = nil, existingCommit: String? = nil) -> PullRequestUpdatePreview {
        PullRequestUpdatePreview(
            sessionID: id, pullRequestURL: Self.url, branchName: "topic", worktreePath: "/tmp/apply",
            remote: GitRemote(name: "origin", fetchURL: "x", pushURL: "x"), pushedCommit: "c1",
            changedFiles: [PullRequestUpdateFile(path: "a.txt", status: .modified)], commitMessage: "Proposed\n",
            existingCommit: existingCommit, verifiedDiffDigest: digest ?? diff.digest
        )
    }

    private func makeFixture() throws -> (model: AppModel, update: PullRequestUpdateModel, calls: Calls, a: SessionRecord, b: SessionRecord) {
        let a = record(), b = record()
        let model = try makeTestAppModel(sessions: [a, b])
        appModel = model
        let calls = Calls()
        calls.attach(to: model.changes.update)
        selectSession(a.id, in: model)
        model.changes.showChangeDiff(diff, for: a.id)
        return (model, model.changes.update, calls, a, b)
    }

    func testConfirmingSendsTheEditedMessageAndTheReviewedDiffOnce() async throws {
        let (model, update, calls, a, _) = try makeFixture()
        update.show()
        XCTAssertTrue(update.isShowingSheet)
        XCTAssertFalse(update.canStart, "The checks have not finished.")
        try await waitUntil { calls.previews.count == 1 }
        calls.previews[0].answer.resume(returning: preview(a.id))
        try await waitUntil { update.state?.isLoading == false }
        XCTAssertEqual(update.commitMessage, "Proposed\n")
        XCTAssertTrue(calls.updates.isEmpty, "Nothing runs before the button.")

        update.commitMessage = "Edited\n"
        update.start()
        update.start()
        XCTAssertFalse(update.canStart)
        try await waitUntil { !calls.updates.isEmpty }
        XCTAssertEqual(calls.updates.map(\.request), [PullRequestUpdateRequest(commitMessage: "Edited\n", reviewedDiffDigest: diff.digest)])
        XCTAssertTrue(model.sessionIsInUse(a.id))
        calls.updates[0].answer.resume(returning: PullRequestOutcome(steps: [], commit: "c2", pullRequestURL: Self.url))
        try await waitUntil { update.state?.isDone == true }
        XCTAssertFalse(update.canStart)
        XCTAssertFalse(model.sessionIsInUse(a.id))
        XCTAssertEqual(calls.updates.count, 1)
    }

    func testADiffOtherThanTheOneShownIsNotOffered() async throws {
        let (_, update, calls, a, _) = try makeFixture()
        update.show()
        try await waitUntil { calls.previews.count == 1 }
        calls.previews[0].answer.resume(returning: preview(a.id, digest: "newer"))
        try await waitUntil { update.state?.isLoading == false }
        XCTAssertNil(update.state?.preview)
        XCTAssertNotNil(update.state?.error)
        XCTAssertFalse(update.canStart)
    }

    func testAFailedPushKeepsItsReasonAndCanBeRetried() async throws {
        let (_, update, calls, a, _) = try makeFixture()
        update.show()
        try await waitUntil { calls.previews.count == 1 }
        calls.previews[0].answer.resume(returning: preview(a.id))
        try await waitUntil { update.canStart }
        update.commitMessage = "Edited\n"
        update.start()
        try await waitUntil { calls.updates.count == 1 }
        calls.updates[0].answer.resume(throwing: AgentBridgeError.pullRequestStepFailed(.push, "no network"))
        try await waitUntil { calls.previews.count == 2 }
        calls.previews[1].answer.resume(returning: preview(a.id, existingCommit: "c2"))
        try await waitUntil { update.canStart }
        XCTAssertEqual(update.state?.failedStep, .push)
        XCTAssertEqual(update.state?.error, "The push step failed: no network")
        XCTAssertEqual(update.commitMessage, "Edited\n")
        update.start()
        try await waitUntil { calls.updates.count == 2 }
        XCTAssertNil(update.state?.error)
        calls.updates[1].answer.resume(returning: PullRequestOutcome(steps: [], commit: "c2", pullRequestURL: Self.url))
        try await waitUntil { update.state?.isDone == true }
    }

    func testTheSheetStaysWithItsSession() async throws {
        let (model, update, calls, a, b) = try makeFixture()
        update.show()
        try await waitUntil { calls.previews.count == 1 }
        selectSession(b.id, in: model)
        XCTAssertFalse(update.isShowingSheet)
        model.changes.showChangeDiff(diff, for: b.id)
        update.show()
        try await waitUntil { calls.previews.count == 2 }
        calls.previews[0].answer.resume(returning: preview(a.id))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(update.state?.preview, "A's answer is not shown for B.")
        calls.previews[1].answer.resume(returning: preview(b.id))
        try await waitUntil { update.canStart }
        XCTAssertEqual(update.state?.preview?.sessionID, b.id)
        model.changes.forget(sessionID: b.id)
        XCTAssertFalse(update.isShowingSheet)
        XCTAssertNil(update.state)
    }

    func testChangesThatAreNotVerifiedOrConfirmedCannotOpenTheSheet() throws {
        let (model, update, calls, a, _) = try makeFixture()
        XCTAssertTrue(update.canShow(for: a))
        let unreadable = WorkspaceChangeDiff(
            baseCommit: diff.baseCommit,
            files: [ChangeFileDiff(path: "a.txt", status: .modified, patch: "+fixed\n", isBinary: false, hasUndecodableText: true)], patch: diff.patch
        )
        model.changes.showChangeDiff(nil, for: a.id)
        model.changes.showChangeDiff(unreadable, for: a.id)
        XCTAssertFalse(update.canShow(for: a), "Files not fully shown need the same confirmation as applying.")
        model.changes[partiallyShownFilesConfirmed: a.id] = true
        XCTAssertTrue(update.canShow(for: a))
        model.changes.showChangeDiff(WorkspaceChangeDiff(baseCommit: diff.baseCommit, files: diff.files, patch: Data("+other\n".utf8)), for: a.id)
        XCTAssertFalse(update.canShow(for: a))
        update.show()
        XCTAssertFalse(update.isShowingSheet)
        XCTAssertTrue(calls.previews.isEmpty)
    }
}
