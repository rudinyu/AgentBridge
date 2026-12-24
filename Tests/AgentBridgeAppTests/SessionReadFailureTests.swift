import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// The selected session's events, shared memory and handoffs are read one by
/// one: a read that fails shows nothing of another session, stops no other
/// read, and is reported once.
@MainActor
final class SessionReadFailureTests: XCTestCase {
    private struct Timeout: Error {}

    /// The two ways the selected session is read.
    private enum Path: CaseIterable { case selection, background }

    /// Kept to the end of the run, as work still ending needs its `AppModel`.
    private static var models: [AppModel] = []

    @MainActor
    private struct Fixture {
        let model: AppModel
        let service: BridgeService
        /// `a` has notes and a handoff to a later commit; `b` is in another repository and has changes.
        let a: SessionRecord
        let b: SessionRecord

        func memoryFile(_ session: SessionRecord) throws -> URL {
            let scope = try SharedMemoryScope(repositoryPath: session.sourceRepositoryPath, snapshotCommit: session.snapshotCommit)
            return service.store.sharedMemoryURL.appendingPathComponent("\(scope.key).json")
        }

        /// Every file that holds handoffs between commits.
        func handoffFiles() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(
                at: service.store.sharedMemoryURL.appendingPathComponent("project-handoffs"), includingPropertiesForKeys: nil
            ).filter { $0.pathExtension == "json" }
        }

