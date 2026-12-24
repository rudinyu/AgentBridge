import AgentBridgeCore
import Darwin
import XCTest
@testable import AgentBridgeApp

/// What one isolated-changes session shows, holds or finishes must never be
/// shown or used in another, and must still be there when the user returns.
@MainActor
final class SessionIsolationTests: XCTestCase {
    private struct Timeout: Error {}

    /// Kept to the end of the run: a preview still loading when a test ends needs
    /// the `AppModel`, which in the App lives as long as the window.
    private static var models: [AppModel] = []

    private struct Fixture {
        let model: AppModel
        let service: BridgeService
        /// Stands in for `codex` and for a custom verifier. It waits for the gate
        /// file, then answers with a plan, or prints its arguments and exits 1.
        let script: URL
        let gate: URL
        let a: SessionRecord
        let b: SessionRecord

        @MainActor func openGate() throws { try Data("go".utf8).write(to: gate) }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while try !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Gives an answer that must be ignored the time to be applied by mistake.
    private func settle() async throws { try await Task.sleep(nanoseconds: 100_000_000) }

    /// Two sessions of one repository with the same change, so their diffs are equal.
    private func makeFixture(provider: AgentProvider = .codex) async throws -> Fixture {
        let model = try makeTestAppModel()
        Self.models.append(model)
        let service = try XCTUnwrap(model.service)
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionIsolationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])
        let script = service.store.rootURL.appendingPathComponent("codex")
        let gate = service.store.rootURL.appendingPathComponent("gate")
        try Data("""
        #!/bin/sh
        if [ "$*" = "login status" ]; then echo 'Logged in using ChatGPT'; exit 0; fi
        tries=0
        while [ ! -s '\(gate.path)' ] && [ $tries -lt 400 ]; do sleep 0.05; tries=$((tries + 1)); done
        if [ "$1" = "verify" ]; then echo "failure of $2"; exit 1; fi
        cat > /dev/null
        echo '{"type":"thread.started","thread_id":"3b12f1df-5232-4804-897e-917bf397618a"}'
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"{\\"title\\":\\"Drafted for A\\",\\"summary\\":\\"S\\",\\"steps\\":[\\"One\\"]}"}}'
        echo '{"type":"turn.completed"}'
        """.utf8).write(to: script)
        XCTAssertEqual(chmod(script.path, 0o700), 0)
        var settings = try service.settings()
        settings.codexBinaryPath = script.path
        settings.usageMode = .subscription
        settings.localModel = LocalModelSettings(backend: .ollama, endpoint: "http://127.0.0.1:11434", model: "fixture-local")
        try service.saveSettings(settings)

        func session() async throws -> SessionRecord {
            let session = try await service.createSession(sourcePath: source.path, provider: provider, accessMode: .isolatedChanges)
            let plan = try service.createChangePlan(sessionID: session.id, title: "Update", summary: "Edit it.", steps: ["Edit."])
            _ = try service.approveChangePlan(sessionID: session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
            try Data("changed\n".utf8).write(to: URL(fileURLWithPath: session.workspacePath).appendingPathComponent("source.txt"))
            return session
        }
        let fixture = Fixture(model: model, service: service, script: script, gate: gate, a: try await session(), b: try await session())
        model.refresh()
        // The refresh selects a session and loads its diff, which holds the run
        // lease a test may need for a diff of its own.
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        return fixture
    }

    private func show(_ session: SessionRecord, in fixture: Fixture) async throws {
        selectSession(session.id, in: fixture.model)
        try await waitUntil { fixture.model.changes.changeDiff(for: session.id) != nil && fixture.model.changeDiffLoadsInFlight.isEmpty }
    }

    private func failure(_ text: String, _ session: SessionRecord) -> VerificationResult {
        VerificationResult(
            command: VerificationCommand(executablePath: "/bin/false", arguments: [], workingDirectoryPath: session.workspacePath),
            exitCode: 1, durationSeconds: 0.1, standardOutput: "", standardError: text, wasCancelled: false, timedOut: false
        )
    }

    // MARK: Verification

