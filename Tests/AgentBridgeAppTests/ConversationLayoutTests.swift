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
        let host: NSHostingView<AnyView>
        let quickContinue: QuickContinueSection
        /// What was on screen before, by window.
        let visibleWindows: Set<ObjectIdentifier>
    }

    /// The window of the last fixture; making the next one closes it.
    private var current: Fixture?
    /// Making a repository and a session takes longer than laying out a window, so a
    /// test makes one for each mode and shows it in a new window each time.
    private var models: [AccessMode: AppModel] = [:]

    /// The sizes of the window: the smallest, a little more, and room for everything.
    /// Not isolated, as a default argument cannot use a constant of the main actor.
    private nonisolated static let smallestHeight: CGFloat = 780
    private nonisolated static let mediumHeight: CGFloat = 813
    private nonisolated static let tallHeight: CGFloat = 1_600
    private nonisolated static let windowHeights = [smallestHeight, mediumHeight, tallHeight]

    override func tearDown() async throws { closeCurrent() }

    private func closeCurrent() {
        guard let fixture = current else { return }
        current = nil
        checkNothingPoppedUp(fixture)
        // Ends the view's timer at once. It would go on refreshing the model, which the
        // next window uses too, until the view is released.
        fixture.host.rootView = AnyView(EmptyView())
        fixture.host.layoutSubtreeIfNeeded()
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

    /// Waits until what the test waits for has happened, and nothing in the window has
    /// moved for a few passes of the run loop since.
    private func settle(_ host: NSView, file: StaticString = #filePath, line: UInt = #line, until isReady: () -> Bool = { true }) {
        let deadline = Date().addingTimeInterval(10)
        var last: [NSRect] = []
        var unchangedPasses = 0
        while unchangedPasses < 5 {
            guard Date() < deadline else { return XCTFail("The window did not settle.", file: file, line: line) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            host.layoutSubtreeIfNeeded()
            // The bounds move when a view scrolls.
            let layout = views(NSView.self, in: host).flatMap { [$0.frame, $0.bounds] }
            unchangedPasses = isReady() && layout == last ? unchangedPasses + 1 : 0
            last = layout
        }
    }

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

    private func makeModel(_ mode: AccessMode) throws -> AppModel {
        if let model = models[mode] { return model }
        let model = try makeTestAppModel()
        let record = try makeSession(mode, in: model)
        for index in 1...20 {
            try XCTUnwrap(model.service).store.appendEvent(AuditEvent(sessionID: record.id, kind: "run.progress", message: "event \(index)"))
        }
        selectSession(record.id, in: model)
        model.refresh()
        XCTAssertEqual(model.events.filter { $0.kind == "run.progress" }.count, 20)
        models[mode] = model
        return model
    }

    private func makeFixture(
        _ mode: AccessMode = .readOnly, banner: Bool = true, expanded: Bool = false, sidebar: Bool = false, height: CGFloat = smallestHeight
    ) throws -> Fixture {
        closeCurrent()
        let model = try makeModel(mode)
        let session = try XCTUnwrap(model.selectedSessionID)
        let draft = model.changes.drafts.draft(for: session)
        for field in [SessionReviewDraft.Field.plan, .run] { draft.removeImages(Set(draft.images(in: field).map(\.id)), from: field) }
        draft.requestText = ""
        draft.runRequest = ""
        model.usageLimits.dismiss(.session(session))
        if banner { try showLimit(for: .session(session), in: model) }
        let quickContinue = QuickContinueSection()
        quickContinue.isExpanded = expanded
        return host(MainWindowView(
            model: model, mainArea: .conversation, isProjectSidebarVisible: sidebar, quickContinue: quickContinue
        ), height: height)
    }

    /// Never shown on screen, so nothing takes the user's keyboard.
    private func host(_ view: MainWindowView, height: CGFloat = smallestHeight) -> Fixture {
        closeCurrent()
        let visibleWindows = Self.visibleWindows()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: height), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(view))
        // Otherwise the window could grow to fit the content.
        host.sizingOptions = []
        window.contentView = host
        settle(host) { view.model.changeDiffLoadsInFlight.isEmpty }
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
        let expected = try headerTop(try makeFixture(banner: false, height: Self.tallHeight))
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
        let expected = try headerTop(host(MainWindowView(model: model), height: Self.tallHeight))
        try showLimit(for: .chat(chat.id), in: model)
        XCTAssertEqual(try headerTop(host(MainWindowView(model: model))), expected, accuracy: 0.5)
    }

    func testTheMemoryPanelScrollsOnlyWithoutRoom() throws {
        for (height, scrolls) in [(Self.smallestHeight, true), (Self.tallHeight, false)] {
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
            settle(fixture.host) { self.providerMenu(fixture).map { $0.visibleRect.contains($0.bounds.insetBy(dx: 0, dy: 1)) } == true }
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
        for height in [Self.mediumHeight, Self.smallestHeight] {
            for sidebar in [false, true] {
                let fixture = try makeFixture(.isolatedChanges, banner: false, sidebar: sidebar, height: height)
                let request = String(repeating: "One more line of the request.\n", count: 30)
                _ = try fill(request, in: .plan, placeholder: "What should change?", of: fixture)
                let panels = panels(fixture)
                XCTAssertEqual(panels.count, 3, "The memory, the changes and the timeline.")
                let changes = frame(panels[1], in: fixture)
                let editor = try XCTUnwrap(views(AttachmentAwareTextView.self, in: panels[1]).first?.enclosingScrollView)
                XCTAssertGreaterThanOrEqual(frame(editor, in: fixture).minY, changes.minY)
                XCTAssertGreaterThanOrEqual(editor.frame.height, ConversationLayout.changeRequestHeights.upperBound)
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
            settle(fixture.host) { self.providerMenu(fixture).map { $0.visibleRect.contains($0.bounds.insetBy(dx: 0, dy: 1)) } == true }
            let menu = try XCTUnwrap(providerMenu(fixture), "expanded \(expanded)")
            XCTAssertEqual(menu.visibleRect.intersection(menu.bounds).height, menu.bounds.height, accuracy: 1, "expanded \(expanded)")
            let panel = try XCTUnwrap(menu.enclosingScrollView)
            XCTAssertGreaterThan(panel.contentView.bounds.minY, 0, "It scrolled to the section.")
        }
    }

    func testOnlyAChangesSessionHasAShortTimeline() throws {
        for (mode, timeline) in [
            (AccessMode.readOnly, ConversationLayout.timelineHeight), (.interactiveManualApproval, ConversationLayout.timelineHeight),
            (.isolatedChanges, ConversationLayout.timelineHeightBesideChanges)
        ] {
            let fixture = try makeFixture(mode, banner: false, expanded: true, height: Self.tallHeight)
            let panels = panels(fixture)
            XCTAssertEqual(try XCTUnwrap(panels.last).frame.height, timeline, accuracy: 0.5, "\(mode)")
            let memory = try XCTUnwrap(panels.first)
            XCTAssertEqual(memory.frame.height, try XCTUnwrap(memory.documentView).frame.height, accuracy: 1, "\(mode)")
        }
        // Without room for everything the memory panel still comes first in a conversation.
        let heights = try [AccessMode.readOnly, .isolatedChanges].map {
            try XCTUnwrap(panels(makeFixture($0, banner: false, expanded: true, height: Self.mediumHeight)).first).frame.height
        }
        XCTAssertGreaterThan(heights[0], heights[1])
    }

    // MARK: Long text in a message box

    private static let longText = String(repeating: "Continue the work from the handoff in shared memory and check each file. ", count: 12)
    /// Taller than every field's upper limit.
    private static let veryLongText = String(repeating: longText, count: 4)

    /// Puts the text in the field and returns its scroll view. An earlier one may be
    /// out of the window by then, so use only the last.
    private func fill(
        _ text: String, in field: SessionReviewDraft.Field = .run, isHandoff: Bool = false, placeholder: String = "Message", of fixture: Fixture
    ) throws -> NSScrollView {
        let draft = fixture.model.changes.drafts.draft(for: try XCTUnwrap(fixture.model.selectedSessionID))
        switch field {
        case .plan: draft.requestText = text
        case .run:
            draft.runRequest = ""
            draft.prefillRunRequest(text, isHandoff: isHandoff)
            XCTAssertEqual(draft.isUnreviewedHandoff, isHandoff)
        }
        return try editor(placeholder, showing: text, in: fixture)
    }

    /// The text's scroll view, by its placeholder, once the field in the window shows
    /// the text. It is looked up each time, as the window may make a new field.
    private func editor(_ placeholder: String = "Message", showing text: String, in fixture: Fixture) throws -> NSScrollView {
        func field() -> AttachmentAwareTextView? {
            views(AttachmentAwareTextView.self, in: fixture.host).first { $0.placeholderString.hasPrefix(placeholder) }
        }
        settle(fixture.host) { field()?.string == text }
        return try XCTUnwrap(field()?.enclosingScrollView, placeholder)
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

    /// What the box of a long message does, from the lowest height, which it has with a short one.
    private enum LongMessage {
        /// It grows to the text's height, up to the upper limit.
        case grows
        /// It stays at the lowest height, and the text scrolls.
        case stays
        /// It takes the few points the transcript still has, and the text scrolls.
        case takesTheLastPoints
    }

    private func checkALongMessage(
        height: CGFloat, expanded: Bool, banner: Bool, _ expected: LongMessage, handoff expectedOfHandoff: LongMessage
    ) throws {
        let limits = ConversationLayout.messageHeights
        let fixture = try makeFixture(banner: banner, expanded: expanded, height: height)
        let header = try headerTop(fixture)
        for (handoff, expected) in [(false, expected), (true, expectedOfHandoff)] {
            let name = "height \(height), expanded \(expanded), banner \(banner), handoff \(handoff)"
            var editor = try fill("Short", isHandoff: handoff, of: fixture)
            XCTAssertEqual(editor.frame.height, limits.lowerBound, accuracy: 0.5, name)
            let short = try gaps(around: editor, in: fixture)

            for (text, isVeryLong) in [(Self.longText, false), (Self.veryLongText, true)] {
                let name = "\(name), very long \(isVeryLong)"
                editor = try fill(text, isHandoff: handoff, of: fixture)
                let long = try gaps(around: editor, in: fixture)
                XCTAssertEqual(long.above, short.above, accuracy: 0.5, name)
                XCTAssertEqual(long.below, short.below, accuracy: 0.5, name)
                XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5, name)

                let box = editor.frame.height
                // At least as tall as the box, also when the text is not.
                let content = try XCTUnwrap(editor.documentView).frame.height
                // A line more than the lowest box shows, or the box had no reason to grow.
                XCTAssertGreaterThan(content, limits.lowerBound + 20, name)
                switch expected {
                case .grows where isVeryLong:
                    XCTAssertEqual(box, limits.upperBound, accuracy: 0.5, name)
                    XCTAssertGreaterThan(content, box, "It scrolls. \(name)")
                case .grows:
                    XCTAssertEqual(box, content, accuracy: 0.5, name)
                    XCTAssertLessThan(box, limits.upperBound, "No taller than the text. \(name)")
                case .stays:
                    XCTAssertEqual(box, limits.lowerBound, accuracy: 0.5, name)
                case .takesTheLastPoints:
                    // How many there are depends on the system's text sizes, so they are not exact.
                    XCTAssertGreaterThanOrEqual(box, limits.lowerBound - 0.5, name)
                    XCTAssertLessThanOrEqual(box, limits.lowerBound + 10, name)
                    let transcript = try XCTUnwrap(panels(fixture).dropFirst().first)
                    XCTAssertEqual(transcript.frame.height, 0, accuracy: 0.5, "The box took what was left. \(name)")
                }
            }
        }
    }

    func testALongMessageGrowsItsBoxWhileThereIsRoom() throws {
        for height in [Self.smallestHeight, Self.mediumHeight] {
            try checkALongMessage(height: height, expanded: false, banner: false, .grows, handoff: .grows)
        }
        for (expanded, banner) in [(false, false), (false, true), (true, false), (true, true)] {
            try checkALongMessage(height: Self.tallHeight, expanded: expanded, banner: banner, .grows, handoff: .grows)
        }
    }

    func testALongMessageScrollsInItsBoxWithoutRoom() throws {
        for (expanded, banner) in [(false, true), (true, false), (true, true)] {
            try checkALongMessage(height: Self.smallestHeight, expanded: expanded, banner: banner, .stays, handoff: .stays)
        }
        // The handoff's notice needs the last points itself.
        try checkALongMessage(height: Self.mediumHeight, expanded: false, banner: true, .takesTheLastPoints, handoff: .stays)
        for banner in [false, true] {
            try checkALongMessage(height: Self.mediumHeight, expanded: true, banner: banner, .stays, handoff: .stays)
        }
    }

    func testALongMessageWithImagesOrTheFileListStaysInItsBox() throws {
        for height in Self.windowHeights {
            for expanded in [false, true] {
                let name = "height \(height), expanded \(expanded)"
                let fixture = try makeFixture(banner: false, expanded: expanded, height: height)
                let draft = fixture.model.changes.drafts.draft(for: try XCTUnwrap(fixture.model.selectedSessionID))
                let header = try headerTop(fixture)
                draft.addImages([try image()], to: .run)
                draft.runRequest = "Short"
                var editor = try editor(showing: "Short", in: fixture)
                let below = try gaps(around: editor, in: fixture).below
                draft.runRequest = Self.longText
                editor = try self.editor(showing: Self.longText, in: fixture)
                XCTAssertEqual(try gaps(around: editor, in: fixture).below, below, accuracy: 0.5, "images, \(name)")
                XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5, "images, \(name)")
                draft.removeImages(Set(draft.runImages.map(\.id)), from: .run)
                editor = try self.editor(showing: Self.longText, in: fixture)
                let withoutImages = try gaps(around: editor, in: fixture).below
                let textView = try XCTUnwrap(editor.documentView as? AttachmentAwareTextView)
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
                textView.insertText("@sour", replacementRange: textView.selectedRange())
                settle(fixture.host) { textView.completion?.isOpen == true }
                XCTAssertEqual(try gaps(around: editor, in: fixture).below, withoutImages, accuracy: 0.5, "file list, \(name)")
                XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5, "file list, \(name)")
            }
        }
    }

    /// These are in a panel that scrolls: whatever the text adds to its height, the
    /// panel's content gets as well, and the text starts where it did.
    func testLongChangeRequestsStayInTheirBoxes() throws {
        for height in Self.windowHeights {
            for expanded in [false, true] {
                for banner in [false, true] {
                    let fixture = try makeFixture(.isolatedChanges, banner: banner, expanded: expanded, height: height)
                    let draft = fixture.model.changes.drafts.draft(for: try XCTUnwrap(fixture.model.selectedSessionID))
                    for (placeholder, field, limits) in [
                        ("What should change?", SessionReviewDraft.Field.plan, ConversationLayout.changeRequestHeights),
                        ("Describe the change", .run, ConversationLayout.runRequestHeights)
                    ] {
                        for images in [[], [try image()]] {
                            let name = "\(placeholder) height \(height), expanded \(expanded), banner \(banner), images \(images.count)"
                            draft.addImages(images, to: field)
                            var editor = try fill("Short", in: field, isHandoff: true, placeholder: placeholder, of: fixture)
                            var content = try XCTUnwrap(editor.enclosingScrollView?.documentView)
                            let top = editor.convert(editor.bounds, to: content).minY
                            let rest = content.frame.height - editor.frame.height
                            XCTAssertEqual(editor.frame.height, limits.lowerBound, accuracy: 0.5, name)
                            editor = try fill(Self.veryLongText, in: field, isHandoff: true, placeholder: placeholder, of: fixture)
                            content = try XCTUnwrap(editor.enclosingScrollView?.documentView)
                            XCTAssertEqual(editor.frame.height, limits.upperBound, accuracy: 0.5, name)
                            XCTAssertEqual(editor.convert(editor.bounds, to: content).minY, top, accuracy: 0.5, name)
                            XCTAssertEqual(content.frame.height - editor.frame.height, rest, accuracy: 0.5, name)
                        }
                    }
                }
            }
        }
    }

    /// The limits of the chat's own field, which are in its frame.
    private static let chatMessageHeights: ClosedRange<CGFloat> = 60...150

    func testALongChatMessageStaysInItsBox() throws {
        for height in Self.windowHeights {
            for images in [[], [try image()]] {
                let model = try makeTestAppModel()
                model.chats.createDiscussion(provider: .codex, profileID: account)
                let chat = try XCTUnwrap(model.chats.selectedDiscussion)
                try showLimit(for: .chat(chat.id), in: model)
                model.chats.addDraftImages(images, to: chat.id)
                let fixture = host(MainWindowView(model: model), height: height)
                let header = try headerTop(fixture)
                var editor = try editor(showing: "", in: fixture)
                let short = frame(editor, in: fixture)
                XCTAssertGreaterThanOrEqual(short.height, Self.chatMessageHeights.lowerBound - 0.5)
                XCTAssertLessThanOrEqual(short.height, Self.chatMessageHeights.upperBound + 0.5)
                model.chats.updateDraft(for: chat.id) { $0.text = Self.veryLongText }
                editor = try self.editor(showing: Self.veryLongText, in: fixture)
                let long = frame(editor, in: fixture)
                let name = "It scrolls. height \(height), images \(images.count)"
                XCTAssertEqual(long.minX, short.minX, accuracy: 0.5, name)
                XCTAssertEqual(long.minY, short.minY, accuracy: 0.5, name)
                XCTAssertEqual(long.width, short.width, accuracy: 0.5, name)
                XCTAssertEqual(long.height, short.height, accuracy: 0.5, name)
                XCTAssertGreaterThan(try XCTUnwrap(editor.documentView).frame.height, short.height)
                XCTAssertEqual(try headerTop(fixture), header, accuracy: 0.5)
            }
        }
    }

    /// What the field answers when the layout around it proposes this size. Only SwiftUI
    /// can ask it, as only SwiftUI makes a `Context`. The answer is kept where it is given,
    /// so an endless one does not have to come through the hosting controller.
    private func size(
        _ text: String, _ width: CGFloat?, _ height: CGFloat?, heights: ClosedRange<CGFloat>? = ConversationLayout.messageHeights
    ) throws -> CGSize {
        final class Answer { var size: CGSize? }
        struct Probe: Layout {
            let proposal: ProposedViewSize
            let answer: Answer
            func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
                answer.size = subviews[0].sizeThatFits(proposal)
                return .zero
            }
            func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
        }
        let answer = Answer()
        _ = NSHostingController(rootView: Probe(proposal: ProposedViewSize(width: width, height: height), answer: answer) {
            ComposerTextView(text: .constant(text), placeholder: "", isEditable: true, onImages: { _ in }, takesInitialFocus: false, heights: heights)
        }).sizeThatFits(in: CGSize(width: 400, height: 400))
        return try XCTUnwrap(answer.size, "The field was not asked.")
    }

    func testTheTextTakesOnlyTheHeightItIsOffered() throws {
        let limits = ConversationLayout.messageHeights
        let (low, high) = (limits.lowerBound, limits.upperBound)
        for (height, expected) in [(nil, high), (0, low), (90, 90), (500, high), (CGFloat.infinity, high)] as [(CGFloat?, CGFloat)] {
            XCTAssertEqual(try size(Self.veryLongText, 400, height).height, expected, "\(String(describing: height))")
            XCTAssertEqual(try size("Short", 400, height).height, low, "\(String(describing: height))")
            // A stack asks for these to find out how narrow and how wide the field can be.
            for width in [0, 20, CGFloat.infinity] {
                XCTAssertEqual(try size(Self.veryLongText, width, height), CGSize(width: width, height: low), "\(width) \(String(describing: height))")
            }
            // Without a width, as under fixedSize(), it has one it can be used at.
            let ideal = try size(Self.veryLongText, nil, height)
            XCTAssertEqual(ideal, try size(Self.veryLongText, ideal.width, height), "\(String(describing: height))")
            XCTAssertGreaterThan(ideal.width, 100)
            XCTAssertLessThan(ideal.width, .infinity)
            XCTAssertEqual(ideal.height, expected, "\(String(describing: height))")
        }
        XCTAssertEqual(try size(Self.veryLongText, 400, 0).width, 400)
    }

    /// The chat's field has no limits of its own and is sized by its frame. It leaves the
    /// answer to SwiftUI, which takes the offered size for a scroll view. The app relies on
    /// that only for real sizes, so what SwiftUI does with an endless one is not tested.
    func testWithoutLimitsTheTextTakesTheSizeItIsOffered() throws {
        for text in ["Short", Self.veryLongText] {
            for offered in [CGSize(width: 400, height: 20), CGSize(width: 400, height: 500), CGSize(width: 20, height: 90)] {
                XCTAssertEqual(try size(text, offered.width, offered.height, heights: nil), offered)
            }
        }
    }
}
