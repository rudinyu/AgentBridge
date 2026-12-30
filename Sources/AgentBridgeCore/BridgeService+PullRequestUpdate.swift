import Foundation

/// Puts newly verified changes on the branch of the pull request a session already
/// opened, as one commit on top of the last one, and pushes it without force. Like
/// opening, it runs only after the user confirms, with the user's own Git and `gh`,
/// and hooks never run. Nothing is rebased or merged.
///
/// The commit is made with `commit-tree`, so it exists, and is saved on the session,
/// before a file of the apply worktree or the branch changes. After a crash:
/// - the branch is at the saved commit: the commit was made, and only the push is left;
/// - the branch is at the earlier commit and every file is as one of the two commits
///   has it: the files are put back and the commit is made again, once on the branch;
/// - anything else is not what AgentBridge left, and is refused.
extension BridgeService {
    private struct PullRequestUpdatePlan {
        let url: String
        let branch: String
        let worktree: URL
        let remote: GitRemote
        let diff: WorkspaceChangeDiff
        /// The base commit plus exactly the verified diff.
        let tree: String
        let entries: [String: WorkspaceManager.TreeEntry]
        /// AgentBridge's commit at the tip of the local branch, and its files.
        let tip: String
        let tipEntries: [String: WorkspaceManager.TreeEntry]
        /// Whether `tip` already holds the verified changes, so that only the push is left.
        let tipHasTheChanges: Bool
        /// A commit whose move into the worktree stopped in the middle.
        let interruptedCommit: String?
        /// The commit the remote branch is at: the last pushed one, or `tip`.
        let remoteTip: String
        let changedFiles: [PullRequestUpdateFile]
    }

    // MARK: Preview

    /// Checks everything an update needs and lists what it would do. Changes nothing.
    public func pullRequestUpdatePreview(sessionID: UUID, cancellation: CancellationFlag = CancellationFlag()) async throws -> PullRequestUpdatePreview {
        let session = try loadSession(sessionID)
        let plan = try await planPullRequestUpdate(session, cancellation: cancellation)
        return PullRequestUpdatePreview(
            sessionID: sessionID,
            pullRequestURL: plan.url,
            branchName: plan.branch,
            worktreePath: plan.worktree.path,
            remote: plan.remote,
            pushedCommit: plan.remoteTip,
            changedFiles: plan.changedFiles,
            commitMessage: Self.proposedPullRequestText(for: session).commitMessage,
            existingCommit: plan.tipHasTheChanges ? plan.tip : nil,
            verifiedDiffDigest: plan.diff.digest
        )
    }

    // MARK: Commit and push

    @discardableResult
    public func updatePullRequest(
        sessionID: UUID,
        request: PullRequestUpdateRequest,
        cancellation: CancellationFlag = CancellationFlag(),
        onStepStarted: (@Sendable (PullRequestStep) -> Void)? = nil
    ) async throws -> PullRequestOutcome {
        let lease = try store.acquireRunLease(for: sessionID)
        defer { withExtendedLifetime(lease) {} }
        var session = try loadSession(sessionID)
        let plan = try await planPullRequestUpdate(session, cancellation: cancellation)
        try requireReviewedDiff(plan.diff, reviewedDigest: request.reviewedDiffDigest)
        if !plan.tipHasTheChanges { try validateUpdateCommitMessage(request.commitMessage) }
        try requirePartiallyShownFilesConfirmed(plan.diff, confirmedDigest: request.partiallyShownFilesConfirmedDigest, sessionID: sessionID)

        var results: [PullRequestStepResult] = []
        var currentStep = PullRequestStep.commit
        do {
            onStepStarted?(.commit)
            results.append(try await commitPullRequestUpdate(&session, plan: plan, message: request.commitMessage, cancellation: cancellation))
            currentStep = .push
            onStepStarted?(.push)
            results.append(try await pushPullRequestUpdate(&session, plan: plan, cancellation: cancellation))
        } catch {
            let reason = OutputRedactor.redact(error.localizedDescription)
            try? store.appendEvent(AuditEvent(
                sessionID: sessionID,
                kind: "change.pr.update_failed",
                message: "The \(currentStep.rawValue) step failed: \(reason)"
            ))
            throw AgentBridgeError.pullRequestStepFailed(currentStep, reason)
        }
        return PullRequestOutcome(steps: results, commit: session.appliedCommit ?? "", pullRequestURL: plan.url)
    }

