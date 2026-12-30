import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

final class PullRequestPresentationTests: XCTestCase {
    private func preview(
        gitHubCLI: GitHubCLIStatus = .ready(executablePath: "/opt/homebrew/bin/gh"),
        matches: Bool = true,
        completed: [PullRequestStep] = [],
        appliedCommit: String? = nil,
        pullRequestURL: String? = nil
    ) -> PullRequestPreview {
        PullRequestPreview(
            sessionID: UUID(),
            branchName: "agentbridge/feature",
            worktreePath: "/tmp/apply",
            remotes: [GitRemote(name: "origin", fetchURL: "git@github.com:octo/app.git", pushURL: "git@github.com:octo/app.git")],
            selectedRemote: "origin",
            proposedBase: "main",
            baseSource: .remoteHead,
            remoteDefaultBranch: "main",
            commitMessage: "Title\n",
            pullRequestTitle: "Title",
            pullRequestBody: "Body\n",
            gitHubCLI: gitHubCLI,
            changedFiles: ["a.txt"],
            worktreeMatchesVerifiedDiff: matches,
            completedSteps: completed,
            appliedCommit: appliedCommit,
            pushedRemote: nil,
            pullRequestURL: pullRequestURL
        )
    }

    private let form = PullRequestPresentation.Form(remote: "origin", base: "main", commitMessage: "Title\n", title: "Title")