    func testAVerificationThatFinishesInAnotherSessionStaysWithItsOwn() async throws {
        let fixture = try await makeFixture(provider: .local)
        let model = fixture.model, a = fixture.a, b = fixture.b
        try await show(a, in: fixture)
        model.changes[a.id].customVerifierPath = fixture.script.path
        model.changes[a.id].customVerifierArgumentsText = "verify\nA only"
        model.runVerification(custom: true)
        XCTAssertTrue(model.changes.isVerifying, model.errorMessage ?? "")

        try await show(b, in: fixture)
        XCTAssertEqual(model.changes[b.id].customVerifierPath, "")
        XCTAssertEqual(model.changes[b.id].customVerifierArgumentsText, "")
        try fixture.openGate()
        try await waitUntil { !model.isRunning }
        XCTAssertFalse(model.changes.isVerifying)
        XCTAssertNil(model.changes[b.id].verificationResult)
        let name = URL(fileURLWithPath: a.sourceRepositoryPath).lastPathComponent, commit = a.snapshotCommit.prefix(12)
        XCTAssertEqual(model.status, "\(name) at commit \(commit): verification did not pass or did not finish; check the CLI output and the activity log.")

        // A's failure cannot be fixed, explained or previewed as B's.
        model.errorMessage = nil
        model.fixLocalChanges()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.errorMessage, "A failed verification is required before fixing changes with Local.")
        do {
            _ = try await model.localHelper.preview(.explainFailure, session: b)
            XCTFail("B has no failed verification.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "There is no failed verification to explain.")
        }

        try await show(a, in: fixture)
        let result = try XCTUnwrap(model.changes[a.id].verificationResult)
        XCTAssertTrue(result.standardOutput.contains("failure of A only"), result.standardOutput + result.standardError)
        XCTAssertEqual(model.changes[a.id].customVerifierPath, fixture.script.path)
    }

    func testTheVerificationStatusNamesItsSessionInBothLanguages() async throws {
        let savedLanguage = UserDefaults.standard.object(forKey: AppLanguage.preferenceKey)
        addTeardownBlock { UserDefaults.standard.set(savedLanguage, forKey: AppLanguage.preferenceKey) }
        let fixture = try await makeFixture(provider: .local)
        let model = fixture.model, a = fixture.a
        let name = URL(fileURLWithPath: a.sourceRepositoryPath).lastPathComponent, commit = a.snapshotCommit.prefix(12)
        let expected: [(AppLanguage, String, String)] = [
            (.english, "/usr/bin/true", "\(name) at commit \(commit): the verification CLI reported success; exit code 0, took "),
            (.traditionalChinese, "/usr/bin/true", "\(name)（提交版本 \(commit)）：驗證 CLI 回報成功；退出代碼 0，耗時 "),
            (.english, "/usr/bin/false", "\(name) at commit \(commit): verification did not pass or did not finish; "),
            (.traditionalChinese, "/usr/bin/false", "\(name)（提交版本 \(commit)）：驗證未通過或未完成；")
        ]
        for (language, verifier, prefix) in expected {
            model.appLanguage = language
            try await show(a, in: fixture)
            model.changes[a.id].customVerifierPath = verifier
            model.changes[a.id].customVerifierArgumentsText = "one"
            model.runVerification(custom: true)
            try await waitUntil { !model.isRunning && model.changeDiffLoadsInFlight.isEmpty }
            XCTAssertTrue(model.localized(model.status).hasPrefix(prefix), "\(model.localized(model.status)) \(model.errorMessage ?? "")")
        }
    }

    func testTheFixPreviewNeverUsesAnotherSessionsFailure() async throws {
        let fixture = try await makeFixture(provider: .local)
        let model = fixture.model, a = fixture.a, b = fixture.b
        for id in [a.id, b.id] {
            var record = try XCTUnwrap(fixture.service.store.session(id: id))
            record.verificationPassed = false
            try fixture.service.store.saveSession(record)
        }
        model.refresh()
        model.changes[a.id].verificationResult = failure("A's secret failure", a)
        try await show(a, in: fixture)
        try await waitUntil { model.changes.localFixPreview != nil || model.changes.localFixPreviewError != nil }
        XCTAssertNotNil(model.changes.localFixPreview, model.changes.localFixPreviewError ?? "")

        try await show(b, in: fixture)
        try await waitUntil { !model.changes.isLoadingLocalFileCandidates && !model.changes.isLoadingLocalChangePreview }
        // The fix preview follows the change preview at once; give it time to appear.
        try await settle()
        try await settle()
        try await settle()
        XCTAssertNil(model.changes.localFixPreview)
        XCTAssertNil(model.changes.localFixPreviewError)
        XCTAssertFalse(model.changes.isLoadingLocalFixPreview)
    }

