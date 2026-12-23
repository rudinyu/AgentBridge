import AgentBridgeCore
import AppKit
import SwiftUI

/// Asks the diff to scroll to and select lines, once per value of `id`.
struct DiffRevealRequest: Equatable {
    let id = UUID()
    let lines: ClosedRange<Int>
}

/// One file's diff in a read-only text view, so text selection across lines and
/// Copy work as usual. Line numbers are drawn beside the text and are never copied.
struct DiffTextView: NSViewRepresentable {
    struct Labels: Equatable {
        var diff: String
        var comment: String
    }

    let patch: DiffPatch
    /// Lines with a saved comment, marked beside their numbers.
    let commentedLines: IndexSet
    let reveal: DiffRevealRequest?
    let focusTarget: DiffFocusTarget
    let labels: Labels
    let onSelect: (DiffLineSelection) -> Void
    /// The context menu item and Control-Command-C.
    let onComment: () -> Void

    static let font = NSFont.monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption2).pointSize, weight: .regular)
    static let lineHeight = ceil(font.ascender - font.descender + font.leading) + 2
    static let columnWidth = ceil(font.maximumAdvancement.width * 100) / 100
    private static let inset = NSSize(width: 4, height: 4)

    /// The height that shows every line, with room for a horizontal scroller.
    static func fullHeight(of patch: DiffPatch) -> CGFloat {
        CGFloat(patch.lines.count) * lineHeight + 2 * inset.height + 16
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> DiffContainerView {
        let view = DiffContainerView(inset: Self.inset)
        view.textView.delegate = context.coordinator
        view.textView.onComment = { [weak coordinator = context.coordinator] in coordinator?.parent.onComment() }
        view.show(patch)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: DiffContainerView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        // Only a changed patch replaces the text. Any other update leaves the
        // selection and the scroll position alone.
        if view.patch !== patch {
            coordinator.isReplacingText = true
            view.show(patch)
            coordinator.isReplacingText = false
        }
        apply(to: view)
        if let reveal, coordinator.lastReveal != reveal.id {
            coordinator.lastReveal = reveal.id
            // Revealing takes the keyboard focus, which ends editing elsewhere and
            // can write view state, so wait for this update to finish.
            DispatchQueue.main.async { [weak view, patch] in
                guard let view, view.patch === patch else { return }
                view.reveal(reveal.lines)
            }
        }
    }

    private func apply(to view: DiffContainerView) {
        view.commentedLines = commentedLines
        focusTarget.view = view.textView
        view.textView.commentTitle = labels.comment
        view.textView.setAccessibilityLabel(labels.diff)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DiffTextView
        var lastReveal: UUID?
        /// The owner drops its selection itself when the patch changes; telling
        /// it here would change its state in the middle of a view update.
        var isReplacingText = false

        init(_ parent: DiffTextView) {
            self.parent = parent
            // A request from before this view existed was already answered.
            lastReveal = parent.reveal?.id
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isReplacingText, let textView = notification.object as? DiffNSTextView else { return }
            let selection = textView.lineSelection
            // `reveal` selects during a view update, so report after it.
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, textView?.patch === self.parent.patch else { return }
                self.parent.onSelect(selection)
            }
        }
    }
}

/// The line number gutter and the scrolling text, side by side. An `NSRulerView`
/// would do the same but draws over the text on recent macOS versions.
final class DiffContainerView: NSView {
    let scrollView = NSScrollView()
    let textView: DiffNSTextView
    private let gutter: DiffGutterView
    private(set) var patch: DiffPatch?

    var commentedLines = IndexSet() {
        didSet { if commentedLines != oldValue { gutter.needsDisplay = true } }
    }

