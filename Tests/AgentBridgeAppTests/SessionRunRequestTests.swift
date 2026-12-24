import AgentBridgeCore
import Darwin
import XCTest
@testable import AgentBridgeApp

/// The unsent message of a conversation, or the "Run request" of a change run:
/// one text per session, cleared only by the run that sent it.
@MainActor
final class SessionRunRequestTests: XCTestCase {
    private struct Timeout: Error {}

    private struct Fixture {
        let model: AppModel
        let source: URL
        /// The stand-in `codex` answers once this file exists, and fails if it says "fail".
        let gate: URL

        @MainActor var drafts: ReviewDraftModel { model.changes.drafts }
        @MainActor func text(_ session: SessionRecord) -> String { drafts.draft(for: session.id).runRequest }
        func answer(succeeds: Bool) throws { try Data((succeeds ? "ok" : "fail").utf8).write(to: gate) }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while try !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func makeFixture() throws -> Fixture {
        let model = try makeTestAppModel()
        let service = try XCTUnwrap(model.service)
        model.changes.drafts.saveDelayNanoseconds = 0
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionRunRequestTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])
        let codex = service.store.rootURL.appendingPathComponent("codex")
        let gate = service.store.rootURL.appendingPathComponent("gate")
        try Data("""
        #!/bin/sh
        if [ "$*" = "login status" ]; then echo 'Logged in using ChatGPT'; exit 0; fi
        cat > /dev/null
        tries=0
        while [ ! -s '\(gate.path)' ] && [ $tries -lt 400 ]; do sleep 0.05; tries=$((tries + 1)); done
        if [ "$(cat '\(gate.path)')" = "fail" ]; then exit 3; fi
        echo '{"type":"thread.started","thread_id":"3b12f1df-5232-4804-897e-917bf397618a"}'
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"answer"}}'
        echo '{"type":"turn.completed"}'
        """.utf8).write(to: codex)
        XCTAssertEqual(chmod(codex.path, 0o700), 0)
        var settings = try service.settings()
        settings.codexBinaryPath = codex.path
        settings.usageMode = .subscription
        try service.saveSettings(settings)
        return Fixture(model: model, source: source, gate: gate)
    }

    private func session(_ fixture: Fixture, _ access: AccessMode = .readOnly, provider: AgentProvider = .codex) async throws -> SessionRecord {
        let service = try XCTUnwrap(fixture.model.service)
        let session = try await service.createSession(sourcePath: fixture.source.path, provider: provider, accessMode: access)
        if access == .isolatedChanges {
            let plan = try service.createChangePlan(sessionID: session.id, title: "Update", summary: "Edit it.", steps: ["Edit."])
            _ = try service.approveChangePlan(sessionID: session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
        }
        fixture.model.refresh()
        return session
    }

    /// Starts the selected session's run and waits for its end.
    private func run(_ fixture: Fixture, _ access: AccessMode, succeeds: Bool, whileRunning: () -> Void) async throws {
        if access == .readOnly { fixture.model.runPrompt() } else { fixture.model.runApprovedChanges() }
        XCTAssertTrue(fixture.model.isRunning, fixture.model.errorMessage ?? "")
        whileRunning()
        try fixture.answer(succeeds: succeeds)
        try await waitUntil { !fixture.model.isRunning }
        try FileManager.default.removeItem(at: fixture.gate)
        XCTAssertEqual(fixture.model.errorMessage == nil, succeeds, fixture.model.errorMessage ?? "")
    }

    // MARK: Runs

    func testTextWrittenForOneSessionIsNotShownOrSentInAnother() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture), b = try await session(fixture, .isolatedChanges)
        selectSession(a.id, in: fixture.model)
        fixture.drafts.draft(for: a.id).runRequest = "Only for A"
        XCTAssertTrue(fixture.model.runRequestIsCurrent("Only for A", sessionID: a.id))
        XCTAssertFalse(fixture.model.runRequestIsCurrent("Only for", sessionID: a.id))
        selectSession(b.id, in: fixture.model)
        XCTAssertEqual(fixture.text(b), "")
        // A context check made for A no longer lets anything be sent.
        XCTAssertFalse(fixture.model.runRequestIsCurrent("Only for A", sessionID: a.id))
        fixture.model.runApprovedChanges()
        XCTAssertEqual(fixture.model.errorMessage, "Enter the change request for the assistant.")
        XCTAssertFalse(fixture.model.isRunning)
        XCTAssertEqual(fixture.text(a), "Only for A")
    }

    func testAFinishedRunClearsOnlyTheTextItSent() async throws {
        for access in [AccessMode.readOnly, .isolatedChanges] {
            let fixture = try makeFixture()
            let a = try await session(fixture, access), b = try await session(fixture)
            selectSession(a.id, in: fixture.model)
            fixture.drafts.draft(for: a.id).runRequest = "Sent from A"
            try await run(fixture, access, succeeds: true) {
                selectSession(b.id, in: fixture.model)
                fixture.drafts.draft(for: b.id).runRequest = "Typed in B"
            }
            XCTAssertEqual(fixture.text(a), "", "\(access)")
            XCTAssertEqual(fixture.text(b), "Typed in B", "\(access)")
            fixture.drafts.saveNowAndWait()
            XCTAssertEqual(try fixture.model.service?.reviewDraft(sessionID: a.id).draft.runRequest, "")
        }
    }

    func testAnEditDuringTheRunIsKept() async throws {
        for access in [AccessMode.readOnly, .isolatedChanges] {
            let fixture = try makeFixture()
            let a = try await session(fixture, access)
            selectSession(a.id, in: fixture.model)
            fixture.drafts.draft(for: a.id).runRequest = "Sent"
            try await run(fixture, access, succeeds: true) {
                fixture.drafts.draft(for: a.id).runRequest = "Sent, and the next one"
            }
            XCTAssertEqual(fixture.text(a), "Sent, and the next one", "\(access)")
        }
    }

    func testAFailedRunKeepsTheText() async throws {
        for access in [AccessMode.readOnly, .isolatedChanges] {
            let fixture = try makeFixture()
            let a = try await session(fixture, access)
            selectSession(a.id, in: fixture.model)
            fixture.drafts.draft(for: a.id).runRequest = "Try this"
            try await run(fixture, access, succeeds: false) {}
            XCTAssertEqual(fixture.text(a), "Try this", "\(access)")
        }
    }

    // MARK: Storage

    func testTheTextComesBackAfterARestartUnsentAndGoesWithTheSession() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        fixture.drafts.draft(for: a.id).prefillRunRequest("From a handoff", isHandoff: true)
        fixture.drafts.saveNowAndWait()

        let store = try XCTUnwrap(fixture.model.service?.store)
        let restarted = AppModel(store: store, service: try BridgeService(store: store))
        restarted.refresh()
        selectSession(a.id, in: restarted)
        let loaded = restarted.changes.drafts.draft(for: a.id)
        XCTAssertEqual(loaded.runRequest, "From a handoff")
        XCTAssertTrue(loaded.isUnreviewedHandoff, "The warning still applies after a restart.")
        XCTAssertFalse(restarted.isRunning)
        XCTAssertFalse(try XCTUnwrap(restarted.service).events(sessionID: a.id).contains { $0.message.contains("From a handoff") })

        let file = store.rootURL.appendingPathComponent("review-drafts/\(a.id.uuidString.lowercased()).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        fixture.model.reviewSessionRemoval(a.id)
        try await waitUntil { fixture.model.sessionRemovalPreview != nil }
        fixture.model.confirmSessionRemoval()
        try await waitUntil { !fixture.model.isRemovingSession }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(fixture.text(a), "")
    }

    // MARK: Prefill

    func testAHandoffPromptGoesToItsTargetAndKeepsTextThatIsThere() async throws {
        let fixture = try makeFixture()
        let model = fixture.model
        let source = try await session(fixture), target = try await session(fixture, provider: .claude)
        model.requestedAccessMode = .readOnly
        for profile in model.accountProfiles[.claude] ?? [] {
            try XCTUnwrap(model.service).setAccountSharedMemoryAllowed(id: profile.id, allowed: true)
        }
        model.refresh()
        fixture.drafts.draft(for: source.id).runRequest = "Unsent in the source"

        func handOff() async throws {
            selectSession(source.id, in: model)
            model.continuationTargetProvider = .claude
            model[continuation: source.id].prompt = "Continue here."
            model.quickContinueAndSwitch()
            try await waitUntil { !model.isSwitchingTarget && model.selectedSessionID == target.id }
            XCTAssertNil(model.errorMessage)
        }
        try await handOff()
        let draft = fixture.drafts.draft(for: target.id)
        XCTAssertEqual(draft.runRequest, "Continue here.")
        XCTAssertTrue(draft.isUnreviewedHandoff)
        // The source keeps its own text, and neither its edits nor its flag touch the other.
        XCTAssertEqual(fixture.text(source), "Unsent in the source")
        XCTAssertFalse(fixture.drafts.draft(for: source.id).isUnreviewedHandoff)
        fixture.drafts.draft(for: source.id).runRequest = "Edited in the source"
        XCTAssertTrue(draft.isUnreviewedHandoff)

        // Clearing the memory from the source leaves the target's text alone.
        selectSession(source.id, in: model)
        model.clearSharedMemory()
        XCTAssertEqual(draft.runRequest, "Continue here.")
        XCTAssertTrue(draft.isUnreviewedHandoff)

        draft.runRequest = "Mine"
        XCTAssertFalse(draft.isUnreviewedHandoff)
        try await handOff()
        XCTAssertEqual(draft.runRequest, "Mine")
        XCTAssertFalse(draft.isUnreviewedHandoff)
    }

    func testClearingTheMemoryClearsTheHandoffPromptOfThatSession() async throws {
        let fixture = try makeFixture()
        let model = fixture.model
        let source = try await session(fixture), target = try await session(fixture, provider: .claude)
        model.requestedAccessMode = .readOnly
        selectSession(source.id, in: model)
        model.continuationTargetProvider = .claude
        model[continuation: source.id].prompt = "Continue here."
        model.quickContinueAndSwitch()
        try await waitUntil { !model.isSwitchingTarget && model.selectedSessionID == target.id }
        XCTAssertEqual(fixture.text(target), "Continue here.")
        model.clearSharedMemory()
        XCTAssertEqual(fixture.text(target), "")
        XCTAssertFalse(fixture.drafts.draft(for: target.id).isUnreviewedHandoff)
    }
}
