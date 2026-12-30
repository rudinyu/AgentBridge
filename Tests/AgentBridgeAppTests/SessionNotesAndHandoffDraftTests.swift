import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// Memory notes are written only to the repository and commit they were read
/// for, and a local model handoff draft waits for the user's answer.
@MainActor
final class SessionNotesAndHandoffDraftTests: XCTestCase {
    private struct Timeout: Error {}

    /// Kept to the end of the run, as work still ending needs its `AppModel`.
    private static var models: [AppModel] = []

    private struct Fixture {
        let model: AppModel
        let service: BridgeService
        /// `a` and `sameScope` share a commit, and so their notes; `b` is at another.
        let a: SessionRecord
        let sameScope: SessionRecord
        let b: SessionRecord

        /// The file that holds the session's shared memory, which exists once it has notes.
        func memoryFile(_ session: SessionRecord) throws -> URL {
            let scope = try SharedMemoryScope(repositoryPath: session.sourceRepositoryPath, snapshotCommit: session.snapshotCommit)
            return service.store.sharedMemoryURL.appendingPathComponent("\(scope.key).json")
        }

        /// Makes the session's shared memory unreadable, though it is still there.
        func breakReads(of session: SessionRecord) throws {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: memoryFile(session).path)
        }

        func repairReads(of session: SessionRecord) throws {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: memoryFile(session).path)
        }

        func notes(_ session: SessionRecord) throws -> String { try service.sharedMemory(sessionID: session.id).notes }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while try !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func makeFixture() async throws -> Fixture {
        let model = try makeTestAppModel()
        Self.models.append(model)
        let service = try XCTUnwrap(model.service)
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionNotesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try runFixtureGit(["init", "-q", source.path])
        func commit(_ text: String) throws {
            try Data(text.utf8).write(to: source.appendingPathComponent("source.txt"))
            try runFixtureGit(["-C", source.path, "add", "source.txt"])
            try runFixtureGit(["-C", source.path, "commit", "-q", "-m", text])
        }
        try commit("one")
        let a = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .readOnly)
        let sameScope = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .readOnly)
        try commit("two")
        let b = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .readOnly)
        for provider in [AgentProvider.codex, .claude] {
            for profile in try service.accountProfiles(provider: provider) {
                try service.setAccountSharedMemoryAllowed(id: profile.id, allowed: true)
            }
        }
        model.refresh()
        let fixture = Fixture(model: model, service: service, a: a, sameScope: sameScope, b: b)
        addTeardownBlock { for session in [a, b] { try? fixture.repairReads(of: session) } }
        return fixture
    }

    // MARK: Memory notes

    func testNotesOfAnotherCommitAreNotSavedAfterAFailedRead() async throws {
        for existing in ["B's own notes", ""] {
            let fixture = try await makeFixture()
            let model = fixture.model
            try fixture.service.setSharedMemoryNotes(sessionID: fixture.a.id, notes: "A's notes")
            // Saved twice, so that there is a file to break when the notes are empty.
            for notes in ["Older", existing] { try fixture.service.setSharedMemoryNotes(sessionID: fixture.b.id, notes: notes) }
            selectSession(fixture.a.id, in: model)
            model.refreshSelectedEvents()
            XCTAssertTrue(model.memoryNotesAreLoaded)
            model.memoryNotes = "A's unsaved edit"

            try fixture.breakReads(of: fixture.b)
            selectSession(fixture.b.id, in: model)
            XCTAssertFalse(model.memoryNotesAreLoaded)
            model.errorMessage = nil
            model.saveMemoryNotes()
            XCTAssertEqual(model.errorMessage, "The notes for this project and commit are not loaded, so nothing was saved. Try again once they load.")

            // The periodic refresh fails the same way and changes nothing.
            model.refresh()
            XCTAssertFalse(model.memoryNotesAreLoaded)

            try fixture.repairReads(of: fixture.b)
            XCTAssertEqual(try fixture.notes(fixture.b), existing)
            model.refresh()
            XCTAssertTrue(model.memoryNotesAreLoaded)
            XCTAssertEqual(model.memoryNotes, existing)
            model.errorMessage = nil
            model.memoryNotes = "New for B"
            model.saveMemoryNotes()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try fixture.notes(fixture.b), "New for B")
            XCTAssertEqual(try fixture.notes(fixture.a), "A's notes")
        }
    }

    func testAHandoffWithNotesThatAreNotLoadedIsRefused() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.a.id, notes: "A's notes")
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.b.id, notes: "B's own notes")
        selectSession(fixture.a.id, in: model)
        model.refreshSelectedEvents()
        try fixture.breakReads(of: fixture.b)
        selectSession(fixture.b.id, in: model)
        model.memoryHandoffTargetSessionID = fixture.a.id
        model.includeMemoryNotes = true
        model.errorMessage = nil
        model.carryForwardSelectedMemory()
        XCTAssertEqual(model.errorMessage, "The notes for this project and commit are not loaded, so no handoff was created and no notes were changed. Try again once they load, or leave the notes out.")
        XCTAssertTrue(try fixture.service.projectMemoryHandoffs(sessionID: fixture.b.id).isEmpty)

        try fixture.repairReads(of: fixture.b)
        XCTAssertEqual(try fixture.notes(fixture.b), "B's own notes")
        model.refresh()
        model.errorMessage = nil
        model.carryForwardSelectedMemory()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try fixture.service.projectMemoryHandoffs(sessionID: fixture.b.id).map(\.notes), ["B's own notes"])
    }

    // MARK: Shared memory of the target account

    private func setClaudeMemory(_ allowed: Bool, _ fixture: Fixture) throws {
        for profile in try fixture.service.accountProfiles(provider: .claude) {
            try fixture.service.setAccountSharedMemoryAllowed(id: profile.id, allowed: allowed)
        }
    }

    private func claudeAllowsMemory(_ fixture: Fixture) throws -> Bool {
        try fixture.service.selectedAccountProfile(provider: .claude).allowsSharedMemory
    }

    func testContinuingTurnsOnMemoryThatWasTurnedOffInTheSameClick() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        selectSession(fixture.a.id, in: model)
        model.continuationTargetProvider = .claude
        XCTAssertFalse(model.quickContinueTurnsOnSharedMemory)
        XCTAssertEqual(model.quickContinueTitle, "Switch and continue")

        try setClaudeMemory(false, fixture)
        model.refresh()
        XCTAssertTrue(model.quickContinueTurnsOnSharedMemory)
        XCTAssertEqual(model.quickContinueTitle, "Turn on shared memory and continue")
        XCTAssertFalse(try claudeAllowsMemory(fixture), "Showing the button changes nothing.")

        model.errorMessage = nil
        model.quickContinueAndSwitch()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try claudeAllowsMemory(fixture))
        XCTAssertFalse(model.quickContinueTurnsOnSharedMemory)
        XCTAssertNotNil(model.providerHandoffDocument)
        try await waitUntil { !model.isSwitchingTarget && model.selectedSession?.provider == .claude }
    }

    func testAFailedSaveKeepsTheMemorySettingTheAccountHad() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        selectSession(fixture.a.id, in: model)
        model.continuationTargetProvider = .claude
        // A file where the handoff folder goes, so that nothing can be saved in it.
        let handoffs = try XCTUnwrap(fixture.service.store.workspaceRootURL).appendingPathComponent("handoffs")
        try? FileManager.default.removeItem(at: handoffs)
        try Data().write(to: handoffs)
        for allowed in [false, true] {
            try setClaudeMemory(allowed, fixture)
            model.refresh()
            model.errorMessage = nil
            model.quickContinueAndSwitch()
            XCTAssertNotNil(model.errorMessage)
            XCTAssertNil(model.providerHandoffDocument)
            XCTAssertEqual(try claudeAllowsMemory(fixture), allowed)
            XCTAssertEqual(model.quickContinueTurnsOnSharedMemory, !allowed)
            XCTAssertEqual(model.selectedSessionID, fixture.a.id)
        }
    }

    func testAFailedSaveIsReportedAlsoWhenTheMemorySettingCannotBePutBack() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        selectSession(fixture.a.id, in: model)
        model.continuationTargetProvider = .claude
        let handoffs = try XCTUnwrap(fixture.service.store.workspaceRootURL).appendingPathComponent("handoffs")
        try? FileManager.default.removeItem(at: handoffs)
        try Data().write(to: handoffs)
        try setClaudeMemory(false, fixture)
        model.refresh()
        model.errorMessage = nil
        model.quickContinueAndSwitch()
        let saveError = try XCTUnwrap(model.errorMessage)
        XCTAssertFalse(try claudeAllowsMemory(fixture))

        // The list of accounts is read again right after memory was turned on. From
        // then on the store's folder takes no new file, so no setting can be saved.
        let folder = fixture.service.store.rootURL.path
        addTeardownBlock { chmod(folder, 0o700) }
        withObservationTracking { _ = model.accountProfiles } onChange: { chmod(folder, 0o500) }
        let previousLanguage = model.appLanguage
        model.appLanguage = .traditionalChinese
        defer { model.appLanguage = previousLanguage }
        model.errorMessage = nil
        model.quickContinueAndSwitch()
        chmod(folder, 0o700)
        XCTAssertTrue(try claudeAllowsMemory(fixture), "The test must make putting it back fail.")
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(message.hasPrefix(model.localized(saveError)), message)
        XCTAssertTrue(message.contains("無法將此帳戶的共用記憶重新關閉"), message)
        XCTAssertFalse(model.quickContinueTurnsOnSharedMemory, "The button shows the setting as it is.")
        XCTAssertNil(model.providerHandoffDocument)
    }

    func testMemoryTurnedOffElsewhereIsNotTurnedOnByAButtonThatDidNotSaySo() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        selectSession(fixture.a.id, in: model)
        model.continuationTargetProvider = .claude
        XCTAssertEqual(model.quickContinueTitle, "Switch and continue")
        try setClaudeMemory(false, fixture)

        model.errorMessage = nil
        model.quickContinueAndSwitch()
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(try claudeAllowsMemory(fixture))
        XCTAssertEqual(model.selectedSessionID, fixture.a.id)
        // The button now says what it does.
        XCTAssertEqual(model.quickContinueTitle, "Turn on shared memory and continue")
    }

    func testSwitchingProviderWithNotesNotLoadedLeavesTheNotesAlone() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.b.id, notes: "B's own notes")
        selectSession(fixture.a.id, in: model)
        model.refreshSelectedEvents()
        model.memoryNotes = "A's secret edit"
        try fixture.breakReads(of: fixture.b)
        selectSession(fixture.b.id, in: model)
        // Saving a handoff also reads the memory. The notes stay not loaded until the next read.
        try fixture.repairReads(of: fixture.b)
        XCTAssertFalse(model.memoryNotesAreLoaded)
        model.requestedAccessMode = .readOnly
        model.continuationTargetProvider = .claude
        model.errorMessage = nil
        model.quickContinueAndSwitch()
        XCTAssertNil(model.errorMessage)
        try await waitUntil { !model.isSwitchingTarget && model.selectedSession?.provider == .claude }
        XCTAssertEqual(try fixture.notes(fixture.b), "B's own notes")
        let document = try XCTUnwrap(fixture.service.projectHandoffMarkdown(sessionID: fixture.b.id))
        XCTAssertFalse(document.latestEntry.contains("A's secret edit"))
    }

    func testUnsavedNotesAreKeptWithinTheirCommitAndAcrossAFailedRead() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.a.id, notes: "Saved")
        selectSession(fixture.a.id, in: model)
        model.refreshSelectedEvents()
        model.memoryNotes = "Unsaved"
        model.refresh()
        XCTAssertEqual(model.memoryNotes, "Unsaved", "A refresh does not replace edits.")

        // Same repository and commit, whose read fails and then recovers.
        try fixture.breakReads(of: fixture.sameScope)
        selectSession(fixture.sameScope.id, in: model)
        XCTAssertTrue(model.memoryNotesAreLoaded)
        XCTAssertEqual(model.memoryNotes, "Unsaved")
        try fixture.repairReads(of: fixture.sameScope)
        model.refresh()
        XCTAssertEqual(model.memoryNotes, "Unsaved")

        // Another commit that cannot be read does not cost the edits either.
        try fixture.service.setSharedMemoryNotes(sessionID: fixture.b.id, notes: "B's own notes")
        try fixture.breakReads(of: fixture.b)
        selectSession(fixture.b.id, in: model)
        selectSession(fixture.a.id, in: model)
        XCTAssertTrue(model.memoryNotesAreLoaded)
        XCTAssertEqual(model.memoryNotes, "Unsaved")
        model.errorMessage = nil
        model.saveMemoryNotes()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try fixture.notes(fixture.sameScope), "Unsaved")
    }

    // MARK: Handoff drafts

    /// Answers draft requests when a test says so.
    @MainActor
    private final class DraftRequests {
        var answers: [CheckedContinuation<LocalHelperOutcome<LocalHelperHandoffDraft>, Error>] = []

        func ask() async throws -> LocalHelperOutcome<LocalHelperHandoffDraft> {
            try await withCheckedThrowingContinuation { answers.append($0) }
        }

        func answer(_ text: String) {
            let draft = LocalHelperHandoffDraft(done: text, next: "Next", prompt: "Prompt")
            answers.removeFirst().resume(returning: LocalHelperOutcome(draft: draft, fallbackReason: nil, preview: nil, usage: nil))
        }
    }

    private let waitingNote = "The local model's draft is ready. Your text stays until you choose whether to replace it."

    private func makeDraftFixture() async throws -> (Fixture, DraftRequests) {
        let fixture = try await makeFixture()
        let requests = DraftRequests()
        fixture.model.localHelper.requestHandoffDraft = { _, _, _ in try await requests.ask() }
        return (fixture, requests)
    }

    private func draft(_ text: String, for session: SessionRecord, _ fixture: Fixture, _ requests: DraftRequests, whileWaiting: () -> Void = {}) async throws {
        fixture.model.localHelper.draftHandoff(session: session)
        try await waitUntil { requests.answers.count == 1 }
        whileWaiting()
        requests.answer(text)
        try await waitUntil { !fixture.model.localHelper.isRunning(.handoffSummary) }
    }

    func testADraftThatArrivesInAnotherSessionIsOfferedOnReturn() async throws {
        let (fixture, requests) = try await makeDraftFixture()
        let model = fixture.model, helper = model.localHelper, a = fixture.a, b = fixture.b
        selectSession(a.id, in: model)
        model[continuation: a.id].done = "Mine"
        try await draft("Drafted", for: a, fixture, requests) { selectSession(b.id, in: model) }
        XCTAssertNil(helper.handoffQuestionSessionID, "The question is not asked over another session.")
        XCTAssertEqual(model[continuation: a.id].done, "Mine")
        XCTAssertEqual(helper.notes(.handoffSummary, for: a.id), [waitingNote])
        XCTAssertFalse(helper.hasWaitingHandoffDraft(for: b.id))

        selectSession(a.id, in: model)
        XCTAssertEqual(helper.handoffQuestionSessionID, a.id)
        // Leaving while the question is open keeps the draft; an answer that
        // arrives over the other session changes nothing.
        selectSession(b.id, in: model)
        XCTAssertNil(helper.handoffQuestionSessionID)
        helper.replaceHandoffText(for: a.id)
        helper.keepHandoffText(for: a.id)
        XCTAssertEqual(model[continuation: a.id].done, "Mine")
        XCTAssertEqual(model[continuation: b.id].done, "")

        selectSession(a.id, in: model)
        XCTAssertEqual(helper.handoffQuestionSessionID, a.id)
        helper.replaceHandoffText(for: a.id)
        XCTAssertEqual(model[continuation: a.id].done, "Drafted")
        XCTAssertFalse(helper.hasWaitingHandoffDraft(for: a.id))
        XCTAssertEqual(helper.notes(.handoffSummary, for: a.id), ["The fields hold the local model's draft. Read and edit them before you continue."])
    }

    func testAQuestionThatWentAwayCanBeAskedAgainAndKeepingTheTextDiscardsTheDraft() async throws {
        let (fixture, requests) = try await makeDraftFixture()
        let model = fixture.model, helper = model.localHelper, a = fixture.a
        selectSession(a.id, in: model)
        model[continuation: a.id].done = "Mine"
        try await draft("Drafted", for: a, fixture, requests)
        XCTAssertEqual(helper.handoffQuestionSessionID, a.id)
        // The window closes the question without an answer.
        helper.handoffQuestionSessionID = nil
        XCTAssertTrue(helper.hasWaitingHandoffDraft(for: a.id))
        helper.askAboutWaitingHandoffDraft()
        try await waitUntil { helper.handoffQuestionSessionID == a.id }

        helper.keepHandoffText(for: a.id)
        XCTAssertEqual(model[continuation: a.id].done, "Mine")
        XCTAssertFalse(helper.hasWaitingHandoffDraft(for: a.id))
        XCTAssertNil(helper.handoffQuestionSessionID)
        XCTAssertEqual(helper.notes(.handoffSummary, for: a.id), ["You kept your text, so the local model's draft was discarded."])
        selectSession(fixture.b.id, in: model)
        selectSession(a.id, in: model)
        XCTAssertNil(helper.handoffQuestionSessionID)
    }

    func testANewRequestReplacesTheWaitingDraft() async throws {
        let (fixture, requests) = try await makeDraftFixture()
        let model = fixture.model, helper = model.localHelper, a = fixture.a
        selectSession(a.id, in: model)
        model[continuation: a.id].done = "Mine"
        try await draft("First", for: a, fixture, requests)
        try await draft("Second", for: a, fixture, requests) {
            XCTAssertFalse(helper.hasWaitingHandoffDraft(for: a.id))
            XCTAssertNil(helper.handoffQuestionSessionID)
            // A second click while it is being written changes nothing.
            helper.draftHandoff(session: a)
        }
        helper.replaceHandoffText(for: a.id)
        XCTAssertEqual(model[continuation: a.id].done, "Second")
    }

    func testAFinishedQuickContinueDropsWaitingAndLateDrafts() async throws {
        for late in [false, true] {
            let (fixture, requests) = try await makeDraftFixture()
            let model = fixture.model, helper = model.localHelper, a = fixture.a
            model.requestedAccessMode = .readOnly
            selectSession(a.id, in: model)
            model[continuation: a.id].done = "Mine"
            model.continuationTargetProvider = .claude
            if late {
                try await draft("Drafted", for: a, fixture, requests) { model.quickContinueAndSwitch() }
            } else {
                try await draft("Drafted", for: a, fixture, requests)
                model.quickContinueAndSwitch()
            }
            XCTAssertNil(model.errorMessage)
            try await waitUntil { !model.isSwitchingTarget && model.selectedSession?.provider == .claude }
            selectSession(a.id, in: model)
            XCTAssertFalse(helper.hasWaitingHandoffDraft(for: a.id), "late: \(late)")
            XCTAssertNil(helper.handoffQuestionSessionID)
            XCTAssertEqual(model[continuation: a.id].done, "", "late: \(late)")
            XCTAssertEqual(helper.notes(.handoffSummary, for: a.id), [])
        }
    }

    func testRemovingTheSessionDropsItsDraft() async throws {
        let (fixture, requests) = try await makeDraftFixture()
        let model = fixture.model, helper = model.localHelper, a = fixture.a
        selectSession(a.id, in: model)
        model[continuation: a.id].done = "Mine"
        try await draft("Drafted", for: a, fixture, requests)
        model.reviewSessionRemoval(a.id)
        try await waitUntil { model.sessionRemovalPreview != nil }
        model.confirmSessionRemoval()
        try await waitUntil { !model.isRemovingSession }
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(helper.hasWaitingHandoffDraft(for: a.id))
        XCTAssertNil(helper.handoffQuestionSessionID)
        XCTAssertEqual(helper.notes(.handoffSummary, for: a.id), [])
    }

    func testTheNotesAboutADraftAreTranslated() {
        for note in [waitingNote, "You kept your text, so the local model's draft was discarded."] {
            XCTAssertNotEqual(AppLocalization.display(note, language: .traditionalChinese), note)
        }
    }
}