    init(inset: NSSize) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        // Lays out only what is shown, so a patch near 1 MiB opens at once.
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let unbounded = CGFloat.greatestFiniteMagnitude
        let container = NSTextContainer(size: NSSize(width: unbounded, height: unbounded))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        textView = DiffNSTextView(frame: .zero, textContainer: container)
        gutter = DiffGutterView(textView: textView)
        super.init(frame: .zero)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = inset
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: unbounded, height: unbounded)
        textView.autoresizingMask = []

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        gutter.scrollView = scrollView
        gutter.container = self
        addSubview(scrollView)
        addSubview(gutter)
        NotificationCenter.default.addObserver(
            self, selector: #selector(contentDidScroll), name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    @objc private func contentDidScroll() { gutter.needsDisplay = true }

    override func layout() {
        super.layout()
        let width = min(gutter.preferredWidth, bounds.width)
        gutter.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        scrollView.frame = NSRect(x: width, y: 0, width: bounds.width - width, height: bounds.height)
        updateMinimumSize()
    }

    /// The width comes from the widest line, not from what has been laid out so
    /// far, so the horizontal scroller does not change while scrolling.
    private func updateMinimumSize() {
        guard let patch else { return }
        let visible = scrollView.contentSize
        let textWidth = CGFloat(patch.maximumColumns) * DiffTextView.columnWidth + 2 * textView.textContainerInset.width + DiffTextView.columnWidth
        let minimum = NSSize(width: max(visible.width, ceil(textWidth)), height: visible.height)
        guard textView.minSize != minimum else { return }
        textView.minSize = minimum
        textView.setFrameSize(NSSize(width: minimum.width, height: max(minimum.height, textView.frame.height)))
    }

    /// Shows the patch, keeping the scroll position when it replaces another version.
    func show(_ patch: DiffPatch) {
        let origin = scrollView.contentView.bounds.origin
        let isReplacement = self.patch != nil
        self.patch = patch
        textView.patch = patch
        gutter.patch = patch
        textView.textStorage?.setAttributedString(Self.attributedText(for: patch))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        needsLayout = true
        layoutSubtreeIfNeeded()
        gutter.needsDisplay = true
        layOutRest(of: patch, from: 0)
        guard isReplacement else { return }
        let clip = scrollView.contentView
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    /// Lays out the rest a few lines at a time between events. TextKit guesses
    /// the height of what it has not laid out, about a third too low here, so
    /// without this the vertical scroller would keep changing while scrolling.
    private func layOutRest(of patch: DiffPatch, from line: Int) {
        guard line < patch.lines.count else { return }
        let last = min(line + 400, patch.lines.count) - 1
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self, weak patch] in
            guard let self, let patch, self.patch === patch, let range = patch.utf16Range(ofLines: line...last) else { return }
            self.textView.layoutManager?.ensureLayout(forCharacterRange: NSRange(range))
            self.gutter.needsDisplay = true
            self.layOutRest(of: patch, from: last + 1)
        }
    }

    private static func attributedText(for patch: DiffPatch) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        paragraph.minimumLineHeight = DiffTextView.lineHeight
        paragraph.maximumLineHeight = DiffTextView.lineHeight
        paragraph.tabStops = []
        paragraph.defaultTabInterval = CGFloat(DiffPatch.tabColumns) * DiffTextView.columnWidth
        let text = NSMutableAttributedString(string: patch.text, attributes: [
            .font: DiffTextView.font, .foregroundColor: NSColor.textColor, .paragraphStyle: paragraph
        ])
        text.beginEditing()
        for (index, line) in patch.lines.enumerated() where !line.canBeCommented {
            guard let range = patch.utf16Range(ofLines: index...index) else { continue }
            text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(range))
        }
        text.endEditing()
        return text
    }

    func select(_ lines: ClosedRange<Int>) {
        guard let range = patch?.utf16Range(ofLines: lines) else { return }
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(range))
    }

    func reveal(_ lines: ClosedRange<Int>) {
        guard let start = patch?.utf16Range(ofLines: lines.lowerBound...lines.lowerBound) else { return }
        select(lines)
        // The start of the first line, so a long line does not scroll sideways.
        textView.scrollRangeToVisible(NSRange(location: start.lowerBound, length: 0))
        // That scrolls only the diff. The panel around it may show little of it,
        // so bring the first lines on screen there too.
        layoutSubtreeIfNeeded()
        guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return }
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(start), actualCharacterRange: nil)
        let line = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        let y = convert(NSPoint(x: 0, y: line.minY + textView.textContainerOrigin.y), from: textView).y
        let height = CGFloat(min(lines.count, 4)) * DiffTextView.lineHeight
        scrollToVisible(NSRect(x: 0, y: y, width: 1, height: height).insetBy(dx: 0, dy: -DiffTextView.lineHeight).intersection(bounds))
    }
}

/// The diff text, with whole-width tints behind added and removed lines.
final class DiffNSTextView: NSTextView {
    var patch: DiffPatch?
    var commentTitle = ""
    var onComment: () -> Void = {}

    /// The selected lines, or why the selection cannot be commented on.
    var lineSelection: DiffLineSelection {
        let range = selectedRange()
        guard let patch, range.location != NSNotFound else { return .nothingSelected }
        return patch.selection(utf16Range: range.location..<(range.location + range.length))
    }

    private var canComment: Bool {
        if case .lines = lineSelection { return true }
        return false
    }

