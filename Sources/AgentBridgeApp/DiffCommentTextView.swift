import AppKit
import SwiftUI

/// The text view of one file's diff, so a closing comment editor can hand the
/// keyboard back to it.
@MainActor
final class DiffFocusTarget {
    weak var view: NSView?

    func takeFocus() {
        guard let view, let window = view.window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(view)
    }
}

/// The box a comment is written in. It takes the keyboard and scrolls into view
/// through AppKit: `FocusState` puts the caret in the box without scrolling the
/// Changes panel, and when the box goes away it leaves the window without a
/// focused view, after which the window's default is the change request field
/// with all its text selected.
struct DiffCommentTextView: NSViewRepresentable {
    @Binding var text: String
    let label: String
    /// Whether the user has just asked for this editor; answered once.
    let focusRequest: Int
    let takeRequest: () -> Bool
    let returnFocus: DiffFocusTarget?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.borderType = .noBorder
        let size = scrollView.contentSize
        let textView = CommentNSTextView(frame: NSRect(origin: .zero, size: size))
        textView.minSize = NSSize(width: 0, height: size.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = .preferredFont(forTextStyle: .caption1)
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.string = text
        textView.delegate = context.coordinator
        scrollView.documentView = textView
        update(textView, context: context)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? CommentNSTextView else { return }
        if textView.string != text, !textView.hasMarkedText() { textView.string = text }
        update(textView, context: context)
    }

    private func update(_ textView: CommentNSTextView, context: Context) {
        textView.setAccessibilityLabel(label)
        textView.returnFocus = returnFocus
        guard context.coordinator.seenRequest != focusRequest else { return }
        context.coordinator.seenRequest = focusRequest
        if takeRequest() { textView.requestFocus() }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DiffCommentTextView
        var seenRequest: Int?
        /// The window's undo manager is shared by every text view in it.
        private let undoManager = UndoManager()

        init(_ parent: DiffCommentTextView) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

final class CommentNSTextView: NSTextView {
    weak var returnFocus: DiffFocusTarget?
    private var wantsFocus = false
    /// The reference above the box and the buttons below it, shown with it.
    private static let surroundings: CGFloat = 36

    func requestFocus() {
        wantsFocus = true
        scheduleFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleFocus()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // Going away with the keyboard: the diff takes it, so it does not fall
        // back to the window and from there to another text field.
        if newWindow == nil, let window, window.firstResponder === self { returnFocus?.takeFocus() }
    }

    /// After the current SwiftUI update, because moving focus ends editing
    /// elsewhere, which can write view state.
    private func scheduleFocus() {
        guard wantsFocus, window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.takeFocus() }
    }

    private func takeFocus() {
        guard wantsFocus, let window else { return }
        wantsFocus = false
        // If the keyboard cannot come here it stays where it is.
        if window.attachedSheet == nil, window.firstResponder === self || window.makeFirstResponder(self) {
            setSelectedRange(NSRange(location: (string as NSString).length, length: 0))
        }
        scrollIntoPanel(attempts: 10)
    }

    /// Scrolls the enclosing panel. The box may not have its place yet right
    /// after it was added, so this looks again until it is on screen.
    private func scrollIntoPanel(attempts: Int) {
        guard let box = enclosingScrollView, window != nil else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        box.scrollToVisible(box.bounds.insetBy(dx: 0, dy: -Self.surroundings))
        // A view that does not clip can report a visible area beyond its bounds.
        let visible = box.visibleRect.intersection(box.bounds)
        guard attempts > 0, box.bounds.isEmpty || visible.height < box.bounds.height - 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            self?.scrollIntoPanel(attempts: attempts - 1)
        }
    }
}

/// Puts the caret at the end when a text field gets the keyboard with all its
/// text selected, as it does as the window's default. The next key then adds to
/// a long request instead of replacing it. A selection made later is kept.
struct CaretAtEndOnFocus: ViewModifier {
    @FocusState private var isFocused: Bool
    @State private var anchor = DiffFocusTarget()

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .background(WindowAnchor(target: anchor))
            .onChange(of: isFocused, initial: true) { _, focused in
                guard focused else { return }
                DispatchQueue.main.async { [anchor] in
                    guard let editor = anchor.view?.window?.firstResponder as? NSTextView, editor.isFieldEditor else { return }
                    let length = (editor.string as NSString).length
                    guard length > 0, editor.selectedRange() == NSRange(location: 0, length: length) else { return }
                    editor.setSelectedRange(NSRange(location: length, length: 0))
                }
            }
    }

    private struct WindowAnchor: NSViewRepresentable {
        let target: DiffFocusTarget

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            target.view = view
            return view
        }

        func updateNSView(_ view: NSView, context: Context) { target.view = view }
    }
}
