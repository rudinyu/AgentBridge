import AgentBridgeCore
import AppKit
import Darwin
import XCTest
@testable import AgentBridgeApp

/// A request that failed on a usage limit is sent once more after the reset, and
/// only when the user asked. The clock is the test's, and a stand-in `codex`
/// counts what reaches it.
@MainActor
final class UsageLimitContinuationTests: XCTestCase {
    private struct Timeout: Error {}

    private final class Clock: @unchecked Sendable {
        final class Alarm {
            let date: Date
            let action: @MainActor @Sendable () -> Void
            init(_ date: Date, _ action: @escaping @MainActor @Sendable () -> Void) { (self.date, self.action) = (date, action) }
        }
        private struct Reference { weak var alarm: Alarm? }

        var now = Date()
        private var alarms: [Reference] = []
        var waiting: [Date] { alarms.compactMap(\.alarm?.date) }

        var closures: WallClock {
            WallClock(now: { self.now }, schedule: { date, action in
                let alarm = Alarm(date, action)
                self.alarms.append(Reference(alarm: alarm))
                return alarm
            })
        }

        @MainActor
        func advance(to date: Date) {
            now = date
            while let due = alarms.compactMap(\.alarm).first(where: { $0.date <= now }) {
                alarms.removeAll { $0.alarm === due || $0.alarm == nil }
                due.action()
            }
        }
    }

    private struct Fixture {
        let model: AppModel
        let clock: Clock
        let line: UsageLimitContinuationLine
        let root: URL
        let source: URL
        /// When the stand-in says the limit resets.
        let reset: Date

        @MainActor var continuations: UsageLimitContinuationModel { model.usageLimits.continuations }
        @MainActor func draft(_ session: SessionRecord) -> SessionReviewDraft { model.changes.drafts.draft(for: session.id) }
        var due: Date { reset.addingTimeInterval(UsageLimitContinuationModel.margin) }

        /// "limit", "ok", "plan" or "hold", which waits for another word.
        func answer(_ word: String) throws {
            try Data(word.utf8).write(to: root.appendingPathComponent("answer"), options: .atomic)
        }

        /// Prompt and arguments of every request that reached the provider.
        func requests() -> [String] {
            let folder = root.appendingPathComponent("requests")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.filter { $0.hasSuffix(".done") }.sorted().compactMap {
                try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)
            }
        }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while try !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Gives something that must not be sent the time to be sent by mistake.
    private func settle() async throws { try await Task.sleep(nanoseconds: 200_000_000) }

