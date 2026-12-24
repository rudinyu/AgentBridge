import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// The change diff of an isolated-changes session loads in the background while
/// holding the session's run lease, and several refreshes ask for it.
@MainActor
final class ChangeDiffRefreshTests: XCTestCase {
    func testOverlappingDiffRequestsDoNotReportTheSessionAsRunningElsewhere() async throws {
        let (model, session) = try await makeModelWithIsolatedChangesSession()
        let loadsBefore = model.changeDiffLoadCount

        // Selecting the session and a refresh both ask for its diff, as at launch;
        // the later requests arrive while the first load holds the lease.
        model.selectedSessionID = session.id
        model.refreshSelectedEvents()
        model.refreshSelectedEvents()
        model.refresh()
        XCTAssertEqual(model.changeDiffLoadsInFlight, [session.id])

        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changes.changeDiff(for: session.id)?.files.map(\.path), ["new.txt"])
        // The requests made meanwhile were served by one more load, not one each.
        XCTAssertEqual(model.changeDiffLoadCount, loadsBefore + 2)
    }

    func testARequestMadeDuringALoadIsServedByALaterLoad() async throws {
        let (model, session) = try await makeModelWithIsolatedChangesSession()
        let service = try XCTUnwrap(model.service)
        let loadsBefore = model.changeDiffLoadCount
        model.selectedSessionID = session.id

        // Hold the lease so the first load reads nothing, and ask again meanwhile.
        var lease: SessionRunLease? = try service.store.acquireRunLease(for: session.id)
        model.refreshSelectedEvents()
        model.refreshSelectedEvents()
        try await waitUntil { model.changeDiffLoadCount == loadsBefore + 1 && model.changes.changeDiff(for: session.id) == nil }

        // Before the follow-up load, free the lease (a lease unlocks when
        // released) and change the workspace: the follow-up must show it.
        withExtendedLifetime(lease) {}
        lease = nil
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true)
        try Data("more\n".utf8).write(to: workspace.appendingPathComponent("later.txt"))
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertEqual(model.changeDiffLoadCount, loadsBefore + 2)
        XCTAssertEqual(model.changes.changeDiff(for: session.id)?.files.map(\.path), ["later.txt", "new.txt"])
        XCTAssertNil(model.errorMessage)
    }

    func testARequestedReloadIsDroppedWhenTheSessionIsNoLongerSelected() async throws {
        let (model, session) = try await makeModelWithIsolatedChangesSession()
        let service = try XCTUnwrap(model.service)
        let loadsBefore = model.changeDiffLoadCount
        model.selectedSessionID = session.id
        let lease = try service.store.acquireRunLease(for: session.id)
        model.refreshSelectedEvents()
        model.refreshSelectedEvents()
        // Deselect once the first load has started and a reload is pending.
        try await waitUntil { model.changeDiffLoadCount == loadsBefore + 1 }
        model.selectedSessionID = nil

        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertEqual(model.changeDiffLoadCount, loadsBefore + 1)
        withExtendedLifetime(lease) {}
    }

    func testNoLoadRunsForASessionDeselectedBeforeItsLoadStarts() async throws {
        let (model, session) = try await makeModelWithIsolatedChangesSession()
        let loadsBefore = model.changeDiffLoadCount
        model.selectedSessionID = session.id
        model.refreshSelectedEvents()
        model.selectedSessionID = nil

        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertEqual(model.changeDiffLoadCount, loadsBefore)
    }

    func testALeaseHeldByOtherWorkKeepsTheShownDiffWithoutAnAlert() async throws {
        let (model, session) = try await makeModelWithIsolatedChangesSession()
        model.selectedSessionID = session.id
        model.refreshSelectedEvents()
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty && model.changes.changeDiff(for: session.id) != nil }
        let shown = model.changes.changeDiff(for: session.id)
        let loadsSoFar = model.changeDiffLoadCount

        // Something else, such as a CLI run of this session, holds its lease.
        let service = try XCTUnwrap(model.service)
        let lease = try service.store.acquireRunLease(for: session.id)
        model.refreshSelectedEvents()
        XCTAssertEqual(model.changeDiffLoadsInFlight, [session.id])
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertEqual(model.changeDiffLoadCount, loadsSoFar + 1)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changes.changeDiff(for: session.id), shown)
        withExtendedLifetime(lease) {}
    }

    func testOtherDiffErrorsAreStillReported() async throws {
        let (model, session) = try await makeModelWithIsolatedChangesSession()
        model.selectedSessionID = session.id
        // A missing workspace makes the diff fail for a reason other than the lease.
        try FileManager.default.removeItem(atPath: session.workspacePath)
        model.refreshSelectedEvents()
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertNotEqual(message, AgentBridgeError.sessionBusyMessage)
    }

    func testNoChangesIsOnlySaidOnceTheSessionsDiffIsLoaded() async throws {
        let (model, session) = try await makeModelWithIsolatedChangesSession()
        let service = try XCTUnwrap(model.service)
        let other = try await service.createSession(sourcePath: session.sourceRepositoryPath, provider: .codex, accessMode: .isolatedChanges)
        model.refresh()
        func state(_ record: SessionRecord) -> ChangeReviewModel.ChangeDiffState { model.changes.changeDiffState(for: record) }
        func files(_ record: SessionRecord) -> Int? {
            if case .loaded(let diff) = state(record) { return diff.files.count }
            return nil
        }
        selectSession(session.id, in: model)
        XCTAssertEqual(state(session), .loading)
        try await waitUntil { files(session) == 1 }
        // Another session starts over, whatever the first one showed.
        selectSession(other.id, in: model)
        XCTAssertEqual(state(other), .loading)
        try await waitUntil { files(other) == 0 }
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }

        // A failed load says so, and not that there are no changes.
        let away = session.workspacePath + "-away"
        try FileManager.default.moveItem(atPath: session.workspacePath, toPath: away)
        selectSession(session.id, in: model)
        XCTAssertEqual(state(session), .loading)
        try await waitUntil { state(session) == .failed }
        try FileManager.default.moveItem(atPath: away, toPath: session.workspacePath)
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        model.refreshSelectedEvents()
        try await waitUntil { files(session) == 1 }

        var running = other
        running.status = .running
        XCTAssertEqual(state(running), .waitingForRun)
    }

    // MARK: - Fixture

    private struct Timeout: Error, CustomStringConvertible {
        var description: String { "Timed out waiting for the change diff to load." }
    }

    private func makeModelWithIsolatedChangesSession() async throws -> (AppModel, SessionRecord) {
        let model = try makeTestAppModel()
        let service = try XCTUnwrap(model.service)
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChangeDiffRefreshTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])

        let session = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .isolatedChanges)
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true)
        try Data("added\n".utf8).write(to: workspace.appendingPathComponent("new.txt"))
        // Show the new session without selecting it, so each test decides when
        // the first diff request is made.
        model.refresh()
        model.selectedSessionID = nil
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        model.changes.clearChangeDiff()
        return (model, session)
    }

    /// Lets the main actor run until `condition` holds; throws after 10 seconds.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