    private func validateUpdateCommitMessage(_ message: String) throws {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              message.utf8.count <= Self.maximumPullRequestTextBytes, !message.contains("\0") else {
            throw AgentBridgeError.invalidInput("Enter a commit message.")
        }
    }

    private func commitPullRequestUpdate(
        _ session: inout SessionRecord,
        plan: PullRequestUpdatePlan,
        message: String,
        cancellation: CancellationFlag
    ) async throws -> PullRequestStepResult {
        if plan.tip != session.appliedCommit {
            // An earlier run stopped after it moved the branch and before it saved that.
            try recordUpdateCommit(plan.tip, digest: plan.tipHasTheChanges ? plan.diff.digest : nil, files: nil, on: &session, branch: plan.branch)
        } else if let pending = session.pendingUpdateCommit {
            if plan.interruptedCommit != nil {
                try await workspaceManager.restoreApplyWorktree(plan.worktree, to: plan.tip, abandoning: pending)
                try await requireCleanApplyWorktree(plan.worktree)
            }
            session.pendingUpdateCommit = nil
            try saveUpdateProgress(&session)
        }
        guard !plan.tipHasTheChanges else {
            return PullRequestStepResult(step: .commit, outcome: .alreadyDone, detail: plan.tip)
        }

        let worktree = plan.worktree
        guard !workspaceManager.applyWorktreeHasFileInTheWay(worktree, from: plan.tipEntries, to: plan.entries) else {
            throw AgentBridgeError.sessionMismatch("An ignored file in the apply worktree is where a changed file would be written, so nothing was committed. Move it away, then try again.")
        }
        guard try await workspaceManager.writeVerifiedTree(for: session, diff: plan.diff, in: worktree) == plan.tree else {
            throw AgentBridgeError.sessionMismatch("The new commit would differ from the verified changes, so nothing was committed.")
        }
        let commit = try await makeCommit(of: plan.tree, parent: plan.tip, message: message, in: worktree, cancellation: cancellation)
        session.pendingUpdateCommit = commit
        try saveUpdateProgress(&session)
        do {
            try await workspaceManager.moveApplyWorktree(worktree, from: plan.tip, to: commit)
            try requireSuccessfulChangeVerification(session, diff: await workspaceManager.applyWorktreeDiff(for: session))
            _ = try await runPublishingGit(
                ["-C", worktree.path, "update-ref", "-m", "commit: AgentBridge pull request update", "refs/heads/\(plan.branch)", commit, plan.tip],
                cancellation: cancellation
            )
        } catch {
            // Git may have moved the branch although it was reported as failed. The saved
            // commit is then recognized by the next attempt, and its files must stay. The
            // same holds when HEAD cannot be read: the next attempt puts back what is needed.
            let head = try? await publishingGitText(["-C", worktree.path, "rev-parse", "--verify", "HEAD^{commit}"]).lowercased()
            if let head, head != commit {
                try await workspaceManager.restoreApplyWorktree(worktree, to: plan.tip, abandoning: commit)
                session.pendingUpdateCommit = nil
                try saveUpdateProgress(&session)
            }
            throw error
        }
        let changed = Self.changedFiles(from: plan.tipEntries, to: plan.entries).count
        try recordUpdateCommit(commit, digest: plan.diff.digest, files: changed, on: &session, branch: plan.branch)
        return PullRequestStepResult(step: .commit, outcome: .done, detail: commit)
    }

