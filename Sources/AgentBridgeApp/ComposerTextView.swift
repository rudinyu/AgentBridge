import AppKit
import SwiftUI

/// The chat composer's text field. Like desktop chat apps, Return sends and
/// Shift-Return (or Option-Return) starts a new line; Return that confirms an
/// input-method candidate, such as Zhuyin or Pinyin, never sends. Pasting or
/// dropping images hands them to `onImages` instead of inserting text.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var isEditable: Bool
    var onImages: ([PendingImageAttachment]) -> Void
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textView = AttachmentAwareTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = .preferredFont(forTextStyle: .body)
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(placeholder)
        textView.placeholderString = placeholder
        textView.onImages = { context.coordinator.parent.onImages($0) }
        textView.onSubmit = { context.coordinator.parent.onSubmit() }
        textView.string = text
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? AttachmentAwareTextView else { return }
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
        }
        textView.isEditable = isEditable
        textView.placeholderString = placeholder
        textView.needsDisplay = true
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView

        /// The window's undo manager is shared by every text view in it, so
        /// each composer has its own and cannot undo another chat's typing.
        private let undoManager = UndoManager()

        init(_ parent: ComposerTextView) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

final class AttachmentAwareTextView: NSTextView {
    var onImages: (([PendingImageAttachment]) -> Void)?
    var onSubmit: (() -> Void)?
    var placeholderString: String = ""

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isReturn, !hasMarkedText(), modifiers.isDisjoint(with: [.shift, .option, .command, .control]) {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        if handleImages(from: .general) { return }
        super.paste(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if handleImages(from: sender.draggingPasteboard) { return true }
        return super.performDragOperation(sender)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if ImageAttachmentEncoder.pasteboardHasImages(sender.draggingPasteboard) { return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if ImageAttachmentEncoder.pasteboardHasImages(sender.draggingPasteboard) { return .copy }
        return super.draggingUpdated(sender)
    }

    private func handleImages(from pasteboard: NSPasteboard) -> Bool {
        guard isEditable, ImageAttachmentEncoder.pasteboardHasImages(pasteboard) else { return false }
        let images = ImageAttachmentEncoder.attachments(from: pasteboard)
        guard !images.isEmpty else { return false }
        onImages?(images)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholderString.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.preferredFont(forTextStyle: .body),
            .foregroundColor: NSColor.placeholderTextColor
        ]
        let origin = NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 5),
            y: textContainerInset.height
        )
        (placeholderString as NSString).draw(at: origin, withAttributes: attributes)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }
}