        /// Swaps the session's events file with a folder, whose read fails, or back.
        func setEventsReadable(_ readable: Bool, _ session: SessionRecord) throws {
            let file = service.store.rootURL.appendingPathComponent("events/\(session.id.uuidString.lowercased()).jsonl")
            let saved = file.appendingPathExtension("saved")
            if readable {
                try FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: saved, to: file)
            } else {
                try FileManager.default.moveItem(at: file, to: saved)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            }
        }

        func setReadable(_ readable: Bool, _ files: [URL]) throws {
            for file in files {
                try FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0o000], ofItemAtPath: file.path)
            }
        }

        func setMemoryReadable(_ readable: Bool, _ session: SessionRecord) throws {
            try setReadable(readable, [memoryFile(session)])
        }

        func select(_ session: SessionRecord, _ path: Path) {
            switch path {
            case .selection:
                model.selectedSessionID = session.id
                model.selectedSessionDidChange()
            case .background:
                model.selectedSessionID = session.id
                refresh(.background)
            }
        }

        func refresh(_ path: Path) {
            switch path {
            case .selection:
                model.refreshSelectedEvents()
            case .background:
                let reads = RefreshReads.load(service: service, selectedSessionID: model.selectedSessionID)
                model.finishBackgroundRefresh(reads, loadedAt: model.refreshGeneration)
            }
        }

        /// Refreshes again after the alert was dismissed, and returns the new one.
        func alertAfterRefresh(_ path: Path) -> String? {
            model.errorMessage = nil
            refresh(path)
            return model.errorMessage
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func makeRepository(_ name: String) throws -> (path: String, commit: (String) throws -> Void) {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionReadFailureTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try runFixtureGit(["init", "-q", source.path])
        return (source.path, { text in
            try Data(text.utf8).write(to: source.appendingPathComponent("source.txt"))
            try self.runFixtureGit(["-C", source.path, "add", "source.txt"])
            try self.runFixtureGit(["-C", source.path, "commit", "-q", "-m", text])
        })
    }

    /// `a` is selected and shown, with an unsaved edit of its notes.
    private func makeFixture() async throws -> Fixture {
        let model = try makeTestAppModel()
        Self.models.append(model)
        model.setupWizard.isPresented = false
        let service = try XCTUnwrap(model.service)
        let alpha = try makeRepository("alpha"), beta = try makeRepository("beta")
        try alpha.commit("one")
        let a = try await service.createSession(sourcePath: alpha.path, provider: .codex, accessMode: .readOnly)
        try alpha.commit("two")
        let later = try await service.createSession(sourcePath: alpha.path, provider: .codex, accessMode: .readOnly)
        try beta.commit("one")
        let b = try await service.createSession(sourcePath: beta.path, provider: .codex, accessMode: .isolatedChanges)
        try Data("added\n".utf8).write(to: URL(fileURLWithPath: b.workspacePath).appendingPathComponent("new.txt"))
        for profile in try service.accountProfiles(provider: .codex) {
            try service.setAccountSharedMemoryAllowed(id: profile.id, allowed: true)
        }
        try service.setSharedMemoryNotes(sessionID: a.id, notes: "A's notes")
        try service.setSharedMemoryNotes(sessionID: b.id, notes: "B's notes")
        _ = try service.carryForwardProjectMemory(sourceSessionID: a.id, targetSessionID: later.id, selectedTurnIDs: [], includeNotes: true)

        let fixture = Fixture(model: model, service: service, a: a, b: b)
        addTeardownBlock { @MainActor in
            for session in [a, b] { try? fixture.setMemoryReadable(true, session) }
            try? fixture.setReadable(true, fixture.handoffFiles())
        }
        model.selectedSessionID = a.id
        model.refresh()
        XCTAssertEqual(model.memorySnapshot?.notes, "A's notes")
        XCTAssertEqual(model.projectMemoryHandoffs.count, 1)
        XCTAssertFalse(model.events.isEmpty)
        XCTAssertNil(model.errorMessage)
        model.memoryNotes = "A's unsaved edit"
        return fixture
    }

    func testAnUnreadableMemoryClearsTheOtherSessionsDataAndStopsNoOtherRead() async throws {
        for path in Path.allCases {
            let fixture = try await makeFixture()
            let model = fixture.model, b = fixture.b
            try fixture.setMemoryReadable(false, b)
            fixture.select(b, path)

            XCTAssertNotNil(model.errorMessage, "\(path)")
            XCTAssertNil(model.memorySnapshot, "\(path)")
            XCTAssertEqual(model.projectMemoryHandoffs, [], "\(path)")
            XCTAssertFalse(model.events.isEmpty, "\(path)")
            XCTAssertTrue(model.events.allSatisfy { $0.sessionID == b.id }, "\(path)")
            XCTAssertFalse(model.memoryNotesAreLoaded, "\(path)")
            XCTAssertEqual(model.memoryNotes, "A's unsaved edit", "\(path)")
            try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
            XCTAssertEqual(model.changes.changeDiff(for: b.id)?.files.map(\.path), ["new.txt"], "\(path)")

            // Once it can be read, one refresh shows all of it.
            try fixture.setMemoryReadable(true, b)
            XCTAssertNil(fixture.alertAfterRefresh(path), "\(path)")
            XCTAssertEqual(model.memorySnapshot?.notes, "B's notes", "\(path)")
            XCTAssertTrue(model.memoryNotesAreLoaded, "\(path)")
            XCTAssertEqual(model.memoryNotes, "B's notes", "\(path)")
            try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        }
    }

    func testAFailureIsReportedOnceUntilItRecoversOrAnotherSessionHasIt() async throws {
        for path in Path.allCases {
            let fixture = try await makeFixture()
            let model = fixture.model
            try fixture.setMemoryReadable(false, fixture.b)
            fixture.select(fixture.b, path)
            let message = try XCTUnwrap(model.errorMessage)
            for _ in 0..<3 { XCTAssertNil(fixture.alertAfterRefresh(path), "\(path)") }
            // The other path does not report it a second time either.
            for other in Path.allCases { XCTAssertNil(fixture.alertAfterRefresh(other), "\(path)") }

            try fixture.setMemoryReadable(true, fixture.b)
            XCTAssertNil(fixture.alertAfterRefresh(path), "\(path)")
            try fixture.setMemoryReadable(false, fixture.b)
            XCTAssertEqual(fixture.alertAfterRefresh(path), message, "\(path)")
            XCTAssertNil(fixture.alertAfterRefresh(path), "\(path)")

            // Another session with the same failure reports it as its own.
            try fixture.setMemoryReadable(false, fixture.a)
            model.errorMessage = nil
            fixture.select(fixture.a, path)
            XCTAssertEqual(model.errorMessage, message, "\(path)")
            XCTAssertNil(fixture.alertAfterRefresh(path), "\(path)")
            try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        }
    }

    func testAPassingFailureKeepsWhatTheSameSessionShows() async throws {
        for path in Path.allCases {
            let fixture = try await makeFixture()
            let model = fixture.model
            let snapshot = model.memorySnapshot, handoffs = model.projectMemoryHandoffs, events = model.events
            let files = try [fixture.memoryFile(fixture.a)] + fixture.handoffFiles()
            try fixture.setReadable(false, files)
            try fixture.setEventsReadable(false, fixture.a)
            fixture.refresh(path)
            XCTAssertNotNil(model.errorMessage, "\(path)")
            XCTAssertEqual(model.memorySnapshot, snapshot, "\(path)")
            XCTAssertEqual(model.projectMemoryHandoffs, handoffs, "\(path)")
            XCTAssertEqual(model.events, events, "\(path)")
            XCTAssertTrue(model.memoryNotesAreLoaded, "\(path)")
            XCTAssertEqual(model.memoryNotes, "A's unsaved edit", "\(path)")

            try fixture.setReadable(true, files)
            try fixture.setEventsReadable(true, fixture.a)
            XCTAssertNil(fixture.alertAfterRefresh(path), "\(path)")
            XCTAssertEqual(model.memoryNotes, "A's unsaved edit", "\(path)")
        }
    }

    func testUnreadableEventsAndHandoffsAreClearedWhileTheMemoryLoads() async throws {
        for path in Path.allCases {
            let fixture = try await makeFixture()
            let model = fixture.model
            let handoffFiles = try fixture.handoffFiles()
            XCTAssertFalse(handoffFiles.isEmpty)
            try fixture.setReadable(false, handoffFiles)
            try fixture.setEventsReadable(false, fixture.b)
            fixture.select(fixture.b, path)
            XCTAssertEqual(model.events, [], "\(path)")
            XCTAssertEqual(model.projectMemoryHandoffs, [], "\(path)")
            XCTAssertEqual(model.memorySnapshot?.notes, "B's notes", "\(path)")
            XCTAssertEqual(model.memoryNotes, "B's notes", "\(path)")
            try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
        }
    }

    func testDifferentFailuresAreEachReportedAndNoneReplacesAnAlertOnScreen() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        try fixture.setMemoryReadable(false, fixture.a)
        try fixture.setEventsReadable(false, fixture.a)
        model.errorMessage = "Shown"
        fixture.refresh(.background)
        XCTAssertEqual(model.errorMessage, "Shown")
        let first = try XCTUnwrap(fixture.alertAfterRefresh(.background))
        fixture.refresh(.background)
        XCTAssertEqual(model.errorMessage, first)
        let second = try XCTUnwrap(fixture.alertAfterRefresh(.background))
        XCTAssertNotEqual(first, second)
        XCTAssertNil(fixture.alertAfterRefresh(.background))
    }

    func testReadsThatFailWithTheSameMessageGiveOneAlert() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        // Another window removed the session, so every read fails the same way.
        var removed = fixture.a
        removed.removedAt = Date()
        try fixture.service.store.saveSessions([removed])
        fixture.refresh(.selection)
        XCTAssertNotNil(model.errorMessage)
        for _ in 0..<3 { XCTAssertNil(fixture.alertAfterRefresh(.selection)) }
    }

    func testAFailureCoveredByTheSetupWindowIsReportedAfterItCloses() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        try fixture.setMemoryReadable(false, fixture.a)
        model.setupWizard.isPresented = true
        fixture.refresh(.background)
        model.setupWizard.isPresented = false
        XCTAssertNotNil(fixture.alertAfterRefresh(.background))
        XCTAssertNil(fixture.alertAfterRefresh(.background))
    }
}
