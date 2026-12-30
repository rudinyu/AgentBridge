import AgentBridgeCore
import AppKit
import Observation

/// What the user has written in one session and has not sent.
/// Every property is kept on this Mac by `ReviewDraftModel` as it changes.
@MainActor
@Observable
final class SessionReviewDraft {
    enum StorageProblem: Equatable {
        /// The text is only in memory; the next change tries again.
        case saveFailed(String)
        /// The file cannot be read and is left alone, so nothing is saved.
        case unreadable(String)
        /// Another window or process saved something else, and the user has to choose.
        case conflict
    }

    enum Notice: Equatable {
        case added
        case addedWithShortenedQuotes
        case removed
        case overLimit(excessBytes: Int)
        case finishOpenComment
    }

    /// The two texts a session can send, each with its own images.
    enum Field { case run, plan }

    let sessionID: UUID

    /// Images that go with `runRequest` and with `requestText`. Like a chat's
    /// unsent images they are in memory only: they are not in `snapshot`.
    private(set) var runImages: [PendingImageAttachment] = []
    private(set) var requestImages: [PendingImageAttachment] = []

    /// The composer's message or the "Run request". Only the existing Send and
    /// Run buttons send it. Any edit counts as reviewing a handoff prompt.
    var runRequest = "" {
        didSet {
            guard runRequest != oldValue, !isApplying else { return }
            isUnreviewedHandoff = false
            changed()
        }
    }
    /// `runRequest` came from a handoff and has not been edited yet.
    fileprivate(set) var isUnreviewedHandoff = false
    /// The "What should change?" text.
    var requestText = "" { didSet { if requestText != oldValue { textChanged() } } }
    fileprivate(set) var insertedBlock: String?
    fileprivate(set) var comments: [DiffReviewComment] = []
    /// The GitHub issues added to the request, which a pull request can name.
    fileprivate(set) var importedIssues: [GitHubIssueReference] = []
    /// The open comment editor without its text, so typing does not redraw what only needs its place.
    fileprivate(set) var editor: EditorTarget?
    var editorText = "" { didSet { if editorText != oldValue { changed() } } }
    fileprivate(set) var problem: StorageProblem?
    var notice: Notice?

    struct EditorTarget: Equatable {
        /// A new value each time an editor opens, so its view takes the focus once.
        let id = UUID()
        let commentID: UUID?
        let path: String
        let lines: [DiffLine]
    }

    /// Saved revision this window's text is based on, and the one being written.
    @ObservationIgnored fileprivate var revision: UUID?
    @ObservationIgnored fileprivate var writingRevision: UUID?
    @ObservationIgnored fileprivate var generation = 0
    @ObservationIgnored fileprivate var savedGeneration = 0
    @ObservationIgnored fileprivate var isApplying = false
    @ObservationIgnored fileprivate var onChange: (SessionReviewDraft) -> Void = { _ in }
    @ObservationIgnored fileprivate let debouncer: DebouncedTask
    /// Counts the times the user asked for the editor. Its view takes the
    /// keyboard once for each, not each time it is drawn or shown again.
    fileprivate(set) var editorFocusRequest = 0
    @ObservationIgnored private var answeredFocusRequest = 0

    func takeEditorFocusRequest() -> Bool {
        guard answeredFocusRequest != editorFocusRequest else { return false }
        answeredFocusRequest = editorFocusRequest
        return true
    }

    /// The comments block added before is still in the request word for word.
    var requestHoldsComments: Bool { DiffReviewRequestText.contains(insertedBlock, in: requestText) }

    fileprivate init(sessionID: UUID, saveDelayNanoseconds: UInt64) {
        self.sessionID = sessionID
        debouncer = DebouncedTask(delayNanoseconds: saveDelayNanoseconds)
    }

    fileprivate var hasUnsavedChanges: Bool { generation != savedGeneration }

    fileprivate var snapshot: ReviewDraft {
        ReviewDraft(
            runRequest: runRequest,
            runRequestIsHandoff: isUnreviewedHandoff,
            requestText: requestText,
            insertedBlock: insertedBlock,
            comments: comments,
            editor: editor.map { ReviewDraft.Editor(commentID: $0.commentID, path: $0.path, lines: $0.lines, text: editorText) },
            importedIssues: importedIssues.isEmpty ? nil : importedIssues
        )
    }

