import AgentBridgeCore
import Darwin
import XCTest
@testable import AgentBridgeApp

/// The window loads the selected session's diff in the background, holding the
/// session's run lease. What the user does meanwhile must wait for that load
/// instead of being refused as if the session were in use elsewhere.
@MainActor
final class ActionDuringDiffLoadTests: XCTestCase {
    private struct Timeout: Error {}

    /// Diff loads that take the real lease and keep it until the test lets go.
    @MainActor
    private final class HeldLoads {
        var isHolding = true
        private(set) var holding: Set<UUID> = []

        func read(_ service: BridgeService, _ id: UUID) async throws -> WorkspaceChangeDiff {
            if isHolding {
                let lease = try service.store.acquireRunLease(for: id)
                holding.insert(id)
                while isHolding { try await Task.sleep(nanoseconds: 5_000_000) }
                withExtendedLifetime(lease) {}
                holding.remove(id)
            }
            return try await service.changesDiff(sessionID: id)
        }
    }

    private struct Fixture {
        let model: AppModel
        let service: BridgeService
        let loads: HeldLoads
        let session: SessionRecord
        let other: SessionRecord
        /// One line for every request the stand-in `codex` was given.
        let calls: URL

        var callCount: Int { ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").count }
        func saved() throws -> SessionRecord { try XCTUnwrap(service.store.session(id: session.id)) }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while try !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Long enough for an action that does not wait to have failed or run.
    private func settle() async throws { try await Task.sleep(nanoseconds: 200_000_000) }

    /// Two sessions with an approved plan and one changed file; the first is
    /// selected with its diff shown, and a further load is holding its lease.
    private func makeFixture(holding: Bool = true) async throws -> Fixture {
        let model = try makeTestAppModel()
        let service = try XCTUnwrap(model.service)
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("ActionDuringDiffLoadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])
        let codex = service.store.rootURL.appendingPathComponent("codex")
        let calls = service.store.rootURL.appendingPathComponent("calls")
        try Data(#"""
        #!/bin/sh
        if [ "$*" = "login status" ]; then echo 'Logged in using ChatGPT'; exit 0; fi
        echo call >> '\#(calls.path)'
        if [ "$1" = "verify" ]; then exit 0; fi
        cat > /dev/null
        echo '{"type":"thread.started","thread_id":"3b12f1df-5232-4804-897e-917bf397618a"}'
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"{\"title\":\"Drafted\",\"summary\":\"S\",\"steps\":[\"One\"]}"}}'
        echo '{"type":"turn.completed"}'
        """#.utf8).write(to: codex)
        XCTAssertEqual(chmod(codex.path, 0o700), 0)
        var settings = try service.settings()
        settings.codexBinaryPath = codex.path
        settings.usageMode = .subscription
        try service.saveSettings(settings)

        func makeSession() async throws -> SessionRecord {
            let session = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .isolatedChanges)
            let plan = try service.createChangePlan(sessionID: session.id, title: "Update", summary: "Edit it.", steps: ["Edit."])
            _ = try service.approveChangePlan(sessionID: session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
            try Data("changed\n".utf8).write(to: URL(fileURLWithPath: session.workspacePath).appendingPathComponent("source.txt"))
            return try XCTUnwrap(service.store.session(id: session.id))
        }
        let session = try await makeSession(), other = try await makeSession()
        let loads = HeldLoads()
        loads.isHolding = false
        model.readChangeDiff = { try await loads.read($0, $1) }
        model.refresh()
        selectSession(session.id, in: model)
        try await waitUntil { model.changes.changeDiff(for: session.id) != nil && model.changeDiffLoadsInFlight.isEmpty }
        let fixture = Fixture(model: model, service: service, loads: loads, session: session, other: other, calls: calls)
        if holding { try await holdALoad(in: fixture) }
        return fixture
    }

    private func holdALoad(in fixture: Fixture) async throws {
        fixture.loads.isHolding = true
        fixture.model.refreshSelectedEvents()
        try await waitUntil { fixture.loads.holding.contains(fixture.session.id) }
    }

    /// Records the workspace's current diff as verified.
    @discardableResult
    private func verify(_ fixture: Fixture) async throws -> String {
        let digest = try await fixture.service.changesDiff(sessionID: fixture.session.id).digest
        var record = try fixture.saved()
        record.lastChangeRunAt = Date()
        record.verificationPassed = true
        record.verificationDiffDigest = digest
        record.verificationCompletedAt = Date().addingTimeInterval(1)
        try fixture.service.store.saveSession(record)
        return digest
    }

    // MARK: Runs

    func testDraftingAPlanWaitsForTheLoad() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.changes.drafts.draft(for: fixture.session.id).requestText = "Change it"
        model.draftChangePlan()
        XCTAssertTrue(model.isRunning, "It shows as started.")
        model.draftChangePlan()
        model.errorMessage = nil
        try await settle()
        XCTAssertTrue(model.isRunning, model.errorMessage ?? "")
        XCTAssertEqual(fixture.callCount, 0)

        fixture.loads.isHolding = false
        try await waitUntil { !model.isRunning }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(fixture.callCount, 1, "A double click starts one request.")
    }

    /// Drawing a large diff again takes seconds, and these do not change it.
    func testDraftingAndVerifyingKeepTheShownDiffButARunDoesNot() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, id = fixture.session.id
        let shown = try XCTUnwrap(model.changes.changeDiff(for: id))
        model.changes.drafts.draft(for: id).requestText = "Change it"
        model.changes.drafts.draft(for: id).runRequest = "Do it"
        model.changes[id].customVerifierPath = fixture.service.store.rootURL.appendingPathComponent("codex").path
        model.changes[id].customVerifierArgumentsText = "verify"
        for step in 0...2 {
            if step > 0 { try await holdALoad(in: fixture) }
            // Drafting is last, as it fills the plan form.
            if step == 0 { model.runApprovedChanges() } else if step == 1 { model.runVerification(custom: true) } else { model.draftChangePlan() }
            XCTAssertTrue(model.isRunning, model.errorMessage ?? "")
            // As every two seconds.
            model.refresh()
            XCTAssertEqual(model.changes.changeDiff(for: id), step == 0 ? nil : shown)
            fixture.loads.isHolding = false
            try await waitUntil { !model.isRunning && model.changeDiffLoadsInFlight.isEmpty }
            XCTAssertNil(model.errorMessage)
            try await waitUntil { model.changes.changeDiff(for: id) == shown }
        }
    }

    func testARunWaitsAndStaysWithItsSession() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.changes.drafts.draft(for: fixture.session.id).runRequest = "Do it"
        model.runApprovedChanges()
        XCTAssertTrue(model.isRunning, model.errorMessage ?? "")
        selectSession(fixture.other.id, in: model)
        try await settle()
        XCTAssertEqual(fixture.callCount, 0)

        fixture.loads.isHolding = false
        try await waitUntil { !model.isRunning }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(fixture.callCount, 1)
        XCTAssertNotNil(try fixture.saved().lastChangeRunAt)
        XCTAssertNil(try fixture.service.store.session(id: fixture.other.id)?.lastChangeRunAt)
    }

    func testAVerificationWaitsForTheLoad() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.changes[fixture.session.id].customVerifierPath = fixture.service.store.rootURL.appendingPathComponent("codex").path
        model.changes[fixture.session.id].customVerifierArgumentsText = "verify"
        model.runVerification(custom: true)
        try await settle()
        XCTAssertTrue(model.changes.isVerifying, model.errorMessage ?? "")
        XCTAssertNil(model.changes[fixture.session.id].verificationResult)
        fixture.loads.isHolding = false
        try await waitUntil { !model.isRunning }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changes[fixture.session.id].verificationResult?.succeeded, true)
    }

    func testCancellingDuringTheWaitStartsNoProviderCall() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.changes.drafts.draft(for: fixture.session.id).requestText = "Change it"
        model.draftChangePlan()
        try await settle()
        model.cancelRun()
        XCTAssertNil(model.errorMessage, "There is no process yet that could not be stopped.")
        // It ends without the load having to end first.
        try await waitUntil { !model.isRunning }
        XCTAssertEqual(model.errorMessage, AgentBridgeError.processCancelled.localizedDescription)
        XCTAssertEqual(fixture.loads.holding, [fixture.session.id])
        fixture.loads.isHolding = false
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertEqual(fixture.callCount, 0)

        // Nothing is left behind that would cancel the next one.
        model.errorMessage = nil
        model.draftChangePlan()
        try await waitUntil { !model.isRunning }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(fixture.callCount, 1)
    }

    func testASessionInUseElsewhereIsStillRefused() async throws {
        let fixture = try await makeFixture(holding: false)
        let model = fixture.model
        // Another window or a terminal holds the lease; this window loads nothing.
        let lease = try fixture.service.store.acquireRunLease(for: fixture.session.id)
        model.changes.drafts.draft(for: fixture.session.id).requestText = "Change it"
        model.draftChangePlan()
        try await waitUntil { !model.isRunning }
        XCTAssertEqual(model.errorMessage, AgentBridgeError.sessionBusyMessage)
        XCTAssertEqual(fixture.callCount, 0)

        model.errorMessage = nil
        model.changes.approveChangePlan()
        try await waitUntil { model.sessionsWithAction.isEmpty }
        XCTAssertEqual(model.errorMessage, AgentBridgeError.sessionBusyMessage)
        withExtendedLifetime(lease) {}
    }

    // MARK: Short actions

    func testRestoringWaitsWithoutANewLoadSlippingIn() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, id = fixture.session.id
        // A reload is asked for, so the loader would go on after this load.
        model.refreshSelectedEvents()
        let loads = model.changeDiffLoadCount
        model.changes.askToRestoreAllChanges()
        let question = try XCTUnwrap(model.changes.restoreAllQuestion)
        model.changes.restoreAllChanges(question)
        model.changes.restoreAllChanges(question)
        XCTAssertEqual(model.sessionsWithAction, [id])
        XCTAssertFalse(model.canStartAnotherRun)
        XCTAssertNotNil(model.sessionRemovalBlocker(for: fixture.session))
        model.refresh()
        XCTAssertNotNil(model.changes.changeDiff(for: id), "The shown diff stays while the action waits.")
        selectSession(fixture.other.id, in: model)
        selectSession(id, in: model)
        try await settle()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changeDiffLoadCount, loads, "No load started.")

        fixture.loads.isHolding = false
        try await waitUntil { model.sessionsWithAction.isEmpty }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try text(of: fixture.session), "original\n")
        XCTAssertEqual(try text(of: fixture.other), "changed\n")
        try await waitUntil { model.changes.changeDiff(for: id)?.files.isEmpty == true }
    }

    func testRestoringAllAsksFirstAndCanBeCancelled() async throws {
        let fixture = try await makeFixture(holding: false)
        let model = fixture.model
        model.changes.askToRestoreAllChanges()
        XCTAssertEqual(model.changes.restoreAllQuestion?.sessionID, fixture.session.id)
        XCTAssertEqual(model.changes.restoreAllQuestion?.fileCount, 1)
        XCTAssertTrue(model.sessionsWithAction.isEmpty)
        model.changes.cancelRestoringAllChanges()
        XCTAssertNil(model.changes.restoreAllQuestion)
        try await settle()
        XCTAssertEqual(try text(of: fixture.session), "changed\n")
    }

    func testRestoringAllIsOnlyForTheSessionItWasAskedFor() async throws {
        let fixture = try await makeFixture(holding: false)
        let model = fixture.model
        model.changes.askToRestoreAllChanges()
        let question = try XCTUnwrap(model.changes.restoreAllQuestion)
        // The selection has changed, and the window is about to report it.
        model.selectedSessionID = fixture.other.id
        model.changes.restoreAllChanges(question)
        XCTAssertTrue(model.sessionsWithAction.isEmpty)
        selectSession(fixture.session.id, in: model)
        try await waitUntil { model.changes.changeDiff(for: fixture.session.id) != nil }
        model.changes.askToRestoreAllChanges()
        XCTAssertNotNil(model.changes.restoreAllQuestion)
        selectSession(fixture.other.id, in: model)
        XCTAssertNil(model.changes.restoreAllQuestion)
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertEqual(try text(of: fixture.session), "changed\n")
        XCTAssertEqual(try text(of: fixture.other), "changed\n")
    }

    func testRestoringAllCoversOnlyTheDiffItWasAskedFor() async throws {
        let fixture = try await makeFixture(holding: false)
        let model = fixture.model, id = fixture.session.id
        model.changes.askToRestoreAllChanges()
        let question = try XCTUnwrap(model.changes.restoreAllQuestion)
        // The files change, and the window shows it, while the question is open.
        try Data("unseen\n".utf8).write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("source.txt"))
        model.refresh()
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty && model.changes.changeDiff(for: id)?.digest != question.diffDigest }
        model.changes.restoreAllChanges(question)
        try await waitUntil { model.sessionsWithAction.isEmpty }
        XCTAssertEqual(model.errorMessage, "The changes are no longer the ones that were shown. Review the current diff and try again.")
        XCTAssertEqual(try text(of: fixture.session), "unseen\n")

        model.errorMessage = nil
        model.changes.askToRestoreAllChanges()
        model.changes.restoreAllChanges(try XCTUnwrap(model.changes.restoreAllQuestion))
        try await waitUntil { model.sessionsWithAction.isEmpty }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try text(of: fixture.session), "original\n")
    }

    private func text(of session: SessionRecord) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: session.workspacePath).appendingPathComponent("source.txt"), encoding: .utf8)
    }

    func testSavingAPlanKeepsTheTextOfTheClickAndWhatIsTypedLater() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.changes.changePlanTitle = "Clicked"
        model.changes.saveChangePlan()
        model.changes.changePlanTitle = "Typed later"
        fixture.loads.isHolding = false
        try await waitUntil { model.sessionsWithAction.isEmpty }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try fixture.saved().changePlan?.title, "Clicked")
        XCTAssertEqual(model.changes.changePlanTitle, "Typed later")
    }

    func testAnApprovalCoversOnlyThePlanThatWasShown() async throws {
        let fixture = try await makeFixture(holding: false)
        let model = fixture.model, id = fixture.session.id
        try show(fixture.service.createChangePlan(sessionID: id, title: "Shown", summary: "S", steps: ["One"]), in: model)
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        try await holdALoad(in: fixture)
        model.changes.approveChangePlan()
        XCTAssertEqual(model.sessionsWithAction, [id], model.errorMessage ?? "")
        XCTAssertNil(try fixture.saved().approvedChangePlanDigest)
        // A plan saved from a terminal, seen by no one here.
        var record = try fixture.saved()
        record.changePlan = ChangePlan(sessionID: id, title: "Unseen", summary: "S", steps: ["Two"])
        try fixture.service.store.saveSession(record)
        fixture.loads.isHolding = false
        try await waitUntil { model.sessionsWithAction.isEmpty }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNotEqual(model.errorMessage, AgentBridgeError.sessionBusyMessage)
        XCTAssertNil(try fixture.saved().approvedChangePlanDigest)
    }

    /// Puts a plan saved by a test in the form, as saving it in the window does.
    private func show(_ plan: ChangePlan, in model: AppModel) throws {
        model.changes.changePlanTitle = plan.title
        model.changes.changePlanSummary = plan.summary
        model.changes.changePlanStepsText = plan.steps.joined(separator: "\n")
        model.changes.changePlanIncludesSharedMemory = plan.includesSharedMemory
        model.refresh()
        XCTAssertTrue(model.changes.selectedChangePlanDraftMatchesSaved)
    }

    func testAnApprovalStopsWhenTheSharedMemoryChangedDuringTheWait() async throws {
        let fixture = try await makeFixture(holding: false)
        let model = fixture.model, id = fixture.session.id
        try show(fixture.service.createChangePlan(sessionID: id, title: "T", summary: "S", steps: ["One"], includesSharedMemory: true), in: model)
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        for changes in [true, false] {
            model.errorMessage = nil
            try await holdALoad(in: fixture)
            model.changes.approveChangePlan()
            if changes { try fixture.service.setSharedMemoryNotes(sessionID: id, notes: "New notes") }
            fixture.loads.isHolding = false
            try await waitUntil { model.sessionsWithAction.isEmpty && model.changeDiffLoadsInFlight.isEmpty }
            XCTAssertEqual(model.errorMessage?.contains("The shared memory changed"), changes ? true : nil, model.errorMessage ?? "")
            XCTAssertEqual(try fixture.saved().approvedChangePlanDigest == nil, changes)
        }
    }

    func testAcceptingAndApplyingCoverOnlyTheDiffThatWasShown() async throws {
        for applies in [false, true] {
            let fixture = try await makeFixture(holding: false)
            let model = fixture.model, id = fixture.session.id
            try await verify(fixture)
            model.refresh()
            try await waitUntil { model.changeDiffLoadsInFlight.isEmpty && model.changes.verifiedCurrentDiff }
            model.changes[id].branchName = "agentbridge/shown"
            func act() { if applies { model.changes.applyChangesToBranch() } else { model.changes.acceptChanges() } }
            func isDone() throws -> Bool {
                let saved = try fixture.saved()
                return applies ? saved.appliedBranchName != nil : saved.changesAcceptedAt != nil
            }

            // While the click waits, the files change and are verified elsewhere.
            // The load has let go of the lease by the time this window goes on.
            model.readChangeDiff = { [weak self] service, sessionID in
                fixture.loads.isHolding = true
                while fixture.loads.isHolding { try await Task.sleep(nanoseconds: 5_000_000) }
                try Data("unseen\n".utf8).write(to: URL(fileURLWithPath: fixture.session.workspacePath).appendingPathComponent("source.txt"))
                try await self?.verify(fixture)
                return try await service.changesDiff(sessionID: sessionID)
            }
            model.refreshSelectedEvents()
            try await waitUntil { fixture.loads.isHolding }
            act()
            fixture.loads.isHolding = false
            try await waitUntil { model.sessionsWithAction.isEmpty }
            XCTAssertEqual(model.errorMessage, "The changes are no longer the ones that were shown. Review the current diff and try again.")
            XCTAssertFalse(try isDone())

            // Once the new diff is on screen it can be approved.
            model.errorMessage = nil
            model.readChangeDiff = { try await $0.changesDiff(sessionID: $1) }
            // The held load may have been started once more by the end of the action.
            try await waitUntil { fixture.loads.isHolding = false; return model.changeDiffLoadsInFlight.isEmpty }
            model.refresh()
            try await waitUntil { model.changeDiffLoadsInFlight.isEmpty && model.changes.verifiedCurrentDiff }
            act()
            try await waitUntil { model.sessionsWithAction.isEmpty }
            XCTAssertNil(model.errorMessage)
            XCTAssertTrue(try isDone())
        }
    }

    func testRemovingTheSessionWaitsForTheLoad() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, id = fixture.session.id
        model.reviewSessionRemoval(id)
        try await waitUntil { model.sessionRemovalPreview != nil }
        model.confirmSessionRemoval()
        try await settle()
        XCTAssertTrue(model.isRemovingSession, model.errorMessage ?? "")
        fixture.loads.isHolding = false
        try await waitUntil { !model.isRemovingSession }
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(try fixture.service.store.session(id: id))
    }

    func testRemovingSeveralSessionsWaitsForTheLoad() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.isSelectingSessions = true
        model.sessionsSelectedForRemoval = [fixture.session.id, fixture.other.id]
        model.reviewBulkSessionRemoval()
        try await waitUntil { model.bulkSessionRemovalReview != nil }
        model.confirmBulkSessionRemoval()
        try await settle()
        XCTAssertNotNil(try fixture.service.store.session(id: fixture.session.id))
        fixture.loads.isHolding = false
        try await waitUntil { !model.isRemovingSession && model.bulkSessionRemovalProgress == nil }
        XCTAssertNil(try fixture.service.store.session(id: fixture.session.id), model.errorMessage ?? "")
        XCTAssertNil(try fixture.service.store.session(id: fixture.other.id))
    }

    func testOpeningAPullRequestWaitsForTheLoad() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model, changes = model.changes
        var record = try fixture.saved()
        record.appliedBranchName = "topic"
        record.appliedWorktreePath = "/nowhere"
        try fixture.service.store.saveSession(record)
        model.refresh()
        changes.readPullRequestPreview = { _, sessionID, _, _ in
            PullRequestPreview(
                sessionID: sessionID, branchName: "topic", worktreePath: "/nowhere",
                remotes: [GitRemote(name: "origin", fetchURL: "/nowhere", pushURL: "/nowhere")],
                selectedRemote: "origin", proposedBase: "main", baseSource: .remoteHead, remoteDefaultBranch: "main",
                commitMessage: "C", pullRequestTitle: "T", pullRequestBody: "B",
                gitHubCLI: .ready(executablePath: "/nowhere/gh"), changedFiles: [], worktreeMatchesVerifiedDiff: true,
                completedSteps: [], appliedCommit: nil, pushedRemote: nil, pullRequestURL: nil
            )
        }
        changes.showPullRequestSheet()
        try await waitUntil { changes.canStartPullRequest }
        changes.openPullRequest()
        try await settle()
        XCTAssertTrue(changes.isOpeningPullRequest, changes.pullRequestError ?? "")
        fixture.loads.isHolding = false
        try await waitUntil { !changes.isOpeningPullRequest }
        // The worktree does not exist, so it stops before Git or gh runs.
        XCTAssertNotNil(changes.pullRequestError)
        XCTAssertNotEqual(changes.pullRequestError, AgentBridgeError.sessionBusyMessage)
        XCTAssertTrue(model.sessionsWithAction.isEmpty)
    }

    func testNoDiffIsLoadedForTheSessionAWorkflowIsWriting() async throws {
        let fixture = try await makeFixture(holding: false)
        let model = fixture.model, id = fixture.session.id
        let digest = String(repeating: "0", count: 64), commit = fixture.session.snapshotCommit, path = fixture.session.sourceRepositoryPath
        let plan = AutonomousRunPlan(
            goal: "Goal", sourceRepositoryPath: path, baseCommit: commit, sourceWasDirty: false, plannerSessionID: UUID(),
            plannerBinding: try AutonomousRoleBinding(role: .planner, provider: .codex, accountProfileID: UUID(), extensionIDs: []),
            tasks: [], changeScope: AutonomousChangeScope(title: "T", summary: "S", steps: ["One"]),
            limits: try AutonomousRunLimits(maxConcurrentAgents: 2, maxReviewRounds: 1, maxDurationSeconds: 60, maxProviderInvocations: 4),
            roleProfiles: [],
            plannedAgents: [AutonomousPlannedAgent(taskID: "implement", sessionID: id, role: .implementer, extensionFingerprint: digest)],
            sourceRepositoryFingerprint: AutonomousRepositoryFingerprint(
                sourceRepositoryPath: path, headCommit: commit, statusDigest: digest, trackedDiffDigest: digest,
                untrackedPathsDigest: digest, untrackedContentDigest: digest
            ),
            settingsSnapshot: BridgeSettings(), shareOutputsWithDependencies: false, shareDiffWithReviewer: true, verification: .none
        )
        let event = AutonomousRunEvent(kind: "plan.generated", message: "generated")
        let loads = model.changeDiffLoadCount
        model.autonomousRuns = [AutonomousRunRecord(plan: plan, status: .running, createdEvent: event)]
        model.refreshSelectedEvents()
        XCTAssertTrue(model.changeDiffLoadsInFlight.isEmpty)
        XCTAssertEqual(model.changes.changeDiffState(for: fixture.session), .waitingForRun)

        model.autonomousRuns = [AutonomousRunRecord(plan: plan, status: .completed, createdEvent: event)]
        model.refreshSelectedEvents()
        try await waitUntil { model.changes.changeDiff(for: id) != nil }
        XCTAssertEqual(model.changeDiffLoadCount, loads + 1)
    }
}
