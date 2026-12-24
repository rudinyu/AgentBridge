import AgentBridgeCore
import Darwin
import XCTest

final class ReviewDraftStoreTests: XCTestCase {
    private struct Fixture {
        let service: BridgeService
        let store: AuditStore
        let session: SessionRecord

        var folder: URL { store.rootURL.appendingPathComponent("review-drafts") }
        var file: URL { folder.appendingPathComponent("\(session.id.uuidString.lowercased()).json") }
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ReviewDraftStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), data = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try FixtureGit.run(["init", "-q", source.path])
        try FixtureGit.run(["-C", source.path, "add", "source.txt"])
        try FixtureGit.run(["-C", source.path, "commit", "-q", "-m", "initial"])
        let store = try AuditStore(rootURL: root.appendingPathComponent("state"), workspaceRootURL: data, managedWorkspaceRoots: [])
        let service = try BridgeService(store: store)
        let session = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .isolatedChanges)
        return Fixture(service: service, store: store, session: session)
    }

    private func sampleDraft(_ request: String = "Rename it 改名") -> ReviewDraft {
        let patch = DiffPatch(path: "a.txt", text: "--- a\n+++ b\n@@ -1 +1 @@\n-a\r\n+é👩‍👩‍👧\n\\ No newline at end of file\n")
        return ReviewDraft(
            runRequest: "Run it 執行",
            runRequestIsHandoff: true,
            requestText: request,
            insertedBlock: "block",
            comments: [DiffReviewComment(path: "a.txt", lines: Array(patch.lines[3...5]), text: "Why?", order: 3)],
            editor: ReviewDraft.Editor(path: "a.txt", lines: [patch.lines[3]], text: "half a tho")
        )
    }

    private func save(_ draft: ReviewDraft, _ fixture: Fixture, replacing: Set<UUID> = []) throws -> (ReviewDraftSaveOutcome, UUID) {
        let revision = UUID()
        return (try fixture.service.saveReviewDraft(draft, sessionID: fixture.session.id, revision: revision, replacing: replacing), revision)
    }

    func testADraftRoundTripsInAPrivateFileBesideTheSessions() async throws {
        let fixture = try await makeFixture()
        XCTAssertEqual(try fixture.service.reviewDraft(sessionID: fixture.session.id), StoredReviewDraft(draft: ReviewDraft(), revision: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.folder.path), "Reading creates nothing.")

        let draft = sampleDraft()
        let (outcome, revision) = try save(draft, fixture)
        XCTAssertEqual(outcome, .saved)
        // A new service, as after a restart.
        let reopened = try BridgeService(store: AuditStore(rootURL: fixture.store.rootURL, workspaceRootURL: fixture.store.workspaceRootURL, managedWorkspaceRoots: []))
        XCTAssertEqual(try reopened.reviewDraft(sessionID: fixture.session.id), StoredReviewDraft(draft: draft, revision: revision))

        XCTAssertEqual(try permissions(fixture.file), 0o600)
        XCTAssertEqual(try permissions(fixture.folder), 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).sorted(), [".lock", fixture.file.lastPathComponent])
    }

    func testDraftsAreKeptPerSessionAndOutOfTheAuditEventsAndDataFolder() async throws {
        let fixture = try await makeFixture()
        let other = try await fixture.service.createSession(sourcePath: fixture.session.sourceRepositoryPath, provider: .claude, accessMode: .isolatedChanges)
        _ = try save(sampleDraft("only for the first session"), fixture)
        XCTAssertTrue(try fixture.service.reviewDraft(sessionID: other.id).draft.isEmpty)

        let roots = [fixture.store.rootURL, try XCTUnwrap(fixture.store.workspaceRootURL)]
        var holders: [String] = []
        for root in roots {
            for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects) {
                if let data = try? Data(contentsOf: url), data.range(of: Data("only for the first session".utf8)) != nil { holders.append(url.lastPathComponent) }
            }
        }
        XCTAssertEqual(holders, [fixture.file.lastPathComponent])
    }

    func testADamagedOrNewerFileIsReportedAndNeverOverwritten() async throws {
        let fixture = try await makeFixture()
        _ = try save(sampleDraft(), fixture)
        let newer = #"{"version":2,"sessionID":"\#(fixture.session.id.uuidString)","drafts":[]}"#
        for (content, word) in [("{ not json", "damaged"), (newer, "newer version"), (#"{"version":1}"#, "damaged"), ("", "damaged")] {
            try Data(content.utf8).write(to: fixture.file)
            XCTAssertThrowsError(try fixture.service.reviewDraft(sessionID: fixture.session.id), content) {
                XCTAssertTrue($0.localizedDescription.contains(word), $0.localizedDescription)
            }
            XCTAssertThrowsError(try save(sampleDraft("new text"), fixture), content)
            XCTAssertThrowsError(try save(ReviewDraft(), fixture), content)
            XCTAssertEqual(try String(contentsOf: fixture.file, encoding: .utf8), content)
        }
        // Only the user's explicit choice deletes it.
        try fixture.service.deleteReviewDraft(sessionID: fixture.session.id)
        XCTAssertEqual(try save(sampleDraft("new text"), fixture).0, .saved)
    }

    func testAFileOfAnotherSessionIsNotShown() async throws {
        let fixture = try await makeFixture()
        let other = try await fixture.service.createSession(sourcePath: fixture.session.sourceRepositoryPath, provider: .codex, accessMode: .isolatedChanges)
        _ = try save(sampleDraft(), fixture)
        try FileManager.default.copyItem(at: fixture.file, to: fixture.folder.appendingPathComponent("\(other.id.uuidString.lowercased()).json"))
        XCTAssertThrowsError(try fixture.service.reviewDraft(sessionID: other.id))
    }

    func testSymbolicLinksAreNotFollowed() async throws {
        let fixture = try await makeFixture()
        _ = try save(sampleDraft(), fixture)
        let outside = fixture.store.rootURL.appendingPathComponent("outside.json")
        try FileManager.default.moveItem(at: fixture.file, to: outside)
        let before = try Data(contentsOf: outside)
        try FileManager.default.createSymbolicLink(at: fixture.file, withDestinationURL: outside)
        XCTAssertThrowsError(try fixture.service.reviewDraft(sessionID: fixture.session.id))
        XCTAssertThrowsError(try save(sampleDraft("x"), fixture))
        XCTAssertEqual(try Data(contentsOf: outside), before)

        // A link in place of the folder is refused as well.
        let moved = fixture.store.rootURL.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: fixture.folder, to: moved)
        try FileManager.default.createSymbolicLink(at: fixture.folder, withDestinationURL: moved)
        XCTAssertThrowsError(try fixture.service.reviewDraft(sessionID: fixture.session.id))
        XCTAssertThrowsError(try save(sampleDraft("x"), fixture))
    }

    func testAnOversizedDraftIsNotWritten() async throws {
        let fixture = try await makeFixture()
        let (_, revision) = try save(sampleDraft(), fixture)
        XCTAssertThrowsError(try save(ReviewDraft(requestText: String(repeating: "x", count: 9 * 1_024 * 1_024)), fixture, replacing: [revision]))
        XCTAssertEqual(try fixture.service.reviewDraft(sessionID: fixture.session.id).revision, revision)
    }

    func testAMessageAloneIsKept() async throws {
        let fixture = try await makeFixture()
        XCTAssertFalse(ReviewDraft(runRequest: "x").isEmpty)
        let (outcome, revision) = try save(ReviewDraft(runRequest: "Only a message"), fixture)
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(try fixture.service.reviewDraft(sessionID: fixture.session.id), StoredReviewDraft(draft: ReviewDraft(runRequest: "Only a message"), revision: revision))
    }

    func testAnEmptyDraftDeletesTheFile() async throws {
        let fixture = try await makeFixture()
        let (_, revision) = try save(sampleDraft(), fixture)
        XCTAssertEqual(try save(ReviewDraft(insertedBlock: "left over"), fixture, replacing: [revision]).0, .saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.path))
        XCTAssertEqual(try save(ReviewDraft(), fixture).0, .saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.path))
    }

    func testARevisionTheWriterHasNotSeenIsNotReplaced() async throws {
        let fixture = try await makeFixture()
        let (_, first) = try save(sampleDraft("first"), fixture)
        let (_, second) = try save(sampleDraft("second"), fixture, replacing: [first])
        XCTAssertEqual(try save(sampleDraft("from another window"), fixture, replacing: [first]).0, .conflict)
        XCTAssertEqual(try save(sampleDraft("new window"), fixture).0, .conflict)
        XCTAssertEqual(try save(ReviewDraft(), fixture, replacing: [first]).0, .conflict)
        XCTAssertEqual(try fixture.service.reviewDraft(sessionID: fixture.session.id).draft.requestText, "second")
        XCTAssertEqual(try save(sampleDraft("third"), fixture, replacing: [first, second]).0, .saved)
    }

    func testRemovingTheSessionDeletesItsDraftAndALateSaveDoesNotBringItBack() async throws {
        let fixture = try await makeFixture()
        let (_, revision) = try save(sampleDraft(), fixture)
        let preview = try await fixture.service.sessionRemovalPreview(sessionID: fixture.session.id)
        let outcome = try await fixture.service.removeSession(sessionID: fixture.session.id, reviewed: preview)
        XCTAssertEqual(outcome, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.path))
        XCTAssertEqual(try save(sampleDraft("late"), fixture, replacing: [revision]).0, .sessionRemoved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.path))
    }

    func testRemovingTheSessionAlsoDeletesADraftThatCannotBeRead() async throws {
        let fixture = try await makeFixture()
        _ = try save(sampleDraft(), fixture)
        try Data("damaged".utf8).write(to: fixture.file)
        let preview = try await fixture.service.sessionRemovalPreview(sessionID: fixture.session.id)
        let outcome = try await fixture.service.removeSession(sessionID: fixture.session.id, reviewed: preview)
        XCTAssertEqual(outcome, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.path))
    }

    func testRemovalSucceedsAndSaysSoWhenTheDraftCannotBeDeleted() async throws {
        let fixture = try await makeFixture()
        // A folder in place of the file cannot be unlinked.
        try FileManager.default.createDirectory(at: fixture.file, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let preview = try await fixture.service.sessionRemovalPreview(sessionID: fixture.session.id)
        let outcome = try await fixture.service.removeSession(sessionID: fixture.session.id, reviewed: preview)
        XCTAssertEqual(outcome, .removedKeepingUnsentText)
        XCTAssertEqual(outcome.warning, "The session was removed, but its unsent text and comments could not be deleted.")
        XCTAssertNil(SessionRemovalOutcome.removed.warning)
        XCTAssertFalse(try fixture.service.sessions().contains { $0.id == fixture.session.id })
    }

    private func permissions(_ url: URL) throws -> Int {
        try XCTUnwrap((FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue)
    }
}
