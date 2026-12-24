import AgentBridgeCore
import AppKit
import SwiftUI

/// One text file in the change review: its diff, then its comments and editor.
/// A type of its own, so selecting text redraws this file and not the window.
struct DiffFileReview: View {
    let model: AppModel
    let sessionID: UUID
    let file: ChangeFileDiff
    let patch: DiffPatch
    let placed: [ReviewDraftModel.Review.Placed]
    let outdated: [DiffReviewComment]
    let showsEditor: Bool
    let editorLines: ClosedRange<Int>?

    /// Bound to the patch it was made in, so it lapses when the diff changes.
    @State private var selected: (patch: DiffPatch, selection: DiffLineSelection)?
    @State private var reveal: DiffRevealRequest?
    @State private var copied = false
    @State private var diffFocus = DiffFocusTarget()

    private var drafts: ReviewDraftModel { model.changes.drafts }

    private var selection: DiffLineSelection {
        guard let selected, selected.patch === patch else { return .nothingSelected }
        return selected.selection
    }

    private var selectedLines: ClosedRange<Int>? {
        if case .lines(let range) = selection { return range }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            toolbar
            DiffTextView(
                patch: patch,
                commentedLines: placed.reduce(into: IndexSet()) { $0.insert(integersIn: $1.lines) },
                reveal: reveal,
                focusTarget: diffFocus,
                labels: DiffTextView.Labels(
                    diff: model.localizedFormat("Diff of %@", file.path),
                    comment: model.localized("Comment on selected lines")
                ),
                onSelect: { selected = (patch, $0) },
                onComment: beginComment
            )
            .frame(height: min(max(DiffTextView.fullHeight(of: patch), 90), 320))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            ForEach(placed) { item in
                if model.changes.drafts.draft(for: sessionID).editor?.commentID != item.id {
                    DiffCommentRow(model: model, sessionID: sessionID, comment: item.comment, isOutdated: false, showsPath: false) {
                        reveal = DiffRevealRequest(lines: item.lines)
                    }
                }
            }
            ForEach(outdated) { comment in
                if model.changes.drafts.draft(for: sessionID).editor?.commentID != comment.id {
                    DiffCommentRow(model: model, sessionID: sessionID, comment: comment, isOutdated: true, showsPath: false, onReveal: nil)
                }
            }
            if showsEditor {
                DiffCommentEditor(model: model, draft: drafts.draft(for: sessionID), isOutdated: editorLines == nil, showsPath: false, returnFocus: diffFocus) {
                    if let editorLines { reveal = DiffRevealRequest(lines: editorLines) }
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button(model.localized("Comment on selected lines")) { beginComment() }
                .disabled(selectedLines == nil)
                .help(model.localized("Select text over one or more lines, or click a line number and Shift-click another. Control-Command-C also works in the diff."))
                .accessibilityHint(selectionNote)
            Text(selectionNote)
                .font(.caption2)
                .foregroundStyle(selectionIsRefused ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.patch, forType: .string)
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copied = false
                }
            } label: {
                Label(copied ? "Copied" : "Copy diff", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
        }
        .controlSize(.small)
    }

    private var selectionIsRefused: Bool {
        switch selection {
        case .lines, .nothingSelected: false
        case .onlyHeaders, .crossesHunks, .tooLong: true
        }
    }

    private var selectionNote: String {
        switch selection {
        case .lines(let range):
            DiffCommentText.reference(DiffLineReference(lines: Array(patch.lines[range])), model: model)
        case .nothingSelected:
            model.localized("Select lines to comment on them.")
        case .onlyHeaders:
            model.localized("The selection has no code lines, so there is nothing to comment on.")
        case .crossesHunks:
            model.localized("The selection covers more than one block of changes. Select lines between two @@ headers.")
        case .tooLong:
            model.localizedFormat("The selection is too long for one comment. Select at most %@ lines.", String(DiffPatch.maximumCommentLines))
        }
    }

    private func beginComment() {
        guard let selectedLines else { return }
        drafts.beginComment(sessionID: sessionID, patch: patch, lines: selectedLines)
    }
}

@MainActor
enum DiffCommentText {
    static func reference(_ reference: DiffLineReference?, model: AppModel) -> String {
        guard let reference else { return "" }
        let numbers = reference.numbers.replacingOccurrences(of: "-", with: "–")
        if reference.first == reference.last {
            return model.localizedFormat(reference.isRemovedOnly ? "Removed line %@ (old numbering)" : "New line %@", numbers)
        }
        return model.localizedFormat(reference.isRemovedOnly ? "Removed lines %@ (old numbering)" : "New lines %@", numbers)
    }
}

/// The line reference, which scrolls to its lines while the diff still has them.
private struct DiffCommentReference: View {
    let model: AppModel
    let path: String?
    let lines: [DiffLine]
    let onReveal: (() -> Void)?

