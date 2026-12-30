import AgentBridgeCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentBridgeApp

/// The window's content must fit its smallest size. SwiftUI centres content that
/// does not, which puts the header under the title bar and cuts off the bottom.
@MainActor
final class ConversationLayoutTests: XCTestCase {
    private struct Fixture {
        let model: AppModel
        let window: NSWindow
        let host: NSView
        let quickContinue: QuickContinueSection
        /// What was on screen before, by window.
        let visibleWindows: Set<ObjectIdentifier>
    }

    /// The window of the last fixture; making the next one closes it.
    private var current: Fixture?

    override func tearDown() async throws { closeCurrent() }

    private func closeCurrent() {
        guard let fixture = current else { return }
        current = nil
        checkNothingPoppedUp(fixture)
        fixture.window.contentView = nil
        fixture.window.close()
    }

    private static func visibleWindows() -> Set<ObjectIdentifier> {
        Set(NSApplication.shared.windows.filter(\.isVisible).map { ObjectIdentifier($0) })
    }

    /// An alert is a window of its own, on the user's screen though the test's is not.
    private func checkNothingPoppedUp(_ fixture: Fixture) {
        XCTAssertNil(fixture.model.errorMessage)
        XCTAssertNil(fixture.window.attachedSheet)
        XCTAssertTrue(Self.visibleWindows().subtracting(fixture.visibleWindows).isEmpty)
    }