    private func makeFixture() throws -> Fixture {
        let service = try XCTUnwrap(makeTestAppModel().service)
        let root = service.store.rootURL
        let clock = Clock(), line = UsageLimitContinuationLine()
        let model = AppModel(store: service.store, service: service, continuations: UsageLimitContinuationModel(clock: clock.closures, line: line))
        model.changes.drafts.saveDelayNanoseconds = 0
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("Continuation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("requests"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])

        let reset = Date(timeIntervalSince1970: ((Date().timeIntervalSince1970 / 60).rounded(.down) + 120) * 60)
        let words = DateFormatter()
        words.locale = Locale(identifier: "en_US_POSIX")
        words.dateFormat = "MMM d, yyyy h:mm a"
        let codex = root.appendingPathComponent("codex")
        try Data("""
        #!/bin/sh
        if [ "$*" = "login status" ]; then echo 'Logged in using ChatGPT'; exit 0; fi
        cd '\(root.path)'
        n="$(date +%s)-$$"
        { echo "arguments: $*"; cat; } > "requests/$n"
        mv "requests/$n" "requests/$n.done"
        while [ "$(cat answer)" = hold ]; do sleep 0.05; done
        case "$(cat answer)" in
        limit) echo "ERROR: You've hit your usage limit. Try again at \(words.string(from: reset))." >&2; exit 1;;
        plan) text='{\\"title\\":\\"T\\",\\"summary\\":\\"S\\",\\"steps\\":[\\"One\\"]}';;
        *) text=answer;;
        esac
        echo '{"type":"thread.started","thread_id":"3b12f1df-5232-4804-897e-917bf397618a"}'
        printf '%s\\n' "{\\"type\\":\\"item.completed\\",\\"item\\":{\\"type\\":\\"agent_message\\",\\"text\\":\\"$text\\"}}"
        echo '{"type":"turn.completed"}'
        """.utf8).write(to: codex)
        XCTAssertEqual(chmod(codex.path, 0o700), 0)
        var settings = try service.settings()
        settings.codexBinaryPath = codex.path
        settings.usageMode = .subscription
        try service.saveSettings(settings)
        model.refresh()
        let fixture = Fixture(model: model, clock: clock, line: line, root: root, source: source, reset: reset)
        try fixture.answer("limit")
        return fixture
    }

    private func session(_ fixture: Fixture, _ access: AccessMode = .readOnly) async throws -> SessionRecord {
        let session = try await XCTUnwrap(fixture.model.service).createSession(sourcePath: fixture.source.path, provider: .codex, accessMode: access)
        fixture.model.refresh()
        return session
    }

    private func image() throws -> PendingImageAttachment {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return PendingImageAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), thumbnail: NSImage())
    }

    /// Sends a message that fails on the limit, with the session's note on screen.
    private func fail(_ session: SessionRecord, _ text: String = "Look at this", in fixture: Fixture) async throws {
        selectSession(session.id, in: fixture.model)
        fixture.model.usageLimits.visibleTarget = .session(session.id)
        fixture.draft(session).runRequest = text
        fixture.model.runPrompt()
        XCTAssertTrue(fixture.model.isRunning, fixture.model.errorMessage ?? "")
        try await waitUntil { !fixture.model.isRunning }
        XCTAssertNotNil(fixture.model.usageLimits.notice(for: session), fixture.model.errorMessage ?? "")
    }

    private func askToContinue(_ session: SessionRecord, in fixture: Fixture) throws {
        let notice = try XCTUnwrap(fixture.model.usageLimits.notice(for: session))
        XCTAssertEqual(fixture.continuations.offeredDate(for: .session(session.id), notice: notice), fixture.due)
        fixture.continuations.schedule(.session(session.id), notice: notice)
        XCTAssertEqual(fixture.continuations.pending[.session(session.id)]?.date, fixture.due)
    }

    private func kinds(_ id: UUID, in fixture: Fixture) throws -> [String] {
        try XCTUnwrap(fixture.model.service).events(sessionID: id).map(\.kind).filter { $0.hasPrefix("usage.continuation.") }
    }

    // MARK: Sending

    func testNothingIsSentWithoutAClick() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        XCTAssertTrue(fixture.continuations.pending.isEmpty)
        XCTAssertTrue(fixture.clock.waiting.isEmpty, "No timer runs until the user asks.")
        fixture.clock.advance(to: fixture.due.addingTimeInterval(60))
        try await settle()
        XCTAssertEqual(fixture.requests().count, 1)
        let notice = try XCTUnwrap(fixture.model.usageLimits.notice(for: a))
        XCTAssertNil(fixture.continuations.offeredDate(for: .session(a.id), notice: notice), "The reset has passed.")
    }

    func testTheSameRequestIsSentOnceAndNewerTextStays() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture), other = try await session(fixture)
        let picture = try image(), later = try image()
        fixture.draft(a).addImages([picture], to: .run)
        try await fail(a, "Private words", in: fixture)
        try askToContinue(a, in: fixture)
        fixture.model.usageLimits.dismiss(.session(a.id))
        XCTAssertNotNil(fixture.continuations.pending[.session(a.id)], "Dismissing the notice hides nothing that will be sent.")

        fixture.draft(a).runRequest = "Typed since"
        fixture.draft(a).removeImages([picture.id], from: .run)
        fixture.draft(a).addImages([later], to: .run)
        selectSession(other.id, in: fixture.model)
        try fixture.answer("ok")
        fixture.clock.advance(to: fixture.reset)
        try await settle()
        XCTAssertEqual(fixture.requests().count, 1, "The margin has not passed.")
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.requests().count == 2 && !fixture.model.isRunning }

        let sent = try XCTUnwrap(fixture.requests().last)
        XCTAssertTrue(sent.contains("Private words"), sent)
        XCTAssertFalse(sent.contains("Typed since"))
        XCTAssertEqual(sent.components(separatedBy: "--image").count, fixture.requests()[0].components(separatedBy: "--image").count)
        XCTAssertTrue(sent.contains("--image"), "The image goes along although it left the composer.")
        XCTAssertEqual(fixture.draft(a).runRequest, "Typed since")
        XCTAssertEqual(fixture.draft(a).runImages, [later])
        XCTAssertEqual(fixture.model.selectedSessionID, other.id)
        XCTAssertNil(fixture.model.usageLimits.notice(for: a))

        for _ in 0..<3 { fixture.model.refresh() }
        fixture.clock.advance(to: fixture.due.addingTimeInterval(86_400))
        try await settle()
        XCTAssertEqual(fixture.requests().count, 2)
        XCTAssertEqual(try kinds(a.id, in: fixture), ["usage.continuation.scheduled", "usage.continuation.sent"])
        let events = try XCTUnwrap(fixture.model.service).events(sessionID: a.id)
        XCTAssertFalse(events.contains { $0.kind.hasPrefix("usage.continuation") && $0.message.contains("Private") })
    }

    func testAFinishedOneClearsTheTextItSent() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        try fixture.answer("ok")
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.requests().count == 2 && !fixture.model.isRunning }
        XCTAssertEqual(fixture.draft(a).runRequest, "")
    }

    func testAnotherLimitNeedsAnotherClick() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.requests().count == 2 && !fixture.model.isRunning }
        XCTAssertNotNil(fixture.model.usageLimits.notice(for: a))
        XCTAssertTrue(fixture.continuations.pending.isEmpty)
        XCTAssertEqual(fixture.draft(a).runRequest, "Look at this")
        // The stand-in repeats the old time; seen from before it, the offer is back.
        fixture.clock.now = Date()
        XCTAssertNotNil(fixture.continuations.offeredDate(for: .session(a.id), notice: try XCTUnwrap(fixture.model.usageLimits.notice(for: a))))
        fixture.clock.advance(to: fixture.due.addingTimeInterval(600))
        try await settle()
        XCTAssertEqual(fixture.requests().count, 2)
    }

    func testSleepingPastTheTimeSendsOnceAfterWaking() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        try fixture.answer("ok")
        let woke = fixture.due.addingTimeInterval(3 * 3_600)
        fixture.clock.advance(to: woke)
        try await settle()
        XCTAssertEqual(fixture.requests().count, 1, "The network gets a moment first.")
        XCTAssertEqual(fixture.clock.waiting, [woke.addingTimeInterval(UsageLimitContinuationModel.delayAfterSleep)])
        fixture.clock.advance(to: woke.addingTimeInterval(UsageLimitContinuationModel.delayAfterSleep))
        try await waitUntil { fixture.requests().count == 2 && !fixture.model.isRunning }
    }

    func testTheSystemClockCallsBackAndLettingGoCancels() async throws {
        var called = 0
        var kept: AnyObject? = WallClock.system.schedule(Date().addingTimeInterval(0.5)) { called += 1 }
        var dropped: AnyObject? = WallClock.system.schedule(Date().addingTimeInterval(0.5)) { called += 100 }
        XCTAssertNotNil(dropped)
        dropped = nil
        try await waitUntil { called > 0 }
        try await settle()
        XCTAssertEqual(called, 1)
        XCTAssertNotNil(kept)
        kept = nil
    }

    // MARK: Several

    func testRequestsOfOneAccountAreSentOneAfterAnother() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture), b = try await session(fixture)
        for session in [a, b] {
            try await fail(session, in: fixture)
            try askToContinue(session, in: fixture)
        }
        try fixture.answer("hold")
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.requests().count == 3 }
        try await settle()
        XCTAssertEqual(fixture.requests().count, 3, "The second waits for the first.")
        XCTAssertEqual(fixture.continuations.pending.values.map(\.isInLine), [true])
        try fixture.answer("ok")
        try await waitUntil { fixture.requests().count == 4 && !fixture.model.isRunning }
        XCTAssertTrue(fixture.continuations.pending.isEmpty)
    }

    func testTheOthersStopWhenTheFirstHitsTheLimitAgain() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture), b = try await session(fixture)
        for session in [a, b] {
            try await fail(session, in: fixture)
            try askToContinue(session, in: fixture)
        }
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.continuations.pending.isEmpty && !fixture.model.isRunning }
        try await settle()
        XCTAssertEqual(fixture.requests().count, 3)
        XCTAssertEqual(Array(fixture.continuations.cancellations.values), [.limitedAgain])
    }

    func testTheLineIsSharedByWindowsAndPassesOn() async throws {
        let line = UsageLimitContinuationLine(), account = UUID()
        var order: [Int] = []
        await line.enter(account)
        let second = Task { await line.enter(account); order.append(2); line.leave(account) }
        await line.enter(UUID())
        try await settle()
        XCTAssertEqual(order, [])
        order.append(1)
        line.leave(account)
        await second.value
        XCTAssertEqual(order, [1, 2])
        await line.enter(account)
    }

    // MARK: Cancelling

    private func assertCancelled(
        _ reason: UsageLimitContinuationCancellation, line: UInt = #line,
        when change: (Fixture, SessionRecord) async throws -> Void
    ) async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        try fixture.answer("ok")
        try await change(fixture, a)
        let count = fixture.requests().count
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.continuations.pending.isEmpty }
        try await settle()
        XCTAssertEqual(fixture.requests().count, count, "Nothing is sent.", line: line)
        XCTAssertEqual(fixture.continuations.cancellations[.session(a.id)], reason, line: line)
        XCTAssertEqual(try kinds(a.id, in: fixture), ["usage.continuation.scheduled", "usage.continuation.cancelled"], line: line)
        XCTAssertEqual(fixture.draft(a).runRequest.isEmpty, reason == .changedSince, "The text stays in the composer.", line: line)
    }

    func testItIsCancelledWhenSomethingElseWasSent() async throws {
        try await assertCancelled(.changedSince) { fixture, a in
            fixture.draft(a).runRequest = "By hand"
            fixture.model.runPrompt()
            XCTAssertTrue(fixture.continuations.pending.isEmpty, "At once, not when it is due.")
            try await waitUntil { !fixture.model.isRunning }
        }
    }

    func testItIsCancelledWhenAnotherWindowChangedTheSession() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        try fixture.answer("ok")
        _ = try await XCTUnwrap(fixture.model.service).runReadOnly(sessionID: a.id, prompt: "From the CLI")
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.continuations.pending.isEmpty }
        try await settle()
        XCTAssertEqual(fixture.requests().count, 2)
        XCTAssertEqual(fixture.continuations.cancellations[.session(a.id)], .changedSince)
    }

    func testItIsCancelledInAPIMode() async throws {
        try await assertCancelled(.apiMode) { fixture, _ in
            // As the CLI does it; the window has not read it yet.
            try XCTUnwrap(fixture.model.service).updateSettings { $0.usageMode = .api }
        }
    }

    func testItIsCancelledWhenAnotherAccountIsSelected() async throws {
        try await assertCancelled(.targetChanged) { fixture, _ in
            let service = try XCTUnwrap(fixture.model.service)
            let other = try service.createAccountProfile(name: "Other", provider: .codex)
            try service.selectAccountProfile(id: other.id, provider: .codex)
        }
    }

    func testItIsCancelledWithoutItsWorkspace() async throws {
        try await assertCancelled(.workspaceGone) { _, a in try FileManager.default.removeItem(atPath: a.workspacePath) }
    }

    func testItIsCancelledWhileTheSessionIsBusy() async throws {
        try await assertCancelled(.busy) { fixture, a in XCTAssertTrue(fixture.model.beginSessionAction(on: a.id)) }
    }

    func testItIsCancelledWhileATerminalIsOpen() async throws {
        try await assertCancelled(.terminalOpen) { fixture, _ in fixture.model.terminal.terminalRunning = true }
    }

    func testItIsCancelledDuringAnAutonomousWorkflow() async throws {
        try await assertCancelled(.autonomousWorkflow) { fixture, _ in fixture.model.isPreparingAutonomousRun = true }
    }

    func testItIsCancelledWhileTheAppIsBusy() async throws {
        try await assertCancelled(.appBusy) { fixture, _ in fixture.model.isSwitchingTarget = true }
    }

    func testItIsCancelledWhileThreeTasksAreRunning() async throws {
        var others: Fixture?
        try await assertCancelled(.runLimit) { fixture, a in
            others = fixture
            try fixture.answer("hold")
            for _ in 1...3 {
                let other = try await session(fixture)
                selectSession(other.id, in: fixture.model)
                fixture.draft(other).runRequest = "Another"
                fixture.model.runPrompt()
            }
            XCTAssertEqual(fixture.model.runningTaskCount, 3, fixture.model.errorMessage ?? "")
            try await waitUntil { fixture.requests().count == 4 }
            selectSession(a.id, in: fixture.model)
        }
        try others?.answer("ok")
        try await waitUntil { others?.model.runningTaskCount == 0 }
    }

    func testClosingTheWindowCancelsIt() async throws {
        try await assertCancelled(.windowClosed) { fixture, _ in
            fixture.continuations.windowClosed()
            XCTAssertTrue(fixture.clock.waiting.isEmpty)
        }
    }

    func testOneWithoutItsRequestIsCancelledAndTheOthersAreStillSent() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture), b = try await session(fixture)
        for session in [a, b] {
            try await fail(session, in: fixture)
            try askToContinue(session, in: fixture)
        }
        // Another failure in the meantime, which is not a limit, replaces the kept request.
        fixture.continuations.requestFailed(
            .message(typed: "", prompt: "", images: []), target: .session(a.id), error: AgentBridgeError.processTimedOut
        )
        XCTAssertNotNil(fixture.continuations.pending[.session(a.id)])
        try fixture.answer("ok")
        fixture.clock.advance(to: fixture.due)
        XCTAssertNil(fixture.continuations.pending[.session(a.id)], "It is not left waiting for its turn.")
        XCTAssertEqual(fixture.continuations.cancellations[.session(a.id)], .removed)
        try await waitUntil { fixture.requests().count == 3 && !fixture.model.isRunning }
        XCTAssertTrue(fixture.continuations.pending.isEmpty)
        XCTAssertTrue(fixture.clock.waiting.isEmpty)
        XCTAssertEqual(try kinds(a.id, in: fixture), ["usage.continuation.scheduled", "usage.continuation.cancelled"])
        XCTAssertEqual(try kinds(b.id, in: fixture), ["usage.continuation.scheduled", "usage.continuation.sent"])
    }

    func testRemovingTheSessionCancelsIt() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        fixture.model.forgetRemovedSession(a.id)
        XCTAssertTrue(fixture.continuations.pending.isEmpty)
        XCTAssertTrue(fixture.clock.waiting.isEmpty)
        fixture.clock.advance(to: fixture.due)
        try await settle()
        XCTAssertEqual(fixture.requests().count, 1)
    }

    func testACancellationElsewhereIsShownInAnAlert() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        fixture.model.usageLimits.visibleTarget = nil
        try FileManager.default.removeItem(atPath: a.workspacePath)
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.model.errorMessage != nil }
        XCTAssertEqual(
            fixture.model.errorMessage,
            "\(fixture.source.lastPathComponent): The request was not sent automatically: Its workspace folder is no longer there."
        )
    }

    func testTheUserCanCancelAndAskAgain() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        try askToContinue(a, in: fixture)
        fixture.continuations.cancelByUser(.session(a.id))
        XCTAssertTrue(fixture.continuations.pending.isEmpty)
        XCTAssertTrue(fixture.continuations.cancellations.isEmpty)
        try askToContinue(a, in: fixture)
        XCTAssertEqual(try kinds(a.id, in: fixture), ["usage.continuation.scheduled", "usage.continuation.cancelled", "usage.continuation.scheduled"])
    }

    // MARK: What is offered

    func testNothingIsOfferedInAPIModeWithoutATimeOrForAnotherFailure() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture)
        try await fail(a, in: fixture)
        let target = WorkNotificationTarget.session(a.id)
        let notice = try XCTUnwrap(fixture.model.usageLimits.notice(for: a))
        fixture.model.settings.usageMode = .api
        XCTAssertNil(fixture.continuations.offeredDate(for: target, notice: notice))
        fixture.model.settings.usageMode = .subscription
        XCTAssertNotNil(fixture.continuations.offeredDate(for: target, notice: notice))

        let content = UsageLimitRequest.Content.message(typed: "a", prompt: "a", images: [])
        let unknown = ProviderUsageLimit(provider: .codex, detail: "limit", resetsAt: nil)
        for error in [AgentBridgeError.usageLimitReached(unknown), .providerFailed(.codex, "exit 1")] {
            fixture.continuations.requestFailed(content, target: target, error: error)
            XCTAssertNil(fixture.continuations.offeredDate(for: target, notice: notice))
        }
    }

    func testAChangeRunIsNeverOffered() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture, .isolatedChanges)
        let service = try XCTUnwrap(fixture.model.service)
        let plan = try service.createChangePlan(sessionID: a.id, title: "Update", summary: "Edit it.", steps: ["Edit."])
        _ = try service.approveChangePlan(sessionID: a.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
        fixture.model.refresh()
        selectSession(a.id, in: fixture.model)
        fixture.draft(a).runRequest = "Edit"
        fixture.model.runApprovedChanges()
        XCTAssertTrue(fixture.model.isRunning, fixture.model.errorMessage ?? "")
        try await waitUntil { !fixture.model.isRunning }
        let notice = try XCTUnwrap(fixture.model.usageLimits.notice(for: a), fixture.model.errorMessage ?? "")
        XCTAssertNil(fixture.continuations.offeredDate(for: .session(a.id), notice: notice))
        XCTAssertNil(try service.sessions().first { $0.id == a.id }?.approvedChangePlanDigest, "The run used the approval up.")
    }

    // MARK: Plan drafts and chats

    func testAPlanDraftIsSentAgainAndAsksBeforeReplacingNewerText() async throws {
        let fixture = try makeFixture()
        let a = try await session(fixture, .isolatedChanges)
        selectSession(a.id, in: fixture.model)
        fixture.model.usageLimits.visibleTarget = .session(a.id)
        fixture.draft(a).requestText = "Plan this"
        fixture.model.draftChangePlan()
        try await waitUntil { !fixture.model.isRunning }
        try askToContinue(a, in: fixture)
        fixture.model.changes.changePlanTitle = "Typed since"
        try fixture.answer("plan")
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.requests().count == 2 && !fixture.model.isRunning }
        XCTAssertNil(fixture.model.errorMessage)
        XCTAssertEqual(fixture.model.changes.changePlanTitle, "Typed since")
        XCTAssertTrue(fixture.model.changes.confirmReplacingPlanFields)
        XCTAssertNil(try XCTUnwrap(fixture.model.service).sessions().first { $0.id == a.id }?.changePlan, "Nothing is saved or approved.")
    }

    private func failingChat(_ fixture: Fixture) async throws -> DiscussionRecord {
        let service = try XCTUnwrap(fixture.model.service)
        let chat = try service.createDiscussion(provider: .codex, accountProfileID: AccountProfile.defaultID(for: .codex))
        fixture.model.refresh()
        fixture.model.usageLimits.visibleTarget = .chat(chat.id)
        fixture.model.chats.updateDraft(for: chat.id) { $0.text = "Ask"; $0.isKeptPrivate = true }
        fixture.model.chats.sendDraft(fixture.model.chats.draft(for: chat.id), as: "Ask", in: chat.id)
        try await waitUntil { !fixture.model.chats.hasActiveDiscussionOperation }
        let failed = try XCTUnwrap(fixture.model.chats.discussions.first { $0.id == chat.id })
        let notice = try XCTUnwrap(fixture.model.usageLimits.notice(for: failed), fixture.model.errorMessage ?? "")
        fixture.continuations.schedule(.chat(chat.id), notice: notice)
        XCTAssertNotNil(fixture.continuations.pending[.chat(chat.id)])
        return failed
    }

    func testChatTurnsAreSentAgainOneAfterAnother() async throws {
        let fixture = try makeFixture()
        let first = try await failingChat(fixture), second = try await failingChat(fixture)
        try fixture.answer("ok")
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.requests().count == 4 && !fixture.model.chats.hasActiveDiscussionOperation }
        XCTAssertTrue(fixture.continuations.cancellations.isEmpty)
        for id in [first.id, second.id] {
            let chat = try XCTUnwrap(fixture.model.service).discussion(id: id)
            XCTAssertEqual(chat.turns.count, 2)
            XCTAssertEqual(chat.turns.last?.userText, "Ask")
            XCTAssertEqual(chat.turns.last?.isShareable, false, "What was kept private stays private.")
            XCTAssertEqual(fixture.model.chats.draft(for: id).text, "")
            XCTAssertEqual(try kinds(id, in: fixture), ["usage.continuation.scheduled", "usage.continuation.sent"])
        }
    }

    func testAChatMovedToAnotherAccountIsLeftAlone() async throws {
        let fixture = try makeFixture()
        let chat = try await failingChat(fixture)
        let service = try XCTUnwrap(fixture.model.service)
        let other = try service.createAccountProfile(name: "Other", provider: .codex)
        _ = try service.setDiscussionTarget(id: chat.id, provider: .codex, accountProfileID: other.id)
        fixture.clock.advance(to: fixture.due)
        try await waitUntil { fixture.continuations.pending.isEmpty }
        try await settle()
        XCTAssertEqual(fixture.requests().count, 1)
        XCTAssertEqual(fixture.continuations.cancellations[.chat(chat.id)], .targetChanged)
    }
}
