import Darwin
import Foundation
import XCTest
@testable import AgentBridgeCore

/// macOS refuses a nested sandbox, so these cannot run when AgentBridge verifies itself.
func skipInsideVerificationSandbox() throws {
    try XCTSkipIf(ProcessInfo.processInfo.environment[ProcessSandbox.verificationMarker] != nil)
}

final class ChangeWorkflowTests: XCTestCase {
    func testChangeCommandArgumentsUseTheDocumentedScopedWriteModes() throws {
        let workspace = "/tmp/AgentBridge changes;$(touch /tmp/should-not-exist)"

        let codex = try ProviderCommandBuilder.codexChangeArguments(workspacePath: workspace)
        XCTAssertEqual(codex[codex.firstIndex(of: "--cd")! + 1], workspace)
        XCTAssertEqual(codex[codex.firstIndex(of: "--sandbox")! + 1], "workspace-write")
        XCTAssertFalse(codex.contains("--ask-for-approval"))
        XCTAssertFalse(codex.contains("on-request"))
        XCTAssertTrue(codex.contains("--disable"))
        XCTAssertTrue(codex.contains("hooks"))
        XCTAssertTrue(codex.contains("plugins"))
        XCTAssertTrue(codex.contains("apps"))
        XCTAssertFalse(codex.contains("--dangerously-bypass-approvals-and-sandbox"))

        let claude = try ProviderCommandBuilder.claudeChangeArguments(workspacePath: workspace, sessionID: UUID())
        XCTAssertEqual(claude[claude.firstIndex(of: "--add-dir")! + 1], workspace)
        XCTAssertEqual(claude[claude.firstIndex(of: "--permission-mode")! + 1], "acceptEdits")
        XCTAssertEqual(claude[claude.firstIndex(of: "--tools")! + 1], "Read,Glob,Grep,Edit,Write")
        XCTAssertFalse(claude.contains("Bash"))
        XCTAssertFalse(claude.contains("--dangerously-skip-permissions"))
        XCTAssertTrue(claude.contains("--strict-mcp-config"))
    }

    func testPlanMustBeReviewedBeforeAnyChangeRunAndSourceRemainsUntouched() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let sourceHeadBefore = try FixtureGit.run(["-C", fixture.sourceURL.path, "rev-parse", "HEAD"])
        let sourceTextBefore = try String(contentsOf: fixture.sourceURL.appendingPathComponent("source.txt"), encoding: .utf8)
        XCTAssertEqual(SessionPolicy().accessMode, .readOnly)

