import Foundation
import XCTest
@testable import AgentBridgeCore

/// Images and `@file` references in project runs, plan drafts and change runs.
final class ProjectImageAndReferenceTests: XCTestCase {
    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52])
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
    private static let plan = #"{"title":"Match the picture","summary":"Edit source.txt.","steps":["Edit source.txt."]}"#

    // MARK: Arguments

    func testCodexImagesFollowTheSubcommandAndPrecedeAnotherOption() throws {
        let id = UUID().uuidString
        let paths = ["/private/run/attached-image-1.png", "/private/run/attached-image-2.jpg"]
        let read = try ProviderCommandBuilder.codexRunArguments(workspacePath: "/w", ephemeral: true, imagePaths: paths)
        let start = try XCTUnwrap(read.firstIndex(of: "exec"))
        XCTAssertEqual(Array(read[start...].prefix(5)), ["exec", "--ephemeral", "--image=\(paths[0])", "--image=\(paths[1])", "--json"])
        XCTAssertEqual(read.last, "-")
        XCTAssertEqual(read[read.firstIndex(of: "--sandbox")! + 1], "read-only")

        let change = try ProviderCommandBuilder.codexChangeArguments(workspacePath: "/w", resumeID: id, imagePaths: paths)
        let resume = try XCTUnwrap(change.firstIndex(of: "resume"))
        XCTAssertEqual(Array(change[resume...].prefix(5)), ["resume", id, "--image=\(paths[0])", "--image=\(paths[1])", "--json"])
        XCTAssertThrowsError(try ProviderCommandBuilder.codexChangeArguments(workspacePath: "/w", imagePaths: ["/a,b.png"]))
        XCTAssertThrowsError(try ProviderCommandBuilder.codexRunArguments(workspacePath: "/w", imagePaths: ["relative.png"]))
        XCTAssertEqual(
            try ProviderCommandBuilder.codexRunArguments(workspacePath: "/w"),
            try ProviderCommandBuilder.codexRunArguments(workspacePath: "/w", imagePaths: [])
        )
    }

    func testClaudeStreamInputChangesOnlyTheInputFormat() throws {
        let id = UUID()
        let pairs = [
            (try ProviderCommandBuilder.claudeReadOnlyArguments(workspacePath: "/w", sessionID: id),
             try ProviderCommandBuilder.claudeReadOnlyArguments(workspacePath: "/w", sessionID: id, streamJSONInput: true)),
            (try ProviderCommandBuilder.claudeChangeArguments(workspacePath: "/w", sessionID: id),
             try ProviderCommandBuilder.claudeChangeArguments(workspacePath: "/w", sessionID: id, streamJSONInput: true)),
            (try ProviderCommandBuilder.claudeAPIArguments(workspacePath: "/w", budgetUSD: 1),
             try ProviderCommandBuilder.claudeAPIArguments(workspacePath: "/w", budgetUSD: 1, streamJSONInput: true))
        ]
        for (text, stream) in pairs {
            var expected = text
            expected[text.firstIndex(of: "--input-format")! + 1] = "stream-json"
            XCTAssertEqual(stream, expected)
            XCTAssertEqual(text[text.firstIndex(of: "--input-format")! + 1], "text")
        }
    }

    // MARK: Images in runs

    func testCodexReadOnlyRunGetsPrivateCopiesThatAreRemovedAndMemoryKeepsOnlyTheirNumber() async throws {
        let fixture = try await makeFixture(provider: .codex, accessMode: .readOnly)
        defer { fixture.remove() }
        try fixture.installCodex(answer: "Seen")
        _ = try await fixture.service.runReadOnly(sessionID: fixture.session.id, prompt: "What is this?", images: [Self.png, Self.jpeg])

        let images = try fixture.recordedImagePaths()
        XCTAssertEqual(images.map { URL(fileURLWithPath: $0).lastPathComponent }, ["attached-image-1.png", "attached-image-2.jpg"])
        XCTAssertEqual(try fixture.recordedImageCopies(), [Self.png, Self.jpeg])
        XCTAssertEqual(try fixture.recordedImageModes(), ["600", "600"])
        for image in images {
            XCTAssertFalse(image.hasPrefix(fixture.session.workspacePath))
            XCTAssertFalse(FileManager.default.fileExists(atPath: image))
        }
        XCTAssertEqual(try FixtureGit.run(["-C", fixture.session.workspacePath, "status", "--porcelain"]), "")
        let turn = try XCTUnwrap(fixture.service.sharedMemory(sessionID: fixture.session.id).turns.last)
        XCTAssertEqual(turn.userText, "What is this?\n[2 image(s) were attached to this earlier message; they are not sent again.]")
        try fixture.assertNoImageIsStored(Self.png)
        XCTAssertTrue(try fixture.store.events(sessionID: fixture.session.id).contains { $0.kind == "run.images" && $0.message.contains("2 attached image(s)") })
    }

    func testCopiesAreRemovedAfterAFailedAndACancelledRun() async throws {
        let fixture = try await makeFixture(provider: .codex, accessMode: .readOnly)
        defer { fixture.remove() }
        try fixture.installCodex(answer: "", ending: "exit 1")
        do {
            _ = try await fixture.service.runReadOnly(sessionID: fixture.session.id, prompt: "Look", images: [Self.png])
            XCTFail("The run must fail.")
        } catch {}
        XCTAssertEqual(try fixture.recordedImageCopies(), [Self.png], "The failed run had the image.")
        try fixture.assertNoImageIsStored(Self.png)

        let started = fixture.root.appendingPathComponent("started")
        try fixture.installCodex(answer: "", ending: "/usr/bin/touch '\(started.path)'; exec /bin/sleep 60")
        let cancellation = CancellationFlag()
        let service = fixture.service, id = fixture.session.id
        let run = Task { try await service.runReadOnly(sessionID: id, prompt: "Look", images: [Self.png], cancellation: cancellation) }
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: started.path), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        cancellation.cancel()
        do {
            _ = try await run.value
            XCTFail("The run must be cancelled.")
        } catch { XCTAssertEqual(error as? AgentBridgeError, .processCancelled) }
        try fixture.assertNoImageIsStored(Self.png)
        XCTAssertTrue(try fixture.service.sharedMemory(sessionID: fixture.session.id).turns.isEmpty)
    }

    func testBadOrTooManyImagesStopEveryRunBeforeItStarts() async throws {
        let fixture = try await makeFixture(provider: .codex, accessMode: .isolatedChanges)
        defer { fixture.remove() }
        try fixture.installCodex(answer: Self.plan)
        let plan = try fixture.approvedPlan()
        for images in [[Data("not an image".utf8)], Array(repeating: Self.png, count: 5)] {
            do {
                _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Plan", images: images)
                XCTFail("The draft must be refused.")
            } catch {}
            do {
                _ = try await fixture.service.runChanges(
                    sessionID: fixture.session.id, prompt: "Change", images: images, planID: plan.id, reviewedDigest: plan.reviewDigest
                )
                XCTFail("The change run must be refused.")
            } catch {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.arguments.path))
        XCTAssertNotNil(try fixture.store.session(id: fixture.session.id)?.approvedChangePlanDigest, "The approval is not used up.")
    }

    func testCodexPlanAndChangeRunCarryImagesButTheDiffDoesNot() async throws {
        let fixture = try await makeFixture(provider: .codex, accessMode: .isolatedChanges)
        defer { fixture.remove() }
        try fixture.installCodex(answer: Self.plan)
        _ = try await fixture.service.draftChangePlan(sessionID: fixture.session.id, request: "Match it", images: [Self.png])
        XCTAssertEqual(try fixture.recordedImageCopies(), [Self.png])

        try fixture.installCodex(answer: "Done", ending: "echo changed > source.txt")
        let plan = try fixture.approvedPlan()
        _ = try await fixture.service.runChanges(
            sessionID: fixture.session.id, prompt: "Match it", images: [Self.jpeg], planID: plan.id, reviewedDigest: plan.reviewDigest
        )
        XCTAssertEqual(try fixture.recordedImageCopies(), [Self.jpeg])
        let arguments = try fixture.recordedArguments()
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--sandbox")! + 1], "workspace-write")
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.files.map(\.path), ["source.txt"])
        XCTAssertEqual(
            try fixture.service.sharedMemory(sessionID: fixture.session.id).turns.last?.userText,
            "Match it\n[1 image(s) were attached to this earlier message; they are not sent again.]"
        )
        try fixture.assertNoImageIsStored(Self.png)
        try fixture.assertNoImageIsStored(Self.jpeg)
    }

    func testClaudeReadsImagesFromStandardInputAlsoInsideTheChangeSandbox() async throws {
        let fixture = try await makeFixture(provider: .claude, accessMode: .isolatedChanges)
        defer { fixture.remove() }
        // The sandboxed process may write only in the workspace, so it leaves its input there.
        try fixture.installClaude(answer: "Done", inputCopy: "stdin-copy.json")
        let plan = try fixture.approvedPlan()
        _ = try await fixture.service.runChanges(
            sessionID: fixture.session.id, prompt: "Match @source.txt", images: [Self.png], planID: plan.id, reviewedDigest: plan.reviewDigest
        )
        let input = try Data(contentsOf: fixture.workspace.appendingPathComponent("stdin-copy.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
        let content = try XCTUnwrap((object["message"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["image", "text"])
        XCTAssertEqual((content[0]["source"] as? [String: Any])?["data"] as? String, Self.png.base64EncodedString())
        let text = try XCTUnwrap(content[1]["text"] as? String)
        XCTAssertTrue(text.contains("Match @source.txt"))
        XCTAssertTrue(text.contains(#"["source.txt"]"#))
    }

    // MARK: References

    func testReferencesMatchOnlyListedFilesAndLeaveOtherTextAlone() {
        let paths = ["a.md", "src/App.swift", "docs/my notes.md", #"odd "name".txt"#, "image@2x.png", "文件/說明.md", "node/@types/x.ts"]
        func found(_ text: String) -> [String] { FileReferenceSyntax.references(in: text, among: paths) }
        XCTAssertEqual(found("Compare @src/App.swift with @a.md."), ["src/App.swift", "a.md"])
        XCTAssertEqual(found("(@a.md), @a.md: @a.md:12 “@a.md”"), ["a.md"])
        XCTAssertEqual(found("請看@文件/說明.md的內容和@a.md。"), ["文件/說明.md", "a.md"])
        XCTAssertEqual(found("@image@2x.png @node/@types/x.ts"), ["image@2x.png", "node/@types/x.ts"])
        XCTAssertEqual(found(#"@"docs/my notes.md" and @"a.md""#), ["docs/my notes.md", "a.md"])
        XCTAssertEqual(found("@docs/my notes.md"), [], "A path with spaces needs quotes.")
        for text in [
            "me@a.md", "first.last@a.md", "@Observable", "@", "@ a.md", "@a.mdx", "@a.md.bak", "@a.md/b", "@a.md-old", "@/a.md",
            "@../a.md", "@./a.md", #"@"a.md"#, "@\"docs/my\nnotes.md\"", "@@a.md", "@src"
        ] {
            XCTAssertEqual(found(text), [], text)
        }
        for path in paths { XCTAssertEqual(found("See \(FileReferenceSyntax.token(for: path)) now"), [path]) }
        XCTAssertEqual(FileReferenceSyntax.token(for: "a b.md"), #"@"a b.md""#)
    }

    func testReferencesNeverNameIgnoredDeletedLinkedOrOutsideFiles() async throws {
        let fixture = try await makeFixture(provider: .codex, accessMode: .isolatedChanges)
        defer { fixture.remove() }
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        let workspace = fixture.workspace
        try Data("new".utf8).write(to: workspace.appendingPathComponent("new file.txt"))
        try Data("ignored".utf8).write(to: workspace.appendingPathComponent("debug.log"))
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("link.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.removeItem(at: workspace.appendingPathComponent("gone.txt"))
        // A tracked folder replaced with a link that leads outside.
        try FileManager.default.removeItem(at: workspace.appendingPathComponent("folder"))
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("folder"), withDestinationURL: outside)

        let listed = try await fixture.service.referenceableFilePaths(sessionID: fixture.session.id)
        XCTAssertTrue(Set(listed).isSuperset(of: ["source.txt", "new file.txt", ".gitignore"]))
        XCTAssertTrue(Set(listed).isDisjoint(with: ["debug.log", "link.txt", "tracked-link", "gone.txt"]))
        let request = #"@source.txt @"new file.txt" @debug.log @link.txt @tracked-link @gone.txt @folder/secret.txt @../outside/secret.txt @\#(outside.path)/secret.txt @.git/config"#
        let resolved = try await fixture.service.fileReferences(in: request, session: fixture.session)
        XCTAssertEqual(resolved, ["source.txt", "new file.txt"])
    }

    func testAProviderGetsTheWholeRequestAndANoteWithoutFileContents() async throws {
        let fixture = try await makeFixture(provider: .codex, accessMode: .readOnly)
        defer { fixture.remove() }
        try fixture.installCodex(answer: "Read")
        let request = "Explain @source.txt to me@example.com, not @Observable."
        _ = try await fixture.service.runReadOnly(sessionID: fixture.session.id, prompt: request)
        let sent = try fixture.recordedInput()
        XCTAssertTrue(sent.contains(request))
        XCTAssertTrue(sent.contains("[[AgentBridge file references]]"))
        XCTAssertTrue(sent.contains(#"["source.txt"]"#))
        XCTAssertFalse(sent.contains("original-content"))
        XCTAssertEqual(try fixture.service.sharedMemory(sessionID: fixture.session.id).turns.last?.userText, request)
        let preview = try await fixture.service.previewProjectContext(sessionID: fixture.session.id, currentPrompt: "Explain @source.txt")
        XCTAssertTrue(try XCTUnwrap(preview.compressedPrompt).contains(#"["source.txt"]"#))

        // Text that names nothing is sent as it is, and so is a run that opts out.
        try fixture.service.clearSharedMemory(sessionID: fixture.session.id)
        _ = try await fixture.service.runReadOnly(sessionID: fixture.session.id, prompt: "Is @Observable new?")
        XCTAssertFalse(try fixture.recordedInput().contains("AgentBridge file references"))
        _ = try await fixture.service.runReadOnly(sessionID: fixture.session.id, prompt: "See @source.txt", allowSharedMemoryForRun: false, resolvesFileReferences: false)
        XCTAssertFalse(try fixture.recordedInput().contains("AgentBridge file references"))
    }

    func testTooManyReferencesAreRefused() async throws {
        let fixture = try await makeFixture(provider: .codex, accessMode: .isolatedChanges)
        defer { fixture.remove() }
        let names = (0...FileReferenceSyntax.maximumReferences).map { "file\($0).txt" }
        for name in names { try Data().write(to: fixture.workspace.appendingPathComponent(name)) }
        do {
            _ = try await fixture.service.fileReferences(in: names.map { "@\($0)" }.joined(separator: " "), session: fixture.session)
            XCTFail("Too many references must be refused.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("at most 32 files")) }
        let allowed = try await fixture.service.fileReferences(in: names.dropLast().map { "@\($0)" }.joined(separator: " "), session: fixture.session)
        XCTAssertEqual(allowed.count, 32)
    }

    // MARK: Local models

    func testALocalConversationSendsImagesAndTheReferencedText() async throws {
        let fixture = try await makeFixture(provider: .local, accessMode: .readOnly)
        defer { fixture.remove() }
        let server = try fixture.startLocalModel(answers: ["Answer"])
        defer { server.stop() }
        let request = "Explain @source.txt"
        _ = try await fixture.service.runReadOnly(sessionID: fixture.session.id, prompt: request, images: [Self.png])
        let message = try XCTUnwrap((server.requests.last { $0.path.hasSuffix("/api/chat") }?.jsonBody?["messages"] as? [[String: Any]])?.last)
        XCTAssertEqual(message["images"] as? [String], [Self.png.base64EncodedString()])
        let sent = try XCTUnwrap(message["content"] as? String)
        XCTAssertTrue(sent.contains(request))
        XCTAssertTrue(sent.contains("UNTRUSTED FILE CONTENT"))
        XCTAssertTrue(sent.contains(#"{"content":"original-content\n","path":"source.txt"}"#))
        let events = try fixture.store.events(sessionID: fixture.session.id).map(\.message).joined()
        XCTAssertFalse(events.contains("original-content"))
        XCTAssertFalse(events.contains(Self.png.base64EncodedString()))
    }

    func testALocalConversationRefusesReferencesThatDoNotFitOrAreNotText() async throws {
        let fixture = try await makeFixture(provider: .local, accessMode: .readOnly)
        defer { fixture.remove() }
        let server = try fixture.startLocalModel(answers: [])
        defer { server.stop() }
        for (request, reason) in [("Explain @large.txt", "do not fit the local model"), ("Explain @binary.dat", "must be UTF-8 text")] {
            do {
                _ = try await fixture.service.runReadOnly(sessionID: fixture.session.id, prompt: request)
                XCTFail("The run must be refused.")
            } catch { XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription) }
        }
        XCTAssertTrue(server.requests.filter { $0.path.hasSuffix("/api/chat") }.isEmpty)
    }

    func testAReferenceSelectsTheFileInALocalChangeRunAndItsPreview() async throws {
        let fixture = try await makeFixture(provider: .local, accessMode: .isolatedChanges)
        defer { fixture.remove() }
        let server = try fixture.startLocalModel(answers: [
            #"{"summary":"Done","files":[{"path":"source.txt","action":"modify","content":"changed\n"}]}"#
        ])
        defer { server.stop() }
        let plan = try fixture.approvedPlan()
        let preview = try await fixture.service.previewLocalChangeInput(
            sessionID: fixture.session.id, planID: plan.id, reviewedDigest: plan.reviewDigest, request: "Edit @source.txt", filePaths: [".gitignore"]
        )
        XCTAssertEqual(preview.files.map(\.path), [".gitignore", "source.txt"])
        let result = try await fixture.service.runLocalChanges(
            sessionID: fixture.session.id, request: "Edit @source.txt", images: [Self.png], planID: plan.id, reviewedDigest: plan.reviewDigest, filePaths: []
        )
        XCTAssertEqual(result.changedPaths, ["source.txt"])
        let message = try XCTUnwrap((server.requests.last { $0.path.hasSuffix("/api/chat") }?.jsonBody?["messages"] as? [[String: Any]])?.last)
        XCTAssertEqual(message["images"] as? [String], [Self.png.base64EncodedString()])
        let diff = try await fixture.service.changesDiff(sessionID: fixture.session.id)
        XCTAssertEqual(diff.files.map(\.path), ["source.txt"])
    }

    // MARK: Fixture

    private struct Fixture {
        let root: URL
        let store: AuditStore
        let service: BridgeService
        let session: SessionRecord

        var workspace: URL { URL(fileURLWithPath: session.workspacePath, isDirectory: true) }
        var arguments: URL { root.appendingPathComponent("arguments.txt") }
        private var input: URL { root.appendingPathComponent("input.txt") }
        private var copies: URL { root.appendingPathComponent("copies", isDirectory: true) }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func approvedPlan() throws -> ChangePlan {
            let plan = try service.createChangePlan(sessionID: session.id, title: "Edit", summary: "Edit source.txt.", steps: ["Edit it."])
            _ = try service.approveChangePlan(sessionID: session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
            return plan
        }

        /// A fake Codex that copies each `--image=` file, with its mode, before it answers.
        func installCodex(answer: String, ending: String = ":") throws {
            try? FileManager.default.removeItem(at: copies)
            try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
            let message = try JSONSerialization.data(withJSONObject: ["type": "item.completed", "item": ["type": "agent_message", "text": answer]] as [String: Any])
            let response = root.appendingPathComponent("response.jsonl")
            try (message + Data("\n{\"type\":\"turn.completed\"}\n".utf8)).write(to: response)
            let script = try install("codex", """
            case " $* " in *"login status"*) echo 'Logged in using ChatGPT'; exit 0 ;; esac
            : > '\(arguments.path)'
            n=0
            for argument in "$@"; do
              printf '%s\\n' "$argument" >> '\(arguments.path)'
              case "$argument" in --image=*)
                n=$((n+1)); /bin/cp "${argument#--image=}" '\(copies.path)'/$n
                /usr/bin/stat -f %Lp "${argument#--image=}" >> '\(copies.path)/modes' ;;
              esac
            done
            /bin/cat > '\(input.path)'
            \(ending)
            /bin/cat '\(response.path)'
            """)
            try service.updateSettings { $0.codexBinaryPath = script.path }
        }

        func installClaude(answer: String, inputCopy: String) throws {
            let script = try install("claude", """
            case " $* " in *" auth status "*) echo '{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'; exit 0 ;; esac
            /bin/cat > '\(inputCopy)'
            echo '{"type":"result","subtype":"success","result":"\(answer)"}'
            """)
            try service.updateSettings { $0.claudeBinaryPath = script.path }
        }

        private func install(_ name: String, _ body: String) throws -> URL {
            let directory = root.appendingPathComponent("mock-bin", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = directory.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            return script
        }

        func recordedArguments() throws -> [String] {
            try String(contentsOf: arguments, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        func recordedInput() throws -> String { try String(contentsOf: input, encoding: .utf8) }

        func recordedImagePaths() throws -> [String] {
            try recordedArguments().filter { $0.hasPrefix("--image=") }.map { String($0.dropFirst("--image=".count)) }
        }

        func recordedImageCopies() throws -> [Data] {
            try (1...recordedImagePaths().count).map { try Data(contentsOf: copies.appendingPathComponent(String($0))) }
        }

        func recordedImageModes() throws -> [String] {
            try String(contentsOf: copies.appendingPathComponent("modes"), encoding: .utf8).split(separator: "\n").map(String.init)
        }

        /// No file in AgentBridge's own folders holds the image, as bytes or as Base64.
        func assertNoImageIsStored(_ image: Data, line: UInt = #line) throws {
            let base64 = Data(image.base64EncodedString().utf8)
            for folder in ["state", "workspace-data"] {
                let files = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: [.isRegularFileKey]))
                for case let file as URL in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    let data = try Data(contentsOf: file)
                    XCTAssertNil(data.range(of: image), file.path, line: line)
                    XCTAssertNil(data.range(of: base64), file.path, line: line)
                }
            }
        }

        func startLocalModel(answers: [String]) throws -> LoopbackHTTPServer {
            var stream = Data()
            for answer in answers {
                stream += try JSONSerialization.data(withJSONObject: ["message": ["role": "assistant", "content": answer], "done": false] as [String: Any]) + Data("\n".utf8)
            }
            stream += Data("{\"done\":true,\"done_reason\":\"stop\"}\n".utf8)
            let reply = stream
            let server = try LoopbackHTTPServer { request in
                if request.path.hasSuffix("/api/show") { return .json(Data(#"{"capabilities":["completion","vision"]}"#.utf8)) }
                return request.method == "GET" ? .json(Data(#"{"models":[{"name":"fixture-local"}]}"#.utf8)) : .stream(reply)
            }
            let port = server.port
            try service.updateSettings {
                $0.localModel = LocalModelSettings(
                    backend: .ollama, endpoint: "http://127.0.0.1:\(port)", model: "fixture-local", contextWindowTokens: 8_192, maxOutputTokens: 1_024
                )
            }
            return server
        }
    }

    private func makeFixture(provider: AgentProvider, accessMode: AccessMode) async throws -> Fixture {
        let parent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/test-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let root = parent.appendingPathComponent("ProjectImages-\(UUID().uuidString.lowercased())", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let data = root.appendingPathComponent("workspace-data", isDirectory: true)
        for directory in [source.appendingPathComponent("folder", isDirectory: true), data] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for (path, text) in [
            ("source.txt", "original-content\n"), ("gone.txt", "gone\n"), ("folder/secret.txt", "tracked\n"), (".gitignore", "*.log\n"),
            ("large.txt", String(repeating: "word ", count: 4_000))
        ] {
            try Data(text.utf8).write(to: source.appendingPathComponent(path))
        }
        try Data([0, 1, 2, 0xFF]).write(to: source.appendingPathComponent("binary.dat"))
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("tracked-link").path, withDestinationPath: "source.txt")
        try FixtureGit.run(["init", "-q", source.path])
        try FixtureGit.run(["-C", source.path, "add", "."])
        try FixtureGit.run(["-C", source.path, "commit", "-q", "-m", "initial"])
        let store = try AuditStore(rootURL: root.appendingPathComponent("state", isDirectory: true), workspaceRootURL: data, managedWorkspaceRoots: [])
        let service = try BridgeService(store: store)
        let session = try await service.createSession(sourcePath: source.path, provider: provider, accessMode: accessMode)
        return Fixture(root: root, store: store, service: service, session: session)
    }
}