    var body: some View {
        let reference = DiffCommentText.reference(DiffLineReference(lines: lines), model: model)
        VStack(alignment: .leading, spacing: 2) {
            if let path { Text(verbatim: path).font(.caption2.monospaced()).textSelection(.enabled) }
            if let onReveal {
                Button(reference, action: onReveal)
                    .buttonStyle(.link)
                    .help(model.localized("Show these lines in the diff"))
            } else {
                Text(verbatim: reference).foregroundStyle(.secondary)
            }
        }
        .font(.caption2)
    }
}

/// The quoted lines of an outdated comment, which the diff no longer shows.
private struct DiffQuotedLines: View {
    let comment: DiffReviewComment
    private static let shown = 6

    var body: some View {
        let lines = comment.quotedPatchLines
        Text(verbatim: lines.prefix(Self.shown).joined(separator: "\n") + (lines.count > Self.shown ? "\n…" : ""))
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(Self.shown + 1)
            .textSelection(.enabled)
    }
}

struct DiffCommentRow: View {
    let model: AppModel
    let sessionID: UUID
    let comment: DiffReviewComment
    let isOutdated: Bool
    let showsPath: Bool
    let onReveal: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isOutdated ? "clock.badge.exclamationmark" : "text.bubble")
                .foregroundStyle(isOutdated ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                DiffCommentReference(model: model, path: showsPath ? comment.path : nil, lines: comment.lines, onReveal: onReveal)
                if isOutdated {
                    Text(model.localized("Outdated: these lines changed after you wrote this, so it is not added to the request."))
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    DiffQuotedLines(comment: comment)
                }
                Text(verbatim: comment.text)
                    .font(.caption)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(model.localized("Edit")) { model.changes.drafts.beginEditing(sessionID: sessionID, commentID: comment.id) }
                .accessibilityLabel(model.localized("Edit comment"))
            Button(model.localized("Delete"), role: .destructive) { model.changes.drafts.deleteComment(sessionID: sessionID, commentID: comment.id) }
                .accessibilityLabel(model.localized("Delete comment"))
        }
        .controlSize(.small)
        .padding(6)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct DiffCommentEditor: View {
    let model: AppModel
    @Bindable var draft: SessionReviewDraft
    let isOutdated: Bool
    let showsPath: Bool
    /// Where the keyboard goes when the editor closes: the file's diff, if it has one.
    let returnFocus: DiffFocusTarget?
    let onReveal: (() -> Void)?

    var body: some View {
        if let editor = draft.editor {
            VStack(alignment: .leading, spacing: 5) {
                DiffCommentReference(model: model, path: showsPath ? editor.path : nil, lines: editor.lines, onReveal: isOutdated ? nil : onReveal)
                if isOutdated {
                    Text(model.localized("These lines changed while the comment was open. You can still save it, but it is outdated and not added to the request."))
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DiffCommentTextView(
                    text: $draft.editorText,
                    label: model.localized("Review comment"),
                    focusRequest: draft.editorFocusRequest,
                    takeRequest: { draft.takeEditorFocusRequest() },
                    returnFocus: returnFocus
                )
                    .frame(height: 60)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    // A new text view per comment, so an unfinished input-method
                    // composition cannot land in another one.
                    .id(editor.id)
                HStack {
                    Button(model.localized("Save comment")) {
                        returnFocus?.takeFocus()
                        model.changes.drafts.saveComment(sessionID: draft.sessionID)
                    }
                        .disabled(!model.changes.drafts.canSaveComment(in: draft))
                    Button(model.localized("Cancel")) {
                        returnFocus?.takeFocus()
                        model.changes.drafts.cancelComment(sessionID: draft.sessionID)
                    }
                    if draft.notice == .finishOpenComment {
                        Text(model.localized("Save or cancel this comment before you open another."))
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
            .controlSize(.small)
            .padding(6)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

/// How many comments there are, the ones whose file is gone, and the button that
/// puts them into the change request.
struct DiffCommentsBar: View {
    let model: AppModel
    let draft: SessionReviewDraft
    /// nil while the diff is not loaded, when no comment can be called outdated.
    let diff: WorkspaceChangeDiff?
    let review: ReviewDraftModel.Review?
    @State private var confirmsRemovingAll = false

    /// Files that show their own comments; every other comment is listed here.
    private var pathsShown: Set<String> {
        Set(diff?.files.filter(ReviewDraftModel.isCommentable).map(\.path) ?? [])
    }

    private var isDrafting: Bool { model.changes.isDrafting(draft.sessionID) }

    var body: some View {
        let placed = review?.placedCount ?? 0
        let detached = (review?.outdated ?? [:]).filter { !pathsShown.contains($0.key) }.values.flatMap { $0 }.sorted { $0.order < $1.order }
        let editorIsDetached = review != nil && draft.editor.map { !pathsShown.contains($0.path) } == true
        let holdsComments = draft.requestHoldsComments
        let holdsOlder = diff.map { model.changes.drafts.requestHoldsOlderComments(draft, in: $0) } ?? false
        if !draft.comments.isEmpty || editorIsDetached || isOverLimit || holdsComments {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label(model.localizedFormat("Review comments: %@", String(draft.comments.count)), systemImage: "text.bubble")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button(addLabel(placed: placed, holdsComments: holdsComments)) {
                        model.changes.addCommentsToRequest(sessionID: draft.sessionID)
                    }
                    .disabled((placed == 0 && !holdsComments) || diff == nil || isDrafting)
                    Button(model.localized("Remove all comments…"), role: .destructive) { confirmsRemovingAll = true }
                        .disabled(draft.comments.isEmpty)
                }
                .controlSize(.small)
                note("Adding only fills “What should change?” above. Nothing is sent, and the plan still needs your review and approval.")
                if let outdated = review?.outdatedCount, outdated > 0 {
                    Text(model.localizedFormat("Outdated comments: %@. Their lines changed after they were written, so they are not added to the request.", String(outdated)))
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if holdsOlder {
                    warning("The change request still has the comments as they were when you added them. It changes only when you press the button above.")
                }
                switch draft.notice {
                case .added where !holdsOlder && holdsComments:
                    note("The comments are in the change request.")
                case .removed:
                    note("The comments were removed from the change request.")
                case .addedWithShortenedQuotes where !holdsOlder && holdsComments:
                    note("The comments are in the change request. Some quoted code was shortened to fit the size limit; your comments are complete.")
                case .overLimit(let excess):
                    Text(model.localizedFormat("Nothing was added: even without quoted code, the change request would be %@ bytes over its limit of %@ bytes. Shorten or delete comments, or shorten the text already in the request.", String(excess), String(BridgeService.maximumChangePlanRequestBytes)))
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                case .added, .addedWithShortenedQuotes, .finishOpenComment, nil:
                    EmptyView()
                }
                if draft.problem != nil {
                    Text(model.localized("New comments are not being saved. See the message under “What should change?”."))
                        .font(.caption2).foregroundStyle(.orange)
                }
                ForEach(detached) { comment in
                    if draft.editor?.commentID != comment.id {
                        DiffCommentRow(model: model, sessionID: draft.sessionID, comment: comment, isOutdated: true, showsPath: true, onReveal: nil)
                    }
                }
                if editorIsDetached {
                    DiffCommentEditor(model: model, draft: draft, isOutdated: true, showsPath: true, returnFocus: nil, onReveal: nil)
                }
            }
            .alert(model.localized("Remove all review comments of this session?"), isPresented: $confirmsRemovingAll) {
                Button(model.localized("Remove all comments"), role: .destructive) { model.changes.drafts.deleteAllComments(sessionID: draft.sessionID) }
                Button(model.localized("Cancel"), role: .cancel) { confirmsRemovingAll = false }
            } message: {
                Text(model.localized("This cannot be undone. Text already added to the change request stays there."))
            }
        }
    }

    private func addLabel(placed: Int, holdsComments: Bool) -> String {
        if holdsComments {
            return model.localized(placed == 0 ? "Remove comments from change request" : "Update comments in change request")
        }
        return placed == 1
            ? model.localized("Add 1 comment to change request")
            : model.localizedFormat("Add %@ comments to change request", String(placed))
    }

    private func warning(_ text: String) -> some View {
        Text(model.localized(text))
            .font(.caption2).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var isOverLimit: Bool {
        if case .overLimit = draft.notice { return true }
        return false
    }

    private func note(_ text: String) -> some View {
        Text(model.localized(text))
            .font(.caption2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Why the review draft is not being saved, and what the user can do about it.
struct ReviewDraftStorageNotice: View {
    let model: AppModel
    let draft: SessionReviewDraft
    @State private var confirmsDeleting = false

    var body: some View {
        if let problem = draft.problem {
            VStack(alignment: .leading, spacing: 4) {
                switch problem {
                case .saveFailed(let reason):
                    warning("Your unsent text could not be saved. It stays here while this window is open, and the next change tries again.", reason: reason)
                case .unreadable(let reason):
                    warning("The unsent text saved earlier for this session could not be read, so this starts empty. The file was left as it is, and what you write now is not saved.", reason: reason)
                    Button(model.localized("Delete the unreadable file…"), role: .destructive) { confirmsDeleting = true }
                case .conflict:
                    warning("Another AgentBridge window saved different unsent text for this session. Nothing was overwritten, and this window stops saving until you choose.", reason: nil)
                    HStack {
                        Button(model.localized("Keep this window's version")) { model.changes.drafts.keepThisDraft(for: draft.sessionID) }
                        Button(model.localized("Use the other version")) { model.changes.drafts.useSavedDraft(for: draft.sessionID) }
                    }
                }
            }
            .controlSize(.small)
            .alert(model.localized("Delete the saved file that cannot be read?"), isPresented: $confirmsDeleting) {
                Button(model.localized("Delete"), role: .destructive) { model.changes.drafts.deleteUnreadableDraft(for: draft.sessionID) }
                Button(model.localized("Cancel"), role: .cancel) { confirmsDeleting = false }
            } message: {
                Text(model.localized("It may hold text or comments a newer version of AgentBridge can still read. This cannot be undone."))
            }
        }
    }

    private func warning(_ text: String, reason: String?) -> some View {
        Label {
            Text(verbatim: [model.localized(text), reason.map(model.localized)].compactMap { $0 }.joined(separator: " "))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(.caption).foregroundStyle(.orange)
    }
}

/// What the diff panel shows without any changed file. Only a loaded diff can
/// say that there are no changes.
struct ChangeDiffPlaceholder: View {
    let state: ChangeReviewModel.ChangeDiffState

    var body: some View {
        switch state {
        case .loaded:
            ContentUnavailableView("No changes in the isolated workspace", systemImage: "doc.text.magnifyingglass")
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Loading the changes…").font(.caption).foregroundStyle(.secondary)
            }
        case .failed:
            ContentUnavailableView("The changes could not be loaded", systemImage: "exclamationmark.triangle")
        case .waitingForRun:
            Text("The changes are shown when the session is no longer running.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