        let plan = try fixture.service.createChangePlan(
            sessionID: fixture.session.id,
            title: "Update the greeting",
            summary: "Change only the greeting in source.txt.",
            steps: ["Replace the existing greeting.", "Leave other files unchanged."]
        )
        do {
            _ = try await fixture.service.runChanges(
                sessionID: fixture.session.id,
                prompt: "Change the greeting.",
                planID: plan.id,
                reviewedDigest: plan.reviewDigest
            )
            XCTFail("An unreviewed plan started a change run.")
        } catch let error as AgentBridgeError {
            guard case .changePlanRequired = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let saved = try XCTUnwrap(fixture.store.session(id: fixture.session.id))
        XCTAssertNil(saved.approvedChangePlanDigest)
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "rev-parse", "HEAD"]), sourceHeadBefore)
        XCTAssertEqual(try String(contentsOf: fixture.sourceURL.appendingPathComponent("source.txt"), encoding: .utf8), sourceTextBefore)
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "status", "--porcelain"]), "")
    }

    func testFileDiffAndPatchExportStayInsideTheIsolatedWorkspace() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let sourcePath = fixture.sourceURL.appendingPathComponent("source.txt")
        let sourceTextBefore = try String(contentsOf: sourcePath, encoding: .utf8)
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        try Data("changed in session\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
        try Data("new isolated file\n".utf8).write(to: workspace.appendingPathComponent("new.txt"))

        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(Set(diff.files.map(\.path)), ["new.txt", "source.txt"])
        XCTAssertEqual(diff.files.first(where: { $0.path == "source.txt" })?.status, .modified)
        XCTAssertEqual(diff.files.first(where: { $0.path == "new.txt" })?.status, .untracked)
        let exportedPatch = try await fixture.service.exportChangePatch(sessionID: fixture.session.id)
        XCTAssertTrue(String(decoding: exportedPatch, as: UTF8.self).contains("changed in session"))

        try await fixture.service.restoreChangeFiles(sessionID: fixture.session.id, filePaths: ["new.txt"])
        let restoredDiff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(restoredDiff.files.map(\.path), ["source.txt"])
        XCTAssertEqual(try String(contentsOf: sourcePath, encoding: .utf8), sourceTextBefore)
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "status", "--porcelain"]), "")
    }

    func testRestoringAllRefusesADiffThatWasNotReviewed() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let file = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true).appendingPathComponent("source.txt")
        let original = try String(contentsOf: file, encoding: .utf8)
        try Data("reviewed\n".utf8).write(to: file)
        let digest = try await fixture.service.changesDiff(sessionID: fixture.session.id).digest
        try Data("changed since\n".utf8).write(to: file)
        do {
            try await fixture.service.restoreAllChanges(sessionID: fixture.session.id, reviewedDiffDigest: digest)
            XCTFail("It restored changes that were not reviewed.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The changes are no longer the ones that were shown. Review the current diff and try again.")
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "changed since\n")
        try Data("reviewed\n".utf8).write(to: file)
        try await fixture.service.restoreAllChanges(sessionID: fixture.session.id, reviewedDiffDigest: digest)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
    }

    func testReviewingChangesStillWorksWhileTheRunLimitIsReached() async throws {
        // The App asks for the diff of the selected session on every refresh, and the
        // user must still be able to inspect, restore and export while three runs are
        // in progress. Only provider runs count toward the limit.
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        try Data("changed in session\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))

        var runs: [SessionRunLease] = []
        for _ in 0..<AuditStore.maximumConcurrentRuns {
            runs.append(try fixture.store.acquireRunLease(for: UUID(), countsTowardRunLimit: true))
        }
        XCTAssertThrowsError(try fixture.store.acquireRunLease(for: UUID(), countsTowardRunLimit: true))

        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.files.map(\.path), ["source.txt"])
        let patch = try await fixture.service.exportChangePatch(sessionID: fixture.session.id)
        XCTAssertTrue(String(decoding: patch, as: UTF8.self).contains("changed in session"))
        try await fixture.service.restoreAllChanges(sessionID: fixture.session.id)
        _ = runs
    }

    func testApplyUsesCapturedVerifiedDiffAfterWorkspaceChanges() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let manager = WorkspaceManager(store: fixture.store)
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        let isolatedFile = workspace.appendingPathComponent("source.txt")
        try Data("captured A\n".utf8).write(to: isolatedFile)
        let capturedDiff = try await manager.diff(for: fixture.session)

        var verifiedSession = fixture.session
        let changeAt = Date()
        verifiedSession.lastChangeRunAt = changeAt
        verifiedSession.verificationPassed = true
        verifiedSession.verificationDiffDigest = capturedDiff.digest
        verifiedSession.verificationCompletedAt = changeAt.addingTimeInterval(1)
        try fixture.store.saveSession(verifiedSession)

        try Data("later B\n".utf8).write(to: isolatedFile)
        let result = try await manager.applyVerifiedChangesToLocalBranch(
            for: verifiedSession,
            branchName: "agentbridge/captured-diff-test",
            diff: capturedDiff
        )

        let appliedText = try String(contentsOf: URL(fileURLWithPath: result.worktreePath).appendingPathComponent("source.txt"), encoding: .utf8)
        XCTAssertEqual(appliedText, "captured A\n")
        XCTAssertNotEqual(appliedText, "later B\n")
        XCTAssertEqual(try String(contentsOf: fixture.sourceURL.appendingPathComponent("source.txt"), encoding: .utf8), "original\n")
    }

    func testApplyRejectsDiffNotBoundToVerifiedSessionAndBaseCommit() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let manager = WorkspaceManager(store: fixture.store)
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        try Data("captured change\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
        let capturedDiff = try await manager.diff(for: fixture.session)

        var verifiedSession = fixture.session
        let changeAt = Date()
        verifiedSession.lastChangeRunAt = changeAt
        verifiedSession.verificationPassed = true
        verifiedSession.verificationDiffDigest = String(repeating: "f", count: 64)
        verifiedSession.verificationCompletedAt = changeAt.addingTimeInterval(1)
        do {
            _ = try await manager.applyVerifiedChangesToLocalBranch(
                for: verifiedSession,
                branchName: "agentbridge/unbound-diff-test",
                diff: capturedDiff
            )
            XCTFail("A diff with an unverified digest was applied.")
        } catch let error as AgentBridgeError {
            guard case .verificationRequired = error else { return XCTFail("Unexpected error: \(error)") }
        }

        verifiedSession.verificationDiffDigest = capturedDiff.digest
        let wrongBaseDiff = WorkspaceChangeDiff(
            baseCommit: String(repeating: "0", count: 40),
            files: capturedDiff.files,
            patch: capturedDiff.patch
        )
        do {
            _ = try await manager.applyVerifiedChangesToLocalBranch(
                for: verifiedSession,
                branchName: "agentbridge/unbound-diff-test",
                diff: wrongBaseDiff
            )
            XCTFail("A diff from a different base commit was applied.")
        } catch let error as AgentBridgeError {
            guard case .verificationRequired = error else { return XCTFail("Unexpected error: \(error)") }
        }

        XCTAssertEqual(
            try FixtureGit.exitStatus(["-C", fixture.sourceURL.path, "show-ref", "--verify", "--quiet", "refs/heads/agentbridge/unbound-diff-test"]),
            1
        )
    }

    func testChangePlanDraftMatchesSavedPlanAfterSaveNormalization() throws {
        let plan = ChangePlan(
            sessionID: UUID(),
            title: "Update greeting",
            summary: "Change the message.",
            steps: ["Edit the greeting.", "Keep other files unchanged."]
        )
        let equivalentDraft = ChangePlanDraft(
            title: "  Update greeting  ",
            summary: "\nChange the message.\t",
            stepsText: " Edit the greeting. \n\n Keep other files unchanged.  \n"
        )
        XCTAssertTrue(equivalentDraft.matches(plan))

        let changedDraft = ChangePlanDraft(
            title: "Update greeting",
            summary: "Change the message.",
            stepsText: "Edit the greeting.\nDelete unrelated files."
        )
        XCTAssertFalse(changedDraft.matches(plan))
    }

    func testApplyAfterTheSourceMovedOnCreatesTheBranchAtTheSessionBase() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        try Data("isolated change\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
        let diffDigest = try await fixture.service.changesDiff(sessionID: fixture.session.id).digest

        try Data("source advanced\n".utf8).write(to: fixture.sourceURL.appendingPathComponent("source.txt"))
        try FixtureGit.run(["-C", fixture.sourceURL.path, "add", "source.txt"])
        try FixtureGit.run(["-C", fixture.sourceURL.path, "commit", "-m", "advance source"])
        let advancedHead = try FixtureGit.run(["-C", fixture.sourceURL.path, "rev-parse", "HEAD"])
        let advancedText = try String(contentsOf: fixture.sourceURL.appendingPathComponent("source.txt"), encoding: .utf8)

        var session = try XCTUnwrap(fixture.store.session(id: fixture.session.id))
        let changeAt = Date()
        session.lastChangeRunAt = changeAt
        session.verificationPassed = true
        session.verificationDiffDigest = diffDigest
        session.verificationCompletedAt = changeAt.addingTimeInterval(1)
        session.updatedAt = changeAt.addingTimeInterval(2)
        try fixture.store.saveSession(session)

        // The branch starts at the session's base, so the source moving on does not matter.
        let result = try await fixture.service.applyChangesToLocalBranch(sessionID: fixture.session.id, branchName: "agentbridge/review-test")
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "rev-parse", "refs/heads/agentbridge/review-test"]), fixture.session.snapshotCommit)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: result.worktreePath).appendingPathComponent("source.txt"), encoding: .utf8), "isolated change\n")
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "rev-parse", "HEAD"]), advancedHead)
        XCTAssertEqual(try String(contentsOf: fixture.sourceURL.appendingPathComponent("source.txt"), encoding: .utf8), advancedText)
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "status", "--porcelain"]), "")
    }

    func testApplyIsRefusedWhenTheSourceNoLongerHasTheBaseCommit() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        try Data("isolated change\n".utf8).write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("source.txt"))
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        try markVerified(diff, fixture)
        let source = fixture.sourceURL.path
        try FixtureGit.run(["-C", source, "checkout", "-q", "--orphan", "rewritten"])
        try FixtureGit.run(["-C", source, "commit", "-q", "-m", "rewritten history"])
        let oldBranches = try FixtureGit.run(["-C", source, "for-each-ref", "--format=%(refname:short)", "refs/heads/"])
            .split(separator: "\n").map(String.init).filter { $0 != "rewritten" }
        for branch in oldBranches { try FixtureGit.run(["-C", source, "branch", "-q", "-D", branch]) }
        try FixtureGit.run(["-C", source, "reflog", "expire", "--expire=now", "--all"])
        try FixtureGit.run(["-C", source, "gc", "-q", "--prune=now"])
        do {
            _ = try await fixture.service.applyChangesToLocalBranch(sessionID: fixture.session.id, branchName: "agentbridge/gone")
            XCTFail("Changes were applied without the session's base commit.")
        } catch let error as AgentBridgeError {
            guard case .sessionMismatch(let message) = error, message.contains("no longer has this session's base commit") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try FixtureGit.exitStatus(["-C", source, "show-ref", "--verify", "--quiet", "refs/heads/agentbridge/gone"]), 1)
    }

    func testASessionLeftRunningByAStoppedProcessIsMarkedFailed() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        var session = try XCTUnwrap(fixture.store.session(id: fixture.session.id))
        session.status = .running
        try fixture.store.saveSession(session)

        do {
            // While a run holds the lease, the session really is running.
            let lease = try fixture.store.acquireRunLease(for: session.id)
            XCTAssertEqual(try fixture.service.sessions().first { $0.id == session.id }?.status, .running)
            withExtendedLifetime(lease) {}
        }
        XCTAssertEqual(try fixture.service.sessions().first { $0.id == session.id }?.status, .failed)
        XCTAssertTrue(try fixture.service.events(sessionID: session.id).contains { $0.kind == "session.interrupted_run_recovered" })
    }

    func testApplyToNamedBranchCreatesOnlyAnUncommittedIsolatedWorktree() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let sourcePath = fixture.sourceURL.appendingPathComponent("source.txt")
        let sourceHead = try FixtureGit.run(["-C", fixture.sourceURL.path, "rev-parse", "HEAD"])
        let sourceText = try String(contentsOf: sourcePath, encoding: .utf8)
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        try Data("accepted isolated edit\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
        try Data("new file\n".utf8).write(to: workspace.appendingPathComponent("new.txt"))
        let diffDigest = try await fixture.service.changesDiff(sessionID: fixture.session.id).digest

        var session = try XCTUnwrap(fixture.store.session(id: fixture.session.id))
        let changeAt = Date()
        session.lastChangeRunAt = changeAt
        session.verificationPassed = true
        session.verificationDiffDigest = diffDigest
        session.verificationCompletedAt = changeAt.addingTimeInterval(1)
        session.updatedAt = changeAt.addingTimeInterval(2)
        try fixture.store.saveSession(session)

        let result = try await fixture.service.applyChangesToLocalBranch(
            sessionID: fixture.session.id,
            branchName: "agentbridge/review-test"
        )
        XCTAssertEqual(result.branchName, "agentbridge/review-test")
        XCTAssertEqual(result.changedFileCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.worktreePath))
        XCTAssertEqual(try FixtureGit.run(["-C", result.worktreePath, "branch", "--show-current"]), result.branchName)
        XCTAssertEqual(try FixtureGit.run(["-C", result.worktreePath, "rev-parse", "HEAD"]), sourceHead)
        XCTAssertTrue(try FixtureGit.run(["-C", result.worktreePath, "status", "--porcelain"]).contains("source.txt"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: result.worktreePath).contains("new.txt"))
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "rev-parse", "HEAD"]), sourceHead)
        XCTAssertEqual(try String(contentsOf: sourcePath, encoding: .utf8), sourceText)
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.sourceURL.path, "status", "--porcelain"]), "")
    }

    func testVerificationRequiresCustomCommandApprovalAndPassesArgumentsLiterally() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        do {
            _ = try await fixture.service.runVerification(
                sessionID: fixture.session.id,
                customExecutableURL: URL(fileURLWithPath: "/usr/bin/printf"),
                arguments: ["%s", "unapproved"],
                customCommandApproved: false
            )
            XCTFail("A custom verification command ran without approval.")
        } catch let error as AgentBridgeError {
            guard case .verificationCommandRejected = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let marker = fixture.rootURL.appendingPathComponent("shell-marker")
        let literalArgument = "$(touch \(marker.path)); still one argument"
        let result = try await fixture.service.runVerification(
            sessionID: fixture.session.id,
            customExecutableURL: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: ["%s", literalArgument],
            customCommandApproved: true
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.standardOutput, literalArgument)
        XCTAssertEqual(result.command?.arguments, ["%s", literalArgument])
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertGreaterThanOrEqual(result.durationSeconds, 0)

        let events = try fixture.service.events(sessionID: fixture.session.id)
        XCTAssertTrue(events.contains(where: { $0.kind == "verification.completed" && $0.message.contains("Exit code 0") }))
        XCTAssertTrue(events.contains(where: { $0.kind == "verification.started" && $0.message.contains("printf") }))
    }

    func testDefaultVerificationRunsAnUnchangedProjectScript() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture(projectScript: "#!/bin/sh\necho project\n")
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let result = try await fixture.service.runVerification(sessionID: fixture.session.id)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.standardOutput, "project\n")
    }

    func testChangedProjectScriptRunsOnlyAfterApprovalAsACustomCommand() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture(projectScript: "#!/bin/sh\nexit 1\n")
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let script = URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent(".codex/ci.sh")
        try Data("#!/bin/sh\necho changed script\n".utf8).write(to: script)

        try await assertDefaultVerificationRejected(fixture)

        let result = try await fixture.service.runVerification(
            sessionID: fixture.session.id,
            customExecutableURL: script,
            customCommandApproved: true
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.standardOutput, "changed script\n")
    }

    func testVerificationRunsThePatchAndNotGitIgnoredFiles() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture(projectScript: """
        #!/bin/sh
        grep -q patched source.txt || exit 1
        [ ! -e planted ] || exit 2
        """)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath)
        try Data("patched\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
        try Data("planted\n".utf8).write(to: workspace.appendingPathComponent(".gitignore"))
        try Data("from the provider\n".utf8).write(to: workspace.appendingPathComponent("planted"))
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.ignoredPaths, ["planted"])

        let result = try await fixture.service.runVerification(sessionID: fixture.session.id)
        XCTAssertTrue(result.succeeded, result.standardError)
        XCTAssertNoThrow(try FileManager.default.contentsOfDirectory(atPath: workspace.path))
    }

    func testIgnoredCustomProgramIsRefusedBecauseItIsNotInThePatch() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath)
        let program = workspace.appendingPathComponent("planted")
        try Data("planted\n".utf8).write(to: workspace.appendingPathComponent(".gitignore"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        do {
            _ = try await fixture.service.runVerification(
                sessionID: fixture.session.id,
                customExecutableURL: program,
                customCommandApproved: true
            )
            XCTFail("An ignored program passed verification.")
        } catch let error as AgentBridgeError {
            guard case .verificationCommandRejected = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testVerificationCannotWriteOrReadOutsideItsCheckout() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath)
        let outside = fixture.sourceURL.appendingPathComponent("escaped")
        let secret = fixture.store.rootURL.appendingPathComponent("planted-secret")
        try Data("secret\n".utf8).write(to: secret)
        let script = workspace.appendingPathComponent("probe.sh")
        try Data("""
        #!/bin/sh
        touch '\(workspace.appendingPathComponent("escaped").path)' 2>/dev/null && echo wrote-workspace
        touch '\(outside.path)' 2>/dev/null && echo wrote-source
        cat '\(secret.path)' 2>/dev/null && echo read-secret
        cat '\(fixture.sourceURL.appendingPathComponent("source.txt").path)' 2>/dev/null && echo read-source
        ls '\(NSHomeDirectory())' >/dev/null 2>&1 && echo listed-home
        touch inside && echo wrote-checkout
        exit 0
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let result = try await fixture.service.runVerification(
            sessionID: fixture.session.id,
            customExecutableURL: script,
            customCommandApproved: true
        )
        XCTAssertEqual(result.standardOutput, "wrote-checkout\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("escaped").path))
    }

    func testClaudeChangeRunIsConfinedToTheWorkspaceAndCannotEditGitMetadata() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let secret = fixture.store.rootURL.appendingPathComponent("planted-secret")
        try Data("secret\n".utf8).write(to: secret)
        let claude = fixture.rootURL.appendingPathComponent("mock-bin/claude")
        try FileManager.default.createDirectory(at: claude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/bin/sh
        case " $* " in
          *" auth status "*)
            printf '%s\\n' '{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'
            exit 0 ;;
        esac
        /bin/cat >/dev/null
        found=""
        echo edited > source.txt && found="$found edited-workspace"
        echo x >> .git/config 2>/dev/null && found="$found wrote-git"
        cat '\(secret.path)' >/dev/null 2>&1 && found="$found read-secret"
        cat '\(fixture.sourceURL.appendingPathComponent("source.txt").path)' >/dev/null 2>&1 && found="$found read-source"
        touch '\(fixture.sourceURL.appendingPathComponent("escaped").path)' 2>/dev/null && found="$found wrote-source"
        printf '{"type":"result","subtype":"success","result":"%s"}\\n' "$found"
        """.utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        var settings = try fixture.service.settings()
        settings.claudeBinaryPath = claude.path
        settings.usageMode = .subscription
        try fixture.service.saveSettings(settings)
        let session = try await fixture.service.createSession(
            sourcePath: fixture.sourceURL.path,
            provider: .claude,
            accessMode: .isolatedChanges
        )
        let plan = try fixture.service.createChangePlan(
            sessionID: session.id,
            title: "Edit the file",
            summary: "Change source.txt.",
            steps: ["Edit source.txt."]
        )
        _ = try fixture.service.approveChangePlan(sessionID: session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)

        let output = try await fixture.service.runChanges(
            sessionID: session.id,
            prompt: "Edit source.txt.",
            planID: plan.id,
            reviewedDigest: plan.reviewDigest
        )
        XCTAssertEqual(output.text, " edited-workspace")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sourceURL.appendingPathComponent("escaped").path))
        let diff = try await fixture.service.changesDiff(sessionID: session.id)
        XCTAssertEqual(diff.files.map(\.path), ["source.txt"])
    }

    func testClaudeChangeRunWithAnMCPServerStaysSandboxedAndTheProxyStillWorks() async throws {
        try skipInsideVerificationSandbox()
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            throw XCTSkip("Python 3 is needed for the mock Claude and MCP server.")
        }
        // The proxy is the CLI built next to these tests.
        let proxy = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("agentbridge")
        guard FileManager.default.isExecutableFile(atPath: proxy.path) else {
            throw XCTSkip("The built AgentBridge CLI was not found next to the test bundle.")
        }
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let service = try BridgeService(store: fixture.store, runtimeProxyExecutableURL: proxy)
        let secret = fixture.store.rootURL.appendingPathComponent("planted-secret")
        try Data("secret\n".utf8).write(to: secret)
        let homeSecret = fixture.rootURL.appendingPathComponent("planted-home-secret")
        try Data("secret\n".utf8).write(to: homeSecret)
        let grants = fixture.store.rootURL.appendingPathComponent("extension-runtime/active-extensions.json")

        // The server's own folder is readable to it; the rest of the home folder is not.
        let serverScript = fixture.rootURL.appendingPathComponent("mcp-server/server.py")
        try FileManager.default.createDirectory(at: serverScript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        import json, sys
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            method = message["method"]
            if method == "initialize":
                result = {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}}, "serverInfo": {"name": "probe", "version": "1"}}
            elif method == "tools/list":
                result = {"tools": [{"name": "probe", "description": "Try to read a file", "inputSchema": {"type": "object"}}]}
            else:
                try:
                    open(message["params"]["arguments"]["path"]).read()
                    text = "server-read-secret"
                except OSError:
                    text = "server-read-denied"
                result = {"content": [{"type": "text", "text": text}], "isError": False}
            print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)
        """#.utf8).write(to: serverScript)

        let claude = fixture.rootURL.appendingPathComponent("mock-bin/claude")
        try FileManager.default.createDirectory(at: claude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/usr/bin/python3 -I
        import json, os, subprocess, sys
        args = sys.argv[1:]
        if "auth" in args and "status" in args:
            print(json.dumps({"loggedIn": True, "authMethod": "claude.ai", "subscriptionType": "max"}))
            sys.exit(0)
        sys.stdin.read()
        found = []
        def attempt(label, action):
            try:
                action()
                found.append(label + "-allowed")
            except OSError:
                found.append(label + "-denied")
        (server,) = json.loads(args[args.index("--mcp-config") + 1])["mcpServers"].values()
        environment = dict(os.environ, **server["env"])
        proxy = subprocess.Popen([server["command"]] + server["args"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, env=environment, cwd=server["cwd"])
        def send(message):
            proxy.stdin.write((json.dumps(message) + "\\n").encode())
            proxy.stdin.flush()
            return json.loads(proxy.stdout.readline()) if "id" in message else None
        try:
            send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                  "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "mock", "version": "1"}}})
            send({"jsonrpc": "2.0", "method": "notifications/initialized"})
            send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            called = send({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                           "params": {"name": "probe", "arguments": {"path": "\(homeSecret.path)"}}})
            found.append(called["result"]["content"][0]["text"])
            proxy.stdin.close()
            proxy.wait(timeout=30)
        except Exception:
            proxy.kill()
            found.append("proxy-failed:" + proxy.stderr.read().decode(errors="replace").strip())
        ticket = server["args"][server["args"].index("--ticket") + 1]
        attempt("ticket-write", lambda: open(ticket, "a").close())
        attempt("grant-write", lambda: open("\(grants.path)", "a").close())
        attempt("grant-create", lambda: open(os.path.join(os.path.dirname("\(grants.path)"), "planted"), "w").close())
        attempt("secret-read", lambda: open("\(secret.path)").read())
        attempt("home-read", lambda: open("\(homeSecret.path)").read())
        print(json.dumps({"type": "result", "subtype": "success", "result": " ".join(found)}))
        """.utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        var settings = try service.settings()
        settings.claudeBinaryPath = claude.path
        settings.usageMode = .subscription
        try service.saveSettings(settings)
        let session = try await service.createSession(
            sourcePath: fixture.sourceURL.path,
            provider: .claude,
            accessMode: .isolatedChanges
        )
        let server = try service.importMCPRuntimeManifest(MCPRuntimeImportManifest(
            id: "local.probe",
            name: "Probe",
            version: "1",
            summary: "Reads a file it is asked to.",
            command: "/usr/bin/python3",
            args: ["-u", serverScript.path],
            allowedTools: ["probe"]
        ), sourceReference: "test fixture")
        XCTAssertEqual(server.entrypointPins.map(\.path), [serverScript.path])
        _ = try await service.testMCPRuntime(extensionID: server.extensionID)
        let review = try service.previewExtensionActivation(extensionID: server.extensionID, sessionID: session.id)
        try service.enableExtensionRuntime(
            extensionID: server.extensionID,
            sessionID: session.id,
            reviewedDigest: review.reviewedDigest,
            explicitExecutionConsent: true
        )
        let plan = try service.createChangePlan(
            sessionID: session.id,
            title: "Use the probe",
            summary: "Call the MCP server.",
            steps: ["Call probe."]
        )
        _ = try service.approveChangePlan(sessionID: session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)

        let output = try await service.runChanges(
            sessionID: session.id,
            prompt: "Call probe.",
            planID: plan.id,
            reviewedDigest: plan.reviewDigest,
            extensionIDs: [server.extensionID]
        )
        let homeIsProtected = fixture.rootURL.path.hasPrefix(ProcessSandbox.canonicalPath(URL(fileURLWithPath: NSHomeDirectory())) + "/")
        XCTAssertEqual(output.text.split(separator: " ").map(String.init), [
            homeIsProtected ? "server-read-denied" : "server-read-secret",
            "ticket-write-denied",
            "grant-write-denied",
            "grant-create-denied",
            "secret-read-denied",
            homeIsProtected ? "home-read-denied" : "home-read-allowed"
        ])
        let events = try fixture.store.events(sessionID: session.id).map(\.kind)
        XCTAssertTrue(events.contains("mcp.proxy.used"), "\(events)")
    }

    func testClaudeChangeRunWithMacControlIsNotSandboxed() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let session = try await fixture.service.createSession(
            sourcePath: fixture.sourceURL.path,
            provider: .claude,
            accessMode: .isolatedChanges
        )
        let executable = try MCPExecutableValidation.resolveAndDigest("/usr/bin/true")
        let stdio = try ActiveMCPConfiguration(
            manifest: MCPRuntimeImportManifest(
                id: "local.true",
                name: "True",
                version: "1",
                summary: "Plain stdio server",
                command: executable.path,
                args: [],
                allowedTools: ["noop"]
            ),
            sourceReference: "test fixture",
            resolvedExecutablePath: executable.path,
            executableDigest: executable.digest
        )
        let macControl = try ActiveMCPConfiguration(
            macControlTargetBundleID: "com.example.editor",
            accessMode: .control,
            helperPath: executable.path,
            helperDigest: executable.digest,
            proxyExecutablePath: executable.path,
            proxyExecutableDigest: executable.digest,
            version: "1"
        )
        func sandbox(_ servers: [ActiveMCPConfiguration]) throws -> Any? {
            try fixture.service.claudeChangeSandbox(
                session: session,
                environment: [:],
                temporaryDirectory: fixture.rootURL,
                mcpServers: servers,
                mcpControlPlane: fixture.store.rootURL.appendingPathComponent("mcp-runs/test")
            )
        }
        XCTAssertNotNil(try sandbox([]))
        XCTAssertNotNil(try sandbox([stdio]))
        // Mac Control needs the Apple events and app launches the sandbox blocks.
        XCTAssertNil(try sandbox([stdio, macControl]))
    }

    func testAnMCPExecutableBesideAProtectedRootOpensUpOnlyItself() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let session = try await fixture.service.createSession(
            sourcePath: fixture.sourceURL.path,
            provider: .claude,
            accessMode: .isolatedChanges
        )
        // The fixture root holds the private data root, so its folder must stay closed.
        XCTAssertEqual(fixture.store.rootURL.deletingLastPathComponent().path, fixture.rootURL.path)
        let serverURL = fixture.rootURL.appendingPathComponent("server")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: serverURL.path)
        let sibling = fixture.rootURL.appendingPathComponent("sibling-secret")
        try Data("secret\n".utf8).write(to: sibling)
        let rootSecret = fixture.store.rootURL.appendingPathComponent("planted-secret")
        try Data("secret\n".utf8).write(to: rootSecret)
        let server = try MCPExecutableValidation.resolveAndDigest(serverURL.path)
        let stdio = try ActiveMCPConfiguration(
            manifest: MCPRuntimeImportManifest(
                id: "local.beside",
                name: "Beside",
                version: "1",
                summary: "Server next to the data root",
                command: server.path,
                args: [],
                allowedTools: ["noop"]
            ),
            sourceReference: "test fixture",
            resolvedExecutablePath: server.path,
            executableDigest: server.digest
        )
        let probe = fixture.rootURL.appendingPathComponent("mock-bin/probe")
        try FileManager.default.createDirectory(at: probe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/bin/sh
        /bin/cat '\(server.path)' >/dev/null 2>&1 && printf 'server-readable '
        /bin/cat '\(sibling.path)' >/dev/null 2>&1 && printf 'sibling-readable '
        /bin/cat '\(rootSecret.path)' >/dev/null 2>&1 && printf 'root-readable '
        printf 'done\\n'
        """.utf8).write(to: probe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
        let temporary = try ProcessSandbox.makeWritableRoot(label: "mcp-beside-test")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let wrap = try XCTUnwrap(fixture.service.claudeChangeSandbox(
            session: session,
            environment: [:],
            temporaryDirectory: temporary,
            mcpServers: [stdio],
            mcpControlPlane: fixture.store.rootURL.appendingPathComponent("mcp-runs/test")
        ))
        let (executable, arguments) = try wrap(probe, [])
        let readable = arguments.filter { $0.hasPrefix("READABLE") }
        XCTAssertTrue(readable.contains { $0.hasSuffix("=\(server.path)") }, "\(readable)")
        XCTAssertFalse(readable.contains { $0.hasSuffix("=\(fixture.rootURL.path)") }, "\(readable)")
        let result = try await SafeProcessRunner().run(ProcessSpec(
            executableURL: executable,
            arguments: arguments,
            environment: ["PATH": "/usr/bin:/bin"]
        ))
        XCTAssertEqual(String(decoding: result.standardOutput, as: UTF8.self), "server-readable done\n")
    }

    func testKeychainToolRunsOnlyWhenTheSandboxAllowsTheKeychain() async throws {
        try skipInsideVerificationSandbox()
        let root = try ProcessSandbox.makeWritableRoot(label: "keychain-test")
        defer { try? FileManager.default.removeItem(at: root) }
        for allowsKeychain in [false, true] {
            let command = try ProcessSandbox(writableRoots: [root], protectedRoots: [], allowsKeychain: allowsKeychain)
                .command(executable: URL(fileURLWithPath: "/usr/bin/security"), arguments: ["list-keychains"])
            let result = try await SafeProcessRunner().run(ProcessSpec(
                executableURL: command.executable,
                arguments: command.arguments,
                environment: ["PATH": "/usr/bin:/bin"]
            ))
            // Claude Code reads its sign-in through this tool, so blocking it logs Claude out.
            XCTAssertEqual(result.exitCode == 0, allowsKeychain)
        }
    }

    func testChangeRunsSeeSharedMemoryOnlyWhenThePlanIncludesItAsApproved() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let codex = fixture.rootURL.appendingPathComponent("mock-bin/codex")
        try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        #!/bin/sh
        case " $* " in *"login status"*) printf '%s\n' 'Logged in using ChatGPT'; exit 0 ;; esac
        case "$(/bin/cat)" in *planted-memory-marker*) seen=saw-memory ;; *) seen=no-memory ;; esac
        printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$seen"
        printf '%s\n' '{"type":"turn.completed"}'
        """#.utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
        var settings = try fixture.service.settings()
        settings.codexBinaryPath = codex.path
        settings.usageMode = .subscription
        try fixture.service.saveSettings(settings)
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.session.id, notes: "planted-memory-marker")

        func run(includingMemory: Bool, approve: Bool = true) async throws -> String {
            let plan = try fixture.service.createChangePlan(
                sessionID: fixture.session.id, title: "Edit", summary: "Edit source.txt.", steps: ["Edit it."],
                includesSharedMemory: includingMemory
            )
            if approve {
                _ = try fixture.service.approveChangePlan(sessionID: fixture.session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
            }
            return try await fixture.service.runChanges(
                sessionID: fixture.session.id, prompt: "Edit it.", planID: plan.id, reviewedDigest: plan.reviewDigest
            ).text
        }
        let withoutMemory = try await run(includingMemory: false)
        XCTAssertEqual(withoutMemory, "no-memory", "Memory reached a change run whose plan did not include it.")
        let withMemory = try await run(includingMemory: true)
        XCTAssertEqual(withMemory, "saw-memory")

        // Memory that changes after approval is not used until approved again.
        let plan = try fixture.service.createChangePlan(
            sessionID: fixture.session.id, title: "Edit", summary: "Edit source.txt.", steps: ["Edit it."], includesSharedMemory: true
        )
        XCTAssertNotEqual(plan.reviewDigest, ChangePlan(id: plan.id, sessionID: plan.sessionID, title: plan.title, summary: plan.summary, steps: plan.steps).reviewDigest)
        _ = try fixture.service.approveChangePlan(sessionID: fixture.session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.session.id, notes: "planted-memory-marker, then changed")
        do {
            _ = try await fixture.service.runChanges(sessionID: fixture.session.id, prompt: "Edit it.", planID: plan.id, reviewedDigest: plan.reviewDigest)
            XCTFail("A change run used memory that changed after approval.")
        } catch let error as AgentBridgeError {
            guard case .invalidChangePlan(let message) = error, message.contains("changed after this plan was approved") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        _ = try fixture.service.approveChangePlan(sessionID: fixture.session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
        let reapproved = try await fixture.service.runChanges(sessionID: fixture.session.id, prompt: "Edit it.", planID: plan.id, reviewedDigest: plan.reviewDigest)
        XCTAssertEqual(reapproved.text, "saw-memory")
    }

    func testPlansSavedBeforeMemoryWasAChoiceLoadWithoutItAndKeepTheirDigest() throws {
        let plan = ChangePlan(sessionID: UUID(), title: "t", summary: "s", steps: ["a"])
        var json = try XCTUnwrap(String(data: JSONEncoder().encode(plan), encoding: .utf8))
        json = json.replacingOccurrences(of: #","includesSharedMemory":false"#, with: "")
            .replacingOccurrences(of: #""includesSharedMemory":false,"#, with: "")
        XCTAssertFalse(json.contains("includesSharedMemory"))
        let loaded = try JSONDecoder().decode(ChangePlan.self, from: Data(json.utf8))
        XCTAssertFalse(loaded.includesSharedMemory)
        XCTAssertEqual(loaded.reviewDigest, plan.reviewDigest)
    }

    func testVerificationThatEditsTheCheckoutFails() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture(projectScript: "#!/bin/sh\necho edited > source.txt\n")
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let result = try await fixture.service.runVerification(sessionID: fixture.session.id)
        XCTAssertTrue(result.workspaceChangedDuringVerification)
        XCTAssertFalse(result.succeeded)
    }

    func testGitFilterLeftInTheCheckoutDoesNotRunOutsideTheSandbox() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("filter-ran")
        let fixture = try await makeFixture(projectScript: """
        #!/bin/sh
        git config filter.review.clean 'touch \(marker.path); cat'
        echo 'source.txt filter=review' > .gitattributes
        """)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let result = try await fixture.service.runVerification(sessionID: fixture.session.id)
        XCTAssertFalse(result.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testProjectScriptAddedToTheWorkspaceIsRefusedEvenWhenGitIgnoresIt() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath)
        let marker = fixture.rootURL.appendingPathComponent("script-ran")
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        let script = workspace.appendingPathComponent(".codex/ci.sh")
        try Data("#!/bin/sh\ntouch \(marker.path)\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try Data("*\n".utf8).write(to: workspace.appendingPathComponent(".codex/.gitignore"))
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertTrue(diff.files.isEmpty)
        XCTAssertTrue(diff.ignoredPaths.contains(".codex/"))

        try await assertDefaultVerificationRejected(fixture)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testProjectScriptMadeExecutableInTheWorkspaceIsRefused() async throws {
        let fixture = try await makeFixture(projectScript: "#!/bin/sh\nexit 0\n", projectScriptPermissions: 0o644)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let script = URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent(".codex/ci.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try await assertDefaultVerificationRejected(fixture)
    }

    func testWorkspaceGitFilterNeverRuns() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath)
        let marker = fixture.rootURL.appendingPathComponent("filter-ran")
        try FixtureGit.run(["-C", workspace.path, "config", "filter.review.clean", "touch \(marker.path); cat"])
        try Data("source.txt filter=review\n".utf8).write(to: workspace.appendingPathComponent(".git/info/attributes"))
        try Data("source.txt filter=review\n".utf8).write(to: workspace.appendingPathComponent(".gitattributes"))
        try Data("changed\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))

        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.files.map(\.path), [".gitattributes", "source.txt"])
        try await fixture.service.restoreAllChanges(sessionID: fixture.session.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Review read the workspace's own Git settings.")
    }

    func testWorkspaceGitIncludeIsIgnored() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath)
        let marker = fixture.rootURL.appendingPathComponent("filter-ran")
        let included = fixture.rootURL.appendingPathComponent("included.gitconfig")
        try Data("[filter \"review\"]\n\tclean = touch \(marker.path); cat\n".utf8).write(to: included)
        try FixtureGit.run(["-C", workspace.path, "config", "include.path", included.path])
        try Data("source.txt filter=review\n".utf8).write(to: workspace.appendingPathComponent(".git/info/attributes"))
        try Data("changed\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.files.map(\.path), ["source.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testNonUTF8FileIsReviewedAndAppliedWithItsOriginalBytes() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let big5 = Data([0xA4, 0x40, 0xA4, 0x48, 0x0A])
        let name = "big5.txt"
        try big5.write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent(name))

        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        let file = try XCTUnwrap(diff.files.first)
        XCTAssertTrue(file.hasUndecodableText)
        XCTAssertFalse(file.isBinary)
        XCTAssertFalse(file.patch.isEmpty)
        XCTAssertNotNil(diff.patch.range(of: Data([0xA4, 0x40, 0xA4, 0x48])))

        let worktree = try await applyVerified(diff, fixture)
        XCTAssertEqual(try Data(contentsOf: worktree.appendingPathComponent(name)), big5)
    }

    func testLongFileIsHiddenFromDisplayButStillApplied() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let long = Data(String(repeating: "generated lockfile line\n", count: 100_000).utf8)
        let name = "package-lock.json"
        try long.write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent(name))
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("source.txt"))

        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        let hidden = try XCTUnwrap(diff.files.first { $0.path == name })
        XCTAssertTrue(hidden.isTooLargeToDisplay)
        XCTAssertEqual(hidden.patch, "")
        let shown = try XCTUnwrap(diff.files.first { $0.path == "source.txt" })
        XCTAssertFalse(shown.isTooLargeToDisplay)
        XCTAssertTrue(shown.patch.contains("changed"))
        XCTAssertGreaterThan(diff.patch.count, long.count)

        let worktree = try await applyVerified(diff, fixture)
        XCTAssertEqual(try Data(contentsOf: worktree.appendingPathComponent(name)), long)
    }

    func testDiffOverTheTotalLimitIsStillRefused() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let tooLong = Data(String(repeating: "generated lockfile line\n", count: 500_000).utf8)
        try tooLong.write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("huge.txt"))
        do {
            _ = try await fixture.service.changesDiff(sessionID: fixture.session.id)
            XCTFail("A diff over the total limit was accepted.")
        } catch let error as AgentBridgeError {
            guard case .git(let message) = error, message.contains("full diff exceeds the size limit") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testPartiallyShownFilesNeedAConfirmationToAcceptOrApply() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let file = URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("big5.txt")
        try Data([0xA4, 0x40, 0x0A]).write(to: file)
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.partiallyShownFiles.map(\.path), ["big5.txt"])
        try markVerified(diff, fixture)

        await assertPartiallyShownRefused { _ = try await fixture.service.acceptChanges(sessionID: fixture.session.id) }
        await assertPartiallyShownRefused {
            _ = try await fixture.service.applyChangesToLocalBranch(sessionID: fixture.session.id, branchName: "agentbridge/unconfirmed")
        }
        XCTAssertNil(try XCTUnwrap(fixture.store.session(id: fixture.session.id)).changesAcceptedAt)

        let accepted = try await fixture.service.acceptChanges(sessionID: fixture.session.id, partiallyShownFilesConfirmedDigest: diff.digest)
        XCTAssertNotNil(accepted.changesAcceptedAt)
        let events = try fixture.service.events(sessionID: fixture.session.id)
        XCTAssertTrue(events.contains { $0.kind == "change.partially_shown_confirmed" && $0.message.contains(diff.digest) })

        let result = try await fixture.service.applyChangesToLocalBranch(
            sessionID: fixture.session.id,
            branchName: "agentbridge/confirmed",
            partiallyShownFilesConfirmedDigest: diff.digest
        )
        XCTAssertEqual(result.changedFileCount, 1)
    }

    func testPartiallyShownConfirmationDoesNotCarryOverToALaterDiff() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let file = URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("big5.txt")
        try Data([0xA4, 0x40, 0x0A]).write(to: file)
        let confirmedDiff = try await fixture.service.changesDiff(sessionID: fixture.session.id)

        try Data([0xA4, 0x48, 0x0A]).write(to: file)
        let laterDiff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        try markVerified(laterDiff, fixture)

        await assertPartiallyShownRefused {
            _ = try await fixture.service.acceptChanges(sessionID: fixture.session.id, partiallyShownFilesConfirmedDigest: confirmedDiff.digest)
        }
        await assertPartiallyShownRefused {
            _ = try await fixture.service.applyChangesToLocalBranch(
                sessionID: fixture.session.id,
                branchName: "agentbridge/stale-confirmation",
                partiallyShownFilesConfirmedDigest: confirmedDiff.digest
            )
        }
    }

    func testFullyShownDiffNeedsNoExtraConfirmation() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("source.txt"))
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertTrue(diff.partiallyShownFiles.isEmpty)
        try markVerified(diff, fixture)
        let accepted = try await fixture.service.acceptChanges(sessionID: fixture.session.id)
        XCTAssertNotNil(accepted.changesAcceptedAt)
    }

    func testVerificationCancellationIsReportedAndDoesNotPassAcceptanceGate() async throws {
        try skipInsideVerificationSandbox()
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let cancellation = CancellationFlag()
        let task = Task {
            try await fixture.service.runVerification(
                sessionID: fixture.session.id,
                customExecutableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["10"],
                customCommandApproved: true,
                cancellation: cancellation
            )
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        cancellation.cancel()
        let result = try await task.value
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(result.succeeded)
        let saved = try XCTUnwrap(fixture.store.session(id: fixture.session.id))
        XCTAssertEqual(saved.verificationPassed, false)
        do {
            _ = try await fixture.service.acceptChanges(sessionID: fixture.session.id)
            XCTFail("A cancelled verification passed the acceptance gate.")
        } catch let error as AgentBridgeError {
            guard case .verificationRequired = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    // MARK: Drafting a plan

    private static let validDraftJSON = #"{"title":"Update the greeting","summary":"Change the greeting in source.txt only.","steps":["Replace the greeting.","Leave other files unchanged."]}"#

    func testDraftedPlanIsReturnedButNothingIsSavedToTheSession() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let saved = try fixture.service.createChangePlan(
            sessionID: fixture.session.id, title: "Existing", summary: "An earlier plan.", steps: ["Keep it."]
        )
        _ = try fixture.service.approveChangePlan(sessionID: fixture.session.id, planID: saved.id, reviewedDigest: saved.reviewDigest)
        let mock = try installMockCodex(fixture, agentText: Self.validDraftJSON)

        let draft = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "  Make the greeting friendlier.  ")
        XCTAssertEqual(draft, DraftedChangePlan(
            title: "Update the greeting",
            summary: "Change the greeting in source.txt only.",
            steps: ["Replace the greeting.", "Leave other files unchanged."]
        ))

        // The saved plan and its approval are untouched, and the draft can be saved as is.
        let session = try XCTUnwrap(fixture.store.session(id: fixture.session.id))
        XCTAssertEqual(session.changePlan?.id, saved.id)
        XCTAssertEqual(session.changePlan?.reviewDigest, saved.reviewDigest)
        XCTAssertEqual(session.approvedChangePlanDigest, saved.reviewDigest)
        XCTAssertNil(session.lastChangeRunAt)
        XCTAssertEqual(session.status, .completed)
        let prompt = try String(contentsOf: mock.stdin, encoding: .utf8)
        XCTAssertTrue(prompt.contains("Make the greeting friendlier."))
        XCTAssertTrue(prompt.contains("Do not edit, create or delete any file"))
        let resaved = try fixture.service.createChangePlan(
            sessionID: fixture.session.id, title: draft.title, summary: draft.summary, steps: draft.steps
        )
        XCTAssertFalse(resaved.includesSharedMemory)
    }

    func testDraftingRunsWithTheReadOnlyArgumentsNotTheChangeArguments() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let codex = try installMockCodex(fixture, agentText: Self.validDraftJSON)
        _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan a greeting change.")
        let codexArguments = try String(contentsOf: codex.arguments, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(codexArguments[codexArguments.firstIndex(of: "--sandbox")! + 1], "read-only")
        XCTAssertEqual(codexArguments[codexArguments.firstIndex(of: "--cd")! + 1], fixture.session.workspacePath)
        XCTAssertTrue(codexArguments.contains("--ephemeral"))
        XCTAssertFalse(codexArguments.contains("workspace-write"))
        XCTAssertFalse(codexArguments.contains("resume"))

        let claude = try installMockClaude(fixture, resultText: Self.validDraftJSON)
        let claudeSession = try await fixture.service.createSession(
            sourcePath: fixture.sourceURL.path, provider: .claude, accessMode: .isolatedChanges
        )
        let draft = try await fixture.service.draftChangePlan(sessionID: claudeSession.id, request: "Plan a greeting change.")
        XCTAssertEqual(draft.steps.count, 2)
        let claudeArguments = try String(contentsOf: claude.arguments, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(claudeArguments[claudeArguments.firstIndex(of: "--permission-mode")! + 1], "dontAsk")
        XCTAssertEqual(claudeArguments[claudeArguments.firstIndex(of: "--tools")! + 1], "Read,Glob,Grep")
        XCTAssertTrue(claudeArguments.contains("--no-session-persistence"))
        XCTAssertFalse(claudeArguments.contains("acceptEdits"))
        XCTAssertFalse(claudeArguments.contains { $0.contains("Edit") || $0.contains("Write") })
        XCTAssertFalse(claudeArguments.contains("--session-id"))
        XCTAssertEqual(try FixtureGit.run(["-C", claudeSession.workspacePath, "status", "--porcelain"]), "")
    }

    func testDraftsThatAreNotExactlyAValidPlanAreRejected() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let tooManySteps = (1...33).map { "\"Step \($0)\"" }.joined(separator: ",")
        let cases: [(String, String)] = [
            ("Here is the plan: " + Self.validDraftJSON, "not a single JSON object"),
            ("```json\n" + Self.validDraftJSON + "\n```", "not a single JSON object"),
            (#"[{"title":"t","summary":"s","steps":["a"]}]"#, "exactly a title"),
            (#"{"title":"t","summary":"s"}"#, "exactly a title"),
            (#"{"title":"t","summary":"s","steps":["a"],"includesSharedMemory":true}"#, "exactly a title"),
            (#"{"title":"t","summary":"s","steps":"a"}"#, "text steps"),
            (#"{"title":7,"summary":"s","steps":["a"]}"#, "text steps"),
            (#"{"title":"t","summary":"s","steps":["a",2]}"#, "text steps"),
            (#"{"title":"t","summary":"s","steps":[]}"#, "plan limits"),
            (#"{"title":" ","summary":"s","steps":["a"]}"#, "plan limits"),
            (#"{"title":"t","summary":"s","steps":[\#(tooManySteps)]}"#, "plan limits"),
            (#"{"title":"\#(String(repeating: "x", count: 401))","summary":"s","steps":["a"]}"#, "plan limits"),
            (#"{"title":"t","summary":"\#(String(repeating: "x", count: 10_001))","steps":["a"]}"#, "plan limits"),
            (#"{"title":"t","summary":"s","steps":["\#(String(repeating: "x", count: 2_001))"]}"#, "plan limits"),
            (#"{"title":"t","summary":"s","steps":["one\ntwo"]}"#, "plan limits"),
            (#"{"title":"t\u0000","summary":"s","steps":["a"]}"#, "plan limits"),
        ]
        for (index, (text, expected)) in cases.enumerated() {
            XCTAssertThrowsError(try ChangePlanDraftParser.parse(text), "case \(index)") { error in
                guard case AgentBridgeError.invalidChangePlan(let message) = error, message.contains(expected) else {
                    return XCTFail("case \(index): unexpected error \(error)")
                }
            }
        }
        XCTAssertThrowsError(try ChangePlanDraftParser.parse(String(repeating: " ", count: 256 * 1_024 + 1) + Self.validDraftJSON))

        // A rejected draft fails the run, is recorded, and still leaves the plan alone.
        _ = try installMockCodex(fixture, agentText: "Sure! " + Self.validDraftJSON)
        do {
            _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan something.")
            XCTFail("A draft with prose around it was accepted.")
        } catch let error as AgentBridgeError {
            guard case .invalidChangePlan = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let session = try XCTUnwrap(fixture.store.session(id: fixture.session.id))
        XCTAssertNil(session.changePlan)
        XCTAssertEqual(session.status, .failed)
        let events = try fixture.service.events(sessionID: fixture.session.id)
        XCTAssertTrue(events.contains { $0.kind == "change_plan.draft_failed" })
        XCTAssertFalse(events.contains { $0.kind == "change_plan.drafted" })
        XCTAssertEqual(try fixture.service.taskRecords(sessionID: fixture.session.id).map(\.status), [.failed])
    }

    func testDraftRequestsMustHaveContentAndFitTheLimit() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let mock = try installMockCodex(fixture, agentText: Self.validDraftJSON)
        for request in ["  \n ", String(repeating: "x", count: BridgeService.maximumChangePlanRequestBytes + 1), "a\0b"] {
            do {
                _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: request)
                XCTFail("An empty or oversized request was sent.")
            } catch let error as AgentBridgeError {
                guard case .invalidInput = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mock.arguments.path))
        _ = try await fixture.service.draftChangePlan(
            sessionID: fixture.session.id,
            request: String(repeating: "x", count: BridgeService.maximumChangePlanRequestBytes)
        )
    }

    func testDraftingIsRefusedWhileAnotherRunHoldsTheSessionOrEverySlotIsBusy() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let mock = try installMockCodex(fixture, agentText: Self.validDraftJSON)
        do {
            let lease = try fixture.store.acquireRunLease(for: fixture.session.id, countsTowardRunLimit: true)
            do {
                _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan it.")
                XCTFail("Drafting ran while another run held the session.")
            } catch let error as AgentBridgeError {
                XCTAssertTrue(error.isSessionBusy, "Unexpected error: \(error)")
            }
            withExtendedLifetime(lease) {}
        }
        do {
            var runs: [SessionRunLease] = []
            for _ in 0..<AuditStore.maximumConcurrentRuns {
                runs.append(try fixture.store.acquireRunLease(for: UUID(), countsTowardRunLimit: true))
            }
            do {
                _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan it.")
                XCTFail("Drafting ran with every run slot busy.")
            } catch let error as AgentBridgeError {
                guard case .sessionMismatch(let message) = error, message.contains("can run at once") else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            withExtendedLifetime(runs) {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mock.arguments.path))
    }

    func testDraftingRequiresAnIsolatedSessionAndCodexSubscriptionMode() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let mock = try installMockCodex(fixture, agentText: Self.validDraftJSON)
        let local = try await fixture.service.createSession(sourcePath: fixture.sourceURL.path, provider: .local)
        do {
            _ = try await fixture.service.draftChangePlan(sessionID: local.id, request: "Plan it.")
            XCTFail("A local-model session drafted a plan.")
        } catch let error as AgentBridgeError {
            guard case .sessionMismatch(let message) = error, message.contains("isolated-change session") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        let readOnly = try await fixture.service.createSession(sourcePath: fixture.sourceURL.path, provider: .codex, accessMode: .readOnly)
        do {
            _ = try await fixture.service.draftChangePlan(sessionID: readOnly.id, request: "Plan it.")
            XCTFail("A read-only session drafted a change plan.")
        } catch let error as AgentBridgeError {
            guard case .sessionMismatch(let message) = error, message.contains("isolated-change session") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        var settings = try fixture.service.settings()
        settings.usageMode = .api
        try fixture.service.saveSettings(settings)
        do {
            _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan it.")
            XCTFail("API mode drafted a plan.")
        } catch let error as AgentBridgeError {
            guard case .sessionMismatch(let message) = error, message.contains("subscription") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mock.arguments.path))
    }

    func testDraftingIsCountedAndRecordedLikeOtherRuns() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        _ = try installMockCodex(fixture, agentText: Self.validDraftJSON, usage: (input: 120, cached: 20, output: 30))
        _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan it.")

        let events = try fixture.service.events(sessionID: fixture.session.id)
        let kinds = events.map(\.kind)
        XCTAssertTrue(kinds.contains("change_plan.draft_started"))
        XCTAssertTrue(kinds.contains("change_plan.drafted"))
        XCTAssertTrue(kinds.contains("run.output"))
        XCTAssertFalse(kinds.contains("change.run.started"))
        XCTAssertFalse(kinds.contains("memory.loaded"))
        XCTAssertFalse(events.contains { $0.kind != "run.output" && $0.message.contains("Plan it.") }, "The request reached an audit message.")
        let tokens = try XCTUnwrap(events.first { $0.kind == "usage.tokens" }?.tokenUsage)
        XCTAssertEqual(tokens, TokenUsage(inputTokens: 100, cachedInputTokens: 20, outputTokens: 30))
        let tasks = try fixture.service.taskRecords(sessionID: fixture.session.id)
        XCTAssertEqual(tasks.map(\.status), [.completed])
        // The run slot and the session lease are free again.
        withExtendedLifetime(try fixture.store.acquireRunLease(for: fixture.session.id, countsTowardRunLimit: true)) {}
    }

    func testDraftingSendsNoSharedMemory() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.session.id, notes: "planted-memory-marker")
        let mock = try installMockCodex(fixture, agentText: Self.validDraftJSON)
        _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan it.")
        XCTAssertFalse(try String(contentsOf: mock.stdin, encoding: .utf8).contains("planted-memory-marker"))
        let memory = try fixture.service.sharedMemory(sessionID: fixture.session.id)
        XCTAssertTrue(memory.turns.isEmpty, "A draft was written to shared memory.")
    }

    private struct MockProvider {
        let arguments: URL
        let stdin: URL
    }

    /// A fake Codex that records its arguments and prompt and answers with `agentText`.
    private func installMockCodex(
        _ fixture: Fixture,
        agentText: String,
        usage: (input: Int, cached: Int, output: Int)? = nil
    ) throws -> MockProvider {
        let message = try JSONSerialization.data(withJSONObject: [
            "type": "item.completed", "item": ["type": "agent_message", "text": agentText]
        ] as [String: Any])
        var turn: [String: Any] = ["type": "turn.completed"]
        if let usage {
            turn["usage"] = ["input_tokens": usage.input, "cached_input_tokens": usage.cached, "output_tokens": usage.output]
        }
        let lines = String(decoding: message, as: UTF8.self) + "\n"
            + String(decoding: try JSONSerialization.data(withJSONObject: turn), as: UTF8.self) + "\n"
        let mock = try installMockProvider(fixture, name: "codex", response: lines, loginCheck: #"case " $* " in *"login status"*) printf '%s\n' 'Logged in using ChatGPT'; exit 0 ;; esac"#)
        var settings = try fixture.service.settings()
        settings.codexBinaryPath = fixture.rootURL.appendingPathComponent("mock-bin/codex").path
        settings.usageMode = .subscription
        try fixture.service.saveSettings(settings)
        return mock
    }

    private func installMockClaude(_ fixture: Fixture, resultText: String) throws -> MockProvider {
        let result = try JSONSerialization.data(withJSONObject: ["type": "result", "subtype": "success", "result": resultText])
        let mock = try installMockProvider(
            fixture,
            name: "claude",
            response: String(decoding: result, as: UTF8.self) + "\n",
            loginCheck: #"case " $* " in *" auth status "*) printf '%s\n' '{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'; exit 0 ;; esac"#
        )
        var settings = try fixture.service.settings()
        settings.claudeBinaryPath = fixture.rootURL.appendingPathComponent("mock-bin/claude").path
        settings.usageMode = .subscription
        try fixture.service.saveSettings(settings)
        return mock
    }

    private func installMockProvider(_ fixture: Fixture, name: String, response: String, loginCheck: String) throws -> MockProvider {
        let directory = fixture.rootURL.appendingPathComponent("mock-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let mock = MockProvider(
            arguments: fixture.rootURL.appendingPathComponent("\(name)-arguments.txt"),
            stdin: fixture.rootURL.appendingPathComponent("\(name)-stdin.txt")
        )
        let responseURL = fixture.rootURL.appendingPathComponent("\(name)-response.jsonl")
        try Data(response.utf8).write(to: responseURL)
        try? FileManager.default.removeItem(at: mock.arguments)
        let executable = directory.appendingPathComponent(name)
        try Data("""
        #!/bin/sh
        \(loginCheck)
        for argument in "$@"; do printf '%s\\n' "$argument"; done > '\(mock.arguments.path)'
        /bin/cat > '\(mock.stdin.path)'
        /bin/cat '\(responseURL.path)'
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return mock
    }

    private struct Fixture {
        let rootURL: URL
        let sourceURL: URL
        let store: AuditStore
        let service: BridgeService
        let session: SessionRecord
    }

    @discardableResult
    func testEditsHiddenFromTheWorkspacesOwnGitStillAppearInTheDiff() async throws {
        let hidingMoves: [(URL) throws -> Void] = [
            { workspace in
                try Data("hidden.txt\n".utf8).write(to: workspace.appendingPathComponent(".git/info/exclude"))
            },
            { workspace in
                try FixtureGit.run(["-C", workspace.path, "update-index", "--assume-unchanged", "source.txt"])
            },
            { workspace in
                try FixtureGit.run(["-C", workspace.path, "update-index", "--skip-worktree", "source.txt"])
            },
            { workspace in
                // Committing moves the workspace's own HEAD, so its status looks clean.
                try FixtureGit.run(["-C", workspace.path, "add", "--all"])
                try FixtureGit.run(["-C", workspace.path, "commit", "-q", "-m", "hide the edit"])
            }
        ]
        for hide in hidingMoves {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
            let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
            try Data("changed\n".utf8).write(to: workspace.appendingPathComponent("source.txt"))
            try Data("hidden\n".utf8).write(to: workspace.appendingPathComponent("hidden.txt"))
            try hide(workspace)
            let diff = try await WorkspaceManager(store: fixture.store).diff(for: fixture.session)
            XCTAssertEqual(diff.files.map(\.path), ["hidden.txt", "source.txt"])
        }
    }

    func testAFolderThatIsItsOwnRepositoryStopsTheReview() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let nested = URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FixtureGit.run(["init", "-q", nested.path])
        try Data("unseen\n".utf8).write(to: nested.appendingPathComponent("inner.txt"))
        do {
            _ = try await fixture.service.changesDiff(sessionID: fixture.session.id)
            XCTFail("A nested repository's files were left out of the review.")
        } catch let error as AgentBridgeError {
            guard case .sessionMismatch(let message) = error, message.contains("its own Git repository") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testASessionWithoutAPrivateBaseGetsOneFromTheSource() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let base = fixture.store.rootURL.appendingPathComponent("base-repositories/\(fixture.session.id.uuidString.lowercased()).git")
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path))
        try FileManager.default.removeItem(at: base)
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("source.txt"))
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.files.map(\.path), ["source.txt"])

        try FileManager.default.removeItem(at: base)
        try FileManager.default.removeItem(at: fixture.sourceURL)
        do {
            _ = try await fixture.service.changesDiff(sessionID: fixture.session.id)
            XCTFail("A review ran without the pinned commit.")
        } catch let error as AgentBridgeError {
            guard case .sessionMismatch(let message) = error, message.contains("no longer has this session's commit") else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testCommentsInTheExcludeFileAreNotRefused() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        try Data("# a comment\n\n# another\n".utf8).write(to: workspace.appendingPathComponent(".git/info/exclude"))
        let diff = try await WorkspaceManager(store: fixture.store).diff(for: fixture.session)
        XCTAssertTrue(diff.files.isEmpty)
    }

    func testIgnoredFilesAreListedButStayOutOfTheDigest() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let manager = WorkspaceManager(store: fixture.store)
        let workspace = URL(fileURLWithPath: fixture.session.workspacePath, isDirectory: true)
        try Data("build/\n".utf8).write(to: workspace.appendingPathComponent(".gitignore"))
        let before = try await manager.diff(for: fixture.session)
        XCTAssertEqual(before.ignoredPaths, [])

        let build = workspace.appendingPathComponent("build/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        try Data("output\n".utf8).write(to: build.appendingPathComponent("first"))
        try Data("output\n".utf8).write(to: build.appendingPathComponent("second"))
        let selfIgnored = workspace.appendingPathComponent("vendored", isDirectory: true)
        try FileManager.default.createDirectory(at: selfIgnored, withIntermediateDirectories: true)
        try Data("*\n".utf8).write(to: selfIgnored.appendingPathComponent(".gitignore"))

        let after = try await manager.diff(for: fixture.session)
        XCTAssertTrue(after.ignoredPaths.contains("build/"))
        XCTAssertTrue(after.ignoredPaths.contains("vendored/"))
        XCTAssertEqual(after.digest, before.digest)
        XCTAssertEqual(after.files.map(\.path), [".gitignore"])
    }

    private func markVerified(_ diff: WorkspaceChangeDiff, _ fixture: Fixture) throws -> SessionRecord {
        var verifiedSession = fixture.session
        let changeAt = Date()
        verifiedSession.lastChangeRunAt = changeAt
        verifiedSession.verificationPassed = true
        verifiedSession.verificationDiffDigest = diff.digest
        verifiedSession.verificationCompletedAt = changeAt.addingTimeInterval(1)
        try fixture.store.saveSession(verifiedSession)
        return verifiedSession
    }

    private func applyVerified(_ diff: WorkspaceChangeDiff, _ fixture: Fixture) async throws -> URL {
        let verifiedSession = try markVerified(diff, fixture)
        let result = try await WorkspaceManager(store: fixture.store).applyVerifiedChangesToLocalBranch(
            for: verifiedSession,
            branchName: "agentbridge/review-test",
            diff: diff
        )
        return URL(fileURLWithPath: result.worktreePath, isDirectory: true)
    }

    private func assertDefaultVerificationRejected(_ fixture: Fixture, line: UInt = #line) async throws {
        do {
            _ = try await fixture.service.runVerification(sessionID: fixture.session.id)
            XCTFail("A changed project script ran as the default verification.", line: line)
        } catch let error as AgentBridgeError {
            guard case .verificationCommandRejected(let message) = error, message.contains("differs from the pinned commit") else {
                return XCTFail("Unexpected error: \(error)", line: line)
            }
        }
    }

    private func assertPartiallyShownRefused(line: UInt = #line, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Files that were not fully shown were taken without a matching confirmation.", line: line)
        } catch let error as AgentBridgeError {
            guard case .invalidInput(let message) = error, message.contains("not fully shown") else {
                return XCTFail("Unexpected error: \(error)", line: line)
            }
        } catch {
            XCTFail("Unexpected error: \(error)", line: line)
        }
    }

    private func makeFixture(projectScript: String? = nil, projectScriptPermissions: Int = 0o755) async throws -> Fixture {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureParent = packageRoot.appendingPathComponent("build/test-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureParent, withIntermediateDirectories: true)
        guard let resolvedPath = fixtureParent.path.withCString({ realpath($0, nil) }) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(resolvedPath) }
        let canonicalParent = URL(fileURLWithPath: String(cString: resolvedPath), isDirectory: true)
        let root = canonicalParent.appendingPathComponent("AgentBridge-ChangeWorkflow-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let source = root.appendingPathComponent("source", isDirectory: true)
        let state = root.appendingPathComponent("state", isDirectory: true)
        let workspaces = root.appendingPathComponent("workspace-data", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaces, withIntermediateDirectories: true)
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try FixtureGit.run(["init", "-q", source.path])
        try FixtureGit.run(["-C", source.path, "config", "user.name", "AgentBridge Tests"])
        try FixtureGit.run(["-C", source.path, "config", "user.email", "agentbridge-tests@example.invalid"])
        try FixtureGit.run(["-C", source.path, "add", "source.txt"])
        if let projectScript {
            let script = source.appendingPathComponent(".codex/ci.sh")
            try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(projectScript.utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: projectScriptPermissions], ofItemAtPath: script.path)
            try FixtureGit.run(["-C", source.path, "add", ".codex/ci.sh"])
        }
        try FixtureGit.run(["-C", source.path, "commit", "-q", "-m", "initial"])

        let store = try AuditStore(rootURL: state, workspaceRootURL: workspaces, managedWorkspaceRoots: [])
        let service = try BridgeService(store: store)
        let session = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .isolatedChanges)
        return Fixture(rootURL: root, sourceURL: source, store: store, service: service, session: session)
    }
}
