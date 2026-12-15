@testable import AgentBridgeCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentBridgeApp

/// The transcripts while an assistive app reads the window. A lazy stack in them
/// could then be laid out forever, for example when a failed message brought up
/// the usage limit banner.
@MainActor
final class TranscriptLayoutTests: XCTestCase {
    /// Ends the test run when the main thread stops answering, which would
    /// otherwise block it for good.
    private final class Watchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var lastBeat = Date()
        private var isStopped = false

        init() {
            Thread.detachNewThread { [self] in
                while true {
                    Thread.sleep(forTimeInterval: 0.5)
                    let (stopped, silence) = lock.withLock { (isStopped, Date().timeIntervalSince(lastBeat)) }
                    if stopped { return }
                    if silence > 10 { fatalError("The window's layout hangs.") }
                }
            }
        }

        func beat() { lock.withLock { lastBeat = Date() } }
        func stop() { lock.withLock { isStopped = true } }
    }

    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
    }

    private static let assistiveAppIsActive = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    private let account = AccountProfile.defaultID(for: .claude)
    private var watchdog: Watchdog?

    override func setUp() async throws {
        watchdog = Watchdog()
        NSApplication.shared.accessibilitySetValue(true, forAttribute: Self.assistiveAppIsActive)
    }

    override func tearDown() async throws {
        NSApplication.shared.accessibilitySetValue(false, forAttribute: Self.assistiveAppIsActive)
        watchdog?.stop()
    }

    private func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            watchdog?.beat()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        watchdog?.beat()
    }

    /// Reading the elements is what makes SwiftUI keep them up to date.
    private func elements(in element: Any) -> [NSObject] {
        guard let element = element as? NSObject else { return [] }
        let children = element.accessibilityAttributeValue(.children) as? [Any] ?? []
        return [element] + children.flatMap { elements(in: $0) }
    }

    private func composer(in view: NSView) -> AttachmentAwareTextView? {
        view as? AttachmentAwareTextView ?? view.subviews.lazy.compactMap { self.composer(in: $0) }.first
    }

    private func modernAXValue(_ element: NSObject, selector: Selector) -> Any? {
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }

    private func texts(in host: NSView) -> [String] {
        elements(in: host).compactMap { element in
            guard let value = modernAXValue(element, selector: #selector(NSAccessibilityProtocol.accessibilityValue)) else { return nil }
            if let string = value as? String { return string }
            return (value as? NSAttributedString)?.string
        }
    }

    /// In front but nearly invisible: a window that is not on screen is not laid
    /// out the way the user's is.
    private func show(_ model: AppModel, height: CGFloat) -> (window: NSWindow, host: NSView) {
        let window = KeyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1160, height: height),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0.02
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: MainWindowView(model: model))
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        settle(0.4)
        _ = host.accessibilityHitTest(NSPoint(x: 500, y: 400))
        _ = elements(in: host)
        settle(0.1)
        return (window, host)
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
    }

    private func turn(_ text: String, answer: String? = nil) -> DiscussionTurn {
        DiscussionTurn(provider: .claude, accountProfileID: account, sourceSharedMemoryConsent: true, isShareable: false, userText: text, assistantText: answer)
    }

    private func makeChat(_ turns: [DiscussionTurn], in model: AppModel) throws -> DiscussionRecord {
        let service = try XCTUnwrap(model.service)
        let chat = DiscussionRecord(
            dataRootPath: try XCTUnwrap(service.store.workspaceRootURL).standardizedFileURL.path, provider: .claude,
            accountProfileID: account, usageProfileIDs: [account], turns: turns, status: turns.isEmpty ? .ready : .completed
        )
        _ = try service.discussionStore.create(chat)
        model.chats.refreshDiscussions()
        model.chats.selectedDiscussionID = chat.id
        return chat
    }

    /// Stands in for Claude Code and answers every message with a usage limit.
    private func useClaudeAtItsLimit(in model: AppModel) throws {
        let service = try XCTUnwrap(model.service)
        let script = service.store.rootURL.appendingPathComponent("claude")
        try Data(#"""
        #!/bin/sh
        case "$*" in *auth*status*) echo '{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"test","email":"test@example.invalid"}'; exit 0;; esac
        cat > /dev/null
        echo '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1998173989},"session_id":"x"}'
        echo '{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"session_id":"x","result":"You'"'"'ve hit your session limit · resets 11:59pm"}'
        exit 1
        """#.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var settings = try service.settings()
        settings.claudeBinaryPath = script.path
        try service.saveSettings(settings)
        model.refresh()
    }

    func testAMessageThatHitsTheLimitDoesNotHangTheChat() throws {
        let model = try makeTestAppModel()
        try useClaudeAtItsLimit(in: model)
        for (count, height) in [(3, 870), (2, 812), (4, 830), (3, 842), (2, 868), (3, 795)] {
            let chat = try makeChat((0..<count).map { turn("word \($0)") }, in: model)
            let (window, host) = show(model, height: CGFloat(height))
            model.chats.updateDraft(for: chat.id) { $0.text = "hello" }
            settle(0.05)
            try XCTUnwrap(composer(in: host)).onSubmit?()
            let deadline = Date().addingTimeInterval(15)
            while model.usageLimits.notice(for: try XCTUnwrap(model.chats.selectedDiscussion)) == nil, Date() < deadline { settle(0.02) }
            // A layout that ends after all can be too late for this.
            _ = try XCTUnwrap(model.usageLimits.notice(for: try XCTUnwrap(model.chats.selectedDiscussion)))
            settle(0.5)
            XCTAssertTrue(texts(in: host).contains("hello"), "The window shows the chat.")
            model.usageLimits.dismiss(.chat(chat.id))
            settle(0.1)
            close(window)
        }
    }

    func testALongChatShowsItsRecentTurnsAndTheEarlierOnesOnRequest() throws {
        let model = try makeTestAppModel()
        let count = 2 * RecentTurns<DiscussionTurn, EmptyView>.pageSize + 5
        _ = try makeChat((1...count).map { turn("question \($0)") }, in: model)
        let (window, host) = show(model, height: 812)
        defer { close(window) }

        func shown() -> [Int] {
            texts(in: host).compactMap { $0.hasPrefix("question ") ? Int($0.dropFirst(9)) : nil }
        }
        // SwiftUI's elements have the accessibility methods but not the protocol.
        func earlierButton() -> NSObject? {
            elements(in: host).first {
                let label = #selector(NSAccessibilityProtocol.accessibilityLabel)
                guard $0.responds(to: label) else { return false }
                return ($0.perform(label)?.takeUnretainedValue() as? String)?.hasPrefix("Show earlier messages") == true
            }
        }
        func showEarlier() throws {
            let button = try XCTUnwrap(earlierButton())
            _ = button.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
            settle(0.5)
        }

        XCTAssertEqual(shown(), Array(26...45))
        try showEarlier()
        XCTAssertEqual(shown(), Array(6...45))
        try showEarlier()
        XCTAssertEqual(shown(), Array(1...45))
        XCTAssertNil(earlierButton())
    }
}
