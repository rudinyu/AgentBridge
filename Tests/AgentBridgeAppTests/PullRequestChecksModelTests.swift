import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// CI results and logs stay with the session and pull request they were read
/// for, and a log is only ever added after what the user already wrote.
@MainActor
final class PullRequestChecksModelTests: XCTestCase {
    private struct Timeout: Error {}

    /// Answers each read when the test chooses.
    @MainActor
    private final class Reads {
        var checks: [(sessionID: UUID, answer: CheckedContinuation<PullRequestChecksReport, Error>)] = []
        var logs: [(sessionID: UUID, maximumBytes: Int, answer: CheckedContinuation<PullRequestCheckLog, Error>)] = []

        func attach(to model: PullRequestChecksModel) {
            model.readChecks = { _, id in try await withCheckedThrowingContinuation { self.checks.append((id, $0)) } }
            model.readLog = { _, id, _, bytes in try await withCheckedThrowingContinuation { self.logs.append((id, bytes, $0)) } }
        }
    }

    private nonisolated static let url = "https://github.com/example/repo/pull/1"
    private let failed = PullRequestCheck(name: "build", workflow: "CI", event: "push", bucket: .fail, state: "FAILURE", link: "https://github.com/example/repo/actions/runs/1/job/2", offersLog: true)

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Gives an answer that must be ignored the time to be applied by mistake.
    private func settle() async throws { try await Task.sleep(nanoseconds: 100_000_000) }

    private func record() -> SessionRecord {
        let id = UUID()
        var session = SessionRecord(
            id: id, provider: .codex, sourceRepositoryPath: "/tmp/source", workspacePath: "/tmp/\(id.uuidString)",
            snapshotCommit: String(repeating: "a", count: 40), sourceWasDirty: false,
            policy: SessionPolicy(accessMode: .isolatedChanges, workspaceReadOnly: false)
        )
        session.pullRequestURL = Self.url
        return session
    }

    private func report(_ url: String = PullRequestChecksModelTests.url, _ checks: [PullRequestCheck] = []) -> PullRequestChecksReport {
        PullRequestChecksReport(
            url: url, state: .open, headCommit: "c", headIsPushedCommit: true, checks: checks, totalCheckCount: checks.count,
            summary: PullRequestChecksSummary(checks.map(\.bucket)), readAt: Date()
        )
    }

    private func makeFixture() throws -> (model: AppModel, reads: Reads, a: SessionRecord, b: SessionRecord) {
        let a = record(), b = record()
        let model = try makeTestAppModel(sessions: [a, b])
        let reads = Reads()
        reads.attach(to: model.changes.checks)
        selectSession(a.id, in: model)
        return (model, reads, a, b)
    }

    private func showLog(_ excerpt: String, _ model: AppModel, _ reads: Reads, _ id: UUID, check: PullRequestCheck? = nil) async throws {
        let count = reads.logs.count
        model.changes.checks.showLog(of: check ?? failed, sessionID: id)
        try await waitUntil { reads.logs.count == count + 1 }
        reads.logs[count].answer.resume(returning: PullRequestCheckLog(excerpt: excerpt, leftOutLineCount: 0, endIsMissing: false))
        try await waitUntil { model.changes.checks.failedLog?.isLoading == false }
    }

    // MARK: Results

