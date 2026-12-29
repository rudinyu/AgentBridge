import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// An issue is only ever added after what the user wrote, when they say so, and
/// to the session its sheet was opened for.
@MainActor
final class IssueImportModelTests: XCTestCase {
    private struct Timeout: Error {}

    @MainActor
    private final class Reads {
        var asked: [(sessionID: UUID, text: String, comments: Bool, answer: CheckedContinuation<GitHubIssue, Error>)] = []
        func attach(to model: IssueImportModel) {
            model.readIssue = { _, id, text, comments in try await withCheckedThrowingContinuation { self.asked.append((id, text, comments, $0)) } }
        }
    }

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
        return session
    }

    private let reference = GitHubIssueReference(host: "github.com", owner: "example", repository: "repo", number: 12)

    private func issue(_ text: String = "It breaks. @octocat") -> GitHubIssue {
        GitHubIssue(reference: reference, title: "Crash", author: "octocat", state: .open, labels: [], text: text, sessionRepository: "example/repo", isInSessionRepository: true)
    }

    private func makeFixture() throws -> (model: AppModel, issues: IssueImportModel, reads: Reads, a: SessionRecord, b: SessionRecord) {
        let a = record(), b = record()
        let model = try makeTestAppModel(sessions: [a, b])
        let reads = Reads()
        reads.attach(to: model.changes.issues)
        selectSession(a.id, in: model)
        return (model, model.changes.issues, reads, a, b)
    }

    private func read(_ issues: IssueImportModel, _ reads: Reads, _ answer: GitHubIssue) async throws {
        let count = reads.asked.count
        issues.query = "12"
        issues.read()
        try await waitUntil { reads.asked.count == count + 1 }
        reads.asked[count].answer.resume(returning: answer)
        try await waitUntil { !issues.isLoading }
    }

    func testNothingIsReadUntilAskedAndNothingAddedUntilConfirmed() async throws {
        let (model, issues, reads, a, _) = try makeFixture()
        model.changes.drafts.draft(for: a.id).requestText = "My words"
        issues.begin(sessionID: a.id)
        XCTAssertFalse(issues.includesComments)
        XCTAssertFalse(issues.canRead)
        try await read(issues, reads, issue())
        XCTAssertEqual(reads.asked.map(\.text), ["12"])
        XCTAssertEqual(reads.asked.map(\.comments), [false])
        XCTAssertEqual(model.changes.drafts.draft(for: a.id).requestText, "My words")

        issues.title = "Edited title"
        let bytes = issues.requestBytesWithIssue
        issues.add()
        let text = model.changes.drafts.draft(for: a.id).requestText
        XCTAssertEqual(text.utf8.count, bytes)
        XCTAssertTrue(text.hasPrefix("My words\n\nThis change is about the GitHub issue example/repo#12."), text)
        XCTAssertTrue(text.contains("Title: Edited title") && text.contains("\\@octocat"), text)
        XCTAssertFalse(issues.isShowing)
        XCTAssertFalse(model.isRunning)
        XCTAssertNil(model.sessions.first { $0.id == a.id }?.changePlan)

        // Importing it again replaces the block and keeps what was typed after it.
        model.changes.drafts.draft(for: a.id).requestText += "\n\nMore"
        issues.begin(sessionID: a.id)
        try await read(issues, reads, issue("Changed"))
        issues.add()
        let again = model.changes.drafts.draft(for: a.id).requestText
        XCTAssertEqual(again.components(separatedBy: "This change is about").count, 2)
        XCTAssertTrue(again.contains("Changed") && !again.contains("It breaks.") && again.hasSuffix("More"), again)
        XCTAssertEqual(model.changes.drafts.draft(for: a.id).importedIssues, [reference])
    }

    func testATextThatDoesNotFitStaysInTheSheet() async throws {
        let (model, issues, reads, a, _) = try makeFixture()
        issues.begin(sessionID: a.id)
        try await read(issues, reads, issue(String(repeating: "x", count: 9_000)))
        XCTAssertFalse(issues.canAdd)
        issues.add()
        XCTAssertTrue(issues.isShowing)
        XCTAssertEqual(model.changes.drafts.draft(for: a.id).requestText, "")
        issues.text = "Short"
        XCTAssertTrue(issues.canAdd)
    }

    func testTheSheetBelongsToItsSession() async throws {
        let (model, issues, reads, a, b) = try makeFixture()
        issues.begin(sessionID: a.id)
        issues.query = "12"
        issues.read()
        try await waitUntil { reads.asked.count == 1 }
        selectSession(b.id, in: model)
        XCTAssertFalse(issues.isShowing)
        issues.begin(sessionID: b.id)
        reads.asked[0].answer.resume(returning: issue())
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(issues.issue, "The late answer was for the other session.")

        issues.query = "13"
        issues.read()
        try await waitUntil { reads.asked.count == 2 }
        reads.asked[1].answer.resume(throwing: AgentBridgeError.invalidInput("No network."))
        try await waitUntil { !issues.isLoading }
        XCTAssertEqual(issues.error, "No network.")
        XCTAssertFalse(issues.canAdd)
        model.changes.forget(sessionID: b.id)
        XCTAssertFalse(issues.isShowing)
    }

    func testThePullRequestOffersToNameTheIssue() async throws {
        let (model, _, _, a, _) = try makeFixture()
        let changes = model.changes
        changes.readPullRequestPreview = { _, id, _, _ in
            PullRequestPreview(
                sessionID: id, branchName: "topic", worktreePath: "/tmp/w",
                remotes: [GitRemote(name: "origin", fetchURL: "", pushURL: "https://github.com/example/repo.git")], selectedRemote: "origin",
                proposedBase: "main", baseSource: .existingBranch, remoteDefaultBranch: "main",
                commitMessage: "m", pullRequestTitle: "t", pullRequestBody: "Body", gitHubCLI: .ready(executablePath: "/bin/gh"),
                changedFiles: ["a"], worktreeMatchesVerifiedDiff: true,
                completedSteps: [], appliedCommit: nil, pushedRemote: nil, pullRequestURL: nil
            )
        }
        changes.drafts.noteImportedIssue(reference, sessionID: a.id)
        changes.showPullRequestSheet()
        try await waitUntil { changes.pullRequestPreview != nil }
        XCTAssertEqual(changes.pullRequestBody, "Body", "It is offered, not written.")
        XCTAssertEqual(changes.pullRequestIssueLines, ["Refs #12"])
        changes.addPullRequestIssueLine("Refs #12")
        XCTAssertEqual(changes.pullRequestBody, "Body\n\nRefs #12")
        XCTAssertEqual(changes.pullRequestIssueLines, [])
    }

    // MARK: Updates

    func testOneClickIsOneUpdateCheck() async throws {
        let counter = Counter()
        let model = UpdateCheckModel { await counter.count(); throw AgentBridgeError.invalidInput("No network.") }
        XCTAssertEqual(model.state, .notChecked)
        model.check()
        model.check()
        try await waitUntil { model.state != .checking }
        XCTAssertEqual(model.state, .failed("No network."))
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }

    private actor Counter {
        private(set) var value = 0
        func count() { value += 1 }
    }
}