    /// Calls `body` with each diff line that touches `rect` and its place in this view.
    func enumerateLines(in rect: NSRect, _ body: (Int, NSRect) -> Void) {
        guard let patch, !patch.lines.isEmpty, let layoutManager, let textContainer, let length = textStorage?.length, length > 0 else { return }
        let origin = textContainerOrigin
        // Any width works: lines never wrap, and tints cover the whole width.
        let area = NSRect(x: 0, y: rect.minY - origin.y, width: 1, height: rect.height)
        let glyphs = layoutManager.glyphRange(forBoundingRect: area, in: textContainer)
        let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        guard characters.length > 0,
              let first = patch.lineIndex(atUTF16Offset: characters.location),
              let last = patch.lineIndex(atUTF16Offset: NSMaxRange(characters) - 1) else { return }
        for index in first...last {
            guard let range = patch.utf16Range(ofLines: index...index), !range.isEmpty, range.upperBound <= length else { continue }
            // A stray carriage return or line separator starts a new row inside one diff line.
            var fragment = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: range.lowerBound), effectiveRange: nil)
            fragment = fragment.union(layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: range.upperBound - 1), effectiveRange: nil))
            body(index, NSRect(x: bounds.minX, y: fragment.minY + origin.y, width: bounds.width, height: fragment.height))
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        enumerateLines(in: rect) { index, frame in
            let color: NSColor
            switch patch?.lines[index].kind {
            case .added: color = .systemGreen.withAlphaComponent(0.16)
            case .removed: color = .systemRed.withAlphaComponent(0.16)
            case .hunkHeader: color = .systemBlue.withAlphaComponent(0.10)
            default: return
            }
            color.setFill()
            frame.intersection(NSRect(x: rect.minX, y: frame.minY, width: rect.width, height: frame.height)).fill(using: .sourceOver)
        }
    }

    // MARK: Commenting

    @objc func commentOnSelectedLines(_ sender: Any?) {
        if canComment { onComment() } else { NSSound.beep() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let item = NSMenuItem(title: commentTitle, action: #selector(commentOnSelectedLines(_:)), keyEquivalent: "")
        item.target = self
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(commentOnSelectedLines(_:)) { return canComment }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, Self.isCommentShortcut(event) {
            commentOnSelectedLines(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    static func isCommentShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .control]
            && event.charactersIgnoringModifiers?.lowercased() == "c"
    }
}

/// Old and new line numbers and comment markers for the lines that are visible.
final class DiffGutterView: NSView {
    private let textView: DiffNSTextView
    weak var scrollView: NSScrollView?
    weak var container: DiffContainerView?
    var patch: DiffPatch? {
        didSet {
            let widest = patch?.lines.reduce(0) { max($0, $1.oldNumber ?? 0, $1.newNumber ?? 0) } ?? 0
            digits = max(3, String(widest).count)
            anchor = nil
        }
    }
    private var digits = 3
    /// The line a Shift-click extends from.
    private var anchor: Int?
    private static let markerWidth: CGFloat = 12
    private static let gap: CGFloat = 6

    init(textView: DiffNSTextView) {
        self.textView = textView
        super.init(frame: .zero)
        clipsToBounds = true
        // The text is what assistive tools read; the numbers of the selected
        // lines are in the comment button's label.
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    private var numberWidth: CGFloat { ceil(CGFloat(digits) * DiffTextView.columnWidth) }
    var preferredWidth: CGFloat { Self.markerWidth + 2 * numberWidth + 3 * Self.gap }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
        guard let patch else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: DiffTextView.font, .foregroundColor: NSColor.secondaryLabelColor]
        let commented = container?.commentedLines ?? []
        textView.enumerateLines(in: textView.convert(bounds, from: self)) { index, frame in
            let y = convert(NSPoint(x: 0, y: frame.minY), from: textView).y
            let line = patch.lines[index]
            func draw(_ number: Int?, trailing: CGFloat) {
                guard let number else { return }
                let text = String(number) as NSString
                text.draw(at: NSPoint(x: trailing - text.size(withAttributes: attributes).width, y: y + 2), withAttributes: attributes)
            }
            draw(line.oldNumber, trailing: Self.markerWidth + numberWidth)
            draw(line.newNumber, trailing: Self.markerWidth + 2 * numberWidth + Self.gap)
            if commented.contains(index) {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(ovalIn: NSRect(x: 3, y: y + (DiffTextView.lineHeight - 6) / 2, width: 6, height: 6)).fill()
            }
        }
    }

    private func line(at event: NSEvent) -> Int? {
        let point = textView.convert(event.locationInWindow, from: nil)
        var found: Int?
        textView.enumerateLines(in: NSRect(x: 0, y: point.y, width: 1, height: 1)) { index, frame in
            if found == nil, frame.minY <= point.y, point.y < frame.maxY { found = index }
        }
        return found
    }

    override func mouseDown(with event: NSEvent) {
        guard let line = line(at: event) else { return }
        if event.modifierFlags.contains(.shift), let anchor {
            container?.select(min(anchor, line)...max(anchor, line))
        } else {
            anchor = line
            container?.select(line...line)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        textView.autoscroll(with: event)
        guard let anchor, let line = line(at: event) else { return }
        container?.select(min(anchor, line)...max(anchor, line))
    }

    override func scrollWheel(with event: NSEvent) { scrollView?.scrollWheel(with: event) }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