    /// A real session, as the window reads its workspace and shows an alert if it
    /// cannot. The tests are not async: scrolling needs the main queue, which those hold.
    private func makeSession(_ mode: AccessMode, in model: AppModel) throws -> SessionRecord {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConversationLayoutTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        let file = source.appendingPathComponent("source.txt")
        try Data("original\n".utf8).write(to: file)
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])
        // Uncommitted, which adds a line to the panel.
        try Data("changed\n".utf8).write(to: file)
        let service = try XCTUnwrap(model.service)
        let created = expectation(description: "The session was created.")
        var result: Result<SessionRecord, Error>?
        Task { @MainActor in
            do { result = .success(try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: mode)) }
            catch { result = .failure(error) }
            created.fulfill()
        }
        wait(for: [created], timeout: 30)
        let record = try XCTUnwrap(result).get()
        XCTAssertTrue(record.sourceWasDirty)
        return record
    }

    private func settle(_ seconds: TimeInterval = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func frame(_ view: NSView, in fixture: Fixture) -> NSRect { view.convert(view.bounds, to: fixture.host) }

    private let limit = AgentBridgeError.usageLimitReached(ProviderUsageLimit(
        provider: .codex, detail: String(repeating: "You've hit your usage limit. ", count: 20), resetsAt: Date().addingTimeInterval(3_600)
    ))
    private let account = AccountProfile.defaultID(for: .codex)

    /// A reminder that was refused adds the banner's longest line.
    private func showLimit(for target: WorkNotificationTarget, in model: AppModel) throws {
        let notice = try XCTUnwrap(model.usageLimits.runFailed(target, profileID: account, error: limit))
        // The tests are not async: scrolling needs the main queue, which those hold.
        let answered = expectation(description: "The reminder was refused.")
        Task { @MainActor in
            await model.setUsageLimitReminder(for: target, notice: notice)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 10)
        XCTAssertNotNil(model.usageLimits.reminders.problems[account])
    }

    private func makeFixture(
        _ mode: AccessMode = .readOnly, banner: Bool = true, expanded: Bool = false, sidebar: Bool = false, height: CGFloat = 780
    ) throws -> Fixture {
        let model = try makeTestAppModel()
        let record = try makeSession(mode, in: model)
        for index in 1...20 {
            try XCTUnwrap(model.service).store.appendEvent(AuditEvent(sessionID: record.id, kind: "run.progress", message: "event \(index)"))
        }
        selectSession(record.id, in: model)
        model.refresh()
        XCTAssertEqual(model.events.filter { $0.kind == "run.progress" }.count, 20)
        if banner { try showLimit(for: .session(record.id), in: model) }
        let quickContinue = QuickContinueSection()
        quickContinue.isExpanded = expanded
        return host(MainWindowView(
            model: model, mainArea: .conversation, isProjectSidebarVisible: sidebar, quickContinue: quickContinue
        ), height: height)
    }

    /// Never shown on screen, so nothing takes the user's keyboard.
    private func host(_ view: MainWindowView, height: CGFloat = 780) -> Fixture {
        closeCurrent()
        let visibleWindows = Self.visibleWindows()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: height), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        // Otherwise the window could grow to fit the content.
        host.sizingOptions = []
        window.contentView = host
        settle()
        let deadline = Date().addingTimeInterval(10)
        while !view.model.changeDiffLoadsInFlight.isEmpty, Date() < deadline { settle(0.01) }
        settle(0.1)
        let fixture = Fixture(model: view.model, window: window, host: host, quickContinue: view.quickContinue, visibleWindows: visibleWindows)
        checkNothingPoppedUp(fixture)
        current = fixture
        return fixture
    }

    /// Where the language menu in the window's header is. Content too tall for the
    /// window moves it up by half of what does not fit.
    private func headerTop(_ fixture: Fixture) throws -> CGFloat {
        XCTAssertEqual(fixture.host.bounds.width, 1160)
        return try XCTUnwrap(views(NSPopUpButton.self, in: fixture.host).map { frame($0, in: fixture).minY }.min())
    }

    /// The first menu in the memory panel, which is in the open quick continue section.
    private func providerMenu(_ fixture: Fixture) -> NSPopUpButton? {
        views(NSPopUpButton.self, in: fixture.host).filter { $0.enclosingScrollView != nil }
            .min { frame($0, in: fixture).minX < frame($1, in: fixture).minX }
    }

    func testTheConversationFitsTheSmallestWindow() throws {
        let expected = try headerTop(try makeFixture(banner: false, height: 1_600))
        for mode in [AccessMode.readOnly, .isolatedChanges] {
            for banner in [false, true] {
                for expanded in [false, true] {
                    for sidebar in [false, true] {
                        let fixture = try makeFixture(mode, banner: banner, expanded: expanded, sidebar: sidebar)
                        XCTAssertEqual(try headerTop(fixture), expected, accuracy: 0.5, "\(mode), banner \(banner), expanded \(expanded), sidebar \(sidebar)")
                    }
                }
            }
        }
    }

    func testTheChatFitsTheSmallestWindow() throws {
        let model = try makeTestAppModel()
        model.chats.createDiscussion(provider: .codex, profileID: account)
        let chat = try XCTUnwrap(model.chats.selectedDiscussion)
        let expected = try headerTop(host(MainWindowView(model: model), height: 1_600))
        try showLimit(for: .chat(chat.id), in: model)
        XCTAssertEqual(try headerTop(host(MainWindowView(model: model))), expected, accuracy: 0.5)
    }

    func testTheMemoryPanelScrollsOnlyWithoutRoom() throws {
        for (height, scrolls) in [(CGFloat(780), true), (1_600, false)] {
            let fixture = try makeFixture(expanded: true, height: height)
            let panel = try XCTUnwrap(providerMenu(fixture)?.enclosingScrollView)
            let content = try XCTUnwrap(panel.documentView).frame.height
            XCTAssertGreaterThanOrEqual(panel.frame.height, 110)
            if scrolls {
                XCTAssertLessThan(panel.frame.height, content)
            } else {
                XCTAssertEqual(panel.frame.height, content, accuracy: 1, "It is as tall as its content.")
            }
        }
    }

    func testContinuingElsewhereShowsTheQuickContinueSection() throws {
        for expanded in [false, true] {
            let fixture = try makeFixture(expanded: expanded)
            XCTAssertEqual(providerMenu(fixture) != nil, expanded)
            if let menu = providerMenu(fixture) { XCTAssertTrue(menu.visibleRect.intersection(menu.bounds).isEmpty, "It starts out of sight.") }
            fixture.quickContinue.show()
            settle(0.8)
            let menu = try XCTUnwrap(providerMenu(fixture), "expanded \(expanded)")
            XCTAssertEqual(menu.visibleRect.intersection(menu.bounds).height, menu.bounds.height, accuracy: 1, "expanded \(expanded)")
        }
    }

    // MARK: A changes session

    /// The scroll views of the conversation from top to bottom, without the
    /// sidebar's and those inside another.
    private func panels(_ fixture: Fixture) -> [NSScrollView] {
        views(NSScrollView.self, in: fixture.host)
            .filter { $0.enclosingScrollView == nil && frame($0, in: fixture).minX > 0 }
            .sorted { frame($0, in: fixture).minY < frame($1, in: fixture).minY }
    }

    func testALongRequestAndDraftPlanAreInSightTogether() throws {
        for height in [CGFloat(812), 780] {
            for sidebar in [false, true] {
                let fixture = try makeFixture(.isolatedChanges, banner: false, sidebar: sidebar, height: height)
                let session = try XCTUnwrap(fixture.model.selectedSessionID)
                fixture.model.changes.drafts.draft(for: session).requestText = String(repeating: "One more line of the request.\n", count: 30)
                settle()
                let panels = panels(fixture)
                XCTAssertEqual(panels.count, 3, "The memory, the changes and the timeline.")
                let changes = frame(panels[1], in: fixture)
                let editor = try XCTUnwrap(views(AttachmentAwareTextView.self, in: panels[1]).first?.enclosingScrollView)
                XCTAssertGreaterThanOrEqual(frame(editor, in: fixture).minY, changes.minY)
                XCTAssertGreaterThanOrEqual(editor.frame.height, 80)
                // The field after Draft plan, 8 points below it.
                let title = try XCTUnwrap(views(NSTextField.self, in: panels[1]).first { $0.isEditable })
                XCTAssertGreaterThan(frame(title, in: fixture).minY, frame(editor, in: fixture).maxY)
                XCTAssertLessThanOrEqual(frame(title, in: fixture).minY - 8, changes.maxY, "height \(height), sidebar \(sidebar)")
                XCTAssertGreaterThan(changes.height, panels[0].frame.height + panels[2].frame.height, "It is the main work area.")
            }
        }
    }

    func testTheMemoryPanelLeavesRoomForTheChanges() throws {
        for banner in [false, true] {
            for sidebar in [false, true] {
                let fixture = try makeFixture(.isolatedChanges, banner: banner, expanded: true, sidebar: sidebar)
                let memory = try XCTUnwrap(panels(fixture).first)
                let changes = try XCTUnwrap(panels(fixture).first { !views(AttachmentAwareTextView.self, in: $0).isEmpty })
                // Enough for the whole quick continue section, once it is scrolled to.
                XCTAssertGreaterThanOrEqual(memory.frame.height, 180, "banner \(banner), sidebar \(sidebar)")
                XCTAssertGreaterThanOrEqual(changes.frame.height, banner ? 60 : 110, "banner \(banner), sidebar \(sidebar)")
            }
        }
    }

    func testContinuingElsewhereShowsTheQuickContinueSectionThereToo() throws {
        for expanded in [false, true] {
            let fixture = try makeFixture(.isolatedChanges, expanded: expanded)
            fixture.quickContinue.show()
            settle(0.8)
            let menu = try XCTUnwrap(providerMenu(fixture), "expanded \(expanded)")
            XCTAssertEqual(menu.visibleRect.intersection(menu.bounds).height, menu.bounds.height, accuracy: 1, "expanded \(expanded)")
            let panel = try XCTUnwrap(menu.enclosingScrollView)
            XCTAssertGreaterThan(panel.contentView.bounds.minY, 0, "It scrolled to the section.")
        }
    }

    func testOnlyAChangesSessionHasAShortTimeline() throws {
        for (mode, timeline) in [(AccessMode.readOnly, CGFloat(220)), (.interactiveManualApproval, 220), (.isolatedChanges, 52)] {
            let fixture = try makeFixture(mode, banner: false, expanded: true, height: 1_600)
            let panels = panels(fixture)
            XCTAssertEqual(try XCTUnwrap(panels.last).frame.height, timeline, accuracy: 0.5, "\(mode)")
            let memory = try XCTUnwrap(panels.first)
            XCTAssertEqual(memory.frame.height, try XCTUnwrap(memory.documentView).frame.height, accuracy: 1, "\(mode)")
        }
        // Without room for everything the memory panel still comes first in a conversation.
        let heights = try [AccessMode.readOnly, .isolatedChanges].map {
            try XCTUnwrap(panels(makeFixture($0, banner: false, expanded: true, height: 812)).first).frame.height
        }
        XCTAssertGreaterThan(heights[0], heights[1])
    }
}
