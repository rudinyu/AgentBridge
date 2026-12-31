import AppKit
import SwiftUI

/// The text field of the chat composer and of project requests. In a chat, like
/// desktop chat apps, Return sends and Shift-Return (or Option-Return) starts a
/// new line; Return that confirms an input-method candidate, such as Zhuyin or
/// Pinyin, never sends. Without `onSubmit`, Return starts a new line. Pasting or
/// dropping images hands them to `onImages` instead of inserting text.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var isEditable: Bool
    var onImages: ([PendingImageAttachment]) -> Void
    var onSubmit: (() -> Void)?
    /// Offers files for an `@…` being typed.
    var completion: FileReferenceCompletion?
    var takesInitialFocus = true
    /// Makes the field as tall as its text, within these limits. With less room
    /// than that it is as tall as the room, but not below the lower limit, and scrolls.
    var heights: ClosedRange<CGFloat>?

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
        if onSubmit != nil { textView.onSubmit = { context.coordinator.parent.onSubmit?() } }
        textView.completion = completion
        textView.string = text
        textView.isEditable = isEditable
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        // A composer is made when a chat is selected or created, so the user
        // can type at once. Later updates reuse it and never ask for focus.
        if takesInitialFocus { textView.requestInitialFocus() }
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? AttachmentAwareTextView else { return }
        context.coordinator.isUpdating = true
        defer { context.coordinator.isUpdating = false }
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
        }
        textView.isEditable = isEditable
        textView.placeholderString = placeholder
        textView.needsDisplay = true
    }

    /// The width when none is proposed, as under `fixedSize()`. SwiftUI's own size for
    /// a scroll view is then 0, and no layout of the app asks for it.
    private static let idealWidth: CGFloat = 240
    /// The insets take about half of this, and hardly a word fits in the rest.
    private static let narrowestTextWidth: CGFloat = 40
    /// More text than this is taller than any limit used here, so it is not measured.
    private static let measuredCharacters = 4_000

    /// Never taller than what is proposed, except for the lower limit: what is
    /// around the field gives it only that much, so more would be drawn outside it.
    /// Endless width is taken as it is: a stack asks for it to learn that the field
    /// can grow, and would not give it the rest of the row otherwise.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let heights, let textView = nsView.documentView as? NSTextView else { return nil }
        let width = max(proposal.width ?? Self.idealWidth, 0)
        let height = min(textHeight(of: textView, width: width, within: heights), proposal.height ?? .infinity)
        return CGSize(width: width, height: max(height, heights.lowerBound))
    }

    private func textHeight(of textView: NSTextView, width: CGFloat, within heights: ClosedRange<CGFloat>) -> CGFloat {
        // A stack asks for these widths only to learn how flexible the field is, and never
        // gives it one. Text wrapped at every letter would claim height it does not need.
        guard width.isFinite, width > Self.narrowestTextWidth else { return heights.lowerBound }
        let padding = 2 * (textView.textContainerInset.width + (textView.textContainer?.lineFragmentPadding ?? 5))
        let height = (String(text.prefix(Self.measuredCharacters)) as NSString).boundingRect(
            with: CGSize(width: width - padding, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: textView.font ?? .preferredFont(forTextStyle: .body)]
        ).height + 2 * textView.textContainerInset.height
        return min(max(height.rounded(.up), heights.lowerBound), heights.upperBound)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        /// Text that SwiftUI sets is not typing, and must not change view state.
        fileprivate(set) var isUpdating = false

        /// The window's undo manager is shared by every text view in it, so
        /// each composer has its own and cannot undo another chat's typing.
        private let undoManager = UndoManager()

        init(_ parent: ComposerTextView) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            updateCompletion(textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            updateCompletion(textView)
        }

        private func updateCompletion(_ textView: NSTextView) {
            guard let completion = parent.completion, !isUpdating else { return }
            completion.update(text: textView.string as NSString, selection: textView.selectedRange(), hasMarkedText: textView.hasMarkedText())
        }
    }
}

final class AttachmentAwareTextView: NSTextView {
    var onImages: (([PendingImageAttachment]) -> Void)?
    var onSubmit: (() -> Void)?
    var completion: FileReferenceCompletion? {
        didSet { completion?.replace = { [weak self] range, text in self?.replaceReference(in: range, with: text) } }
    }
    var placeholderString: String = ""
    private var wantsInitialFocus = false

    /// Takes keyboard focus once, when the view is in a window. The request is
    /// dropped, not kept for later, if the view cannot be typed in or a sheet
    /// is open by then: focus must not move while the user is doing something else.
    func requestInitialFocus() {
        wantsInitialFocus = true
        scheduleInitialFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleInitialFocus()
    }

    /// Waits for the current SwiftUI update to finish, because moving focus
    /// ends editing elsewhere, which can write to view state.
    private func scheduleInitialFocus() {
        guard wantsInitialFocus, window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.takeInitialFocus() }
    }

    private func takeInitialFocus() {
        guard wantsInitialFocus, let window else { return }
        wantsInitialFocus = false
        guard isEditable, window.attachedSheet == nil, window.firstResponder !== self,
              window.makeFirstResponder(self) else { return }
        let end = NSRange(location: (string as NSString).length, length: 0)
        setSelectedRange(end)
        scrollRangeToVisible(end)
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // While an input method composes, it gets every key, also Return and Esc.
        if let key = completionKey(for: event), !hasMarkedText(), modifiers.isDisjoint(with: [.shift, .option, .command, .control]),
           completion?.handle(key) == true {
            return
        }
        if isReturn, let onSubmit, !hasMarkedText(), modifiers.isDisjoint(with: [.shift, .option, .command, .control]) {
            onSubmit()
            return
        }
        super.keyDown(with: event)
    }

    private func completionKey(for event: NSEvent) -> FileReferenceCompletion.Key? {
        switch event.keyCode {
        case 126: .up
        case 125: .down
        case 36, 76, 48: .accept
        case 53: .close
        default: nil
        }
    }

    /// Goes the way typing does, so it can be undone and is reported as a change.
    private func replaceReference(in range: NSRange, with text: String) {
        guard isEditable, !hasMarkedText(), NSMaxRange(range) <= (string as NSString).length else { return }
        insertText(text, replacementRange: range)
    }

    override func paste(_ sender: Any?) {
        if handleImages(from: .general) { return }
        super.paste(sender)
    }

    /// A plain text view cannot read raw image data, so AppKit would disable
    /// Paste for a copied screenshot and ⌘V would never reach `paste(_:)`.
    /// `validateMenuItem(_:)` asks this method too.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSText.paste(_:)), acceptsImages(from: .general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    /// `NSTextView` registers for image drags but refuses raw image data here,
    /// and then `performDragOperation(_:)` is never called.
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let superAccepts = super.prepareForDragOperation(sender)
        return superAccepts || acceptsImages(from: sender.draggingPasteboard)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if handleImages(from: sender.draggingPasteboard) { return true }
        return super.performDragOperation(sender)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if acceptsImages(from: sender.draggingPasteboard) { return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if acceptsImages(from: sender.draggingPasteboard) { return .copy }
        return super.draggingUpdated(sender)
    }

    private func acceptsImages(from pasteboard: NSPasteboard) -> Bool {
        isEditable && ImageAttachmentEncoder.pasteboardHasImages(pasteboard)
    }

    private func handleImages(from pasteboard: NSPasteboard) -> Bool {
        guard acceptsImages(from: pasteboard) else { return false }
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
