import AgentBridgeCore
import Foundation

/// How the commit, push and pull request sheet shows its steps and whether it can
/// start. Kept apart from the view so it can be tested without SwiftUI.
enum PullRequestPresentation {
    enum StepState: Equatable {
        case pending
        case running
        case done
        case failed
    }

    /// The English source text; the view passes it through `model.localized`.
    static func title(of step: PullRequestStep) -> String {
        switch step {
        case .commit: "Commit in the apply worktree"
        case .push: "Push the branch"
        case .pullRequest: "Open the pull request"
        }
    }

    /// Why the steps cannot run at all, or nil when gh is ready.
    static func blockingMessage(for status: GitHubCLIStatus) -> String? {
        switch status {
        case .ready: nil
        case .notInstalled: "The GitHub CLI (gh) is not installed. Install it with `brew install gh`, then try again."
        case .notAuthenticated: "Sign in with `gh auth login` in Terminal, then try again."
        }
    }

    /// Every step in order, with what is known about it: done in an earlier run,
    /// running now, the one that failed, or still to come.
    static func stepStates(
        completed: [PullRequestStep],
        running: PullRequestStep?,
        failed: PullRequestStep?
    ) -> [(step: PullRequestStep, state: StepState)] {
        PullRequestStep.allCases.map { step in
            if completed.contains(step) { return (step, .done) }
            if step == failed { return (step, .failed) }
            if step == running { return (step, .running) }
            if let running, PullRequestStep.allCases.firstIndex(of: step)! < PullRequestStep.allCases.firstIndex(of: running)! {
                return (step, .done)
            }
            return (step, .pending)
        }
    }

    struct Form: Equatable {
        var remote: String
        var base: String
        var commitMessage: String
        var title: String
    }

    /// Whether the confirm button can start the remaining steps.
    static func canStart(preview: PullRequestPreview?, form: Form, isRunning: Bool) -> Bool {
        guard let preview, !isRunning,
              preview.pullRequestURL == nil,
              blockingMessage(for: preview.gitHubCLI) == nil,
              preview.remotes.contains(where: { $0.name == form.remote }) else { return false }
        let base = form.base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base != preview.branchName,
              !form.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !form.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // A recorded commit is what gets pushed; otherwise the worktree must still be the verified diff.
        return preview.appliedCommit != nil || preview.worktreeMatchesVerifiedDiff
    }

    // MARK: Updating an open pull request

    /// Whether a recorded pull request can get the changes as they are verified now:
    /// they are not the ones its last commit holds, or that commit is not pushed yet.
    static func offersUpdate(_ session: SessionRecord, verifiedCurrentDiff: Bool) -> Bool {
        guard session.pullRequestURL != nil else { return false }
        if session.hasUnfinishedPullRequestUpdate { return true }
        guard verifiedCurrentDiff, let verified = session.verificationDiffDigest else { return false }
        if let applied = session.appliedDiffDigest { return applied != verified }
        // An older record does not say what was committed, only when it was pushed.
        guard let verifiedAt = session.verificationCompletedAt, let pushedAt = session.pushedAt else { return true }
        return verifiedAt > pushedAt
    }

    static func canStartUpdate(preview: PullRequestUpdatePreview?, commitMessage: String, isBusy: Bool) -> Bool {
        guard let preview, !isBusy else { return false }
        return preview.existingCommit != nil || !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func updateButtonTitle(preview: PullRequestUpdatePreview?, failedStep: PullRequestStep?) -> String {
        if failedStep != nil { return "Retry" }
        return preview?.existingCommit == nil ? "Commit and Push" : "Push"
    }

    /// Only the commit and the push; the pull request is open already.
    static func updateStepStates(
        preview: PullRequestUpdatePreview, running: PullRequestStep?, failed: PullRequestStep?, isDone: Bool
    ) -> [(step: PullRequestStep, state: StepState)] {
        let completed: [PullRequestStep] = isDone ? [.commit, .push] : preview.existingCommit != nil ? [.commit] : []
        return stepStates(completed: completed, running: running, failed: failed).filter { $0.step != .pullRequest }
    }

    static func title(of status: ChangeFileStatus) -> String { "value.file.\(status.rawValue)" }

    /// The step a failed run stopped at, from the error the service threw.
    static func failedStep(of error: Error) -> PullRequestStep? {
        if case .pullRequestStepFailed(let step, _)? = error as? AgentBridgeError { return step }
        return nil
    }

    /// Only an https address is opened, without a user name that could pose as the host.
    static func browserURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), url.scheme == "https", url.host != nil, url.user == nil else { return nil }
        return url
    }

    // MARK: CI checks

    static func title(of bucket: PullRequestCheckBucket) -> String { "value.check.\(bucket.rawValue)" }

    static func symbol(of bucket: PullRequestCheckBucket) -> String {
        switch bucket {
        case .fail: "xmark.octagon.fill"
        case .cancel: "slash.circle"
        case .pending: "clock"
        case .unknown: "questionmark.circle"
        case .pass: "checkmark.circle.fill"
        case .skipping: "forward.circle"
        }
    }

    /// Why the results may not be about the changes as they are now.
    static func notes(for report: PullRequestChecksReport) -> [String] {
        var notes: [String] = []
        switch report.state {
        case .merged: notes.append("This pull request is already merged.")
        case .closed: notes.append("This pull request is closed.")
        case .open, .unknown: break
        }
        if !report.headIsPushedCommit {
            notes.append("The newest commit of the pull request is not the one AgentBridge pushed, so these results are about a different version of the code.")
        }
        return notes
    }

    static func message(for notice: PullRequestChecksModel.Notice) -> String {
        switch notice {
        case .added: "The log was added to “What should change?” at the top of this panel. Review it there, then draft a plan."
        case .alreadyThere: "This log is already in “What should change?”, so nothing was added."
        }
    }
}
