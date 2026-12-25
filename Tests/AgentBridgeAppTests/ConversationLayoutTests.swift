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
        let record = SessionRecord(
            provider: .codex, sourceRepositoryPath: "/tmp/source", workspacePath: "/tmp/\(UUID().uuidString)",
            snapshotCommit: String(repeating: "a", count: 40), sourceWasDirty: true, policy: SessionPolicy(accessMode: mode)
        )
        let model = try makeTestAppModel(sessions: [record])
        for index in 1...20 {
            try XCTUnwrap(model.service).store.appendEvent(AuditEvent(sessionID: record.id, kind: "run.progress", message: "event \(index)"))
        }
        selectSession(record.id, in: model)
        model.refresh()
        XCTAssertEqual(model.events.count, 20)
        if banner { try showLimit(for: .session(record.id), in: model) }
        let quickContinue = QuickContinueSection()
        quickContinue.isExpanded = expanded
        return host(MainWindowView(
            model: model, mainArea: .conversation, isProjectSidebarVisible: sidebar, quickContinue: quickContinue
        ), height: height)
    }

    /// Never shown on screen, so nothing takes the user's keyboard.
    private func host(_ view: MainWindowView, height: CGFloat = 780) -> Fixture {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: height), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        // Otherwise the window could grow to fit the content.
        host.sizingOptions = []
        window.contentView = host
        settle()
        return Fixture(model: view.model, window: window, host: host, quickContinue: view.quickContinue)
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
}