    func testOneSessionsVerificationAndConfirmationDoNotCountInAnother() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, a = fixture.a, b = fixture.b
        let diff = try await fixture.service.changesDiff(sessionID: a.id)
        let other = try await fixture.service.changesDiff(sessionID: b.id)
        XCTAssertEqual(diff.digest, other.digest, "The hardest case: both sessions made the same change.")
        var record = try XCTUnwrap(fixture.service.store.session(id: a.id))
        record.lastChangeRunAt = Date()
        record.verificationPassed = true
        record.verificationDiffDigest = diff.digest
        record.verificationCompletedAt = Date().addingTimeInterval(1)
        try fixture.service.store.saveSession(record)
        model.refresh()

        try await show(a, in: fixture)
        XCTAssertTrue(model.changes.verifiedCurrentDiff)
        model.changes[partiallyShownFilesConfirmed: a.id] = true
        model.changes[a.id].branchName = "a-branch"

        // Before B's own diff is loaded, A's is not used in its place.
        selectSession(b.id, in: model)
        XCTAssertNil(model.changes.changeDiff(for: b.id))
        XCTAssertFalse(model.changes.verifiedCurrentDiff)
        try await show(b, in: fixture)
        XCTAssertFalse(model.changes.verifiedCurrentDiff)
        XCTAssertFalse(model.changes[partiallyShownFilesConfirmed: b.id])
        XCTAssertEqual(model.changes[b.id].branchName, "")
        model.changes[b.id].branchName = "b-branch"
        model.changes.applyChangesToBranch()
        try await waitUntil { model.errorMessage != nil }
        XCTAssertNil(try fixture.service.store.session(id: b.id)?.appliedBranchName)

