import AgentBridgeCore
import AppKit
import XCTest
@testable import AgentBridgeApp

/// Each chat keeps its own unsent text, images and sharing choice.
@MainActor
final class DiscussionDraftTests: XCTestCase {
    func testDraftsStayWithTheirChatWhenSwitching() throws {
        let (model, first, second) = try makeModelWithTwoChats()
        let picture = image()
        model.chats.openDiscussion(first.id)
        model.chats.updateDraft(for: first.id) { $0.text = "only for the first chat" }
        model.chats.addDraftImages([picture], to: first.id)

        model.chats.openDiscussion(second.id)
        XCTAssertEqual(model.chats.draft(for: second.id), DiscussionDraft())
        model.chats.updateDraft(for: second.id) { $0.text = "second" }
        // An image whose reading began in the first chat still lands there.
        let late = image()
        model.chats.addDraftImages([late], to: first.id)

        model.chats.openDiscussion(first.id)
        XCTAssertEqual(model.chats.draft(for: first.id).text, "only for the first chat")
        XCTAssertEqual(model.chats.draft(for: first.id).images, [picture, late])
        XCTAssertEqual(model.chats.draft(for: second.id).text, "second")
        XCTAssertEqual(model.chats.draft(for: second.id).images, [])
    }

    func testImagesOverTheLimitAreLeftOutOfTheDraft() throws {
        let (model, first, _) = try makeModelWithTwoChats()
        let images = (0...ChatImagePayload.maximumImagesPerTurn).map { _ in image() }
        model.chats.addDraftImages(images, to: first.id)
        XCTAssertEqual(model.chats.draft(for: first.id).images, Array(images.dropLast()))
        XCTAssertNotNil(model.errorMessage)
    }