    fileprivate func apply(_ stored: StoredReviewDraft) {
        isApplying = true
        defer { isApplying = false }
        let draft = stored.draft
        runRequest = draft.runRequest
        isUnreviewedHandoff = draft.runRequestIsHandoff
        requestText = draft.requestText
        insertedBlock = draft.insertedBlock
        comments = draft.comments
        editor = draft.editor.map { EditorTarget(commentID: $0.commentID, path: $0.path, lines: $0.lines) }
        editorText = draft.editor?.text ?? ""
        importedIssues = draft.importedIssues ?? []
        revision = stored.revision
        savedGeneration = generation
    }

    /// The files whose diff must stay in view, as their comments are listed under it.
    var pathsWithComments: Set<String> { Set(comments.map(\.path) + [editor?.path].compactMap { $0 }) }

    var hasRunRequest: Bool { !runRequest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Offers a text to review and send. Text the user already has is kept.
    func prefillRunRequest(_ text: String, isHandoff: Bool) {
        guard !hasRunRequest else { return }
        runRequest = text
        isUnreviewedHandoff = isHandoff
        changed()
    }

    func images(in field: Field) -> [PendingImageAttachment] {
        switch field {
        case .run: runImages
        case .plan: requestImages
        }
    }

    func addImages(_ images: [PendingImageAttachment], to field: Field) {
        switch field {
        case .run: runImages += images
        case .plan: requestImages += images
        }
    }

    func removeImages(_ ids: Set<UUID>, from field: Field) {
        switch field {
        case .run: runImages.removeAll { ids.contains($0.id) }
        case .plan: requestImages.removeAll { ids.contains($0.id) }
        }
    }

    /// Offers the images a plan was drafted from to its change run, where the
    /// user sees them and can remove them. Returns false if some did not fit.
    func carryImagesToRun(_ images: [PendingImageAttachment]) -> Bool {
        let new = images.filter { !runImages.contains($0) }
        let room = max(0, ChatImagePayload.maximumImagesPerTurn - runImages.count)
        runImages += new.prefix(room)
        return new.count <= room
    }

    /// Clears the text that was sent, unless the user changed it meanwhile.
    func clearRunRequest(ifStill sent: String) {
        if runRequest == sent { runRequest = "" }
    }

    private func textChanged() {
        if !isApplying { notice = nil }
        changed()
    }

    fileprivate func changed() {
        guard !isApplying else { return }
        generation += 1
        onChange(self)
    }
}

/// Keeps each session's unsent message, change request and diff comments, in memory and
/// in the private store, and turns the comments into change request text. Nothing
/// here sends or drafts anything.
@MainActor
@Observable
final class ReviewDraftModel {
    /// How the comments stand against the diff that is shown.
    struct Review {
        struct Placed: Identifiable, Equatable {
            let comment: DiffReviewComment
            let lines: ClosedRange<Int>
            var id: UUID { comment.id }
        }

        /// Comments whose lines the diff still has, by path, in line order.
        var placed: [String: [Placed]] = [:]
        /// Comments whose lines changed, by path, in the order they were written.
        var outdated: [String: [DiffReviewComment]] = [:]
        /// Where the open editor's lines are, if the diff still has them.
        var editorLines: ClosedRange<Int>?

        var placedCount: Int { placed.values.reduce(0) { $0 + $1.count } }
        var outdatedCount: Int { outdated.values.reduce(0) { $0 + $1.count } }
    }

    @ObservationIgnored private var drafts: [UUID: SessionReviewDraft] = [:]
    @ObservationIgnored private var patches: [String: DiffPatch] = [:]
    /// Saves run one after another here, off the main thread, so a later save
    /// never lands before an earlier one.
    @ObservationIgnored private let queue = DispatchQueue(label: "org.agentbridge.review-drafts", qos: .userInitiated)
    @ObservationIgnored private var service: () -> BridgeService? = { nil }
    @ObservationIgnored var saveDelayNanoseconds: UInt64 = 600_000_000
    /// Set once in `attach`, and read again only by `deinit`.
    @ObservationIgnored nonisolated(unsafe) private var terminationObserver: NSObjectProtocol?

