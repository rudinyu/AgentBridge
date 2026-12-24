import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// A refresh runs every two seconds, so a read that keeps failing is reported
/// once, and does not stop the reads that do not depend on it.
@MainActor
final class RefreshFailureTests: XCTestCase {
    private struct Timeout: Error {}
    private struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Kept to the end of the run, as work still ending needs its `AppModel`.
    private static var models: [AppModel] = []

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Two sessions of one repository and account, the first one selected.
    private func makeFixture(_ mode: AccessMode = .readOnly) async throws -> (AppModel, BridgeService, SessionRecord, SessionRecord) {
        let model = try makeTestAppModel()
        Self.models.append(model)
        model.setupWizard.isPresented = false
        let service = try XCTUnwrap(model.service)
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("RefreshFailureTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("one\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "one"])
        let a = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: mode)
        let b = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: mode)
        model.selectedSessionID = a.id
        model.refresh()
        try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        XCTAssertNil(model.errorMessage)
        return (model, service, a, b)
    }

    /// Applies a periodic refresh whose reads `change` may replace.
    private func refresh(_ model: AppModel, _ change: (inout RefreshReads) -> Void = { _ in }) throws {
        var reads = RefreshReads.load(service: try XCTUnwrap(model.service), selectedSessionID: model.selectedSessionID)
        change(&reads)
        model.finishBackgroundRefresh(reads, loadedAt: model.refreshGeneration)
    }

    private func alert(_ model: AppModel, _ change: (inout RefreshReads) -> Void = { _ in }) throws -> String? {
        model.errorMessage = nil
        try refresh(model, change)
        return model.errorMessage
    }

    private let failures: [(String, (inout RefreshReads, Error) -> Void)] = [
        ("settings", { $0.settings = .failure($1) }),
        ("accounts", { $0.accountProfiles = .failure($1) }),
        ("selected accounts", { $0.selectedProfileIDs = .failure($1) }),
        ("sessions", { $0.sessions = .failure($1) }),
        ("chats", { $0.discussions = .failure($1) }),
        ("tasks", { $0.taskRecords = .failure($1) })
    ]

    func testADiffFailureIsReportedOnceAndAgainAfterItRecovered() async throws {
        let (model, _, a, _) = try await makeFixture(.isolatedChanges)
        let away = a.workspacePath + "-away"
        func alertAfterDiffLoad() async throws -> String? {
            _ = try alert(model)
            try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
            return model.errorMessage
        }
        for _ in 0..<2 {
            try FileManager.default.moveItem(atPath: a.workspacePath, toPath: away)
            let first = try await alertAfterDiffLoad()
            XCTAssertNotNil(first)
            XCTAssertNotNil(model.changes.changeDiff(for: a.id), "The last good diff stays.")
            for _ in 0..<2 {
                let repeated = try await alertAfterDiffLoad()
                XCTAssertNil(repeated)
            }
            try FileManager.default.moveItem(atPath: away, toPath: a.workspacePath)
            let recovered = try await alertAfterDiffLoad()
            XCTAssertNil(recovered)
        }
    }

    func testAnAppFailureIsReportedOnceAcrossRefreshesAndSessions() async throws {
        let (model, _, a, b) = try await makeFixture()
        for (name, fail) in failures {
            let broken: (inout RefreshReads) -> Void = { fail(&$0, Failure("Broken")) }
            XCTAssertEqual(try alert(model, broken), "Broken", name)
            XCTAssertNil(try alert(model, broken), name)
            // The switch itself reads the tasks, which may recover them.
            for session in [b, a] where name != "tasks" {
                selectSession(session.id, in: model)
                XCTAssertNil(try alert(model, broken), name)
            }
            XCTAssertEqual(try alert(model) { fail(&$0, Failure("Broken differently")) }, "Broken differently", name)
            XCTAssertNil(try alert(model), name)
            XCTAssertEqual(try alert(model, broken), "Broken", "\(name) after it recovered")
            XCTAssertNil(try alert(model), name)
        }
        // The same message from several reads gives one alert, and an open one stays.
        model.errorMessage = "Open"
        let all: (inout RefreshReads) -> Void = { reads in for (_, fail) in self.failures { fail(&reads, Failure("All")) } }
        try refresh(model, all)
        XCTAssertEqual(model.errorMessage, "Open")
        XCTAssertEqual(try alert(model, all), "All")
        XCTAssertNil(try alert(model, all))
    }

    func testOtherReadsAreAppliedWhenOneFails() async throws {
        let (model, service, a, _) = try await makeFixture()
        for (index, (name, fail)) in failures.enumerated() {
            try service.setSharedMemoryNotes(sessionID: a.id, notes: "Notes \(index)")
            let sessions = model.sessions, profiles = model.accountProfiles, settings = model.settings
            try refresh(model) { fail(&$0, Failure(name)) }
            XCTAssertEqual(model.sessions, sessions, name)
            XCTAssertEqual(model.accountProfiles, profiles, name)
            XCTAssertEqual(model.settings, settings, name)
            // Without the sessions, nothing is known about the selected one.
            XCTAssertEqual(model.memorySnapshot?.notes, name == "sessions" ? "Notes \(index - 1)" : "Notes \(index)", name)
        }
    }

    func testAnUnreadableEventsFileOfAnotherSessionIsReportedOnceAndBlocksNoSwitch() async throws {
        let (model, service, a, b) = try await makeFixture()
        let file = service.store.rootURL.appendingPathComponent("events/\(b.id.uuidString.lowercased()).jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertNotNil(model.usage.usageStatistics)
        model.errorMessage = nil
        model.refresh(forceUsageStatistics: true)
        XCTAssertEqual(model.errorMessage, "Could not save session data: Could not read the audit file \(file.lastPathComponent).")
        XCTAssertNotNil(model.usage.usageStatistics, "The last numbers of the same account and session stay.")
        for _ in 0..<2 { XCTAssertNil(try alert(model)) }

        // Its own session shows no events, and nobody else's numbers.
        selectSession(b.id, in: model)
        XCTAssertNil(try alert(model))
        XCTAssertEqual(model.events, [])
        XCTAssertNotNil(model.memorySnapshot)
        XCTAssertNil(model.usage.usageStatistics)
        selectSession(a.id, in: model)
        XCTAssertFalse(model.events.isEmpty)
        XCTAssertNil(try alert(model))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        model.refresh(forceUsageStatistics: true)
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.usage.usageStatistics)
    }

    func testAFailureOfAUserActionIsAlertedEveryTime() async throws {
        let (model, service, a, _) = try await makeFixture()
        // The refresh already reported what saving the notes then fails with.
        var removed = a
        removed.removedAt = Date()
        try service.store.saveSessions([removed])
        model.refreshSelectedEvents()
        let message = try XCTUnwrap(model.errorMessage)
        for _ in 0..<2 {
            model.errorMessage = nil
            model.saveMemoryNotes()
            XCTAssertEqual(model.errorMessage, message)
        }
    }
}
