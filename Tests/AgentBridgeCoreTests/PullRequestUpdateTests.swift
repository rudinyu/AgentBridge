import Darwin
import Foundation
import XCTest
@testable import AgentBridgeCore

/// Newly verified changes on the branch of an already opened pull request. The
/// remote is a local bare repository and `gh` a script that answers from files, so
/// nothing reaches the network or GitHub.
final class PullRequestUpdateTests: XCTestCase {
    private static let branch = "agentbridge/pr-test"
    private static let url = "https://github.com/example/repo/pull/7"

    private struct Fixture {
        let root: URL
        let source: URL
        let remote: URL
        let store: AuditStore
        let service: BridgeService
        let environment: [String: String]
        let id: UUID
        let snapshot: String
        let worktree: URL
        let workspace: URL
        /// The commit the pull request was opened with.
        let first: String

        func session() throws -> SessionRecord { try XCTUnwrap(store.session(id: id)) }

        func change(_ body: (inout SessionRecord) -> Void) throws {
            var session = try session()
            body(&session)
            try store.saveSession(session)
        }

        func inWorktree(_ arguments: String...) throws -> String { try FixtureGit.run(["-C", worktree.path] + arguments) }

        func remoteTip() throws -> String {
            try FixtureGit.run(["--git-dir", remote.path, "rev-parse", "refs/heads/\(PullRequestUpdateTests.branch)"])
        }

        func write(_ text: String, _ path: String) throws { try Data(text.utf8).write(to: workspace.appendingPathComponent(path)) }

        /// Marks the workspace as it is now as verified, as a passed verification does.
        func verify() async throws {
            let digest = try await service.changesDiff(sessionID: id).digest
            try change {
                $0.lastChangeRunAt = Date()
                $0.verificationPassed = true
                $0.verificationDiffDigest = digest
                $0.verificationCompletedAt = Date().addingTimeInterval(1)
            }
        }

        @discardableResult
        func update(_ message: String = "Fix the build\n", confirmingPartial: Bool = false, on other: BridgeService? = nil) async throws -> PullRequestOutcome {
            let service = other ?? self.service
            let preview = try await service.pullRequestUpdatePreview(sessionID: id)
            return try await service.updatePullRequest(sessionID: id, request: PullRequestUpdateRequest(
                commitMessage: message, reviewedDiffDigest: preview.verifiedDiffDigest,
                partiallyShownFilesConfirmedDigest: confirmingPartial ? preview.verifiedDiffDigest : nil
            ))
        }

        /// The fields the fake `gh` answers with instead of an open pull request at the remote's commit.
        func answer(state: String = "OPEN", head: String? = nil, branch: String = PullRequestUpdateTests.branch, base: String = "master") throws {
            try Data(state.utf8).write(to: root.appendingPathComponent("gh-state"))
            try Data(branch.utf8).write(to: root.appendingPathComponent("gh-branch"))
            try Data(base.utf8).write(to: root.appendingPathComponent("gh-base"))
            if let head { try Data(head.utf8).write(to: root.appendingPathComponent("gh-head")) }
        }

        func gitHubCalls() throws -> Int {
            let log = try? String(contentsOf: root.appendingPathComponent("gh-calls"), encoding: .utf8)
            return log?.split(separator: "\n").count ?? 0
        }

        func kinds() throws -> [String] { try store.events(sessionID: id).map(\.kind) }

        /// The remote refuses every push while the hook is there.
        func setRemoteRefusesPushes(_ refuses: Bool) throws {
            let hook = remote.appendingPathComponent("hooks/pre-receive")
            try? FileManager.default.removeItem(at: hook)
            guard refuses else { return }
            try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\necho refused for the test >&2\nexit 1\n".utf8).write(to: hook)
            XCTAssertEqual(chmod(hook.path, 0o755), 0)
        }
    }

    /// What must not change when an update is refused.
    private struct State: Equatable {
        let tip: String, remoteTip: String?, status: String, files: [String: Data], session: SessionRecord