    func testStartsOnlyWithReadyGitHubCLIAndAMatchingWorktree() {
        XCTAssertTrue(PullRequestPresentation.canStart(preview: preview(), form: form, isRunning: false))
        XCTAssertFalse(PullRequestPresentation.canStart(preview: nil, form: form, isRunning: false))
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(), form: form, isRunning: true))
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(gitHubCLI: .notInstalled), form: form, isRunning: false))
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(gitHubCLI: .notAuthenticated(executablePath: "/x/gh")), form: form, isRunning: false))
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(matches: false), form: form, isRunning: false))
        // A recorded commit is pushed as it is, so a retry does not need the worktree check.
        XCTAssertTrue(PullRequestPresentation.canStart(preview: preview(matches: false, appliedCommit: "abc"), form: form, isRunning: false))
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(pullRequestURL: "https://github.com/octo/app/pull/1"), form: form, isRunning: false))
    }

    func testStartNeedsAKnownRemoteABaseOtherThanTheBranchAndText() {
        var edited = form
        edited.remote = "upstream"
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(), form: edited, isRunning: false))
        edited = form
        edited.base = "  "
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(), form: edited, isRunning: false))
        edited.base = "agentbridge/feature"
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(), form: edited, isRunning: false))
        edited = form
        edited.title = " \n"
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(), form: edited, isRunning: false))
        edited = form
        edited.commitMessage = ""
        XCTAssertFalse(PullRequestPresentation.canStart(preview: preview(), form: edited, isRunning: false))
    }

    func testBlockingMessagesNameWhatToDo() {
        XCTAssertNil(PullRequestPresentation.blockingMessage(for: .ready(executablePath: "/x/gh")))
        XCTAssertEqual(
            PullRequestPresentation.blockingMessage(for: .notAuthenticated(executablePath: "/x/gh")),
            "Sign in with `gh auth login` in Terminal, then try again."
        )
        XCTAssertTrue(PullRequestPresentation.blockingMessage(for: .notInstalled)?.contains("brew install gh") == true)
    }

    func testStepStatesShowEarlierProgressTheRunningStepAndAFailure() {
        func states(_ completed: [PullRequestStep], running: PullRequestStep? = nil, failed: PullRequestStep? = nil) -> [PullRequestPresentation.StepState] {
            PullRequestPresentation.stepStates(completed: completed, running: running, failed: failed).map(\.state)
        }
        XCTAssertEqual(states([]), [.pending, .pending, .pending])
        XCTAssertEqual(states([], running: .push), [.done, .running, .pending])
        XCTAssertEqual(states([.commit], failed: .push), [.done, .failed, .pending])
        XCTAssertEqual(states([.commit, .push, .pullRequest]), [.done, .done, .done])
        XCTAssertEqual(PullRequestPresentation.stepStates(completed: [], running: nil, failed: nil).map(\.step), [.commit, .push, .pullRequest])
    }

    func testFailedStepComesFromTheServiceError() {
        XCTAssertEqual(PullRequestPresentation.failedStep(of: AgentBridgeError.pullRequestStepFailed(.push, "rejected")), .push)
        XCTAssertNil(PullRequestPresentation.failedStep(of: AgentBridgeError.invalidInput("no gh")))
    }

    func testOnlyHTTPSAddressesOpenInTheBrowser() {
        XCTAssertEqual(PullRequestPresentation.browserURL("https://github.com/octo/app/pull/1")?.host, "github.com")
        XCTAssertNil(PullRequestPresentation.browserURL("file:///etc/passwd"))
        XCTAssertNil(PullRequestPresentation.browserURL(nil))
    }

    // MARK: Updating an open pull request

    private func session(_ change: (inout SessionRecord) -> Void = { _ in }) -> SessionRecord {
        var session = SessionRecord(
            provider: .codex, sourceRepositoryPath: "/tmp/source", workspacePath: "/tmp/workspace", snapshotCommit: String(repeating: "a", count: 40),
            sourceWasDirty: false, policy: SessionPolicy(accessMode: .isolatedChanges, workspaceReadOnly: false)
        )
        session.appliedCommit = "c1"
        session.appliedDiffDigest = "first"
        session.pushedRemote = "origin"
        session.pushedCommit = "c1"
        session.pushedAt = Date(timeIntervalSince1970: 1_000)
        session.pullRequestURL = "https://github.com/octo/app/pull/1"
        session.verificationPassed = true
        session.verificationDiffDigest = "second"
        session.verificationCompletedAt = Date(timeIntervalSince1970: 2_000)
        change(&session)
        return session
    }

    func testAnUpdateIsOfferedForAnOpenedPullRequestAndANewerVerifiedDiff() {
        func offers(verified: Bool = true, _ change: (inout SessionRecord) -> Void = { _ in }) -> Bool {
            PullRequestPresentation.offersUpdate(session(change), verifiedCurrentDiff: verified)
        }
        XCTAssertTrue(offers())
        XCTAssertFalse(offers(verified: false))
        XCTAssertFalse(offers { $0.verificationDiffDigest = "first" })
        XCTAssertFalse(offers { $0.pullRequestURL = nil })
        // A commit that is not pushed yet is offered whatever is verified now.
        XCTAssertTrue(offers(verified: false) { $0.appliedCommit = "c2" })
        XCTAssertTrue(offers(verified: false) { $0.pendingUpdateCommit = "c2" })
        // Older records only say when the branch was pushed.
        XCTAssertTrue(offers { $0.appliedDiffDigest = nil; $0.pushedCommit = nil })
        XCTAssertFalse(offers { $0.appliedDiffDigest = nil; $0.pushedCommit = nil; $0.pushedAt = Date(timeIntervalSince1970: 3_000) })
    }

    func testAnUpdateStartsWithAMessageOrACommitThatIsAlreadyMade() {
        func preview(_ existingCommit: String?) -> PullRequestUpdatePreview {
            PullRequestUpdatePreview(
                sessionID: UUID(), pullRequestURL: "https://github.com/octo/app/pull/1", branchName: "topic", worktreePath: "/tmp/apply",
                remote: GitRemote(name: "origin", fetchURL: "x", pushURL: "x"), pushedCommit: "c1", changedFiles: [],
                commitMessage: "Title\n", existingCommit: existingCommit, verifiedDiffDigest: "second"
            )
        }
        XCTAssertTrue(PullRequestPresentation.canStartUpdate(preview: preview(nil), commitMessage: "Fix", isBusy: false))
        XCTAssertFalse(PullRequestPresentation.canStartUpdate(preview: preview(nil), commitMessage: " \n", isBusy: false))
        XCTAssertFalse(PullRequestPresentation.canStartUpdate(preview: preview(nil), commitMessage: "Fix", isBusy: true))
        XCTAssertFalse(PullRequestPresentation.canStartUpdate(preview: nil, commitMessage: "Fix", isBusy: false))
        XCTAssertTrue(PullRequestPresentation.canStartUpdate(preview: preview("c2"), commitMessage: "", isBusy: false))
        XCTAssertEqual(PullRequestPresentation.updateButtonTitle(preview: preview(nil), failedStep: nil), "Commit and Push")
        XCTAssertEqual(PullRequestPresentation.updateButtonTitle(preview: preview("c2"), failedStep: nil), "Push")
        XCTAssertEqual(PullRequestPresentation.updateButtonTitle(preview: preview("c2"), failedStep: .push), "Retry")

        func states(_ existing: String?, running: PullRequestStep? = nil, failed: PullRequestStep? = nil, isDone: Bool = false) -> [PullRequestPresentation.StepState] {
            PullRequestPresentation.updateStepStates(preview: preview(existing), running: running, failed: failed, isDone: isDone).map(\.state)
        }
        XCTAssertEqual(states(nil), [.pending, .pending])
        XCTAssertEqual(states(nil, running: .push), [.done, .running])
        XCTAssertEqual(states("c2", failed: .push), [.done, .failed])
        XCTAssertEqual(states(nil, isDone: true), [.done, .done])
    }

    func testUpdateWordsAndMessagesAreTranslated() {
        let words = [ChangeFileStatus.added, .modified, .deleted, .typeChanged, .untracked, .unknown].map(PullRequestPresentation.title(of:))
        for text in words + ["Commit and Push", "Push", "Retry"] {
            XCTAssertNotEqual(AppLocalization.display(text, language: .traditionalChinese), text, text)
        }
        XCTAssertEqual(AppLocalization.display(PullRequestPresentation.title(of: ChangeFileStatus.typeChanged), language: .english), "type changed")
        XCTAssertEqual(
            AppLocalization.display("The push step failed: Branch topic no longer exists on the remote, so the pull request was not updated.", language: .traditionalChinese),
            "推送步驟失敗：遠端已沒有分支 topic，因此沒有更新拉取要求。"
        )
    }

    func testEveryStepTitleAndBlockingMessageIsTranslated() {
        let texts = PullRequestStep.allCases.map(PullRequestPresentation.title(of:))
            + [GitHubCLIStatus.notInstalled, .notAuthenticated(executablePath: "/x/gh")].compactMap(PullRequestPresentation.blockingMessage(for:))
        for text in texts {
            XCTAssertNotEqual(AppLocalization.display(text, language: .traditionalChinese), text, text)
        }
        XCTAssertEqual(
            AppLocalization.display("The push step failed: git exited with code 1.", language: .traditionalChinese),
            "推送步驟失敗：git 結束代碼 1。"
        )
    }
}
