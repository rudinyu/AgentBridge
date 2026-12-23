import AppKit
import SwiftUI
import XCTest
@testable import AgentBridgeApp

/// The chat message box: pasting and dropping images, and taking keyboard focus
/// when a chat is opened. Every pasteboard here is private to the test, and the
/// windows are never shown.
@MainActor
final class ComposerTextViewTests: XCTestCase {
    // MARK: Paste

    func testPasteIsEnabledForACopiedImageAndHandsItOver() throws {
        let png = try pngData(), tiff = try XCTUnwrap(bitmap().tiffRepresentation)
        for (type, data) in [(NSPasteboard.PasteboardType.png, png), (.tiff, tiff)] {
            useAsGeneralPasteboard { $0.setData(data, forType: type) }
            let textView = makeTextView()
            var received: [PendingImageAttachment] = []
            textView.onImages = { received += $0 }

            XCTAssertTrue(textView.validateUserInterfaceItem(pasteItem), type.rawValue)
            XCTAssertTrue(textView.validateMenuItem(pasteItem), type.rawValue)
            textView.paste(nil)
            XCTAssertEqual(received.count, 1, type.rawValue)
            XCTAssertEqual(textView.string, "")
        }
    }

    func testCopiedTextIsPastedAsTextEvenBesideAnImage() throws {
        let png = try pngData()
        for includesImage in [false, true] {
            useAsGeneralPasteboard {
                $0.setString("hello", forType: .string)
                if includesImage { $0.setData(png, forType: .png) }
            }
            let textView = makeTextView()
            textView.onImages = { _ in XCTFail("Text wins over raw image data.") }
            XCTAssertTrue(textView.validateUserInterfaceItem(pasteItem))
            XCTAssertTrue(textView.validateMenuItem(pasteItem))
            textView.paste(nil)
            XCTAssertEqual(textView.string, "hello")
        }
    }

    func testPasteIsDisabledWhenThereIsNothingToPaste() {
        useAsGeneralPasteboard { _ in }
        XCTAssertFalse(makeTextView().validateUserInterfaceItem(pasteItem))
        XCTAssertFalse(makeTextView().validateMenuItem(pasteItem))
    }

    func testPasteIsDisabledWhenTheBoxIsNotEditable() throws {
        let png = try pngData()
        useAsGeneralPasteboard { $0.setData(png, forType: .png) }
        let textView = makeTextView()
        textView.isEditable = false
        textView.onImages = { _ in XCTFail("The box cannot be changed.") }
        XCTAssertFalse(textView.validateUserInterfaceItem(pasteItem))
        XCTAssertFalse(textView.validateMenuItem(pasteItem))
        textView.paste(nil)
    }

    func testOtherMenuItemsKeepTheirOwnValidation() throws {
        let png = try pngData()
        useAsGeneralPasteboard { $0.setData(png, forType: .png) }
        let textView = makeTextView()
        let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        XCTAssertFalse(textView.validateUserInterfaceItem(copy), "Nothing is selected.")
        textView.string = "hello"
        textView.selectAll(nil)
        XCTAssertTrue(textView.validateUserInterfaceItem(copy))
    }

    // MARK: Drag and drop

    func testDroppingRawImageDataHandsItOver() throws {
        let window = makeWindow()
        let textView = makeTextView()
        window.contentView = textView
        var received: [PendingImageAttachment] = []
        textView.onImages = { received += $0 }
        let pasteboard = makePasteboard()
        pasteboard.setData(try pngData(), forType: .png)
        let drag = DraggingInfo(pasteboard: pasteboard, window: window)

        // AppKit does this itself when the window is first shown.
        textView.updateDragTypeRegistration()
        XCTAssertNotNil(pasteboard.availableType(from: textView.registeredDraggedTypes))
        XCTAssertEqual(textView.draggingEntered(drag), .copy)
        XCTAssertEqual(textView.draggingUpdated(drag), .copy)
        XCTAssertTrue(textView.prepareForDragOperation(drag))
        XCTAssertTrue(textView.performDragOperation(drag))
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(textView.string, "")
    }

    func testDroppingAnImageFileHandsItOver() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try pngData().write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let window = makeWindow()
        let textView = makeTextView()
        window.contentView = textView
        var received: [PendingImageAttachment] = []
        textView.onImages = { received += $0 }
        let pasteboard = makePasteboard()
        pasteboard.writeObjects([file as NSURL])
        let drag = DraggingInfo(pasteboard: pasteboard, window: window)