    func attach(service: @escaping () -> BridgeService?) {
        self.service = service
        guard terminationObserver == nil else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNowAndWait() }
        }
    }

    deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }

    // MARK: Drafts

    /// The session's draft, read from the store the first time it is asked for.
    func draft(for sessionID: UUID) -> SessionReviewDraft {
        if let draft = drafts[sessionID] { return draft }
        let draft = SessionReviewDraft(sessionID: sessionID, saveDelayNanoseconds: saveDelayNanoseconds)
        load(into: draft)
        draft.onChange = { [weak self] in self?.scheduleSave($0) }
        drafts[sessionID] = draft
        return draft
    }

    private func load(into draft: SessionReviewDraft) {
        guard let service = service() else { return }
        do {
            draft.apply(try service.reviewDraft(sessionID: draft.sessionID))
            draft.problem = nil
        } catch {
            draft.problem = .unreadable(error.localizedDescription)
        }
    }

    /// Shows what another window saved meanwhile, if this one has nothing newer.
    func pickUpSavedDraft(for sessionID: UUID) {
        guard let draft = drafts[sessionID], let service = service(),
              draft.problem == nil, !draft.hasUnsavedChanges, draft.writingRevision == nil else { return }
        let generation = draft.generation
        queue.async { [weak self] in
            // A file that cannot be read now is reported when this window next saves.
            guard let stored = try? service.reviewDraft(sessionID: sessionID) else { return }
            Task { @MainActor in
                guard let self, self.drafts[sessionID] === draft, draft.problem == nil,
                      draft.generation == generation, draft.writingRevision == nil,
                      draft.revision != stored.revision else { return }
                draft.apply(stored)
            }
        }
    }

    /// Forgets a removed session. Core already deleted its file, and a save
    /// that is still waiting is refused there because the session is gone.
    func forget(sessionID: UUID) {
        guard let draft = drafts.removeValue(forKey: sessionID) else { return }
        draft.debouncer.cancel()
        draft.onChange = { _ in }
    }

    // MARK: Saving

    private func scheduleSave(_ draft: SessionReviewDraft) {
        guard canSave(draft) else { return }
        draft.debouncer.schedule { [weak self, weak draft] _ in
            guard let self, let draft else { return }
            self.save(draft)
        }
    }

    private func canSave(_ draft: SessionReviewDraft) -> Bool {
        switch draft.problem {
        case nil, .saveFailed: true
        case .unreadable, .conflict: false
        }
    }

    /// Saves what is waiting, for example when another session is selected.
    func saveNow() {
        for draft in drafts.values where draft.hasUnsavedChanges { save(draft) }
    }

    /// Saves what is waiting before the app or its window goes away.
    func saveNowAndWait() {
        for draft in drafts.values where draft.hasUnsavedChanges && canSave(draft) {
            draft.debouncer.cancel()
            guard let work = saveWork(for: draft) else { continue }
            let result = queue.sync(execute: work.run)
            finish(draft, work: work, result: result)
        }
        // A save already under way for another session ends before this returns.
        queue.sync {}
    }

    private struct SaveWork: Sendable {
        let generation: Int
        let revision: UUID
        let isEmpty: Bool
        let run: @Sendable () -> Result<ReviewDraftSaveOutcome, Error>
    }

    private func saveWork(for draft: SessionReviewDraft) -> SaveWork? {
        guard let service = service() else { return nil }
        let snapshot = draft.snapshot
        let sessionID = draft.sessionID
        let revision = UUID()
        // The save under way, if any, is ahead in the queue and may have finished.
        let replacing = Set([draft.revision, draft.writingRevision].compactMap { $0 })
        return SaveWork(generation: draft.generation, revision: revision, isEmpty: snapshot.isEmpty) {
            Result { try service.saveReviewDraft(snapshot, sessionID: sessionID, revision: revision, replacing: replacing) }
        }
    }

    private func save(_ draft: SessionReviewDraft) {
        // One save at a time; when it ends, newer changes are saved.
        guard canSave(draft), draft.hasUnsavedChanges, draft.writingRevision == nil,
              let work = saveWork(for: draft) else { return }
        draft.debouncer.cancel()
        draft.writingRevision = work.revision
        queue.async { [weak self] in
            let result = work.run()
            Task { @MainActor in
                draft.writingRevision = nil
                guard let self else { return }
                self.finish(draft, work: work, result: result)
                if case .success = result, draft.hasUnsavedChanges { self.save(draft) }
            }
        }
    }

    private func finish(_ draft: SessionReviewDraft, work: SaveWork, result: Result<ReviewDraftSaveOutcome, Error>) {
        // `saveNowAndWait` may already have finished a newer save.
        guard work.generation > draft.savedGeneration else { return }
        switch result {
        case .success(.saved):
            draft.revision = work.isEmpty ? nil : work.revision
            draft.savedGeneration = work.generation
            if case .saveFailed = draft.problem { draft.problem = nil }
        case .success(.conflict):
            draft.problem = .conflict
        case .success(.sessionRemoved):
            draft.savedGeneration = draft.generation
        case .failure(let error):
            draft.problem = .saveFailed(error.localizedDescription)
        }
    }

    // MARK: Storage problems

    /// Drops this window's text for what the other window saved.
    func useSavedDraft(for sessionID: UUID) {
        let draft = draft(for: sessionID)
        guard draft.problem == .conflict else { return }
        load(into: draft)
    }

    /// Replaces what the other window saved with this window's text.
    func keepThisDraft(for sessionID: UUID) {
        let draft = draft(for: sessionID)
        guard draft.problem == .conflict, let service = service() else { return }
        do {
            draft.revision = try service.reviewDraft(sessionID: sessionID).revision
            draft.problem = nil
            draft.changed()
            save(draft)
        } catch {
            draft.problem = .unreadable(error.localizedDescription)
        }
    }

    /// Deletes a file that cannot be read, after the user agreed, and saves again.
    func deleteUnreadableDraft(for sessionID: UUID) {
        let draft = draft(for: sessionID)
        guard case .unreadable = draft.problem, let service = service() else { return }
        do {
            try service.deleteReviewDraft(sessionID: sessionID)
            draft.revision = nil
            draft.problem = nil
            draft.changed()
            save(draft)
        } catch {
            draft.problem = .unreadable(error.localizedDescription)
        }
    }

    // MARK: Comments and the diff

    /// The file's patch, split into lines once and kept until it changes. The
    /// diff is loaded again every few seconds, usually with the same text.
    func patch(for file: ChangeFileDiff) -> DiffPatch {
        if let patch = patches[file.path], patch.represents(file) { return patch }
        let patch = DiffPatch(file: file)
        patches[file.path] = patch
        return patch
    }

    /// Forgets the patches of files the present diff does not have.
    func keepPatches(for diff: WorkspaceChangeDiff?) {
        let paths = Set(diff?.files.map(\.path) ?? [])
        patches = patches.filter { paths.contains($0.key) }
    }

    static func isCommentable(_ file: ChangeFileDiff) -> Bool {
        !file.isBinary && !file.isTooLargeToDisplay
    }

    private func patches(in diff: WorkspaceChangeDiff) -> [DiffPatch] {
        diff.files.filter(Self.isCommentable).map { patch(for: $0) }
    }

    func review(of draft: SessionReviewDraft, in diff: WorkspaceChangeDiff) -> Review {
        var review = Review()
        guard !draft.comments.isEmpty || draft.editor != nil else { return review }
        let patches = patches(in: diff)
        for comment in draft.comments {
            if let lines = comment.position(in: patches) {
                review.placed[comment.path, default: []].append(Review.Placed(comment: comment, lines: lines))
            } else {
                review.outdated[comment.path, default: []].append(comment)
            }
        }
        for path in review.placed.keys {
            review.placed[path]?.sort {
                ($0.lines.lowerBound, $0.lines.upperBound, $0.comment.order) < ($1.lines.lowerBound, $1.lines.upperBound, $1.comment.order)
            }
        }
        if let editor = draft.editor {
            review.editorLines = patches.first { $0.path == editor.path }?.position(of: editor.lines)
        }
        return review
    }

    /// Opens an editor for a new comment on these lines. An open editor with
    /// text is kept, and the user is told to finish it first.
    @discardableResult
    func beginComment(sessionID: UUID, patch: DiffPatch, lines: ClosedRange<Int>) -> Bool {
        guard lines.lowerBound >= 0, lines.upperBound < patch.lines.count else { return false }
        return open(SessionReviewDraft.EditorTarget(commentID: nil, path: patch.path, lines: Array(patch.lines[lines])), text: "", in: draft(for: sessionID))
    }

    @discardableResult
    func beginEditing(sessionID: UUID, commentID: UUID) -> Bool {
        let draft = draft(for: sessionID)
        guard let comment = draft.comments.first(where: { $0.id == commentID }) else { return false }
        return open(SessionReviewDraft.EditorTarget(commentID: commentID, path: comment.path, lines: comment.lines), text: comment.text, in: draft)
    }

    private func open(_ target: SessionReviewDraft.EditorTarget, text: String, in draft: SessionReviewDraft) -> Bool {
        if let open = draft.editor {
            let original = open.commentID.flatMap { id in draft.comments.first { $0.id == id }?.text } ?? ""
            guard draft.editorText == original || draft.editorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                draft.notice = .finishOpenComment
                // Shows the open editor, which may be scrolled away.
                draft.editorFocusRequest += 1
                return false
            }
        }
        draft.notice = nil
        draft.editorFocusRequest += 1
        draft.editor = target
        draft.editorText = text
        draft.changed()
        return true
    }

    func canSaveComment(in draft: SessionReviewDraft) -> Bool {
        draft.editor != nil && !draft.editorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func saveComment(sessionID: UUID) {
        let draft = draft(for: sessionID)
        guard let editor = draft.editor, canSaveComment(in: draft) else { return }
        if let index = draft.comments.firstIndex(where: { $0.id == editor.commentID }) {
            draft.comments[index].text = draft.editorText
        } else {
            let order = (draft.comments.map(\.order).max() ?? 0) + 1
            draft.comments.append(DiffReviewComment(path: editor.path, lines: editor.lines, text: draft.editorText, order: order))
        }
        closeEditor(of: draft)
    }

    func cancelComment(sessionID: UUID) {
        closeEditor(of: draft(for: sessionID))
    }

    private func closeEditor(of draft: SessionReviewDraft) {
        draft.editor = nil
        draft.editorText = ""
        draft.notice = nil
        draft.changed()
    }

    func deleteComment(sessionID: UUID, commentID: UUID) {
        let draft = draft(for: sessionID)
        draft.comments.removeAll { $0.id == commentID }
        draft.notice = nil
        if draft.editor?.commentID == commentID {
            closeEditor(of: draft)
        } else {
            draft.changed()
        }
    }

    /// Removes the saved comments. An unfinished new comment stays open.
    func deleteAllComments(sessionID: UUID) {
        let draft = draft(for: sessionID)
        draft.comments = []
        draft.notice = nil
        if draft.editor?.commentID != nil { closeEditor(of: draft) } else { draft.changed() }
    }

    /// Puts the comments on lines the diff still has into the "What should
    /// change?" text. The user's own text stays, and a block added before is
    /// replaced if it is still there word for word, or removed if no comment is
    /// left to add.
    func addCommentsToRequest(sessionID: UUID, diff: WorkspaceChangeDiff) {
        let draft = draft(for: sessionID)
        switch compose(draft, in: diff) {
        case .nothingToAdd:
            guard draft.requestHoldsComments else { break }
            draft.requestText = DiffReviewRequestText.removing(draft.insertedBlock, from: draft.requestText)
            draft.insertedBlock = nil
            draft.changed()
            draft.notice = .removed
        case .overLimit(let excess):
            draft.notice = .overLimit(excessBytes: excess)
        case .ready(let block, let shortened):
            draft.requestText = DiffReviewRequestText.inserting(block, into: draft.requestText, replacing: draft.insertedBlock)
            draft.insertedBlock = block
            draft.changed()
            draft.notice = shortened ? .addedWithShortenedQuotes : .added
        }
    }

    /// The request with `text` in place of `previous`, or after what the user has
    /// there when `previous` is not there word for word. It stays as it is when
    /// it already holds `text`.
    func requestText(adding text: String, replacing previous: String?, sessionID: UUID) -> String {
        let request = draft(for: sessionID).requestText
        return DiffReviewRequestText.contains(text, in: request) ? request : DiffReviewRequestText.inserting(text, into: request, replacing: previous)
    }

    /// Adds `text` and leaves the rest alone, so the comments added before can
    /// still be updated. False if it was already there.
    func addToRequest(_ text: String, replacing previous: String?, sessionID: UUID) -> Bool {
        let new = requestText(adding: text, replacing: previous, sessionID: sessionID)
        let draft = draft(for: sessionID)
        guard new != draft.requestText else { return false }
        draft.requestText = new
        return true
    }

    /// Remembers which issue the request is about; its text is only in the request.
    func noteImportedIssue(_ reference: GitHubIssueReference, sessionID: UUID) {
        let draft = draft(for: sessionID)
        guard !draft.importedIssues.contains(where: { $0.isSameIssue(as: reference) }) else { return }
        draft.importedIssues.append(reference)
        draft.changed()
    }

    /// Whether the request still holds comments as they were added before the
    /// diff or the comments changed.
    func requestHoldsOlderComments(_ draft: SessionReviewDraft, in diff: WorkspaceChangeDiff) -> Bool {
        guard draft.requestHoldsComments else { return false }
        if case .ready(let block, _) = compose(draft, in: diff) { return block != draft.insertedBlock }
        return true
    }

    private func compose(_ draft: SessionReviewDraft, in diff: WorkspaceChangeDiff) -> DiffReviewRequestComposer.Outcome {
        DiffReviewRequestComposer.compose(
            draft.comments,
            in: patches(in: diff),
            otherBytes: DiffReviewRequestText.otherBytes(in: draft.requestText, previousBlock: draft.insertedBlock)
        )
    }
}