    func testTurningOffSharingAppliesOnlyToThatChatUntilItsAccountChanges() throws {
        let (model, first, second) = try makeModelWithTwoChats()
        XCTAssertTrue(model.chats.nextTurnIsShareable(in: first), "The default account allows sharing.")
        model.chats.updateDraft(for: first.id) { $0.isKeptPrivate = true }
        XCTAssertFalse(model.chats.nextTurnIsShareable(in: first))
        XCTAssertTrue(model.chats.nextTurnIsShareable(in: second))

        model.chats.setDiscussionTarget(id: first.id, provider: .claude, profileID: AccountProfile.defaultID(for: .claude))
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.chats.draft(for: first.id).isKeptPrivate)
    }

    func testASuccessfulSendClearsOnlyTheSentChatEvenWhenAnotherIsSelected() async throws {
        let (model, first, second) = try makeModelWithTwoChats()
        model.chats.openDiscussion(first.id)
        model.chats.updateDraft(for: first.id) { $0.text = "sent"; $0.isKeptPrivate = true }
        model.chats.addDraftImages([image()], to: first.id)
        model.chats.updateDraft(for: second.id) { $0.text = "sent" }
        let waiting = image()
        model.chats.addDraftImages([waiting], to: second.id)

        let succeeded = await send(in: first.id, model: model) {
            model.chats.openDiscussion(second.id)
        }

        XCTAssertTrue(succeeded, model.errorMessage ?? "")
        XCTAssertEqual(model.chats.draft(for: first.id).text, "")
        XCTAssertEqual(model.chats.draft(for: first.id).images, [])
        XCTAssertTrue(model.chats.draft(for: first.id).isKeptPrivate, "The sharing choice outlives a send.")
        XCTAssertEqual(model.chats.draft(for: second.id).text, "sent")
        XCTAssertEqual(model.chats.draft(for: second.id).images, [waiting])
        let turn = try XCTUnwrap(model.service?.discussion(id: first.id).turns.first)
        XCTAssertEqual(turn.attachments.count, 1)
        XCTAssertFalse(turn.isShareable)
    }

    func testASuccessfulSendKeepsWhatWasChangedMeanwhile() async throws {
        let (model, first, _) = try makeModelWithTwoChats()
        model.chats.updateDraft(for: first.id) { $0.text = "sent" }
        model.chats.addDraftImages([image()], to: first.id)
        let added = image()

        let succeeded = await send(in: first.id, model: model) {
            model.chats.updateDraft(for: first.id) { $0.text = "a new thought" }
            model.chats.addDraftImages([added], to: first.id)
        }

        XCTAssertTrue(succeeded, model.errorMessage ?? "")
        XCTAssertEqual(model.chats.draft(for: first.id).text, "a new thought")
        XCTAssertEqual(model.chats.draft(for: first.id).images, [added])
    }

    func testAFailedSendKeepsTheDraft() async throws {
        let (model, first, second) = try makeModelWithTwoChats(codexSucceeds: false)
        model.chats.updateDraft(for: first.id) { $0.text = "keep me" }
        model.chats.addDraftImages([image()], to: first.id)
        let before = model.chats.draft(for: first.id)

        let succeeded = await send(in: first.id, model: model) {
            model.chats.openDiscussion(second.id)
        }

        XCTAssertFalse(succeeded)
        XCTAssertEqual(model.chats.draft(for: first.id), before)
    }

    func testRemovingAChatDropsItsDraft() throws {
        let (model, first, second) = try makeModelWithTwoChats()
        model.chats.updateDraft(for: first.id) { $0.text = "first" }
        model.chats.updateDraft(for: second.id) { $0.text = "second" }

        model.chats.confirmDiscussionRemoval(first)
        XCTAssertEqual(Array(model.chats.discussionDrafts.keys), [second.id])
        // A late edit does not bring the draft of a removed chat back.
        model.chats.updateDraft(for: first.id) { $0.text = "late" }
        XCTAssertNil(model.chats.discussionDrafts[first.id])

        // Removed by the CLI or another window, and noticed on refresh.
        try XCTUnwrap(model.service).removeDiscussion(id: second.id)
        model.chats.refreshDiscussions()
        XCTAssertTrue(model.chats.discussionDrafts.isEmpty)
    }

    // MARK: Helpers

    private func send(in id: UUID, model: AppModel, whileRunning: () -> Void) async -> Bool {
        let finished = expectation(description: "send finished")
        var result = false
        let draft = model.chats.draft(for: id)
        model.chats.sendDraft(draft, as: draft.text, in: id) {
            result = $0
            finished.fulfill()
        }
        whileRunning()
        await fulfillment(of: [finished], timeout: 30)
        return result
    }

    private func image() -> PendingImageAttachment {
        PendingImageAttachment(
            data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D]),
            thumbnail: NSImage(size: NSSize(width: 1, height: 1))
        )
    }

    /// Two Codex chats over a stand-in `codex` that answers or fails at once.
    private func makeModelWithTwoChats(codexSucceeds: Bool = true) throws -> (AppModel, DiscussionRecord, DiscussionRecord) {
        let model = try makeTestAppModel()
        let service = try XCTUnwrap(model.service)
        let codex = service.store.rootURL.appendingPathComponent("codex")
        try Data("""
        #!/bin/sh
        if [ "$*" = "login status" ]; then echo 'Logged in using ChatGPT'; exit 0; fi
        cat > /dev/null
        \(codexSucceeds ? "" : "exit 3")
        echo '{"type":"thread.started","thread_id":"3b12f1df-5232-4804-897e-917bf397618a"}'
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"answer"}}'
        echo '{"type":"turn.completed"}'
        """.utf8).write(to: codex)
        XCTAssertEqual(chmod(codex.path, 0o700), 0)
        var settings = try service.settings()
        settings.codexBinaryPath = codex.path
        settings.usageMode = .subscription
        try service.saveSettings(settings)
        let profile = AccountProfile.defaultID(for: .codex)
        let first = try service.createDiscussion(provider: .codex, accountProfileID: profile)
        let second = try service.createDiscussion(provider: .codex, accountProfileID: profile)
        model.refresh()
        model.chats.refreshDiscussions()
        return (model, first, second)
    }
}