        init(_ fixture: Fixture) throws {
            tip = try fixture.inWorktree("rev-parse", "refs/heads/\(PullRequestUpdateTests.branch)")
            remoteTip = try? fixture.remoteTip()
            status = try fixture.inWorktree("status", "--porcelain", "-uall")
            var files: [String: Data] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: fixture.worktree.path) {
                files[path] = try? Data(contentsOf: fixture.worktree.appendingPathComponent(path))
            }
            self.files = files
            session = try fixture.session()
        }
    }

    private func assertRefused(_ fixture: Fixture, _ part: String, line: UInt = #line) async throws {
        let before = try State(fixture)
        do {
            try await fixture.service.updatePullRequest(sessionID: fixture.id, request: PullRequestUpdateRequest(
                commitMessage: "x", reviewedDiffDigest: fixture.service.changesDiff(sessionID: fixture.id).digest
            ))
            XCTFail("The update was not refused.", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(part), error.localizedDescription, line: line)
        }
        XCTAssertEqual(try State(fixture), before, line: line)
    }

    // MARK: Updating

    func testAVerifiedFixBecomesOneCommitOnTheSamePullRequest() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try fixture.write("another\n", "more.txt")
        try await fixture.verify()

        let before = try State(fixture)
        let preview = try await fixture.service.pullRequestUpdatePreview(sessionID: fixture.id)
        XCTAssertEqual(try State(fixture), before, "A preview changes nothing.")
        XCTAssertEqual(preview.pullRequestURL, Self.url)
        XCTAssertEqual(preview.branchName, Self.branch)
        XCTAssertEqual(preview.remote.name, "origin")
        XCTAssertEqual(preview.pushedCommit, fixture.first)
        XCTAssertNil(preview.existingCommit)
        XCTAssertTrue(preview.commitMessage.hasPrefix("Update the source text\n"))
        // Compared with the last pushed commit, not with the base.
        XCTAssertEqual(preview.changedFiles, [
            PullRequestUpdateFile(path: "more.txt", status: .added), PullRequestUpdateFile(path: "source.txt", status: .modified)
        ])

        let outcome = try await fixture.update("Fix the build\n\nWith a reason.  \n")
        XCTAssertEqual(outcome.steps.map(\.step), [.commit, .push])
        XCTAssertEqual(outcome.steps.map(\.outcome), [.done, .done])
        XCTAssertEqual(outcome.pullRequestURL, Self.url)
        let second = outcome.commit
        XCTAssertEqual(try fixture.inWorktree("rev-parse", "HEAD", "HEAD^"), "\(second)\n\(fixture.first)")
        XCTAssertEqual(try fixture.inWorktree("symbolic-ref", "--short", "HEAD"), Self.branch)
        XCTAssertEqual(try fixture.inWorktree("log", "-1", "--format=%an <%ae>%n%B"), "AgentBridge Tests <agentbridge-tests@example.invalid>\nFix the build\n\nWith a reason.")
        XCTAssertEqual(try fixture.inWorktree("status", "--porcelain", "-uall"), "")
        XCTAssertEqual(try fixture.remoteTip(), second)
        var session = try fixture.session()
        XCTAssertEqual(session.appliedCommit, second)
        XCTAssertEqual(session.pushedCommit, second)
        XCTAssertNil(session.pendingUpdateCommit)
        XCTAssertEqual(session.appliedDiffDigest, session.verificationDiffDigest)
        XCTAssertEqual(session.pullRequestURL, Self.url)
        XCTAssertFalse(session.hasUnfinishedPullRequestUpdate)
        XCTAssertTrue(try fixture.kinds().contains("change.pr.update_committed"))
        XCTAssertTrue(try fixture.kinds().contains("change.pr.updated"))
        // CI results are now compared with the new commit.
        let report = try await fixture.service.pullRequestChecks(sessionID: fixture.id)
        XCTAssertEqual(report.headCommit, second)
        XCTAssertTrue(report.headIsPushedCommit)

        try fixture.write("fixed again\n", "source.txt")
        try await fixture.verify()
        let third = try await fixture.update().commit
        XCTAssertEqual(try fixture.inWorktree("rev-parse", "HEAD^"), second)
        XCTAssertEqual(try fixture.remoteTip(), third)
        XCTAssertEqual(try fixture.inWorktree("rev-list", "--count", "\(fixture.snapshot)..HEAD"), "3")
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.source.path, "rev-parse", "HEAD"]), fixture.snapshot)
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.source.path, "status", "--porcelain"]), "")

        // Another branch is still possible, and starts the progress over.
        _ = try await fixture.service.applyChangesToLocalBranch(sessionID: fixture.id, branchName: "agentbridge/second")
        session = try fixture.session()
        XCTAssertNil(session.pullRequestURL)
        XCTAssertNil(session.appliedDiffDigest)
        XCTAssertNil(session.pushedCommit)
        XCTAssertNil(session.pendingUpdateCommit)
    }

    func testTheNewCommitIsExactlyTheBasePlusTheVerifiedDiff() async throws {
        let fixture = try await makeFixture()
        let manager = FileManager.default
        let workspace = fixture.workspace
        // The first commit changed source.txt, added new.txt and deleted old.txt.
        try fixture.write("original\n", "source.txt")
        try fixture.write("to be removed\n", "old.txt")
        try manager.removeItem(at: workspace.appendingPathComponent("new.txt"))
        try Data([0, 1, 2, 0xFF, 0]).write(to: workspace.appendingPathComponent("image.bin"))
        XCTAssertEqual(chmod(workspace.appendingPathComponent("run.sh").path, 0o755), 0)
        try manager.moveItem(at: workspace.appendingPathComponent("folder/a.txt"), to: workspace.appendingPathComponent("renamed ü.txt"))
        try manager.removeItem(at: workspace.appendingPathComponent("folder"))
        try fixture.write("now a file\n", "folder")
        try manager.createSymbolicLink(atPath: workspace.appendingPathComponent("link").path, withDestinationPath: "source.txt")
        try await fixture.verify()

        let preview = try await fixture.service.pullRequestUpdatePreview(sessionID: fixture.id)
        XCTAssertEqual(preview.changedFiles.map { "\($0.status.rawValue) \($0.path)" }, [
            "added folder", "deleted folder/a.txt", "added image.bin", "added link", "deleted new.txt",
            "added old.txt", "added renamed ü.txt", "modified run.sh", "modified source.txt"
        ])
        let commit = try await fixture.update().commit
        XCTAssertEqual(try fixture.inWorktree("status", "--porcelain", "-uall"), "")
        XCTAssertEqual(try fixture.inWorktree("diff", "--no-renames", "--name-status", fixture.snapshot, "HEAD").split(separator: "\n").count, 6)
        XCTAssertEqual(try fixture.inWorktree("diff", "--name-only", fixture.snapshot, "HEAD", "--", "source.txt", "old.txt", "new.txt"), "")
        XCTAssertTrue(try fixture.inWorktree("ls-tree", "HEAD", "run.sh").hasPrefix("100755"))
        XCTAssertTrue(try fixture.inWorktree("ls-tree", "HEAD", "link").hasPrefix("120000"))
        XCTAssertEqual(try Data(contentsOf: fixture.worktree.appendingPathComponent("image.bin")), Data([0, 1, 2, 0xFF, 0]))

        // The same changes on a new branch, staged by Git itself, are the same tree.
        let other = try await fixture.service.applyChangesToLocalBranch(sessionID: fixture.id, branchName: "agentbridge/compare")
        try FixtureGit.run(["-C", other.worktreePath, "add", "--all"])
        XCTAssertEqual(try FixtureGit.run(["-C", other.worktreePath, "write-tree"]), try fixture.inWorktree("rev-parse", "\(commit)^{tree}"))
    }

    func testNoHookRuns() async throws {
        let fixture = try await makeFixture()
        let marker = fixture.root.appendingPathComponent("hook-ran")
        let hooks = fixture.source.appendingPathComponent(".git/hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        for name in ["pre-commit", "commit-msg", "post-commit", "pre-push", "post-index-change", "reference-transaction"] {
            let hook = hooks.appendingPathComponent(name)
            try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8).write(to: hook)
            XCTAssertEqual(chmod(hook.path, 0o755), 0)
        }
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        try await fixture.update()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    /// A record from before updates existed has the commit and the remote only.
    func testASessionRecordedByAnOlderVersionCanBeUpdated() async throws {
        let fixture = try await makeFixture()
        try fixture.change { $0.appliedDiffDigest = nil; $0.pushedCommit = nil }
        try await assertRefused(fixture, "nothing to update")
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        try fixture.setRemoteRefusesPushes(true)
        _ = try? await fixture.update()
        XCTAssertEqual(try fixture.session().pushedCommit, fixture.first)
        try fixture.setRemoteRefusesPushes(false)
        let commit = try await fixture.update().commit
        XCTAssertEqual(try fixture.remoteTip(), commit)
    }

    // MARK: Refusals

    func testTheSameChangesAreNothingToUpdate() async throws {
        let fixture = try await makeFixture()
        let calls = try fixture.gitHubCalls()
        try await assertRefused(fixture, "nothing to update")
        XCTAssertEqual(try fixture.gitHubCalls(), calls)
    }

    func testOnlyTheVerifiedAndReviewedDiffIsUsed() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await assertRefused(fixture, AgentBridgeError.verificationRequired.localizedDescription)
        try await fixture.verify()
        let reviewed = try await fixture.service.pullRequestUpdatePreview(sessionID: fixture.id)
        try fixture.change { $0.verificationPassed = false }
        try await assertRefused(fixture, AgentBridgeError.verificationRequired.localizedDescription)

        // Verified again with other content after the preview was shown.
        try fixture.write("something else\n", "source.txt")
        try await fixture.verify()
        let before = try State(fixture)
        do {
            try await fixture.service.updatePullRequest(sessionID: fixture.id, request: PullRequestUpdateRequest(
                commitMessage: "x", reviewedDiffDigest: reviewed.verifiedDiffDigest
            ))
            XCTFail("A diff that was not reviewed was committed.")
        } catch AgentBridgeError.invalidInput(let message) {
            XCTAssertTrue(message.contains("no longer the ones that were shown"), message)
        }
        do {
            try await fixture.update(" \n")
            XCTFail("An empty commit message was accepted.")
        } catch AgentBridgeError.invalidInput(let message) {
            XCTAssertEqual(message, "Enter a commit message.")
        }
        XCTAssertEqual(try State(fixture), before)
    }

    func testFilesNotFullyShownNeedTheSameConfirmationAsApplying() async throws {
        let fixture = try await makeFixture()
        try Data([0x63, 0x61, 0x66, 0xE9, 0x0A]).write(to: fixture.workspace.appendingPathComponent("latin1.txt"))
        try await fixture.verify()
        do {
            try await fixture.update()
            XCTFail("A file that was not fully shown was committed without a confirmation.")
        } catch AgentBridgeError.invalidInput(let message) {
            XCTAssertTrue(message.contains("not fully shown"), message)
        }
        XCTAssertEqual(try fixture.remoteTip(), fixture.first)
        let commit = try await fixture.update(confirmingPartial: true).commit
        XCTAssertEqual(try fixture.remoteTip(), commit)
    }

    func testAMergedClosedOrDifferentPullRequestIsNotUpdated() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        try fixture.answer(state: "MERGED")
        try await assertRefused(fixture, "already merged")
        try fixture.answer(state: "CLOSED")
        try await assertRefused(fixture, "is closed")
        try fixture.answer(state: "SOMETHING")
        try await assertRefused(fixture, "could not be recognized")
        try fixture.answer(branch: "someone/else")
        try await assertRefused(fixture, "is not for branch")
        try fixture.answer(base: Self.branch)
        try await assertRefused(fixture, "is the base branch")
        try fixture.answer()
        try FixtureGit.run(["-C", fixture.source.path, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/\(Self.branch)"])
        try await assertRefused(fixture, "default branch")
    }

    func testARemoteRepositoryOtherThanThePullRequestsIsRefused() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        // The script answers with example/repo as the head repository.
        try FixtureGit.run(["-C", fixture.source.path, "remote", "set-url", "origin", "https://github.com/someone/fork.git"])
        try await assertRefused(fixture, "of the repository AgentBridge pushed to")
    }

    func testARemoteBranchThatMovedOrIsGoneIsNotPushedTo() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        // GitHub knows of a commit the record does not have.
        try fixture.answer(head: String(repeating: "d", count: 40))
        try await assertRefused(fixture, "is not at the commit AgentBridge last pushed")
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("gh-head"))

        let clone = fixture.root.appendingPathComponent("colleague")
        try FixtureGit.run(["clone", "-q", "-b", Self.branch, fixture.remote.path, clone.path])
        try FixtureGit.run(["-C", clone.path, "commit", "-q", "--allow-empty", "-m", "someone else"])
        try FixtureGit.run(["-C", clone.path, "push", "-q", "origin", Self.branch])
        try await assertRefused(fixture, "is not at the commit AgentBridge last pushed")
        // Set back to an earlier commit, a push would still be a fast-forward.
        try FixtureGit.run(["--git-dir", fixture.remote.path, "update-ref", "refs/heads/\(Self.branch)", fixture.snapshot])
        try await assertRefused(fixture, "is not at the commit AgentBridge last pushed")
        try fixture.answer(head: fixture.first)
        try FixtureGit.run(["--git-dir", fixture.remote.path, "update-ref", "-d", "refs/heads/\(Self.branch)"])
        try await assertRefused(fixture, "no longer exists on the remote")
    }

    func testAnApplyWorktreeThatWasChangedIsLeftAsItIs() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        let file = fixture.worktree.appendingPathComponent("source.txt"), committed = try Data(contentsOf: file)
        try Data("mine\n".utf8).write(to: file)
        try await assertRefused(fixture, "has changes AgentBridge did not make")
        // An edit hidden from `git status` is found too.
        _ = try fixture.inWorktree("update-index", "--assume-unchanged", "source.txt")
        try await assertRefused(fixture, "has changes AgentBridge did not make")
        _ = try fixture.inWorktree("update-index", "--no-assume-unchanged", "source.txt")
        try committed.write(to: file)
        let extra = fixture.worktree.appendingPathComponent("extra.txt")
        try Data("mine\n".utf8).write(to: extra)
        try await assertRefused(fixture, "has changes AgentBridge did not make")
        try FileManager.default.removeItem(at: extra)

        _ = try fixture.inWorktree("switch", "-q", "-c", "elsewhere")
        try await assertRefused(fixture, "no longer on branch")
        _ = try fixture.inWorktree("switch", "-q", "--detach", Self.branch)
        try await assertRefused(fixture, "no longer on branch")
        _ = try fixture.inWorktree("switch", "-q", Self.branch)
        _ = try fixture.inWorktree("commit", "-q", "--allow-empty", "-m", "mine")
        try await assertRefused(fixture, "has commits AgentBridge did not make")
        _ = try fixture.inWorktree("reset", "-q", "--hard", fixture.first)

        let commit = try await fixture.update().commit
        XCTAssertEqual(try fixture.remoteTip(), commit)
    }

    // MARK: Failures

    func testAFailureWhilePreparingLeavesTheWorktreeAtTheRecordedCommit() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try fixture.write("ignored elsewhere\n", "notes.txt")
        try FileManager.default.removeItem(at: fixture.workspace.appendingPathComponent("folder/a.txt"))
        try await fixture.verify()
        func assertFails(_ part: String, line: UInt = #line) async throws {
            let before = try State(fixture)
            do {
                try await fixture.update()
                XCTFail("The update did not fail.", line: line)
            } catch AgentBridgeError.pullRequestStepFailed(let step, let reason) {
                XCTAssertEqual(step, .commit, line: line)
                XCTAssertTrue(reason.contains(part), reason, line: line)
            }
            let after = try State(fixture)
            XCTAssertEqual(after.files, before.files, line: line)
            XCTAssertEqual(after.status, "", line: line)
            XCTAssertEqual(after.tip, fixture.first, line: line)
            XCTAssertEqual(after.remoteTip, fixture.first, line: line)
            XCTAssertNil(after.session.pendingUpdateCommit, line: line)
            XCTAssertEqual(after.session.appliedCommit, fixture.first, line: line)
            XCTAssertTrue(try fixture.kinds().contains("change.pr.update_failed"), line: line)
        }

        // Git is told to sign the commit, as it does for the user's own ones.
        try FixtureGit.run(["-C", fixture.source.path, "config", "commit.gpgsign", "true"])
        try FixtureGit.run(["-C", fixture.source.path, "config", "gpg.program", "/usr/bin/false"])
        try await assertFails("git exited with code")
        try FixtureGit.run(["-C", fixture.source.path, "config", "--unset", "commit.gpgsign"])

        // The files are already in the worktree when the branch cannot be moved.
        let lock = fixture.source.appendingPathComponent(".git/refs/heads/\(Self.branch).lock")
        try Data().write(to: lock)
        try await assertFails("git exited with code")
        try FileManager.default.removeItem(at: lock)

        // An ignored file of the user is not replaced by a new one.
        let exclude = fixture.source.appendingPathComponent(".git/info/exclude")
        try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("notes.txt\n".utf8).write(to: exclude)
        let mine = fixture.worktree.appendingPathComponent("notes.txt")
        try Data("mine\n".utf8).write(to: mine)
        try fixture.change { $0.appliedDiffDigest = nil }
        try await assertFails("An ignored file in the apply worktree")
        XCTAssertEqual(try String(contentsOf: mine, encoding: .utf8), "mine\n")
        try FileManager.default.removeItem(at: mine)

        let commit = try await fixture.update().commit
        XCTAssertEqual(try fixture.inWorktree("rev-parse", "HEAD^"), fixture.first)
        XCTAssertEqual(try fixture.remoteTip(), commit)
    }

    func testAFailureKeepsItsReasonAndTheFilesWhenHeadCannotBeRead() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        let gitFolder = URL(fileURLWithPath: try fixture.inWorktree("rev-parse", "--absolute-git-dir"))
        let headFile = gitFolder.appendingPathComponent("HEAD"), head = try Data(contentsOf: headFile)
        // The branch cannot be moved, and signing, the last thing before the files
        // change, leaves HEAD at a branch that does not exist.
        let lock = fixture.source.appendingPathComponent(".git/refs/heads/\(Self.branch).lock")
        try Data().write(to: lock)
        let signer = fixture.root.appendingPathComponent("signer")
        try Data("""
        #!/bin/sh
        cat > /dev/null
        echo 'ref: refs/heads/missing' > '\(headFile.path)'
        printf '\\n[GNUPG:] SIG_CREATED \\n' >&2
        printf -- '-----BEGIN PGP SIGNATURE-----\\n\\ntest\\n-----END PGP SIGNATURE-----\\n'
        """.utf8).write(to: signer)
        XCTAssertEqual(chmod(signer.path, 0o755), 0)
        try FixtureGit.run(["-C", fixture.source.path, "config", "commit.gpgsign", "true"])
        try FixtureGit.run(["-C", fixture.source.path, "config", "gpg.program", signer.path])
        do {
            try await fixture.update()
            XCTFail("The update did not fail.")
        } catch AgentBridgeError.pullRequestStepFailed(let step, let reason) {
            XCTAssertEqual(step, .commit)
            XCTAssertTrue(reason.contains(".lock"), reason)
        }
        XCTAssertThrowsError(try fixture.inWorktree("rev-parse", "--verify", "HEAD^{commit}"))
        let source = fixture.worktree.appendingPathComponent("source.txt")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "fixed\n", "Nothing is put back.")
        XCTAssertNotNil(try fixture.session().pendingUpdateCommit)

        // The next attempt recognizes what was left.
        try head.write(to: headFile)
        try FileManager.default.removeItem(at: lock)
        try FixtureGit.run(["-C", fixture.source.path, "config", "--unset", "commit.gpgsign"])
        let commit = try await fixture.update().commit
        XCTAssertEqual(try fixture.inWorktree("rev-parse", "HEAD^"), fixture.first)
        XCTAssertEqual(try fixture.remoteTip(), commit)
        XCTAssertNil(try fixture.session().pendingUpdateCommit)
    }

    func testAFailedPushIsRetriedWithoutASecondCommitAlsoAfterARestart() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        try fixture.setRemoteRefusesPushes(true)
        do {
            try await fixture.update()
            XCTFail("The refused push succeeded.")
        } catch AgentBridgeError.pullRequestStepFailed(let step, let reason) {
            XCTAssertEqual(step, .push)
            XCTAssertTrue(reason.contains("git exited with code"), reason)
        }
        let commit = try fixture.inWorktree("rev-parse", "HEAD")
        XCTAssertNotEqual(commit, fixture.first)
        XCTAssertEqual(try fixture.remoteTip(), fixture.first)
        let failed = try fixture.session()
        XCTAssertEqual(failed.appliedCommit, commit)
        XCTAssertEqual(failed.lastPushedCommit, fixture.first)
        XCTAssertTrue(failed.hasUnfinishedPullRequestUpdate)
        // The pull request is still at the commit that was pushed.
        let report = try await fixture.service.pullRequestChecks(sessionID: fixture.id)
        XCTAssertTrue(report.headIsPushedCommit)
        // Opening again would report the push as done.
        do {
            try await fixture.service.openPullRequest(sessionID: fixture.id, request: PullRequestRequest(remote: "origin", base: "master", commitMessage: "x", title: "x", body: "x"))
            XCTFail("An unfinished update was treated as a finished pull request.")
        } catch AgentBridgeError.invalidInput(let message) {
            XCTAssertTrue(message.contains("not finished"), message)
        }
        let openPreview = try await fixture.service.pullRequestPreview(sessionID: fixture.id)
        XCTAssertEqual(openPreview.completedSteps, [.commit, .pullRequest])

        try fixture.setRemoteRefusesPushes(false)
        let restarted = try makeService(store: fixture.store, environment: fixture.environment)
        let preview = try await restarted.pullRequestUpdatePreview(sessionID: fixture.id)
        XCTAssertEqual(preview.existingCommit, commit)
        XCTAssertEqual(preview.pushedCommit, fixture.first)
        XCTAssertEqual(preview.changedFiles.map(\.path), ["source.txt"])
        let outcome = try await fixture.update(on: restarted)
        XCTAssertEqual(outcome.steps.map(\.outcome), [.alreadyDone, .done])
        XCTAssertEqual(outcome.commit, commit)
        XCTAssertEqual(try fixture.remoteTip(), commit)
        XCTAssertEqual(try fixture.inWorktree("rev-list", "--count", "\(fixture.first)..HEAD"), "1")
        try await assertRefused(fixture, "nothing to update")
    }

    func testAnotherFixAfterAFailedPushGoesOnTopAndBothArePushed() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        try fixture.setRemoteRefusesPushes(true)
        _ = try? await fixture.update()
        let second = try fixture.inWorktree("rev-parse", "HEAD")
        try fixture.setRemoteRefusesPushes(false)
        try fixture.write("better\n", "more.txt")
        try await fixture.verify()
        let preview = try await fixture.service.pullRequestUpdatePreview(sessionID: fixture.id)
        XCTAssertNil(preview.existingCommit)
        XCTAssertEqual(preview.changedFiles.map(\.path), ["more.txt", "source.txt"])
        let third = try await fixture.update().commit
        XCTAssertEqual(try fixture.inWorktree("rev-list", "\(fixture.first)..HEAD"), "\(third)\n\(second)")
        XCTAssertEqual(try fixture.remoteTip(), third)
    }

    /// Makes a commit whose push fails, then puts the record back to how it was
    /// saved before the branch moved, as a crash at that moment leaves it.
    private func interruptBeforeTheCommitWasRecorded(_ fixture: Fixture) async throws -> String {
        try fixture.setRemoteRefusesPushes(true)
        _ = try? await fixture.update()
        try fixture.setRemoteRefusesPushes(false)
        let commit = try fixture.inWorktree("rev-parse", "HEAD")
        XCTAssertNotEqual(commit, fixture.first)
        let digest = try await firstDigest(fixture)
        try fixture.change {
            $0.appliedCommit = fixture.first
            $0.appliedDiffDigest = digest
            $0.pushedCommit = fixture.first
            $0.pendingUpdateCommit = commit
        }
        return commit
    }

    private func firstDigest(_ fixture: Fixture) async throws -> String {
        try XCTUnwrap(String(contentsOf: fixture.root.appendingPathComponent("first-digest"), encoding: .utf8))
    }

    func testACommitThatWasNotRecordedBeforeACrashIsRecognized() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        let commit = try await interruptBeforeTheCommitWasRecorded(fixture)
        XCTAssertTrue(try fixture.session().hasUnfinishedPullRequestUpdate)
        let restarted = try makeService(store: fixture.store, environment: fixture.environment)
        let preview = try await restarted.pullRequestUpdatePreview(sessionID: fixture.id)
        XCTAssertEqual(preview.existingCommit, commit)
        let outcome = try await fixture.update(on: restarted)
        XCTAssertEqual(outcome.steps.map(\.outcome), [.alreadyDone, .done])
        XCTAssertEqual(outcome.commit, commit)
        XCTAssertEqual(try fixture.remoteTip(), commit)
        XCTAssertEqual(try fixture.inWorktree("rev-list", "--count", "\(fixture.first)..HEAD"), "1")
        XCTAssertNil(try fixture.session().pendingUpdateCommit)
    }

    func testAPushThatWasNotRecordedBeforeACrashIsRecognized() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        let commit = try await fixture.update().commit
        try fixture.change { $0.pushedCommit = fixture.first }
        // GitHub may still report the earlier commit.
        try fixture.answer(head: fixture.first)
        let outcome = try await fixture.update()
        XCTAssertEqual(outcome.steps.map(\.outcome), [.alreadyDone, .alreadyDone])
        XCTAssertEqual(try fixture.session().pushedCommit, commit)
        XCTAssertEqual(try fixture.inWorktree("rev-list", "--count", "\(fixture.first)..HEAD"), "1")
    }

    func testAMoveThatStoppedHalfwayIsPutBackUnlessSomethingElseChanged() async throws {
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try fixture.write("added\n", "added.txt")
        try fixture.write("added too\n", "later.txt")
        try await fixture.verify()
        let interrupted = try await interruptBeforeTheCommitWasRecorded(fixture)
        // The branch and index never moved, and only some files were written.
        _ = try fixture.inWorktree("reset", "-q", "--hard", fixture.first)
        try Data("fixed\n".utf8).write(to: fixture.worktree.appendingPathComponent("source.txt"))
        try Data("added\n".utf8).write(to: fixture.worktree.appendingPathComponent("added.txt"))

        // Content that is in neither commit may be the user's.
        let mine = fixture.worktree.appendingPathComponent("later.txt")
        try Data("mine\n".utf8).write(to: mine)
        try await assertRefused(fixture, "has changes AgentBridge did not make")
        try FileManager.default.removeItem(at: mine)
        let unrelated = fixture.worktree.appendingPathComponent("run.sh"), original = try Data(contentsOf: unrelated)
        try Data("mine\n".utf8).write(to: unrelated)
        try await assertRefused(fixture, "has changes AgentBridge did not make")
        try original.write(to: unrelated)

        let before = try State(fixture)
        let preview = try await fixture.service.pullRequestUpdatePreview(sessionID: fixture.id)
        XCTAssertNil(preview.existingCommit)
        XCTAssertEqual(try State(fixture), before)
        let outcome = try await fixture.update("Another message\n")
        XCTAssertEqual(outcome.steps.map(\.outcome), [.done, .done])
        XCTAssertNotEqual(outcome.commit, interrupted)
        XCTAssertEqual(try fixture.inWorktree("rev-list", "\(fixture.first)..HEAD"), outcome.commit)
        XCTAssertEqual(try fixture.remoteTip(), outcome.commit)
        XCTAssertEqual(try fixture.inWorktree("status", "--porcelain", "-uall"), "")
    }

    // MARK: Command line

    func testTheCommandLineChangesNothingWithoutConfirm() async throws {
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("agentbridge")
        guard FileManager.default.isExecutableFile(atPath: cli.path) else {
            throw XCTSkip("The built AgentBridge CLI was not found next to the test bundle.")
        }
        let fixture = try await makeFixture()
        try fixture.write("fixed\n", "source.txt")
        try await fixture.verify()
        func run(_ arguments: String...) throws -> (status: Int32, text: String) {
            let process = Process()
            process.executableURL = cli
            process.arguments = ["changes", "pr", fixture.id.uuidString.lowercased(), "--update"] + arguments
            // The private data folder is found through the home folder, here the fixture's.
            process.environment = fixture.environment.merging(["CFFIXED_USER_HOME": fixture.environment["HOME"]!]) { $1 }
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        let before = try State(fixture)
        let preview = try run()
        XCTAssertEqual(preview.status, 0, preview.text)
        for part in [Self.url, Self.branch, fixture.remote.path, fixture.first, "modified  source.txt", "Update the source text", "Nothing was committed or pushed."] {
            XCTAssertTrue(preview.text.contains(part), preview.text)
        }
        XCTAssertNotEqual(try run("--base", "main").status, 0)
        XCTAssertNotEqual(try run("--message-file").status, 0)
        XCTAssertEqual(try State(fixture), before)

        let message = fixture.root.appendingPathComponent("message.txt")
        try Data("From a file\n".utf8).write(to: message)
        let confirmed = try run("--message-file", message.path, "--confirm")
        XCTAssertEqual(confirmed.status, 0, confirmed.text)
        XCTAssertTrue(confirmed.text.contains("Updated pull request: \(Self.url)"), confirmed.text)
        XCTAssertEqual(try fixture.inWorktree("log", "-1", "--format=%s"), "From a file")
        XCTAssertEqual(try fixture.remoteTip(), try fixture.inWorktree("rev-parse", "HEAD"))
        let again = try run("--confirm")
        XCTAssertNotEqual(again.status, 0)
        XCTAssertTrue(again.text.contains("nothing to update"), again.text)
    }

    // MARK: Fixture

    private func makeService(store: AuditStore, environment: [String: String]) throws -> BridgeService {
        let service = try BridgeService(store: store, baseEnvironment: environment)
        service.gitHubCLISearchDirectories = []
        return service
    }

    /// A session whose verified changes were applied, pushed and opened as a pull request.
    private func makeFixture() async throws -> Fixture {
        let parent = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/test-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard let resolved = realpath(parent.path, nil) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("PullRequestUpdate-\(UUID().uuidString.lowercased())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), remote = root.appendingPathComponent("remote.git")
        let home = root.appendingPathComponent("home"), data = root.appendingPathComponent("data")
        let state = home.appendingPathComponent("Library/Application Support/AgentBridge")
        for directory in [source.appendingPathComponent("folder"), data, state, root.appendingPathComponent("bin")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        for (path, text) in [("source.txt", "original\n"), ("old.txt", "to be removed\n"), ("run.sh", "#!/bin/sh\n"), ("folder/a.txt", "in a folder\n")] {
            try Data(text.utf8).write(to: source.appendingPathComponent(path))
        }
        try FixtureGit.run(["init", "-q", "--initial-branch=master", source.path])
        try FixtureGit.run(["-C", source.path, "config", "user.name", "AgentBridge Tests"])
        try FixtureGit.run(["-C", source.path, "config", "user.email", "agentbridge-tests@example.invalid"])
        try FixtureGit.run(["-C", source.path, "add", "."])
        try FixtureGit.run(["-C", source.path, "commit", "-q", "-m", "initial"])
        try FixtureGit.run(["init", "-q", "--bare", "--initial-branch=master", remote.path])
        try FixtureGit.run(["-C", source.path, "remote", "add", "origin", remote.path])
        try FixtureGit.run(["-C", source.path, "push", "-q", "origin", "master"])
        try FixtureGit.run(["-C", source.path, "fetch", "-q", "origin"])
        try FixtureGit.run(["-C", source.path, "remote", "set-head", "origin", "master"])
        let snapshot = try FixtureGit.run(["-C", source.path, "rev-parse", "HEAD"])

        let script = """
        #!/bin/sh
        cd '\(root.path)'
        echo "$1 $2" >> gh-calls
        case "$1 $2" in
        "auth status") exit 0 ;;
        "pr create") echo "\(Self.url)"; exit 0 ;;
        "pr view")
          [ -e gh-state ] || exit 1
          head="$(cat gh-head 2>/dev/null || /usr/bin/git --git-dir remote.git rev-parse 'refs/heads/\(Self.branch)')"
          printf '{"state":"%s","headRefName":"%s","headRefOid":"%s","baseRefName":"%s","headRepository":{"id":"R","name":"repo"},"headRepositoryOwner":{"id":"O","login":"example"},"statusCheckRollup":[]}' \\
            "$(cat gh-state)" "$(cat gh-branch)" "$head" "$(cat gh-base)"
          exit 0 ;;
        esac
        exit 1
        """
        let gh = root.appendingPathComponent("bin/gh")
        try Data(script.utf8).write(to: gh)
        XCTAssertEqual(chmod(gh.path, 0o755), 0)

        try WorkspaceRootConfigurationStore.save(selectedRootURL: data, priorRootURLs: [], privateRootURL: state)
        let store = try AuditStore(rootURL: state, workspaceRootURL: data, managedWorkspaceRoots: [])
        let environment = ["HOME": home.path, "PATH": "\(root.path)/bin:/usr/bin:/bin", "USER": NSUserName()]
        let service = try makeService(store: store, environment: environment)
        let created = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .isolatedChanges)
        _ = try service.createChangePlan(sessionID: created.id, title: "Update the source text", summary: "Replace the original line.", steps: ["Edit source.txt"])
        let workspace = URL(fileURLWithPath: created.workspacePath, isDirectory: true)
        try Data("accepted isolated edit\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
        try Data("new file\n".utf8).write(to: workspace.appendingPathComponent("new.txt"))
        try FileManager.default.removeItem(at: workspace.appendingPathComponent("old.txt"))
        func fixture(worktree: String, first: String) -> Fixture {
            Fixture(
                root: root, source: source, remote: remote, store: store, service: service, environment: environment, id: created.id,
                snapshot: snapshot, worktree: URL(fileURLWithPath: worktree, isDirectory: true), workspace: workspace, first: first
            )
        }
        try await fixture(worktree: "/", first: "").verify()
        let applied = try await service.applyChangesToLocalBranch(sessionID: created.id, branchName: Self.branch)
        let preview = try await service.pullRequestPreview(sessionID: created.id)
        let outcome = try await service.openPullRequest(sessionID: created.id, request: try XCTUnwrap(PullRequestRequest(preview: preview)))
        XCTAssertEqual(outcome.pullRequestURL, Self.url)
        let opened = fixture(worktree: applied.worktreePath, first: outcome.commit)
        let session = try opened.session()
        XCTAssertEqual(session.pushedCommit, outcome.commit)
        XCTAssertEqual(session.appliedDiffDigest, session.verificationDiffDigest)
        try Data(try XCTUnwrap(session.appliedDiffDigest).utf8).write(to: root.appendingPathComponent("first-digest"))
        try opened.answer()
        return opened
    }
}
