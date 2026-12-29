import AppKit
import SwiftUI
import XCTest
@testable import AgentBridgeApp

/// A window's waiting requests are cancelled when that window closes, and by nothing else.
@MainActor
final class WindowCloseObserverTests: XCTestCase {
    private final class Closes { var count = 0 }

    private struct Content: View {
        let closes: Closes
        let version: Int

        var body: some View {
            Color.clear
                .frame(width: 200, height: 100)
                .background(WindowCloseObserver { closes.count += 1 })
                .id(version)
        }
    }

    private func makeWindow(_ closes: Closes) -> (window: NSWindow, host: NSHostingView<Content>) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Content(closes: closes, version: 0))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func observers(in view: NSView) -> [WindowCloseObserver.ObservingView] {
        ((view as? WindowCloseObserver.ObservingView).map { [$0] } ?? []) + view.subviews.flatMap(observers)
    }

    func testOnlyClosingItsOwnWindowCounts() throws {
        let first = Closes(), second = Closes()
        let a = makeWindow(first), b = makeWindow(second)
        XCTAssertEqual(observers(in: a.host).count, 1)

        // Such as the Updates window, a sheet or the terminal's own window.
        let other = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        other.close()
        a.window.orderOut(nil)
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: a.window)
        XCTAssertEqual([first.count, second.count], [0, 0])

        a.window.close()
        XCTAssertEqual([first.count, second.count], [1, 0])
        b.window.close()
        XCTAssertEqual([first.count, second.count], [1, 1])
    }

    func testBuildingTheViewAgainDoesNotCountAndTheNewOneStillObserves() throws {
        let closes = Closes()
        let (window, host) = makeWindow(closes)
        let before = try XCTUnwrap(observers(in: host).first)
        host.rootView = Content(closes: closes, version: 1)
        host.layoutSubtreeIfNeeded()
        drainMainQueue()
        XCTAssertFalse(observers(in: host).contains { $0 === before }, "The view was not built again.")
        XCTAssertEqual(closes.count, 0)
        window.close()
        XCTAssertGreaterThan(closes.count, 0)
    }

    func testAViewThatMovesFollowsItsNewWindow() {
        let closes = Closes()
        let a = makeWindow(Closes()), b = makeWindow(Closes())
        let view = WindowCloseObserver.ObservingView()
        view.onClose = { closes.count += 1 }
        a.host.addSubview(view)
        view.removeFromSuperview()
        b.host.addSubview(view)
        a.window.close()
        XCTAssertEqual(closes.count, 0)
        b.window.close()
        XCTAssertEqual(closes.count, 1)
    }
}