        try await show(a, in: fixture)
        XCTAssertTrue(model.changes.verifiedCurrentDiff)
        XCTAssertTrue(model.changes[partiallyShownFilesConfirmed: a.id])
        XCTAssertEqual(model.changes[a.id].branchName, "a-branch")
    }

    // MARK: Results and drafts

    func testALocalChangeSummaryIsShownOnlyInItsSessionAndIsStillThereOnReturn() async throws {
        let fixture = try await makeFixture(provider: .local)
        let model = fixture.model
        let result = LocalChangeRunResult(summary: "What A did", changedPaths: [], inputBytes: 1, outputBytes: 1)
        try await show(fixture.a, in: fixture)
        model.changes[fixture.a.id].localChangeResult = result
        try await show(fixture.b, in: fixture)
        XCTAssertNil(model.changes[fixture.b.id].localChangeResult)
        try await show(fixture.a, in: fixture)
        XCTAssertEqual(model.changes[fixture.a.id].localChangeResult, result)
    }

    func testAPlanDraftedWhileAnotherSessionIsSelectedWaitsForItsOwn() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, a = fixture.a, b = fixture.b
        try await show(a, in: fixture)
        model.changes.drafts.draft(for: a.id).requestText = "Change it"
        model.draftChangePlan()
        XCTAssertTrue(model.isRunning, model.errorMessage ?? "")
        try await show(b, in: fixture)
        try fixture.openGate()
        try await waitUntil { !model.isRunning }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changes.changePlanTitle, "Update")
        XCTAssertFalse(model.changes.confirmReplacingPlanFields)

        selectSession(a.id, in: model)
        XCTAssertEqual(model.changes.changePlanTitle, "Drafted for A")
        // The window may report the same selection again.
        model.selectedSessionDidChange()
        XCTAssertEqual(model.changes.changePlanTitle, "Drafted for A")
        XCTAssertEqual(try fixture.service.store.session(id: a.id)?.changePlan?.title, "Update", "Nothing is saved.")
        selectSession(b.id, in: model)
        XCTAssertEqual(model.changes.changePlanTitle, "Update")
    }

    func testHandoffDetailsAndTheNotesOptionStayWithTheirSession() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, a = fixture.a, b = fixture.b
        selectSession(a.id, in: model)
        model[continuation: a.id].done = "Done in A"
        model.includeMemoryNotes = true
        selectSession(b.id, in: model)
        XCTAssertEqual(model[continuation: b.id].done, "")
        XCTAssertFalse(model.includeMemoryNotes)
        selectSession(a.id, in: model)
        XCTAssertEqual(model[continuation: a.id].done, "Done in A")
    }

    func testRemovingASessionForgetsItsValues() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, a = fixture.a
        try await show(a, in: fixture)
        model.changes[a.id].branchName = "a-branch"
        model.changes[a.id].customVerifierPath = "/bin/false"
        model.changes[a.id].verificationResult = failure("A failed", a)
        model[continuation: a.id].prompt = "Continue"
        model.reviewSessionRemoval(a.id)
        try await waitUntil { model.sessionRemovalPreview != nil }
        model.confirmSessionRemoval()
        try await waitUntil { !model.isRemovingSession }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changes[a.id].branchName, "")
        XCTAssertEqual(model.changes[a.id].customVerifierPath, "")
        XCTAssertNil(model.changes[a.id].verificationResult)
        XCTAssertNil(model.changes.changeDiff(for: a.id))
        XCTAssertEqual(model[continuation: a.id].prompt, "")
    }

    // MARK: Pull request sheet

    /// Answers preview loads in the order and at the time a test chooses.
    @MainActor
    private final class PreviewLoads {
        struct Load { let sessionID: UUID; let remote: String?; let answer: CheckedContinuation<PullRequestPreview, Error> }
        var loads: [Load] = []

        func read(_ sessionID: UUID, _ remote: String?) async throws -> PullRequestPreview {
            try await withCheckedThrowingContinuation { loads.append(Load(sessionID: sessionID, remote: remote, answer: $0)) }
        }

        func answer(_ index: Int, base: String = "main") {
            let load = loads[index]
            let remotes = ["origin", "fork"].map { GitRemote(name: $0, fetchURL: "/nowhere/\($0)", pushURL: "/nowhere/\($0)") }
            load.answer.resume(returning: PullRequestPreview(
                sessionID: load.sessionID, branchName: "topic", worktreePath: "/nowhere", remotes: remotes,
                selectedRemote: load.remote ?? "origin", proposedBase: base, baseSource: .remoteHead, remoteDefaultBranch: base,
                commitMessage: "Commit \(load.sessionID)", pullRequestTitle: "Title \(load.sessionID)", pullRequestBody: "Body",
                gitHubCLI: .ready(executablePath: "/nowhere/gh"), changedFiles: [], worktreeMatchesVerifiedDiff: true,
                completedSteps: [], appliedCommit: nil, pushedRemote: nil, pullRequestURL: nil
            ))
        }
    }

    private func makePullRequestFixture() async throws -> (Fixture, PreviewLoads) {
        let fixture = try await makeFixture()
        for id in [fixture.a.id, fixture.b.id] {
            var record = try XCTUnwrap(fixture.service.store.session(id: id))
            record.appliedBranchName = "topic"
            record.appliedWorktreePath = "/nowhere"
            try fixture.service.store.saveSession(record)
        }
        fixture.model.refresh()
        let loads = PreviewLoads()
        fixture.model.changes.readPullRequestPreview = { _, sessionID, remote, _ in try await loads.read(sessionID, remote) }
        return (fixture, loads)
    }

    func testALatePullRequestPreviewDoesNotFillAnotherSessionsSheet() async throws {
        let (fixture, loads) = try await makePullRequestFixture()
        let changes = fixture.model.changes, a = fixture.a, b = fixture.b
        selectSession(a.id, in: fixture.model)
        changes.showPullRequestSheet()
        try await waitUntil { loads.loads.count == 1 }

        selectSession(b.id, in: fixture.model)
        XCTAssertFalse(changes.isShowingPullRequestSheet, "A's sheet is not left open over B.")
        changes.showPullRequestSheet()
        try await waitUntil { loads.loads.count == 2 }
        loads.answer(0)
        try await settle()
        XCTAssertNil(changes.pullRequestPreview)
        XCTAssertTrue(changes.isLoadingPullRequestPreview, "A's answer does not end B's load.")
        XCTAssertFalse(changes.canStartPullRequest)

        loads.answer(1)
        try await waitUntil { !changes.isLoadingPullRequestPreview }
        XCTAssertEqual(changes.pullRequestPreview?.sessionID, b.id)
        XCTAssertEqual(changes.pullRequestTitle, "Title \(b.id)")
        XCTAssertTrue(changes.canStartPullRequest)
    }

    func testOnlyTheNewestRemoteChoiceIsApplied() async throws {
        let (fixture, loads) = try await makePullRequestFixture()
        let changes = fixture.model.changes
        selectSession(fixture.a.id, in: fixture.model)
        changes.showPullRequestSheet()
        try await waitUntil { loads.loads.count == 1 }
        loads.answer(0)
        try await waitUntil { !changes.isLoadingPullRequestPreview }
        changes.selectPullRequestRemote("fork")
        try await waitUntil { loads.loads.count == 2 }
        changes.selectPullRequestRemote("origin")
        try await waitUntil { loads.loads.count == 3 }
        loads.answer(2, base: "main")
        try await waitUntil { !changes.isLoadingPullRequestPreview }
        loads.answer(1, base: "fork-base")
        try await settle()
        XCTAssertEqual(changes.pullRequestRemote, "origin")
        XCTAssertEqual(changes.pullRequestBase, "main")
    }

    func testAPullRequestThatFailsAfterASwitchReportsToItsOwnSession() async throws {
        let (fixture, loads) = try await makePullRequestFixture()
        let model = fixture.model, changes = model.changes, a = fixture.a, b = fixture.b
        selectSession(a.id, in: model)
        changes.showPullRequestSheet()
        try await waitUntil { loads.loads.count == 1 }
        loads.answer(0)
        try await waitUntil { changes.canStartPullRequest }
        // The apply worktree does not exist, so this stops before Git or gh runs.
        changes.openPullRequest()
        XCTAssertTrue(changes.isOpeningPullRequest)
        selectSession(b.id, in: model)
        XCTAssertFalse(changes.isShowingPullRequestSheet)
        changes.showPullRequestSheet()
        XCTAssertFalse(changes.isShowingPullRequestSheet, "One pull request is opened at a time.")

        try await waitUntil { loads.loads.count == 2 }
        XCTAssertEqual(loads.loads[1].sessionID, a.id)
        XCTAssertNotNil(model.errorMessage, "The closed sheet cannot show the failure.")
        changes.showPullRequestSheet()
        try await waitUntil { loads.loads.count == 3 }
        XCTAssertNil(changes.pullRequestError)
        XCTAssertNil(changes.pullRequestFailedStep)
        // The refresh after A's failure answers while B's sheet is open.
        loads.answer(1)
        try await settle()
        XCTAssertNil(changes.pullRequestPreview)
        loads.answer(2)
        try await waitUntil { !changes.isLoadingPullRequestPreview }
        XCTAssertEqual(changes.pullRequestPreview?.sessionID, b.id)
    }

    // MARK: Removal when the unsent text cannot be deleted

    /// A folder in place of the draft file cannot be unlinked.
    private func blockDraftDeletion(_ session: SessionRecord, _ fixture: Fixture) throws {
        let file = fixture.service.store.rootURL.appendingPathComponent("review-drafts/\(session.id.uuidString.lowercased()).json")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func testASessionRemovedWithoutItsDraftIsStillCleanedUp() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, a = fixture.a
        try await show(a, in: fixture)
        model.changes[a.id].branchName = "a-branch"
        try blockDraftDeletion(a, fixture)
        model.reviewSessionRemoval(a.id)
        try await waitUntil { model.sessionRemovalPreview != nil }
        model.errorMessage = nil
        model.confirmSessionRemoval()
        try await waitUntil { !model.isRemovingSession }
        XCTAssertEqual(model.errorMessage, "The session was removed, but its unsent text and comments could not be deleted.")
        XCTAssertEqual(model.status, "Removed the session and deleted its isolated workspace.")
        XCTAssertNotEqual(model.selectedSessionID, a.id)
        XCTAssertFalse(model.sessions.contains { $0.id == a.id })
        XCTAssertEqual(model.changes[a.id].branchName, "")
    }

    func testBulkRemovalCountsASessionRemovedWithoutItsDraft() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, a = fixture.a
        try await show(a, in: fixture)
        model.changes[a.id].branchName = "a-branch"
        try blockDraftDeletion(a, fixture)
        let label = model.bulkRemovalLabel(for: a)
        model.setSelectingSessions(true)
        model.selectAllShownSessions()
        model.reviewBulkSessionRemoval()
        try await waitUntil { model.bulkSessionRemovalReview != nil && !model.isRemovingSession }
        XCTAssertEqual(model.bulkSessionRemovalReview?.removable.count, 2)
        model.errorMessage = nil
        model.confirmBulkSessionRemoval()
        try await waitUntil { !model.isRemovingSession }
        XCTAssertEqual(
            model.errorMessage,
            "Removed 2 of 2 sessions.\n\(label) was removed, but its unsent text and comments could not be deleted."
        )
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertNil(model.selectedSessionID)
        XCTAssertEqual(model.changes[a.id].branchName, "")
    }
}
