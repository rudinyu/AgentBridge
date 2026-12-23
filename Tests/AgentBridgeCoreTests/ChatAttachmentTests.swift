import Darwin
import Foundation
import XCTest
@testable import AgentBridgeCore

final class ChatAttachmentTests: XCTestCase {
    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52])
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])

    // MARK: Validation

    func testFormatIsSniffedFromBytesNotNames() {
        XCTAssertEqual(ChatImageMediaType.sniff(Self.png), .png)
        XCTAssertEqual(ChatImageMediaType.sniff(Self.jpeg), .jpeg)
        XCTAssertEqual(ChatImageMediaType.sniff(Data("GIF89a......".utf8)), .gif)
        XCTAssertEqual(ChatImageMediaType.sniff(Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBPVP8 ".utf8)), .webp)
        XCTAssertNil(ChatImageMediaType.sniff(Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEfmt ".utf8)))
        XCTAssertNil(ChatImageMediaType.sniff(Data("<svg xmlns=…>".utf8)))
        XCTAssertNil(ChatImageMediaType.sniff(Data()))
    }

    func testPayloadRejectsEmptyOversizedAndUnknownData() {
        XCTAssertThrowsError(try ChatImagePayload(data: Data()))
        XCTAssertThrowsError(try ChatImagePayload(data: Data("%PDF-1.7 not an image".utf8)))
        var huge = Self.png
        huge.append(Data(count: ChatImagePayload.maximumBytes))
        XCTAssertThrowsError(try ChatImagePayload(data: huge))
        XCTAssertNoThrow(try ChatImagePayload(data: Self.png))
        XCTAssertNoThrow(try ChatImagePayload.validateCount(ChatImagePayload.maximumImagesPerTurn))
        XCTAssertThrowsError(try ChatImagePayload.validateCount(ChatImagePayload.maximumImagesPerTurn + 1))
    }

    // MARK: Storage

    func testStoreWritesPrivateFilesAndDetectsTampering() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ChatAttachmentStore(rootURL: root.appendingPathComponent("attachments"))
        let discussionID = UUID()
        let saved = try store.save([try ChatImagePayload(data: Self.png), try ChatImagePayload(data: Self.jpeg)], discussionID: discussionID)
        XCTAssertEqual(saved.map(\.mediaType), [.png, .jpeg])
        XCTAssertTrue(saved[1].fileName.hasSuffix(".jpg"))

        let url = store.fileURL(for: saved[0], discussionID: discussionID)
        var info = stat()
        XCTAssertEqual(stat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(stat(store.directoryURL(discussionID: discussionID).path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertEqual(try store.load(saved[0], discussionID: discussionID).data, Self.png)

        // A file replaced with something else is refused, even at the same size.
        var swapped = Self.jpeg
        swapped.append(Data(count: Self.png.count - Self.jpeg.count))
        try swapped.write(to: url)
        XCTAssertThrowsError(try store.load(saved[0], discussionID: discussionID))

        store.removeAll(discussionID: discussionID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directoryURL(discussionID: discussionID).path))
    }

    func testStoreRefusesSymbolicLinks() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ChatAttachmentStore(rootURL: root.appendingPathComponent("attachments"))
        let discussionID = UUID()
        let saved = try store.save([try ChatImagePayload(data: Self.png)], discussionID: discussionID)
        let url = store.fileURL(for: saved[0], discussionID: discussionID)
        let elsewhere = root.appendingPathComponent("elsewhere.png")
        try Self.png.write(to: elsewhere)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try store.load(saved[0], discussionID: discussionID))
    }

    // MARK: Transcript compatibility

    func testOlderTurnsWithoutAttachmentsStillDecode() throws {
        let legacy = """
        {"accountProfileID":"\(UUID().uuidString)","id":"\(UUID().uuidString)","isShareable":true,\
        "provider":"local","sourceSharedMemoryConsent":true,"timestamp":"2026-01-01T00:00:00Z","userText":"hi"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let turn = try decoder.decode(DiscussionTurn.self, from: Data(legacy.utf8))
        XCTAssertEqual(turn.attachments, [])
        XCTAssertNil(turn.assistantText)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plain = try XCTUnwrap(String(data: encoder.encode(turn), encoding: .utf8))
        XCTAssertFalse(plain.contains("attachments"), "A turn without images keeps the old on-disk shape.")

        let withImage = DiscussionTurn(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            provider: .codex, accountProfileID: UUID(), sourceSharedMemoryConsent: true, isShareable: true,
            userText: "look", attachments: [ChatAttachment(mediaType: .png, byteCount: 16)]
        )
        let roundTrip = try decoder.decode(DiscussionTurn.self, from: encoder.encode(withImage))
        XCTAssertEqual(roundTrip, withImage)
    }

    // MARK: Provider requests

    func testOllamaRequestCarriesBase64Images() throws {
        let settings = LocalModelSettings(backend: .ollama, endpoint: "http://127.0.0.1:11434", model: "qwen2.5vl")
        let request = try LocalModelClient.chatRequest(settings: settings, prompt: "What is this?", images: [try ChatImagePayload(data: Self.png)])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let message = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first)
        XCTAssertEqual(message["content"] as? String, "What is this?")
        XCTAssertEqual(message["images"] as? [String], [Self.png.base64EncodedString()])

        let textOnly = try LocalModelClient.chatRequest(settings: settings, prompt: "Hi")
        let textBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(textOnly.httpBody)) as? [String: Any])
        XCTAssertNil((textBody["messages"] as? [[String: Any]])?.first?["images"])
    }

    func testOpenAICompatibleRequestUsesContentParts() throws {
        let settings = LocalModelSettings(backend: .openAICompatible, endpoint: "http://127.0.0.1:1234/v1", model: "vision")
        let request = try LocalModelClient.chatRequest(settings: settings, prompt: "Describe", images: [try ChatImagePayload(data: Self.jpeg)])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let content = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["type"] as? String, "text")
        XCTAssertEqual(content.first?["text"] as? String, "Describe")
        let imageURL = try XCTUnwrap((content.last?["image_url"] as? [String: Any])?["url"] as? String)
        XCTAssertEqual(imageURL, "data:image/jpeg;base64,\(Self.jpeg.base64EncodedString())")
    }

    func testVisionCapabilityParsing() {
        XCTAssertEqual(LocalModelClient.ollamaSupportsVision(Data(#"{"capabilities":["completion","vision"]}"#.utf8)), true)
        XCTAssertEqual(LocalModelClient.ollamaSupportsVision(Data(#"{"capabilities":["completion"]}"#.utf8)), false)
        XCTAssertNil(LocalModelClient.ollamaSupportsVision(Data(#"{"details":{}}"#.utf8)))
        XCTAssertEqual(LocalModelClient.lmStudioSupportsVision(Data(#"{"models":[{"key":"m","type":"vlm"}]}"#.utf8), model: "m"), true)
        XCTAssertEqual(LocalModelClient.lmStudioSupportsVision(Data(#"{"models":[{"key":"m","type":"llm"}]}"#.utf8), model: "m"), false)
        XCTAssertEqual(LocalModelClient.lmStudioSupportsVision(Data(#"{"models":[{"key":"m","capabilities":{"vision":true}}]}"#.utf8), model: "m"), true)
        XCTAssertNil(LocalModelClient.lmStudioSupportsVision(Data(#"{"models":[{"key":"other","type":"vlm"}]}"#.utf8), model: "m"))
    }

    func testCodexImagesAreSeparateSingleValueOptionsInsideExec() throws {
        let arguments = try ProviderCommandBuilder.codexDiscussionArguments(
            workspacePath: "/tmp/w",
            imagePaths: ["/tmp/w/attached-image-1.png", "/tmp/w/attached-image-2.jpg"]
        )
        let exec = try XCTUnwrap(arguments.firstIndex(of: "exec"))
        XCTAssertEqual(Array(arguments[(exec + 1)...(exec + 2)]), ["--image=/tmp/w/attached-image-1.png", "--image=/tmp/w/attached-image-2.jpg"])
        XCTAssertEqual(arguments[exec + 3], "--skip-git-repo-check", "A flag must follow the images so Codex cannot read more values into --image.")
        XCTAssertEqual(arguments.last, "-")
        XCTAssertThrowsError(try ProviderCommandBuilder.codexDiscussionArguments(workspacePath: "/tmp/w", imagePaths: ["/tmp/a,b.png"]))
        XCTAssertThrowsError(try ProviderCommandBuilder.codexDiscussionArguments(workspacePath: "/tmp/w", imagePaths: ["relative.png"]))
        XCTAssertEqual(
            try ProviderCommandBuilder.codexDiscussionArguments(workspacePath: "/tmp/w"),
            try ProviderCommandBuilder.codexDiscussionArguments(workspacePath: "/tmp/w", imagePaths: [])
        )
    }

    func testClaudeImagesUseStreamJSONWithToolsStillDisabled() throws {
        let arguments = try ProviderCommandBuilder.claudeDiscussionArguments(streamJSONInput: true)
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--input-format")! + 1], "stream-json")
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--tools")! + 1], "")
        XCTAssertEqual(try ProviderCommandBuilder.claudeDiscussionArguments()[arguments.firstIndex(of: "--input-format")! + 1], "text")

        let line = try ProviderCommandBuilder.claudeStreamJSONUserMessage(prompt: "What is in it?", images: [try ChatImagePayload(data: Self.png)])
        XCTAssertEqual(line.last, 0x0A)
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1, "The message must be exactly one stream-json line.")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "user")
        let content = try XCTUnwrap((object["message"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["image", "text"])
        let source = try XCTUnwrap(content[0]["source"] as? [String: Any])
        XCTAssertEqual(source["media_type"] as? String, "image/png")
        XCTAssertEqual(source["data"] as? String, Self.png.base64EncodedString())
        XCTAssertEqual(content[1]["text"] as? String, "What is in it?")
    }

    // MARK: End to end with a local server

    func testLocalDiscussionSendsImagesStoresThemAndOnlyNotesThemLater() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, service) = try makeService(root: root)
        let modelList = Data(#"{"models":[{"name":"vision-test"}]}"#.utf8)
        let show = Data(#"{"capabilities":["completion","vision"],"model_info":{}}"#.utf8)
        let reply = Data([
            #"{"message":{"role":"assistant","content":"a red square"},"done":false}"#,
            #"{"done":true,"done_reason":"stop"}"#
        ].joined(separator: "\n").appending("\n").utf8)
        let server = try LoopbackHTTPServer { request in
            if request.method == "GET" { return .json(modelList) }
            if request.path.hasSuffix("/api/show") { return .json(show) }
            return .stream(reply)
        }
        defer { server.stop() }
        var settings = try service.settings()
        settings.localModel = LocalModelSettings(backend: .ollama, endpoint: "http://127.0.0.1:\(server.port)", model: "vision-test")
        try service.saveSettings(settings)
        let discussion = try service.createDiscussion(provider: .local)

        let output = try await service.sendDiscussionMessage(id: discussion.id, prompt: "What colour?", images: [Self.png])
        XCTAssertEqual(output.text, "a red square")
        let chats = server.requests.filter { $0.path.hasSuffix("/api/chat") }
        let firstMessage = try XCTUnwrap((chats.first?.jsonBody?["messages"] as? [[String: Any]])?.first)
        XCTAssertEqual(firstMessage["images"] as? [String], [Self.png.base64EncodedString()])

        let saved = try service.discussion(id: discussion.id)
        let attachment = try XCTUnwrap(saved.turns.first?.attachments.first)
        let url = service.discussionAttachmentURL(discussionID: discussion.id, attachment: attachment)
        XCTAssertEqual(try Data(contentsOf: url), Self.png)

        _ = try await service.sendDiscussionMessage(id: discussion.id, prompt: "And now?")
        let second = try XCTUnwrap((server.requests.filter { $0.path.hasSuffix("/api/chat") }.last?.jsonBody?["messages"] as? [[String: Any]])?.first)
        XCTAssertNil(second["images"], "Earlier images are not sent again.")
        XCTAssertTrue((second["content"] as? String ?? "").contains("image(s) were attached to this earlier message"))

        try service.removeDiscussion(id: discussion.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testLocalDiscussionRefusesImagesForTextOnlyModelWithoutKeepingThem() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, service) = try makeService(root: root)
        let server = try LoopbackHTTPServer { request in
            if request.method == "GET" { return .json(Data(#"{"models":[{"name":"text-only"}]}"#.utf8)) }
            if request.path.hasSuffix("/api/show") { return .json(Data(#"{"capabilities":["completion"]}"#.utf8)) }
            return .stream(Data())
        }
        defer { server.stop() }
        var settings = try service.settings()
        settings.localModel = LocalModelSettings(backend: .ollama, endpoint: "http://127.0.0.1:\(server.port)", model: "text-only")
        try service.saveSettings(settings)
        let discussion = try service.createDiscussion(provider: .local)

        do {
            _ = try await service.sendDiscussionMessage(id: discussion.id, prompt: "What colour?", images: [Self.png])
            XCTFail("A text-only model must not receive images.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("cannot read images"), error.localizedDescription)
        }
        XCTAssertFalse(server.requests.contains { $0.path.hasSuffix("/api/chat") })
    }

    // MARK: Moving the data root

    func testChangingTheDataRootCopiesImagesPrivatelyAndKeepsTheSource() async throws {
        let fixture = try makeRootChangeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        try await fixture.changeRoot()

        for (attachment, bytes) in zip(fixture.attachments, [Self.png, Self.jpeg]) {
            let copied = fixture.newStoreURL(attachment)
            XCTAssertEqual(try Data(contentsOf: copied), bytes)
            XCTAssertEqual(try permissions(copied), 0o600)
            XCTAssertEqual(try permissions(copied.deletingLastPathComponent()), 0o700)
            XCTAssertEqual(try Data(contentsOf: fixture.oldStoreURL(attachment)), bytes)
        }
        XCTAssertEqual(try permissions(fixture.newRoot.appendingPathComponent("discussion-attachments")), 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.newStoreURL(fixture.attachments[0]).deletingLastPathComponent().path)
        XCTAssertEqual(Set(names), Set(fixture.attachments.map(\.fileName)), "No temporary file is left behind.")
        XCTAssertEqual(try fixture.migratedRecord()?.turns.first?.attachments, fixture.attachments)
    }

    func testChangingTheDataRootSkipsAnImageThatIsAlreadyMissing() async throws {
        let fixture = try makeRootChangeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.removeItem(at: fixture.oldStoreURL(fixture.attachments[0]))

        try await fixture.changeRoot()

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.newStoreURL(fixture.attachments[0]).path))
        XCTAssertEqual(try Data(contentsOf: fixture.newStoreURL(fixture.attachments[1])), Self.jpeg)
        XCTAssertNotNil(try fixture.migratedRecord())
    }

    func testChangingTheDataRootSucceedsWhenTheWholeImageFolderIsMissing() async throws {
        let fixture = try makeRootChangeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let folder = fixture.oldRoot.appendingPathComponent("discussion-attachments")
        try FileManager.default.removeItem(at: folder)

        try await fixture.changeRoot()

        XCTAssertNotNil(try fixture.migratedRecord())
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "Nothing is created in the old root.")
    }

    func testChangingTheDataRootRefusesLinkedOrAlteredImagesBeforeCopyingTheChat() async throws {
        let elsewhereName = "elsewhere"
        let tamperings: [(String, (RootChangeFixture) throws -> Void)] = [
            ("linked image", { fixture in
                let url = fixture.oldStoreURL(fixture.attachments[0])
                let elsewhere = fixture.root.appendingPathComponent(elsewhereName)
                try FileManager.default.moveItem(at: url, to: elsewhere)
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: elsewhere)
            }),
            ("dangling link", { fixture in
                let url = fixture.oldStoreURL(fixture.attachments[0])
                try FileManager.default.removeItem(at: url)
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: fixture.root.appendingPathComponent("nothing"))
            }),
            ("linked chat folder", { fixture in
                let folder = fixture.oldStoreURL(fixture.attachments[0]).deletingLastPathComponent()
                let elsewhere = fixture.root.appendingPathComponent(elsewhereName)
                try FileManager.default.moveItem(at: folder, to: elsewhere)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
            }),
            ("altered image", { fixture in
                try (Self.png + Data([0])).write(to: fixture.oldStoreURL(fixture.attachments[0]))
            })
        ]
        for (name, tamper) in tamperings {
            let fixture = try makeRootChangeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            try tamper(fixture)
            do {
                try await fixture.changeRoot()
                XCTFail("A \(name) must stop the root change.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("A chat image in the old data root was changed or is not a regular file"),
                    "\(name): \(error.localizedDescription)"
                )
            }
            XCTAssertNil(try fixture.migratedRecord(), "\(name): no record may exist without its images.")
            XCTAssertEqual(
                try WorkspaceRootConfigurationStore.load(privateRootURL: fixture.privateRoot)?.selectedRootURL.lastPathComponent,
                fixture.oldRoot.lastPathComponent,
                name
            )
        }
    }

    func testChangingTheDataRootAcceptsIdenticalCopiesOnRetryButNotDifferentOnes() async throws {
        let fixture = try makeRootChangeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // An earlier attempt copied the first image; the second one conflicts.
        let first = fixture.newStoreURL(fixture.attachments[0])
        let second = fixture.newStoreURL(fixture.attachments[1])
        try FileManager.default.createDirectory(at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ChatAttachmentStore.writeNewPrivateFile(Self.png, to: first)
        let different = Data(Self.jpeg.reversed())
        try ChatAttachmentStore.writeNewPrivateFile(different, to: second)

        do {
            try await fixture.changeRoot()
            XCTFail("A different image at the destination must stop the root change.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("different chat image \(fixture.attachments[1].fileName)"), error.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: second), different, "Nothing is overwritten.")
        XCTAssertNil(try fixture.migratedRecord())

        try FileManager.default.removeItem(at: second)
        try await fixture.changeRoot()
        XCTAssertEqual(try Data(contentsOf: first), Self.png)
        XCTAssertEqual(try Data(contentsOf: second), Self.jpeg)
        XCTAssertNotNil(try fixture.migratedRecord())
    }

    // MARK: Helpers

    private struct RootChangeFixture {
        let root: URL
        let discussionID: UUID
        let attachments: [ChatAttachment]
        var privateRoot: URL { root.appendingPathComponent("private", isDirectory: true) }
        var oldRoot: URL { root.appendingPathComponent("old-data", isDirectory: true) }
        var newRoot: URL { root.appendingPathComponent("new-data", isDirectory: true) }

        func oldStoreURL(_ attachment: ChatAttachment) -> URL { imageURL(attachment, in: oldRoot) }
        func newStoreURL(_ attachment: ChatAttachment) -> URL { imageURL(attachment, in: newRoot) }

        private func imageURL(_ attachment: ChatAttachment, in dataRoot: URL) -> URL {
            dataRoot.appendingPathComponent("discussion-attachments/\(discussionID.uuidString.lowercased())/\(attachment.fileName)")
        }

        func changeRoot() async throws {
            _ = try await WorkspaceRootCoordinator.changeRoot(to: newRoot, privateRootURL: privateRoot)
        }

        func migratedRecord() throws -> DiscussionRecord? {
            try DiscussionStore(rootURL: newRoot.appendingPathComponent("discussions", isDirectory: true)).record(id: discussionID)
        }
    }

    /// A data root with one chat whose only turn carries a PNG and a JPEG. The
    /// folder is outside this repository, where a data root is not allowed.
    private func makeRootChangeFixture() throws -> RootChangeFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentBridge-ImageMigration-\(UUID().uuidString.lowercased())", isDirectory: true)
        let oldRoot = root.appendingPathComponent("old-data", isDirectory: true)
        let privateRoot = root.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: oldRoot, withIntermediateDirectories: true)
        try WorkspaceRootConfigurationStore.save(selectedRootURL: oldRoot, priorRootURLs: [], privateRootURL: privateRoot)
        let service = try BridgeService(store: AuditStore(rootURL: privateRoot, workspaceRootURL: oldRoot, managedWorkspaceRoots: []))
        var discussion = try service.createDiscussion(provider: .codex)
        let attachments = try service.chatAttachmentStore.save(
            [try ChatImagePayload(data: Self.png), try ChatImagePayload(data: Self.jpeg)],
            discussionID: discussion.id
        )
        discussion.turns.append(DiscussionTurn(
            provider: .codex, accountProfileID: AccountProfile.defaultID(for: .codex),
            sourceSharedMemoryConsent: true, isShareable: false,
            userText: "look", assistantText: "seen", attachments: attachments
        ))
        discussion.revision += 1
        _ = try service.discussionStore.save(discussion)
        return RootChangeFixture(root: root, discussionID: discussion.id, attachments: attachments)
    }

    private func permissions(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private func makeService(root: URL) throws -> (AuditStore, BridgeService) {
        let dataRoot = root.appendingPathComponent("user-data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let store = try AuditStore(
            rootURL: root.appendingPathComponent("state", isDirectory: true),
            workspaceRootURL: dataRoot,
            managedWorkspaceRoots: []
        )
        return (store, try BridgeService(store: store, baseEnvironment: ["HOME": root.path, "USER": "attachment-test"]))
    }

    private func temporaryDirectory() throws -> URL {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let parent = packageRoot.appendingPathComponent("build/test-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard let resolved = parent.path.withCString({ realpath($0, nil) }) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("AgentBridge-Attachments-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return root
    }
}
