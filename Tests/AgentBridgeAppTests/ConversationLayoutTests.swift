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

    // MARK: Long text in a message box

    private static let longText = String(repeating: "Continue the work from the handoff in shared memory and check each file. ", count: 12)

    /// The text's scroll view, by its placeholder.
    private func editor(_ placeholder: String, in fixture: Fixture) throws -> NSScrollView {
        try XCTUnwrap(views(AttachmentAwareTextView.self, in: fixture.host).first { $0.placeholderString.hasPrefix(placeholder) }?.enclosingScrollView, placeholder)
    }

    /// The text fills its box, so what is above and below stays as far from the
    /// text as it is with a short one. Drawn outside the box it would be closer.
    private func gaps(around editor: NSScrollView, in fixture: Fixture) throws -> (above: CGFloat, below: CGFloat) {
        let panels = panels(fixture)
        let index = try XCTUnwrap(panels.firstIndex(of: editor))
        let text = frame(editor, in: fixture)
        return (text.minY - frame(panels[index - 1], in: fixture).maxY, frame(panels[index + 1], in: fixture).minY - text.maxY)
    }

    private func image() throws -> PendingImageAttachment {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return PendingImageAttachment(
            data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), thumbnail: NSImage(size: NSSize(width: 64, height: 64))
        )
    }

    func testALongMessageStaysInItsBox() throws {
        for height in [CGFloat(780), 813, 1_600] {
            for expanded in [false, true] {
                for banner in [false, true] {
                    let fixture = try makeFixture(banner: banner, expanded: expanded, height: height)
                    let draft = fixture.model.changes.drafts.draft(for: try XCTUnwrap(fixture.model.selectedSessionID))
                    let header = try headerTop(fixture)
                    for handoff in [false, true] {
                        let name = "height \(height), expanded \(expanded), banner \(banner), handoff \(handoff)"
                        func fill(_ text: String) {
                            draft.runRequest = ""
                            draft.prefillRunRequest(text, isHandoff: handoff)
                            settle(0.15)
                        }
                        fill("Short")
                        XCTAssertEqual(draft.isUnreviewedHandoff, handoff)
                        let editor = try editor("Message", in: fixture)
                        XCTAssertEqual(editor.frame.height, 78, accuracy: 0.5, name)
                        let short = try gaps(around: editor, in: fixture)
                        let room = try XCTUnwrap(panels(fixture).dropFirst().first).frame.height
                        fill(Self.longText)
                        let long = try gaps(around: editor, in: fixture)
                        XCTAssertEqual(long.above, short.above, accuracy: 0.5, name)
                        XCTAssertEqual(long.below, short.below, accuracy: 0.5, name)
                        XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5, name)
                        let content = try XCTUnwrap(editor.documentView).frame.height
                        XCTAssertGreaterThan(content, 100, name)
                        if room >= 60 {
                            XCTAssertGreaterThanOrEqual(editor.frame.height, content - 0.5, "The transcript gives way. \(name)")
                        } else {
                            XCTAssertGreaterThanOrEqual(editor.frame.height, 77.5, name)
                        }
                        fill(String(repeating: Self.longText, count: 4))
                        XCTAssertLessThanOrEqual(editor.frame.height, 118.5, name)
                        XCTAssertEqual(try gaps(around: editor, in: fixture).below, short.below, accuracy: 0.5, name)
                        XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5, name)
                    }
                }
            }
        }
    }

    func testALongMessageWithImagesOrTheFileListStaysInItsBox() throws {
        for height in [CGFloat(780), 813, 1_600] {
            for expanded in [false, true] {
                let name = "height \(height), expanded \(expanded)"
                let fixture = try makeFixture(banner: false, expanded: expanded, height: height)
                let draft = fixture.model.changes.drafts.draft(for: try XCTUnwrap(fixture.model.selectedSessionID))
                let header = try headerTop(fixture)
                draft.addImages([try image()], to: .run)
                draft.runRequest = "Short"
                settle()
                let editor = try editor("Message", in: fixture)
                let below = try gaps(around: editor, in: fixture).below
                draft.runRequest = Self.longText
                settle()
                XCTAssertEqual(try gaps(around: editor, in: fixture).below, below, accuracy: 0.5, "images, \(name)")
                XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5, "images, \(name)")
                draft.removeImages(Set(draft.runImages.map(\.id)), from: .run)
                settle()
                let withoutImages = try gaps(around: editor, in: fixture).below
                let textView = try XCTUnwrap(editor.documentView as? AttachmentAwareTextView)
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
                textView.insertText("@sour", replacementRange: textView.selectedRange())
                settle(1)
                XCTAssertEqual(textView.completion?.isOpen, true, name)
                XCTAssertEqual(try gaps(around: editor, in: fixture).below, withoutImages, accuracy: 0.5, "file list, \(name)")
                XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5, "file list, \(name)")
            }
        }
    }

    /// These are in a panel that scrolls: whatever the text adds to its height, the
    /// panel's content gets as well, and the text starts where it did.
    func testLongChangeRequestsStayInTheirBoxes() throws {
        for height in [CGFloat(780), 813, 1_600] {
            for expanded in [false, true] {
                for banner in [false, true] {
                    let fixture = try makeFixture(.isolatedChanges, banner: banner, expanded: expanded, height: height)
                    let draft = fixture.model.changes.drafts.draft(for: try XCTUnwrap(fixture.model.selectedSessionID))
                    for (placeholder, field, limits) in [
                        ("What should change?", SessionReviewDraft.Field.plan, CGFloat(32)...CGFloat(80)), ("Describe the change", .run, 70...120)
                    ] {
                        func fill(_ text: String) {
                            switch field {
                            case .plan: draft.requestText = text
                            case .run:
                                draft.runRequest = ""
                                draft.prefillRunRequest(text, isHandoff: true)
                            }
                            settle(0.15)
                        }
                        for images in [[], [try image()]] {
                            let name = "\(placeholder) height \(height), expanded \(expanded), banner \(banner), images \(images.count)"
                            draft.addImages(images, to: field)
                            fill("Short")
                            let editor = try editor(placeholder, in: fixture)
                            let content = try XCTUnwrap(editor.enclosingScrollView?.documentView)
                            let top = editor.convert(editor.bounds, to: content).minY
                            let rest = content.frame.height - editor.frame.height
                            XCTAssertEqual(editor.frame.height, limits.lowerBound, accuracy: 0.5, name)
                            fill(String(repeating: Self.longText, count: 4))
                            XCTAssertEqual(editor.frame.height, limits.upperBound, accuracy: 0.5, name)
                            XCTAssertEqual(editor.convert(editor.bounds, to: content).minY, top, accuracy: 0.5, name)
                            XCTAssertEqual(content.frame.height - editor.frame.height, rest, accuracy: 0.5, name)
                        }
                    }
                }
            }
        }
    }

    func testALongChatMessageStaysInItsBox() throws {
        for height in [CGFloat(780), 813, 1_600] {
            for images in [[], [try image()]] {
                let model = try makeTestAppModel()
                model.chats.createDiscussion(provider: .codex, profileID: account)
                let chat = try XCTUnwrap(model.chats.selectedDiscussion)
                try showLimit(for: .chat(chat.id), in: model)
                model.chats.addDraftImages(images, to: chat.id)
                let fixture = host(MainWindowView(model: model), height: height)
                let header = try headerTop(fixture)
                let editor = try editor("Message", in: fixture)
                let short = frame(editor, in: fixture)
                XCTAssertTrue((59.5...150.5).contains(short.height))
                model.chats.updateDraft(for: chat.id) { $0.text = String(repeating: Self.longText, count: 4) }
                settle()
                XCTAssertEqual(frame(editor, in: fixture), short, "It scrolls. height \(height), images \(images.count)")
                XCTAssertGreaterThan(try XCTUnwrap(editor.documentView).frame.height, short.height)
                XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5)
            }
        }
    }

    /// The sizes a stack asks for to find out how far a view can shrink and grow.
    func testTheTextTakesOnlyTheHeightItIsOffered() throws {
        struct Probe: Layout {
            let proposal: ProposedViewSize
            let answer: (CGSize) -> Void
            func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
                let size = subviews[0].sizeThatFits(proposal)
                answer(size)
                return CGSize(width: 400, height: 400)
            }
            func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
        }
        func size(_ text: String, _ width: CGFloat?, _ height: CGFloat?) throws -> CGSize {
            var result: CGSize?
            let probe = Probe(proposal: ProposedViewSize(width: width, height: height), answer: { result = $0 })
            let host = NSHostingView(rootView: probe {
                ComposerTextView(text: .constant(text), placeholder: "", isEditable: true, onImages: { _ in }, takesInitialFocus: false, heights: 78...118)
            })
            host.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(result)
        }
        let long = String(repeating: Self.longText, count: 4)
        for (height, expected) in [(nil, 118), (0, 78), (90, 90), (500, 118), (CGFloat.infinity, 118)] as [(CGFloat?, CGFloat)] {
            XCTAssertEqual(try size(long, 400, height).height, expected, "\(String(describing: height))")
            XCTAssertEqual(try size("Short", 400, height).height, 78, "\(String(describing: height))")
            // Also while a stack asks how wide it can be.
            for width in [nil, 0, CGFloat.infinity] as [CGFloat?] {
                XCTAssertTrue((78...118).contains(try size(long, width, height).height), "\(String(describing: width)) \(String(describing: height))")
            }
        }
        XCTAssertEqual(try size(long, 0, 0).width, 0)
        XCTAssertEqual(try size(long, 400, 0).width, 400)
        XCTAssertEqual(try size(long, .infinity, 0).width, .infinity)
    }
}