        textView.updateDragTypeRegistration()
        XCTAssertNotNil(pasteboard.availableType(from: textView.registeredDraggedTypes))
        XCTAssertTrue(textView.prepareForDragOperation(drag))
        XCTAssertTrue(textView.performDragOperation(drag))
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(textView.string, "")
    }

    func testUnreadableImageDataIsNeitherHandedOverNorInserted() {
        let pasteboard = makePasteboard()
        pasteboard.setData(Data("not an image".utf8), forType: .png)
        let window = makeWindow()
        let textView = makeTextView()
        window.contentView = textView
        textView.onImages = { _ in XCTFail("There is no image to hand over.") }
        XCTAssertFalse(textView.performDragOperation(DraggingInfo(pasteboard: pasteboard, window: window)))
        useAsGeneralPasteboard { $0.setData(Data("not an image".utf8), forType: .png) }
        textView.paste(nil)
        XCTAssertEqual(textView.string, "")
    }

    func testAnImageIsNotAcceptedByADropWhenTheBoxIsNotEditable() throws {
        let window = makeWindow()
        let textView = makeTextView()
        window.contentView = textView
        textView.isEditable = false
        let pasteboard = makePasteboard()
        pasteboard.setData(try pngData(), forType: .png)
        let drag = DraggingInfo(pasteboard: pasteboard, window: window)
        XCTAssertEqual(textView.draggingEntered(drag), [])
        XCTAssertFalse(textView.prepareForDragOperation(drag))
    }

    // MARK: Focus

    func testOpeningAnotherChatFocusesItsBoxWithTheCaretAtTheEnd() throws {
        let window = makeWindow()
        let first = UUID(), second = UUID()
        let host = NSHostingView(rootView: Composer(chat: first, text: "first"))
        window.contentView = host
        settle(host)
        let firstBox = try XCTUnwrap(window.firstResponder as? AttachmentAwareTextView)
        XCTAssertEqual(firstBox.string, "first")

        host.rootView = Composer(chat: second, text: "草稿 👋🏽")
        settle(host)
        let secondBox = try XCTUnwrap(window.firstResponder as? AttachmentAwareTextView)
        XCTAssertFalse(secondBox === firstBox)
        XCTAssertEqual(secondBox.string, "草稿 👋🏽")
        XCTAssertEqual(secondBox.selectedRange(), NSRange(location: ("草稿 👋🏽" as NSString).length, length: 0))
    }

    func testUpdatingTheSameChatDoesNotTakeFocusBack() throws {
        let window = makeWindow()
        let chat = UUID()
        let host = NSHostingView(rootView: Composer(chat: chat, text: "draft"))
        window.contentView = host
        settle(host)
        XCTAssertTrue(window.firstResponder is AttachmentAwareTextView)

        window.makeFirstResponder(nil)
        host.rootView = Composer(chat: chat, text: "draft", isEditable: false)
        settle(host)
        host.rootView = Composer(chat: chat, text: "changed")
        settle(host)
        XCTAssertTrue(window.firstResponder === window)
    }

    func testALockedBoxDoesNotTakeFocusEvenOnceItUnlocks() {
        let window = makeWindow()
        let chat = UUID()
        let host = NSHostingView(rootView: Composer(chat: chat, text: "draft", isEditable: false))
        window.contentView = host
        settle(host)
        XCTAssertFalse(window.firstResponder is AttachmentAwareTextView)
        host.rootView = Composer(chat: chat, text: "draft")
        settle(host)
        XCTAssertFalse(window.firstResponder is AttachmentAwareTextView)
    }

    func testFocusRequestedBeforeEnteringAWindowIsTakenOnce() {
        let window = makeWindow()
        let container = NSView()
        window.contentView = container
        let textView = makeTextView()
        textView.string = "draft"
        textView.requestInitialFocus()
        drainMainQueue()

        container.addSubview(textView)
        drainMainQueue()
        XCTAssertTrue(window.firstResponder === textView)

        textView.removeFromSuperview()
        container.addSubview(textView)
        drainMainQueue()
        XCTAssertFalse(window.firstResponder === textView)
    }

    func testFocusIsNotTakenWhileASheetIsOpen() {
        let window = SheetWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.openSheet = makeWindow()
        let textView = makeTextView()
        window.contentView = textView
        textView.requestInitialFocus()
        drainMainQueue()
        window.openSheet = nil
        drainMainQueue()
        XCTAssertFalse(window.firstResponder === textView)
    }

    // MARK: Helpers

    private var pasteItem: NSMenuItem {
        NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    }

    /// Makes `NSPasteboard.general` a private pasteboard until the test ends, for
    /// AppKit's own reads too, so the user's clipboard is neither read nor changed.
    private func useAsGeneralPasteboard(_ fill: (NSPasteboard) -> Void) {
        let pasteboard = makePasteboard()
        fill(pasteboard)
        guard let method = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)) else {
            return XCTFail("NSPasteboard.general has no getter to replace.")
        }
        let block: @convention(block) (AnyObject) -> NSPasteboard = { _ in pasteboard }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        addTeardownBlock { @MainActor in method_setImplementation(method, original) }
        XCTAssertTrue(NSPasteboard.general === pasteboard)
    }

    private func makePasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { @MainActor in pasteboard.releaseGlobally() }
        return pasteboard
    }

    private func makeTextView() -> AttachmentAwareTextView {
        let textView = AttachmentAwareTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        textView.isRichText = false
        textView.importsGraphics = false
        return textView
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func settle(_ view: NSView) {
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            drainMainQueue()
        }
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 10)
    }

    private func bitmap() throws -> NSBitmapImageRep {
        try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
    }

    private func pngData() throws -> Data {
        try XCTUnwrap(bitmap().representation(using: .png, properties: [:]))
    }
}

/// The composer as the chat view uses it: one text view per chat.
private struct Composer: View {
    var chat: UUID
    var text: String
    var isEditable = true

    var body: some View {
        ComposerTextView(text: .constant(text), placeholder: "", isEditable: isEditable, onImages: { _ in }, onSubmit: {})
            .id(chat)
    }
}

private final class SheetWindow: NSWindow {
    var openSheet: NSWindow?
    override var attachedSheet: NSWindow? { openSheet }
}

private final class DraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow?
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    init(pasteboard: NSPasteboard, window: NSWindow) {
        draggingPasteboard = pasteboard
        draggingDestinationWindow = window
    }

    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { NSPoint(x: 20, y: 20) }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