    /// Makes the commit object with the user's identity and signing setup. No branch,
    /// index or file changes, and `commit-tree` runs no hooks.
    private func makeCommit(of tree: String, parent: String, message: String, in worktree: URL, cancellation: CancellationFlag) async throws -> String {
        // What `git commit --cleanup=whitespace` does to the message of the first commit.
        let cleaned = try await runPublishingGit(["-C", worktree.path, "stripspace"], standardInput: Data(message.utf8), cancellation: cancellation)
        let messageFile = try writePrivatePublishingFile(String(decoding: cleaned.standardOutput, as: UTF8.self), name: "commit-message")
        defer { try? FileManager.default.removeItem(at: messageFile) }
        // `commit-tree` signs only when told to.
        let signing = try await runPublishingGit(
            ["-C", worktree.path, "config", "--type=bool", "--get", "commit.gpgSign"], allowedExitCodes: [0, 1], cancellation: cancellation
        )
        let signs = String(decoding: signing.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        let made = try await runPublishingGit(
            ["-C", worktree.path, "commit-tree", tree, "-p", parent] + (signs ? ["-S"] : []) + ["-F", messageFile.path],
            timeout: 120, cancellation: cancellation
        )
        let commit = String(decoding: made.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let contents = try await publishingGitText(["-C", worktree.path, "rev-parse", "\(commit)^{tree}", "\(commit)^@"], cancellation: cancellation)
        guard contents.lowercased() == "\(tree)\n\(parent)" else {
            throw AgentBridgeError.sessionMismatch("The new commit would differ from the verified changes, so nothing was committed.")
        }
        return commit
    }

    private func recordUpdateCommit(_ commit: String, digest: String?, files: Int?, on session: inout SessionRecord, branch: String) throws {
        session.pushedCommit = session.lastPushedCommit
        session.appliedCommit = commit
        session.appliedDiffDigest = digest
        session.pendingUpdateCommit = nil
        if digest != nil { session.changesAcceptedAt = Date() }
        try saveUpdateProgress(&session)
        try store.appendEvent(AuditEvent(
            sessionID: session.id,
            kind: "change.pr.update_committed",
            message: files.map {
                "Committed an update of \($0) files on branch \(branch) as \(commit.prefix(12)) in the apply worktree."
            } ?? "Recognized commit \(commit.prefix(12)) on branch \(branch), which AgentBridge made before it was interrupted."
        ))
    }

    private func saveUpdateProgress(_ session: inout SessionRecord) throws {
        session.updatedAt = Date()
        try store.saveSession(session)
    }

    private func pushPullRequestUpdate(
        _ session: inout SessionRecord,
        plan: PullRequestUpdatePlan,
        cancellation: CancellationFlag
    ) async throws -> PullRequestStepResult {
        guard let commit = session.appliedCommit else { throw AgentBridgeError.sessionMismatch("The branch tip is not the commit AgentBridge made, so nothing was pushed.") }
        try await requireCommittedWorktree(session: session, worktree: plan.worktree)
        // The remote can have changed since the check before the commit.
        let remoteTip = try await remoteBranchTip(plan.branch, remote: plan.remote.name, worktree: plan.worktree, cancellation: cancellation)
        guard remoteTip == commit || remoteTip == plan.remoteTip else { throw Self.remoteBranchMoved(plan.branch) }
        let isPushed = remoteTip == commit
        if !isPushed {
            // Exactly the recorded commit, whatever the local branch is by now.
            _ = try await runPublishingGit(
                ["-C", plan.worktree.path, "push", "--no-verify", "--porcelain", plan.remote.name, "\(commit):refs/heads/\(plan.branch)"],
                timeout: 300, cancellation: cancellation
            )
        }
        session.pushedCommit = commit
        session.pushedAt = Date()
        try saveUpdateProgress(&session)
        try store.appendEvent(AuditEvent(
            sessionID: session.id,
            kind: "change.pr.updated",
            message: "Updated pull request \(plan.url): branch \(plan.branch) on remote \(plan.remote.name) is now at \(commit.prefix(12)), pushed without force."
        ))
        return PullRequestStepResult(step: .push, outcome: isPushed ? .alreadyDone : .done, detail: plan.remote.name)
    }

    // MARK: Checks

    /// Every check before an update. It reads the workspace, the apply worktree, the
    /// remote branch and the pull request, and throws the reason when one does not hold.
    private func planPullRequestUpdate(_ session: SessionRecord, cancellation: CancellationFlag) async throws -> PullRequestUpdatePlan {
        let (_, url, repository) = try openedPullRequest(session.id)
        guard let branch = session.appliedBranchName, let recorded = session.appliedCommit?.lowercased(),
              let remoteName = session.pushedRemote, let pushed = session.lastPushedCommit?.lowercased() else {
            throw AgentBridgeError.invalidInput("The commit and remote of this pull request are not recorded, so it cannot be updated. Apply the changes to a new branch.")
        }
        try requireSuccessfulChangeVerification(session)
        let diff = try await workspaceManager.diff(for: session)
        try requireSuccessfulChangeVerification(session, diff: diff)
        guard !diff.files.isEmpty else { throw AgentBridgeError.invalidInput("The workspace has no changes to apply.") }

        // The apply worktree: on its branch, at AgentBridge's commit, with nothing else in it.
        let worktree = try workspaceManager.validatedApplyWorktree(for: session)
        let head = try await runPublishingGit(["-C", worktree.path, "symbolic-ref", "--quiet", "--short", "HEAD"], allowedExitCodes: [0, 1], cancellation: cancellation)
        guard String(decoding: head.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == branch else {
            throw AgentBridgeError.sessionMismatch("The apply worktree is no longer on branch \(branch).")
        }
        let tip = try await publishingGitText(["-C", worktree.path, "rev-parse", "--verify", "HEAD^{commit}"], cancellation: cancellation).lowercased()
        let pending = session.pendingUpdateCommit?.lowercased()
        guard tip == recorded || tip == pending else {
            throw AgentBridgeError.sessionMismatch("Branch \(branch) in the apply worktree has commits AgentBridge did not make, so the pull request was not updated.")
        }
        var interrupted: String?
        do {
            try await requireCleanApplyWorktree(worktree)
            if tip == recorded, let committedDigest = session.appliedDiffDigest,
               try await workspaceManager.applyWorktreeDiff(for: session).digest != committedDigest { throw Self.applyWorktreeChanged }
        } catch {
            guard let pending, tip == recorded, try await workspaceManager.applyWorktreeIsBetween(worktree, tip, pending) else { throw error }
            interrupted = pending
        }

        let verified = try await workspaceManager.verifiedTree(for: session, diff: diff)
        let tipTree = try await publishingGitText(["-C", worktree.path, "rev-parse", "--verify", "\(tip)^{tree}"], cancellation: cancellation).lowercased()
        // The first commit went through the user's own clean filters, so the digest
        // also counts: the same diff again is never an update.
        let tipHasTheChanges = tipTree == verified.tree || (tip == recorded && session.appliedDiffDigest == diff.digest)
        guard !(tipHasTheChanges && tip == pushed) else {
            throw AgentBridgeError.invalidInput("The pull request already has the verified changes, so there is nothing to update.")
        }

        let source = URL(fileURLWithPath: session.sourceRepositoryPath, isDirectory: true).standardizedFileURL
        guard let remote = try await gitRemotes(in: source).first(where: { $0.name == remoteName }) else {
            throw AgentBridgeError.invalidInput("The source repository has no remote named \(remoteName).")
        }
        if let remoteDefault = try await remoteHeadBranch(remote: remoteName, in: source), remoteDefault == branch {
            throw AgentBridgeError.invalidInput("The branch to push is the remote's default branch. Apply the changes to a new branch.")
        }
        let headCommit = try await requireOpenPullRequest(
            url: url, repository: repository, branch: branch, remote: remote, cancellation: cancellation
        )
        let remoteTip = try await remoteBranchTip(branch, remote: remoteName, worktree: worktree, cancellation: cancellation)
        // After a push that was interrupted the remote may be at the new commit, and
        // GitHub may not have noticed yet.
        guard remoteTip == pushed || remoteTip == tip, headCommit == pushed || headCommit == remoteTip else {
            throw Self.remoteBranchMoved(branch)
        }
        let tipEntries = try await workspaceManager.treeEntries(of: tip, in: worktree)
        let remoteEntries = remoteTip == tip ? tipEntries : try await workspaceManager.treeEntries(of: remoteTip, in: worktree)
        return PullRequestUpdatePlan(
            url: url, branch: branch, worktree: worktree, remote: remote, diff: diff,
            tree: verified.tree, entries: verified.entries, tip: tip, tipEntries: tipEntries,
            tipHasTheChanges: tipHasTheChanges, interruptedCommit: interrupted, remoteTip: remoteTip,
            changedFiles: Self.changedFiles(from: remoteEntries, to: tipHasTheChanges ? tipEntries : verified.entries)
        )
    }

    private static func changedFiles(from old: [String: WorkspaceManager.TreeEntry], to new: [String: WorkspaceManager.TreeEntry]) -> [PullRequestUpdateFile] {
        Set(old.keys).union(new.keys).sorted().compactMap { path in
            switch (old[path], new[path]) {
            case (nil, _): return PullRequestUpdateFile(path: path, status: .added)
            case (_, nil): return PullRequestUpdateFile(path: path, status: .deleted)
            case (let before?, let after?):
                guard before != after else { return nil }
                // Modes such as 100644 and 120000 start with the type of the file.
                return PullRequestUpdateFile(path: path, status: before.mode.prefix(3) == after.mode.prefix(3) ? .modified : .typeChanged)
            }
        }
    }

    private static let applyWorktreeChanged = AgentBridgeError.sessionMismatch(
        "The apply worktree has changes AgentBridge did not make, so the pull request was not updated. Remove them, or apply the changes to a new branch."
    )

    private func requireCleanApplyWorktree(_ worktree: URL) async throws {
        let status = try await runPublishingGit(["-C", worktree.path, "status", "--porcelain=v1", "-z", "--untracked-files=all"])
        guard status.standardOutput.isEmpty else { throw Self.applyWorktreeChanged }
    }

    private static func remoteBranchMoved(_ branch: String) -> AgentBridgeError {
        .sessionMismatch("Branch \(branch) on the remote is not at the commit AgentBridge last pushed, so the pull request was not updated. If GitHub is still showing a recent push, try again in a moment.")
    }

    /// The commit a branch is at where a push would go, asked from the remote itself.
    private func remoteBranchTip(_ branch: String, remote: String, worktree: URL, cancellation: CancellationFlag) async throws -> String {
        // `ls-remote NAME` reads the fetch address, and a remote can push to another.
        let fetchURL = try await publishingGitText(["-C", worktree.path, "remote", "get-url", remote], cancellation: cancellation)
        let pushURL = try await publishingGitText(["-C", worktree.path, "remote", "get-url", "--push", remote], cancellation: cancellation)
        let reference = "refs/heads/\(branch)"
        let result = try await runPublishingGit(
            ["-C", worktree.path, "ls-remote", "--refs", "--", fetchURL == pushURL ? remote : pushURL, reference], cancellation: cancellation
        )
        for line in String(decoding: result.standardOutput, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: "\t").map(String.init)
            if fields.count == 2, fields[1] == reference { return fields[0].lowercased() }
        }
        throw AgentBridgeError.sessionMismatch("Branch \(branch) no longer exists on the remote, so the pull request was not updated.")
    }

    private struct UpdatablePullRequest: Decodable {
        struct Owner: Decodable { let login: String }
        struct Repository: Decodable { let name: String }
        let state: String
        let headRefName: String
        let headRefOid: String
        let baseRefName: String
        let headRepository: Repository?
        let headRepositoryOwner: Owner?
    }

    /// Asks GitHub whether the pull request is open and is for this branch of the
    /// repository that is pushed to. Returns the commit it is at.
    private func requireOpenPullRequest(
        url: String,
        repository: GitHubRepository,
        branch: String,
        remote: GitRemote,
        cancellation: CancellationFlag
    ) async throws -> String {
        let gh = try await requireGitHubCLI(host: repository.host)
        let view = try await runPublishingProcess(
            gh, ["pr", "view", url, "--json", "state,headRefName,headRefOid,baseRefName,headRepository,headRepositoryOwner"],
            workingDirectory: nil, timeout: 60, cancellation: cancellation
        )
        guard let pullRequest = try? JSONDecoder().decode(UpdatablePullRequest.self, from: view.standardOutput),
              Self.captures(#"([0-9a-fA-F]{40,64})"#, inWhole: pullRequest.headRefOid) != nil else {
            throw Self.unrecognizedGitHubCLIOutput
        }
        switch PullRequestState(rawValue: pullRequest.state.uppercased()) {
        case .open: break
        case .merged: throw AgentBridgeError.invalidInput("The pull request is already merged, so it was not updated. Apply the changes to a new branch.")
        case .closed: throw AgentBridgeError.invalidInput("The pull request is closed, so it was not updated. Reopen it, or apply the changes to a new branch.")
        default: throw Self.unrecognizedGitHubCLIOutput
        }
        guard pullRequest.baseRefName != branch else {
            throw AgentBridgeError.invalidInput("The branch to push is the base branch. Apply the changes to a new branch.")
        }
        var isSameHead = pullRequest.headRefName == branch
        // A remote through an SSH alias or a local path names no GitHub repository. The
        // commits compared by the caller then have to tell that it is the same branch.
        if let pushedTo = Self.gitHubRepository(fromRemoteURL: remote.pushURL) {
            isSameHead = isSameHead
                && pushedTo.host == repository.host
                && pullRequest.headRepositoryOwner?.login.lowercased() == pushedTo.owner.lowercased()
                && pullRequest.headRepository?.name.lowercased() == pushedTo.name.lowercased()
        }
        guard isSameHead else {
            throw AgentBridgeError.sessionMismatch("The pull request is not for branch \(branch) of the repository AgentBridge pushed to, so it was not updated.")
        }
        return pullRequest.headRefOid.lowercased()
    }
}