    func testASlowReadOnlyReachesTheSessionItWasStartedFor() async throws {
        let (model, reads, a, b) = try makeFixture()
        let checks = model.changes.checks
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 1 }
        XCTAssertEqual(checks.results(for: a)?.isLoading, true)
        selectSession(b.id, in: model)
        reads.checks[0].answer.resume(returning: report(Self.url, [failed]))
        try await waitUntil { checks.results(for: a)?.isLoading == false }
        XCTAssertEqual(checks.results(for: a)?.report?.checks, [failed])
        XCTAssertNil(checks.results(for: b))
    }

    func testOnlyTheNewestReadIsShown() async throws {
        let (model, reads, a, _) = try makeFixture()
        let checks = model.changes.checks
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 1 }
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 2 }
        reads.checks[0].answer.resume(returning: report(Self.url, [failed]))
        try await settle()
        XCTAssertNil(checks.results(for: a)?.report)
        XCTAssertEqual(checks.results(for: a)?.isLoading, true)
        reads.checks[1].answer.resume(returning: report())
        try await waitUntil { checks.results(for: a)?.isLoading == false }
        XCTAssertEqual(checks.results(for: a)?.report?.summary, .noChecks)

        // A failure keeps the older results, which show when they were read.
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 3 }
        reads.checks[2].answer.resume(throwing: AgentBridgeError.invalidInput("No network."))
        try await waitUntil { checks.results(for: a)?.isLoading == false }
        XCTAssertEqual(checks.results(for: a)?.error, "No network.")
        XCTAssertNotNil(checks.results(for: a)?.report)
        XCTAssertNotEqual(model.errorMessage, "No network.", "It is shown beside the button only.")
    }

    func testResultsOfAnEarlierPullRequestAreDropped() async throws {
        let (model, reads, a, _) = try makeFixture()
        let checks = model.changes.checks
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 1 }
        reads.checks[0].answer.resume(returning: report())
        try await waitUntil { checks.results(for: a)?.isLoading == false }

        // Applying again forgets the pull request; a new one gets another address.
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 2 }
        var again = a
        again.pullRequestURL = "https://github.com/example/repo/pull/2"
        try XCTUnwrap(model.service).store.saveSession(again)
        model.refresh()
        try await waitUntil { model.sessions.first { $0.id == a.id }?.pullRequestURL == again.pullRequestURL }
        XCTAssertNil(checks.results(for: again))
        reads.checks[1].answer.resume(returning: report())
        try await settle()
        XCTAssertNil(checks.results(for: again))
        XCTAssertNil(checks.results(for: a), "The late answer was dropped, not kept for the old address.")

        // The App's record can be older than the store the results came from.
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 3 }
        reads.checks[2].answer.resume(returning: report("https://github.com/example/repo/pull/3", [failed]))
        try await waitUntil { checks.results(for: again)?.isLoading != true }
        XCTAssertNil(checks.results(for: again))
    }

    func testRemovingTheSessionClearsItsResultsAndLog() async throws {
        let (model, reads, a, _) = try makeFixture()
        let checks = model.changes.checks
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 1 }
        try await showLog("error: broken", model, reads, a.id)
        model.changes.forget(sessionID: a.id)
        reads.checks[0].answer.resume(returning: report())
        try await settle()
        XCTAssertNil(checks.results(for: a))
        XCTAssertNil(checks.failedLog)
        XCTAssertFalse(checks.isShowingLog)
    }

    // MARK: Log

    func testAddingALogKeepsTheUsersTextAndTheCommentsBlock() async throws {
        let (model, reads, a, b) = try makeFixture()
        let checks = model.changes.checks, drafts = model.changes.drafts
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 1 }
        reads.checks[0].answer.resume(returning: report())
        try await waitUntil { checks.results(for: a)?.isLoading == false }
        let patch = "--- a\n+++ b\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n"
        let diff = WorkspaceChangeDiff(
            baseCommit: "base", files: [ChangeFileDiff(path: "x.txt", status: .modified, patch: patch, isBinary: false)], patch: Data(patch.utf8)
        )
        model.changes.showChangeDiff(diff, for: a.id)
        let draft = drafts.draft(for: a.id)
        draft.requestText = "My own words"
        func comment(_ text: String, _ lines: ClosedRange<Int>) {
            XCTAssertTrue(drafts.beginComment(sessionID: a.id, patch: drafts.patch(for: diff.files[0]), lines: lines))
            draft.editorText = text
            drafts.saveComment(sessionID: a.id)
        }
        comment("First", 4...4)
        model.changes.addCommentsToRequest(sessionID: a.id)
        let before = draft.requestText

        try await showLog("error: broken", model, reads, a.id)
        XCTAssertEqual(checks.logText, "error: broken")
        checks.logText = "error: broken, edited"
        XCTAssertTrue(checks.canAddLog)
        checks.addLogToRequest()
        let block = PullRequestCheckRequest.block(for: failed, excerpt: "error: broken, edited")
        XCTAssertEqual(draft.requestText, before + "\n\n" + block)
        XCTAssertFalse(checks.isShowingLog)
        XCTAssertEqual(checks.results(for: a)?.notice, .added)
        XCTAssertEqual(drafts.draft(for: b.id).requestText, "")
        XCTAssertFalse(model.isRunning, "Nothing is sent or drafted.")

        // The same log again adds nothing, and the comments can still be updated.
        try await showLog("error: broken, edited", model, reads, a.id)
        checks.addLogToRequest()
        XCTAssertEqual(draft.requestText, before + "\n\n" + block)
        XCTAssertEqual(checks.results(for: a)?.notice, .alreadyThere)
        XCTAssertFalse(checks.isShowingLog)
        comment("Second", 5...5)
        model.changes.addCommentsToRequest(sessionID: a.id)
        XCTAssertTrue(draft.requestText.hasPrefix("My own words\n\n"))
        XCTAssertTrue(draft.requestText.hasSuffix("\n\n" + block))
        XCTAssertEqual(draft.requestText.components(separatedBy: "Comment: First").count, 2)
        XCTAssertEqual(draft.requestText.components(separatedBy: "Comment: Second").count, 2)

        // A changed log replaces its own block only.
        let commented = draft.requestText
        try await showLog("error: other", model, reads, a.id)
        checks.addLogToRequest()
        XCTAssertEqual(draft.requestText, commented.replacingOccurrences(of: "error: broken, edited", with: "error: other"))
        XCTAssertTrue(draft.requestHoldsComments)
    }

    /// Reads a log longer than any excerpt, cut to the size asked for as Core does.
    private func readLongLogs(_ model: AppModel, _ text: String = "error: broken") {
        model.changes.checks.readLog = { _, _, check, bytes in
            let excerpt = String(String(repeating: "\(check.name) \(text)\n", count: 1_000).prefix(bytes))
            return PullRequestCheckLog(excerpt: excerpt, leftOutLineCount: 1, endIsMissing: false)
        }
    }

    private func addLog(of check: PullRequestCheck, _ model: AppModel, _ id: UUID) async throws {
        let checks = model.changes.checks
        checks.showLog(of: check, sessionID: id)
        try await waitUntil { checks.failedLog?.isLoading == false }
        XCTAssertTrue(checks.canAddLog, "\(checks.requestBytesWithLog)")
        checks.addLogToRequest()
        XCTAssertFalse(checks.isShowingLog)
    }

    private func copies(of check: PullRequestCheck, in text: String) -> Int {
        text.components(separatedBy: "The CI check \"\(check.name)\"").count - 1
    }

    func testAddingTheSameLongLogAgainLeavesOneCopy() async throws {
        let (model, reads, a, _) = try makeFixture()
        let checks = model.changes.checks
        checks.check(sessionID: a.id)
        try await waitUntil { reads.checks.count == 1 }
        reads.checks[0].answer.resume(returning: report())
        try await waitUntil { checks.results(for: a)?.isLoading == false }
        readLongLogs(model)
        let draft = model.changes.drafts.draft(for: a.id)
        // With this much text the first log is already cut to what is left.
        for own in [445, 4_000] {
            draft.requestText = String(repeating: "x", count: own)
            try await addLog(of: failed, model, a.id)
            XCTAssertEqual(checks.results(for: a)?.notice, .added)
            let once = draft.requestText
            XCTAssertEqual(copies(of: failed, in: once), 1)
            try await addLog(of: failed, model, a.id)
            XCTAssertEqual(draft.requestText, once)
            XCTAssertEqual(checks.results(for: a)?.notice, .alreadyThere)
        }

        // A log that changed since takes the place of the old one.
        let own = String(repeating: "x", count: 4_000)
        draft.requestText += "\n\nAnd after"
        readLongLogs(model, "error: fails differently")
        try await addLog(of: failed, model, a.id)
        XCTAssertEqual(checks.results(for: a)?.notice, .added)
        XCTAssertEqual(copies(of: failed, in: draft.requestText), 1)
        XCTAssertTrue(draft.requestText.hasPrefix(own + "\n\nThe CI check"))
        XCTAssertTrue(draft.requestText.hasSuffix("\n\nAnd after"))
        XCTAssertTrue(draft.requestText.contains("fails differently"))
        XCTAssertFalse(draft.requestText.contains("error: broken"))
    }

    func testALogTheUserEditedInTheRequestIsKept() async throws {
        let (model, reads, a, _) = try makeFixture()
        let draft = model.changes.drafts.draft(for: a.id)
        try await showLog("error: first", model, reads, a.id)
        model.changes.checks.addLogToRequest()
        draft.requestText = draft.requestText.replacingOccurrences(of: "error: first", with: "error: first, my note")
        let edited = draft.requestText
        try await showLog("error: second", model, reads, a.id)
        model.changes.checks.addLogToRequest()
        XCTAssertEqual(draft.requestText, edited + "\n\n" + PullRequestCheckRequest.block(for: failed, excerpt: "error: second"))
    }

    func testTheLogsOfTwoChecksAreBothKeptAndReplacedSeparately() async throws {
        let (model, reads, a, _) = try makeFixture()
        let draft = model.changes.drafts.draft(for: a.id)
        let lint = PullRequestCheck(name: "lint", workflow: "CI", event: "push", bucket: .fail, state: "FAILURE", link: "https://github.com/example/repo/actions/runs/1/job/3", offersLog: true)
        func add(_ check: PullRequestCheck, _ excerpt: String) async throws {
            try await showLog(excerpt, model, reads, a.id, check: check)
            model.changes.checks.addLogToRequest()
        }
        try await add(failed, "error: one")
        try await add(lint, "error: two")
        try await add(failed, "error: three")
        XCTAssertEqual(
            draft.requestText,
            PullRequestCheckRequest.block(for: failed, excerpt: "error: three") + "\n\n" + PullRequestCheckRequest.block(for: lint, excerpt: "error: two")
        )

        // A removed session leaves nothing to replace.
        model.changes.checks.forget(sessionID: a.id)
        try await add(lint, "error: four")
        XCTAssertEqual(copies(of: lint, in: draft.requestText), 2)
    }

    func testALogThatDoesNotFitIsNotAddedAndStaysInTheSheet() async throws {
        let (model, reads, a, _) = try makeFixture()
        let checks = model.changes.checks
        let draft = model.changes.drafts.draft(for: a.id)
        try await showLog("short", model, reads, a.id)
        XCTAssertEqual(reads.logs[0].maximumBytes, BridgeService.defaultCheckLogExcerptBytes)

        draft.requestText = String(repeating: "x", count: 5_000)
        try await showLog("error", model, reads, a.id)
        let offered = reads.logs[1].maximumBytes
        XCTAssertLessThan(offered, 3_000)
        checks.logText = String(repeating: "e", count: offered)
        XCTAssertTrue(checks.canAddLog, "What is asked for fits: \(checks.requestBytesWithLog)")

        let edited = String(repeating: "失", count: 1_500)
        checks.logText = edited
        XCTAssertGreaterThan(checks.requestBytesWithLog, BridgeService.maximumChangePlanRequestBytes)
        checks.addLogToRequest()
        XCTAssertEqual(draft.requestText.utf8.count, 5_000)
        XCTAssertTrue(checks.isShowingLog)
        XCTAssertEqual(checks.logText, edited)
    }

    func testALogIsNotAddedWhileAPlanIsDraftedOrWithoutText() async throws {
        let (model, reads, a, _) = try makeFixture()
        let checks = model.changes.checks
        try await showLog("error: broken", model, reads, a.id)
        model.changes.draftingSessionIDs.insert(a.id)
        checks.addLogToRequest()
        XCTAssertEqual(model.changes.drafts.draft(for: a.id).requestText, "")
        XCTAssertTrue(checks.isShowingLog)
        model.changes.draftingSessionIDs.remove(a.id)
        checks.logText = " \n"
        XCTAssertFalse(checks.canAddLog)
    }

    func testTheLogSheetClosesWithItsSessionAndAddsNothingElsewhere() async throws {
        let (model, reads, a, b) = try makeFixture()
        let checks = model.changes.checks
        try await showLog("error: broken in A", model, reads, a.id)
        selectSession(b.id, in: model)
        XCTAssertFalse(checks.isShowingLog)
        checks.addLogToRequest()
        // Even if the sheet were still open, it would not add to or from A.
        checks.isShowingLog = true
        checks.addLogToRequest()
        for id in [a.id, b.id] { XCTAssertEqual(model.changes.drafts.draft(for: id).requestText, "") }

        // A log that arrives late does not fill the sheet of another check.
        selectSession(a.id, in: model)
        checks.showLog(of: failed, sessionID: a.id)
        try await waitUntil { reads.logs.count == 2 }
        selectSession(b.id, in: model)
        checks.showLog(of: failed, sessionID: b.id)
        try await waitUntil { reads.logs.count == 3 }
        reads.logs[1].answer.resume(returning: PullRequestCheckLog(excerpt: "A's log", leftOutLineCount: 0, endIsMissing: false))
        try await settle()
        XCTAssertEqual(checks.logText, "")
        XCTAssertEqual(checks.failedLog?.isLoading, true)
        reads.logs[2].answer.resume(throwing: AgentBridgeError.invalidInput("The log expired."))
        try await waitUntil { checks.failedLog?.isLoading == false }
        XCTAssertEqual(checks.failedLog?.error, "The log expired.")
        XCTAssertFalse(checks.canAddLog)
    }

    // MARK: Texts

    func testEveryCheckTextIsTranslated() {
        let summaries: [PullRequestChecksSummary] = [.noChecks, .failed, .pending, .cancelled, .unknown, .passed]
        let closed = [PullRequestState.merged, .closed].flatMap { state in
            PullRequestPresentation.notes(for: PullRequestChecksReport(
                url: "", state: state, headCommit: "", headIsPushedCommit: false, checks: [], totalCheckCount: 0, summary: .noChecks, readAt: Date()
            ))
        }
        XCTAssertEqual(closed.count, 4)
        let texts = summaries.map(\.message) + closed + PullRequestCheckBucket.allCases.map(PullRequestPresentation.title(of:))
            + [PullRequestChecksModel.Notice.added, .alreadyThere].map(PullRequestPresentation.message(for:))
        for text in texts { XCTAssertNotEqual(AppLocalization.display(text, language: .traditionalChinese), text) }
        for bucket in PullRequestCheckBucket.allCases {
            XCTAssertEqual(AppLocalization.display(PullRequestPresentation.title(of: bucket), language: .english), bucket.title)
        }
        XCTAssertNil(PullRequestPresentation.browserURL("https://github.com@evil.example/x"))
        XCTAssertEqual(PullRequestPresentation.notes(for: report()), [])
    }
}
