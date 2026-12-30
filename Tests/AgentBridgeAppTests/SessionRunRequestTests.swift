import AgentBridgeCore
import AppKit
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

    // MARK: Images

    private func image() throws -> PendingImageAttachment {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return PendingImageAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), thumbnail: NSImage())
    }

    func testImagesStayWithTheirSessionAndOutOfTheStoredDraft() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture), b = try await session(fixture, .isolatedChanges)
        selectSession(a.id, in: fixture.model)
        let picture = try image()
        fixture.model.addProjectImages([picture], to: .run, sessionID: a.id)
        fixture.drafts.draft(for: a.id).runRequest = "Look"
        selectSession(b.id, in: fixture.model)
        XCTAssertTrue(fixture.drafts.draft(for: b.id).runImages.isEmpty)
        XCTAssertNil(fixture.model.projectPrompt(for: b.id))
        fixture.model.addProjectImages([try image()], to: .plan, sessionID: b.id)
        XCTAssertTrue(fixture.drafts.draft(for: b.id).runImages.isEmpty, "Each text has its own images.")
        selectSession(a.id, in: fixture.model)
        XCTAssertEqual(fixture.drafts.draft(for: a.id).runImages, [picture])

        fixture.drafts.saveNowAndWait()
        let store = try XCTUnwrap(fixture.model.service?.store)
        let file = store.rootURL.appendingPathComponent("review-drafts/\(a.id.uuidString.lowercased()).json")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(picture.data.base64EncodedString().prefix(40)))

        fixture.model.addProjectImages(try (0..<4).map { _ in try image() }, to: .run, sessionID: a.id)
        XCTAssertEqual(fixture.drafts.draft(for: a.id).runImages.count, 4)
        XCTAssertNotNil(fixture.model.errorMessage)
        fixture.drafts.draft(for: a.id).removeImages([picture.id], from: .run)
        XCTAssertFalse(fixture.drafts.draft(for: a.id).runImages.contains(picture))
    }

    func testAFailedRunKeepsImagesAndAFinishedOneClearsOnlyThoseItSent() async throws {
        for access in [AccessMode.readOnly, .isolatedChanges] {
            let fixture = try makeFixture()
            let a = try await session(fixture, access), b = try await session(fixture)
            selectSession(a.id, in: fixture.model)
            let sent = try image(), added = try image(), other = try image()
            let draft = fixture.drafts.draft(for: a.id)
            draft.runRequest = "Match this"
            fixture.model.addProjectImages([sent], to: .run, sessionID: a.id)
            try await run(fixture, access, succeeds: false) {}
            XCTAssertEqual(draft.runImages, [sent], "\(access)")

            if access == .isolatedChanges {
                // The diff loads again after a run, and holds the session meanwhile.
                try await waitUntil { fixture.model.changeDiffLoadsInFlight.isEmpty }
                let service = try XCTUnwrap(fixture.model.service), plan = try XCTUnwrap(fixture.model.selectedSession?.changePlan)
                _ = try service.approveChangePlan(sessionID: a.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
                fixture.model.refresh()
            }
            fixture.model.errorMessage = nil
            try await run(fixture, access, succeeds: true) {
                fixture.model.addProjectImages([added], to: .run, sessionID: a.id)
                selectSession(b.id, in: fixture.model)
                fixture.model.addProjectImages([other], to: .run, sessionID: b.id)
            }
            XCTAssertEqual(draft.runImages, [added], "\(access)")
            XCTAssertEqual(fixture.drafts.draft(for: b.id).runImages, [other], "\(access)")
        }
    }

    func testImagesOfADraftedPlanAreOfferedToItsRunOnce() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture, .isolatedChanges)
        let draft = fixture.drafts.draft(for: a.id)
        let own = try (0..<3).map { _ in try image() }, planned = try (0..<2).map { _ in try image() }
        draft.addImages(own, to: .run)
        draft.addImages(planned, to: .plan)
        XCTAssertFalse(draft.carryImagesToRun(draft.requestImages), "Only one more fits.")
        XCTAssertEqual(draft.runImages, own + [planned[0]])
        draft.removeImages(Set(own.map(\.id)), from: .run)
        XCTAssertTrue(draft.carryImagesToRun(draft.requestImages))
        XCTAssertEqual(draft.runImages, planned)
        XCTAssertEqual(draft.requestImages, planned, "The plan request keeps them with its text.")
    }

    func testDraftingAPlanCarriesItsImagesToTheRunRequestOnlyWhenItSucceeds() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture, .isolatedChanges), b = try await session(fixture)
        selectSession(a.id, in: fixture.model)
        let picture = try image()
        let draft = fixture.drafts.draft(for: a.id)
        draft.requestText = "Match this"
        fixture.model.addProjectImages([picture], to: .plan, sessionID: a.id)
        // "answer" is not a plan, so this draft fails.
        fixture.model.draftChangePlan()
        try fixture.answer(succeeds: true)
        try await waitUntil { !fixture.model.isRunning }
        XCTAssertNotNil(fixture.model.errorMessage)
        XCTAssertEqual(draft.requestImages, [picture])
        XCTAssertTrue(draft.runImages.isEmpty)

        let codex = try XCTUnwrap(fixture.model.service).store.rootURL.appendingPathComponent("codex")
        let script = try String(contentsOf: codex, encoding: .utf8)
        try Data(script.replacingOccurrences(
            of: #""text":"answer""#, with: #""text":"{\"title\":\"T\",\"summary\":\"S\",\"steps\":[\"One\"]}""#
        ).utf8).write(to: codex)
        fixture.model.errorMessage = nil
        fixture.model.draftChangePlan()
        selectSession(b.id, in: fixture.model)
        try await waitUntil { !fixture.model.isRunning }
        XCTAssertNil(fixture.model.errorMessage)
        XCTAssertEqual(draft.runImages, [picture])
        XCTAssertTrue(fixture.drafts.draft(for: b.id).runImages.isEmpty)
        XCTAssertNil(fixture.model.sessions.first { $0.id == a.id }?.lastChangeRunAt, "Nothing was run.")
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

    private func quickContinue(_ source: SessionRecord, to provider: AgentProvider, _ fixture: Fixture) async throws -> SessionRecord {
        let model = fixture.model
        selectSession(source.id, in: model)
        model.continuationTargetProvider = provider
        model[continuation: source.id].prompt = "Continue here."
        model.quickContinueAndSwitch()
        try await waitUntil { !model.isSwitchingTarget && model.selectedSession?.provider == provider }
        XCTAssertNil(model.errorMessage)
        return try XCTUnwrap(model.selectedSession)
    }

    func testAQuickContinueKeepsTheAccessMode() async throws {
        let cases: [(AccessMode, AgentProvider, AccessMode)] = [
            (.readOnly, .claude, .readOnly), (.isolatedChanges, .claude, .isolatedChanges),
            (.interactiveManualApproval, .claude, .interactiveManualApproval),
            (.readOnly, .local, .readOnly), (.isolatedChanges, .local, .isolatedChanges), (.interactiveManualApproval, .local, .readOnly)
        ]
        for (mode, provider, expected) in cases {
            let fixture = try makeFixture()
            // Something else than the source has.
            let requested: AccessMode = mode == .readOnly ? .interactiveManualApproval : .readOnly
            fixture.model.setRequestedAccessMode(requested)
            let source = try await session(fixture, mode)
            let target = try await quickContinue(source, to: provider, fixture)
            XCTAssertEqual(target.policy.accessMode, expected, "\(mode) to \(provider)")
            XCTAssertEqual(target.snapshotCommit, source.snapshotCommit)
            let draft = fixture.drafts.draft(for: target.id)
            XCTAssertEqual(draft.runRequest, expected == .interactiveManualApproval ? "" : "Continue here.", "\(mode) to \(provider)")
            XCTAssertEqual(draft.isUnreviewedHandoff, expected != .interactiveManualApproval)
            if provider == .claude { XCTAssertEqual(fixture.model.requestedAccessMode, requested) }
        }
    }

    func testAContinuedChangesSessionStartsWithoutThePlanAndFilesOfItsSource() async throws {
        let fixture = try makeFixture()
        let model = fixture.model
        let source = try await session(fixture, .isolatedChanges)
        XCTAssertNotNil(model.sessions.first { $0.id == source.id }?.approvedChangePlanDigest)
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: source.workspacePath).appendingPathComponent("source.txt"))

        let target = try await quickContinue(source, to: .claude, fixture)
        XCTAssertNil(target.changePlan)
        XCTAssertNil(target.approvedChangePlanDigest)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: target.workspacePath).appendingPathComponent("source.txt"), encoding: .utf8), "original\n")
        model.runApprovedChanges()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.errorMessage, "Save and explicitly approve the current work plan first.")
        model.errorMessage = nil

        // The next time the same session is used, and its text is kept.
        fixture.drafts.draft(for: target.id).runRequest = "Mine"
        let again = try await quickContinue(source, to: .claude, fixture)
        XCTAssertEqual(again.id, target.id)
        XCTAssertEqual(fixture.text(again), "Mine")
        XCTAssertFalse(fixture.drafts.draft(for: again.id).isUnreviewedHandoff)
    }

    func testAPIModeDecidesTheModeAfterTheSwitch() async throws {
        let fixture = try makeFixture()
        let model = fixture.model
        let codex = try await session(fixture, .isolatedChanges), claude = try await session(fixture, .isolatedChanges, provider: .claude)
        func useClaudeAPI() throws {
            model.settings.defaultProvider = .claude
            model.settings.usageMode = .api
            try model.persistSettings {
                $0.defaultProvider = .claude
                $0.usageMode = .api
            }
        }
        try useClaudeAPI()
        let paid = try await quickContinue(codex, to: .claude, fixture)
        XCTAssertEqual(paid.policy.accessMode, .readOnly)
        // Codex has no API mode, so the switch goes back to the subscription.
        try useClaudeAPI()
        let subscription = try await quickContinue(claude, to: .codex, fixture)
        XCTAssertEqual(model.settings.usageMode, .subscription)
        XCTAssertEqual(subscription.id, codex.id)
    }

    func testAProviderSwitchInTheSidebarStillUsesTheNewSessionMode() async throws {
        let fixture = try makeFixture()
        let model = fixture.model
        let source = try await session(fixture)
        selectSession(source.id, in: model)
        model.selectDefaultProvider(.claude)
        try await waitUntil { !model.isSwitchingTarget && model.selectedSession?.provider == .claude }
        XCTAssertEqual(model.selectedSession?.policy.accessMode, .interactiveManualApproval)
        let target = try XCTUnwrap(model.selectedSession)
        XCTAssertEqual(fixture.text(target), "")
    }

    func testClearingTheMemoryClearsTheHandoffPromptOfThatSession() async throws {
        let fixture = try makeFixture()
        let model = fixture.model
        let source = try await session(fixture), target = try await session(fixture, provider: .claude)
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
