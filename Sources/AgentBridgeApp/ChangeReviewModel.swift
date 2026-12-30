import AppKit
import AgentBridgeCore
import Observation

/// How a drafted plan goes into the plan form.
enum ChangePlanDraftFill {
    struct Fields: Equatable {
        var title: String
        var summary: String
        var stepsText: String
    }

    /// Whether filling the form would replace anything the user typed. Blank
    /// fields hold nothing to lose; the shared-memory toggle is never filled.
    static func replacesUserText(title: String, summary: String, stepsText: String) -> Bool {
        [title, summary, stepsText].contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// A draft fills the form without a second question when the form still holds
    /// what it held when drafting started (already agreed to), or nothing at all.
    static func canFillWithoutAsking(current: Fields, atStart: Fields) -> Bool {
        current == atStart || !replacesUserText(title: current.title, summary: current.summary, stepsText: current.stepsText)
    }

    static func fields(for draft: DraftedChangePlan) -> Fields {
        Fields(title: draft.title, summary: draft.summary, stepsText: draft.steps.joined(separator: "\n"))
    }
}

/// What the user entered and the results shown for one isolated-changes session.
/// In memory only, and dropped when the session is removed.
struct SessionReviewValues {
    var verificationResult: VerificationResult?
    var localChangeResult: LocalChangeRunResult?
    var branchName = ""
    var customVerifierPath = ""
    var customVerifierArgumentsText = ""
    /// The digest of the diff whose partly shown files the user confirmed.
    var partiallyShownFilesConfirmedDigest: String?
    /// A plan draft that finished while another session was selected.
    var waitingPlanDraft: WaitingPlanDraft?

    struct WaitingPlanDraft {
        let draft: DraftedChangePlan
        let fieldsAtStart: ChangePlanDraftFill.Fields
        /// It was offered in the form, and is dropped when the session is left.
        var wasOffered = false
    }
}

/// The commit, push and pull request form of one session.
struct PullRequestSheetState {
    var preview: PullRequestPreview?
    var isLoading = false
    /// The newest load of `preview`; an older one that answers late is dropped.
    var load: UUID?
    var remote = ""
    var base = ""
    var commitMessage = ""
    var title = ""
    var body = ""
    var draft = true
    var isOpening = false
    var runningStep: PullRequestStep?
    var failedStep: PullRequestStep?
    var error: String?
}

/// Review of an isolated-change session: the plan draft and its approval,
/// the current diff, per-file restore, patch export, verification results,
/// acceptance and applying to a local branch. Running the approved change
/// and the verifier stays on `AppModel` with the other runs.
@MainActor
@Observable
final class ChangeReviewModel {
    var changePlanTitle = ""
    var changePlanSummary = ""
    var changePlanStepsText = ""
    var changePlanIncludesSharedMemory = false
    /// The diff shown last and the session it was read from. Read it with
    /// `changeDiff(for:)`, which never returns another session's.
    private var shownDiff: (sessionID: UUID, diff: WorkspaceChangeDiff)?
    /// Which files' diffs are expanded, for each session.
    private var expansions: [UUID: DiffFileExpansion] = [:]
    private var valuesBySession: [UUID: SessionReviewValues] = [:]
    var localFileCandidates: [LocalChangeFileCandidate] = []
    var localFileCandidatesError: String?
    var isLoadingLocalFileCandidates = false
    var selectedLocalPaths: Set<String> = []
    var localFileSearchText = ""
    var localNewFilePathsText = ""
    var localFixNote = ""
    var localChangePreview: LocalChangeInputPreview?
    var localFixPreview: LocalChangeInputPreview?
    var localChangePreviewError: String?
    var localFixPreviewError: String?
    var isLoadingLocalChangePreview = false
    var isLoadingLocalFixPreview = false
    @ObservationIgnored private var localChangePreviewRevision = 0
    @ObservationIgnored private var localFixPreviewRevision = 0
    /// Preview refreshes wait for a short pause in typing, and a newer refresh,
    /// a run or a fix supersedes one in flight.
    @ObservationIgnored let localPreviewDebouncer = DebouncedTask(delayNanoseconds: 300_000_000)
    @ObservationIgnored private var localFileCandidatesRevision = 0
    @ObservationIgnored private var localFileCandidatesTask: Task<Void, Never>?
    /// Sessions whose verifier is running; several can run at once.
    var verifyingSessionIDs: Set<UUID> = []
    var isVerifying: Bool { !verifyingSessionIDs.isEmpty }
    /// Each session's change request text and diff comments. They are kept on
    /// this Mac until they are cleared or the session is removed, and are sent
    /// only as the request of a plan draft the user starts.
    let drafts = ReviewDraftModel()
    /// The CI results of each session's pull request.
    let checks = PullRequestChecksModel()
    /// Updating each session's open pull request with newly verified changes.
    let update = PullRequestUpdateModel()
    /// Imports a GitHub issue into the "What should change?" text.
    let issues = IssueImportModel()
    /// The session whose diff could not be loaded, until a load succeeds.
    private var changeDiffFailedSessionID: UUID?

    enum ChangeDiffState: Equatable {
        case loaded(WorkspaceChangeDiff)
        case loading
        case failed
        /// The session is running, and its diff is read when it finishes.
        case waitingForRun
    }
    /// The sessions a plan is being drafted for, while their read-only runs last.
    var draftingSessionIDs: Set<UUID> = []
    var confirmReplacingPlanFields = false
    /// "Restore all" waits for an answer about this session and this diff.
    struct RestoreAllQuestion: Equatable {
        let sessionID: UUID
        let diffDigest: String
        let fileCount: Int
    }
    private(set) var restoreAllQuestion: RestoreAllQuestion?
    /// A finished draft waiting for the user to agree to replace newer text.
    private(set) var pendingDraft: DraftedChangePlan?
    /// The commit, push and pull request sheet. Nothing runs until its confirm button.
    var isShowingPullRequestSheet = false
    /// The session the sheet is for. It stays while the sheet closes.
    private(set) var pullRequestSessionID: UUID?
    private var pullRequestStates: [UUID: PullRequestSheetState] = [:]
    /// Reads a preview for a session, remote and base. Tests replace it to answer late.
    @ObservationIgnored var readPullRequestPreview: @MainActor (BridgeService, UUID, String?, String?) async throws -> PullRequestPreview = {
        try await $0.pullRequestPreview(sessionID: $1, remote: $2, base: $3)
    }

    var isDraftingSelectedPlan: Bool {
        app.selectedSession.map { isDrafting($0.id) } ?? false
    }

    func isDrafting(_ sessionID: UUID) -> Bool { draftingSessionIDs.contains(sessionID) }

    /// The diff is read again every few seconds, usually with the same result.
    /// That one is not stored again, as it would redraw every file.
    func showChangeDiff(_ diff: WorkspaceChangeDiff?, for sessionID: UUID) {
        if changeDiffFailedSessionID != nil { changeDiffFailedSessionID = nil }
        if let diff {
            let old = expansions[sessionID] ?? DiffFileExpansion()
            var expansion = old
            expansion.update(for: diff, needed: drafts.draft(for: sessionID).pathsWithComments)
            if expansion != old { expansions[sessionID] = expansion }
            // The patches first: they differ sooner than the files do.
            if let shown = changeDiff(for: sessionID), shown.patch == diff.patch, shown == diff { return }
        }
        shownDiff = diff.map { (sessionID, $0) }
        drafts.keepPatches(for: diff)
    }

    /// The files that say "Show diff" in place of their lines. A file with a
    /// comment or the open comment editor is never one of them.
    func collapsedDiffPaths(for sessionID: UUID) -> [String] {
        guard let diff = changeDiff(for: sessionID) else { return [] }
        return (expansions[sessionID] ?? DiffFileExpansion()).collapsedPaths(in: diff, needed: drafts.draft(for: sessionID).pathsWithComments)
    }

    func showDiff(of path: String, for sessionID: UUID) {
        expansions[sessionID, default: DiffFileExpansion()].show(path)
    }

    func showMoreDiffs(for sessionID: UUID) {
        guard let diff = changeDiff(for: sessionID) else { return }
        expansions[sessionID, default: DiffFileExpansion()].showMore(in: diff, needed: drafts.draft(for: sessionID).pathsWithComments)
    }

    /// The shown diff, if it is this session's: comments and local model
    /// requests quote its code, and accepting or applying is about it.
    func changeDiff(for sessionID: UUID) -> WorkspaceChangeDiff? {
        shownDiff?.sessionID == sessionID ? shownDiff?.diff : nil
    }

    func clearChangeDiff() { if shownDiff != nil { shownDiff = nil } }

    /// One session's results and form values. Work that takes time captures the
    /// session first and stores under it, whichever session is selected then.
    subscript(sessionID: UUID) -> SessionReviewValues {
        get { valuesBySession[sessionID] ?? SessionReviewValues() }
        set { valuesBySession[sessionID] = newValue }
    }

    /// Forgets everything held for a removed session.
    func forget(sessionID: UUID) {
        drafts.forget(sessionID: sessionID)
        checks.forget(sessionID: sessionID)
        update.forget(sessionID: sessionID)
        issues.forget(sessionID: sessionID)
        valuesBySession[sessionID] = nil
        expansions[sessionID] = nil
        if restoreAllQuestion?.sessionID == sessionID { restoreAllQuestion = nil }
        pullRequestStates[sessionID] = nil
        if pullRequestSessionID == sessionID {
            isShowingPullRequestSheet = false
            pullRequestSessionID = nil
        }
        if shownDiff?.sessionID == sessionID { shownDiff = nil }
        if changeDiffFailedSessionID == sessionID { changeDiffFailedSessionID = nil }
    }

    func changeDiffFailed(for sessionID: UUID) { changeDiffFailedSessionID = sessionID }

    /// What the diff panel can say about the session's changes.
    func changeDiffState(for session: SessionRecord) -> ChangeDiffState {
        if let diff = changeDiff(for: session.id) { return .loaded(diff) }
        if app.activeRunFlags[session.id] != nil || session.status == .running || app.isWrittenByRunningWorkflow(session.id) { return .waitingForRun }
        return changeDiffFailedSessionID == session.id ? .failed : .loading
    }

    /// Fills the "What should change?" text. It sends and drafts nothing.
    func addCommentsToRequest(sessionID: UUID) {
        guard !isDrafting(sessionID), let diff = changeDiff(for: sessionID) else { return }
        drafts.addCommentsToRequest(sessionID: sessionID, diff: diff)
    }

    /// Saves the draft of the session that was shown, and drops its diff until
    /// the selected session's own is loaded.
    func selectedSessionDidChange() {
        drafts.saveNow()
        if shownDiff?.sessionID != app.selectedSessionID { shownDiff = nil }
        if changeDiffFailedSessionID != app.selectedSessionID { changeDiffFailedSessionID = nil }
        // The sheet is about the session it was opened for. Steps already
        // confirmed there go on, and report to that session.
        if pullRequestSessionID != app.selectedSessionID { isShowingPullRequestSheet = false }
        if restoreAllQuestion?.sessionID != app.selectedSessionID { restoreAllQuestion = nil }
        checks.selectedSessionDidChange()
        update.selectedSessionDidChange()
        issues.selectedSessionDidChange()
        if let sessionID = app.selectedSessionID { drafts.pickUpSavedDraft(for: sessionID) }
    }

    var selectedChangePlanDraftMatchesSaved: Bool {
        guard let plan = app.selectedSession?.changePlan else { return false }
        return ChangePlanDraft(
            title: changePlanTitle,
            summary: changePlanSummary,
            stepsText: changePlanStepsText,
            includesSharedMemory: changePlanIncludesSharedMemory
        ).matches(plan)
    }

    var selectedChangePlanIsApproved: Bool {
        guard selectedChangePlanDraftMatchesSaved,
              let session = app.selectedSession,
              let plan = session.changePlan else { return false }
        return session.approvedChangePlanDigest == plan.reviewDigest
    }

    var verifiedCurrentDiff: Bool {
        guard let session = app.selectedSession, let diff = changeDiff(for: session.id),
              session.verificationPassed == true,
              session.verificationDiffDigest == diff.digest,
              let verifiedAt = session.verificationCompletedAt,
              let lastChangeAt = session.lastChangeRunAt else { return false }
        return verifiedAt >= lastChangeAt
    }

    /// Bound to the session and the digest, so a confirmation lapses as soon as
    /// the diff changes and never counts for another session with an equal diff.
    subscript(partiallyShownFilesConfirmed sessionID: UUID) -> Bool {
        get {
            guard let digest = changeDiff(for: sessionID)?.digest else { return false }
            return self[sessionID].partiallyShownFilesConfirmedDigest == digest
        }
        set { self[sessionID].partiallyShownFilesConfirmedDigest = newValue ? changeDiff(for: sessionID)?.digest : nil }
    }

    func awaitingPartiallyShownFilesConfirmation(for sessionID: UUID) -> Bool {
        changeDiff(for: sessionID)?.partiallyShownFiles.isEmpty == false && !self[partiallyShownFilesConfirmed: sessionID]
    }

    func loadChangePlanDraftFromSelectedSession() {
        // A draft waiting for an answer belongs to the session that was shown.
        confirmReplacingPlanFields = false
        pendingDraft = nil
        for (id, values) in valuesBySession where id != app.selectedSessionID && values.waitingPlanDraft?.wasOffered == true {
            valuesBySession[id]?.waitingPlanDraft = nil
        }
        if let plan = app.selectedSession?.changePlan {
            changePlanTitle = plan.title
            changePlanSummary = plan.summary
            changePlanStepsText = plan.steps.joined(separator: "\n")
            changePlanIncludesSharedMemory = plan.includesSharedMemory
        } else {
            changePlanTitle = ""
            changePlanSummary = ""
            changePlanStepsText = ""
            changePlanIncludesSharedMemory = false
        }
        // Kept until the session is left, because one selection change can load the form twice.
        if let id = app.selectedSessionID, let waiting = valuesBySession[id]?.waitingPlanDraft {
            valuesBySession[id]?.waitingPlanDraft?.wasOffered = true
            receiveDraft(waiting.draft, fieldsAtStart: waiting.fieldsAtStart)
        }
        localFileSearchText = ""
        selectedLocalPaths = []
        localNewFilePathsText = ""
        localFixNote = ""
        localChangePreviewRevision += 1
        localFixPreviewRevision += 1
        localChangePreview = nil
        localFixPreview = nil
        localChangePreviewError = nil
        localFixPreviewError = nil
        isLoadingLocalChangePreview = false
        isLoadingLocalFixPreview = false
        localFileCandidates = []
        reloadLocalFileCandidates()
    }

    func reloadLocalFileCandidates() {
        localFileCandidatesRevision += 1
        let candidatesRevision = localFileCandidatesRevision
        localFileCandidatesTask?.cancel()
        localFileCandidatesTask = nil
        localFileCandidatesError = nil
        isLoadingLocalFileCandidates = false
        if let session = app.selectedSession, session.provider == .local, session.policy.accessMode == .isolatedChanges {
            isLoadingLocalFileCandidates = true
            localFileCandidatesTask = Task { @MainActor [weak self] in
                guard let self else { return }
                // Selecting an isolated-changes session also starts an initial
                // diff load; let that read finish before fetching the picker's
                // file list so the list matches the diff shown.
                while self.app.changeDiffLoadsInFlight.contains(session.id) {
                    guard !Task.isCancelled,
                          self.localFileCandidatesRevision == candidatesRevision,
                          self.app.selectedSessionID == session.id else { return }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                guard !Task.isCancelled,
                      self.localFileCandidatesRevision == candidatesRevision,
                      self.app.selectedSessionID == session.id,
                      let service = self.app.service else { return }
                do {
                    let candidates = try await service.localChangeFileCandidates(sessionID: session.id)
                    guard !Task.isCancelled,
                          self.localFileCandidatesRevision == candidatesRevision,
                          self.app.selectedSessionID == session.id else { return }
                    self.localFileCandidates = candidates
                    self.localFileCandidatesError = nil
                    self.isLoadingLocalFileCandidates = false
                    self.refreshLocalPreviews()
                } catch {
                    guard !Task.isCancelled,
                          self.localFileCandidatesRevision == candidatesRevision,
                          self.app.selectedSessionID == session.id else { return }
                    self.localFileCandidatesError = error.localizedDescription
                    self.isLoadingLocalFileCandidates = false
                }
            }
        }
    }

    var localNewFilePaths: [String] {
        localNewFilePathsText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var filteredLocalFileCandidates: [LocalChangeFileCandidate] {
        let query = localFileSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return localFileCandidates }
        return localFileCandidates.filter { $0.path.localizedCaseInsensitiveContains(query) }
    }

    /// A Local run or fix is in progress for the shown session, so previews wait
    /// for it to finish instead of reporting what the run is changing.
    var localPreviewIsPaused: Bool {
        guard let session = app.selectedSession, session.provider == .local else { return false }
        return app.selectedSessionIsRunning
    }

    func refreshLocalPreviews() {
        localChangePreviewRevision += 1
        localFixPreviewRevision += 1
        let changeRevision = localChangePreviewRevision
        let fixRevision = localFixPreviewRevision
        localChangePreview = nil
        localFixPreview = nil
        localChangePreviewError = nil
        localFixPreviewError = nil
        isLoadingLocalFixPreview = false
        guard !localPreviewIsPaused else {
            localPreviewDebouncer.cancel()
            isLoadingLocalChangePreview = false
            return
        }
        isLoadingLocalChangePreview = true
        localPreviewDebouncer.schedule { [weak self] isCurrent in
            guard let self, isCurrent(),
                  self.localChangePreviewRevision == changeRevision,
                  self.localFixPreviewRevision == fixRevision else { return }
            await self.loadLocalPreview(forFix: false, revision: changeRevision)
            guard isCurrent(),
                  self.localChangePreviewRevision == changeRevision,
                  self.localFixPreviewRevision == fixRevision else { return }
            await self.loadLocalPreview(forFix: true, revision: fixRevision)
        }
    }

    /// Called when a Local run or fix starts: any preview in flight is dropped,
    /// and the previews shown so far stay until the run refreshes them.
    func cancelLocalPreviews() {
        localPreviewDebouncer.cancel()
        localChangePreviewRevision += 1
        localFixPreviewRevision += 1
        isLoadingLocalChangePreview = false
        isLoadingLocalFixPreview = false
    }

    private func loadLocalPreview(forFix: Bool, revision: Int) async {
        guard let service = app.service, let session = app.selectedSession,
              session.provider == .local, let plan = session.changePlan,
              session.approvedChangePlanDigest == plan.reviewDigest else {
            if forFix {
                localFixPreview = nil
                localFixPreviewError = nil
                isLoadingLocalFixPreview = false
            } else {
                localChangePreview = nil
                localChangePreviewError = nil
                isLoadingLocalChangePreview = false
            }
            return
        }
        let failure: LocalHelperVerificationFailure?
        if forFix, session.verificationPassed == false,
           let result = self[session.id].verificationResult, !result.succeeded, !result.wasCancelled, result.skippedReason == nil {
            failure = LocalHelperVerificationFailure(result: result, workspacePath: session.workspacePath)
        } else {
            failure = nil
        }
        guard !forFix || failure != nil else {
            localFixPreview = nil
            localFixPreviewError = nil
            isLoadingLocalFixPreview = false
            return
        }
        if forFix {
            localFixPreview = nil
            localFixPreviewError = nil
            isLoadingLocalFixPreview = true
        } else {
            localChangePreview = nil
            localChangePreviewError = nil
            isLoadingLocalChangePreview = true
        }
        let selected = selectedLocalPaths.sorted()
        let newPaths = localNewFilePaths
        let note = localFixNote
        let request = drafts.draft(for: session.id).runRequest
        while app.changeDiffLoadsInFlight.contains(session.id) {
            let isCurrent = forFix
                ? revision == localFixPreviewRevision
                : revision == localChangePreviewRevision
            guard isCurrent else { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let isCurrent = forFix
            ? revision == localFixPreviewRevision
            : revision == localChangePreviewRevision
        guard isCurrent else { return }
        do {
            // A fix preview lets Core add the changed files exactly as the fix run
            // does, skipping the ones that cannot be sent, so both agree.
            let preview: LocalChangeInputPreview
            if forFix, let failure {
                preview = try await service.previewLocalFixInput(
                    sessionID: session.id,
                    failure: failure,
                    note: note,
                    filePaths: selected,
                    newFilePaths: newPaths
                )
            } else {
                preview = try await service.previewLocalChangeInput(
                    sessionID: session.id,
                    planID: plan.id,
                    reviewedDigest: plan.reviewDigest,
                    request: request,
                    filePaths: selected,
                    newFilePaths: newPaths
                )
            }
            let isCurrent = forFix
                ? revision == localFixPreviewRevision
                : revision == localChangePreviewRevision
            guard isCurrent else { return }
            if forFix {
                localFixPreview = preview
                isLoadingLocalFixPreview = false
            } else {
                localChangePreview = preview
                isLoadingLocalChangePreview = false
            }
        } catch {
            let isCurrent = forFix
                ? revision == localFixPreviewRevision
                : revision == localChangePreviewRevision
            guard isCurrent else { return }
            // A run that started meanwhile explains any failure; the panel shows
            // the neutral paused note instead of an error.
            let message = localPreviewIsPaused ? nil : error.localizedDescription
            if forFix {
                localFixPreview = nil
                localFixPreviewError = message
                isLoadingLocalFixPreview = false
            } else {
                localChangePreview = nil
                localChangePreviewError = message
                isLoadingLocalChangePreview = false
            }
        }
    }

    /// Drafting fills the title, summary and steps, so text the user already wrote
    /// there is only replaced after they agree to it.
    func requestChangePlanDraft() {
        pendingDraft = nil
        dropWaitingPlanDraft()
        if ChangePlanDraftFill.replacesUserText(title: changePlanTitle, summary: changePlanSummary, stepsText: changePlanStepsText) {
            confirmReplacingPlanFields = true
        } else {
            app.draftChangePlan()
        }
    }

    /// The answer to the replace question: either start drafting, or fill in a
    /// draft that arrived after the form changed.
    func confirmReplacingPlanFieldsWithDraft() {
        confirmReplacingPlanFields = false
        dropWaitingPlanDraft()
        if let draft = pendingDraft {
            pendingDraft = nil
            fillPlanFields(with: draft)
            app.status = "The draft is in the plan form. Edit it, then save it for review."
        } else {
            app.draftChangePlan()
        }
    }

    func cancelReplacingPlanFields() {
        confirmReplacingPlanFields = false
        pendingDraft = nil
        dropWaitingPlanDraft()
    }

    private func dropWaitingPlanDraft() {
        if let id = app.selectedSessionID { valuesBySession[id]?.waitingPlanDraft = nil }
    }

    /// Keeps a draft that finished while another session was selected, to offer
    /// it in the form of its own session when the user returns.
    func keepDraft(_ draft: DraftedChangePlan, fieldsAtStart: ChangePlanDraftFill.Fields, for sessionID: UUID) {
        self[sessionID].waitingPlanDraft = SessionReviewValues.WaitingPlanDraft(draft: draft, fieldsAtStart: fieldsAtStart)
    }

    var planFields: ChangePlanDraftFill.Fields {
        ChangePlanDraftFill.Fields(title: changePlanTitle, summary: changePlanSummary, stepsText: changePlanStepsText)
    }

    /// Fills a finished draft into the form when the form still shows what the
    /// user agreed to replace; otherwise asks again before replacing new text.
    func receiveDraft(_ draft: DraftedChangePlan, fieldsAtStart: ChangePlanDraftFill.Fields) {
        if ChangePlanDraftFill.canFillWithoutAsking(current: planFields, atStart: fieldsAtStart) {
            fillPlanFields(with: draft)
            app.status = "The draft is in the plan form. Edit it, then save it for review."
        } else {
            pendingDraft = draft
            confirmReplacingPlanFields = true
            app.status = "The draft is ready. Choose whether it replaces the plan fields."
        }
    }

    /// Fills the form only. The shared-memory choice stays the user's, and nothing is saved.
    func fillPlanFields(with draft: DraftedChangePlan) {
        let fields = ChangePlanDraftFill.fields(for: draft)
        changePlanTitle = fields.title
        changePlanSummary = fields.summary
        changePlanStepsText = fields.stepsText
    }

    func saveChangePlan() {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let service = app.service, let session = app.selectedSession,
              session.policy.accessMode == .isolatedChanges else {
            app.errorMessage = "Create an isolated-changes session first."
            return
        }
        let steps = changePlanStepsText
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let title = changePlanTitle, summary = changePlanSummary, includesSharedMemory = changePlanIncludesSharedMemory
        let fields = planFields
        app.performSessionAction(on: session.id) { [self] in
            let plan = try service.createChangePlan(
                sessionID: session.id,
                title: title,
                summary: summary,
                steps: steps,
                includesSharedMemory: includesSharedMemory
            )
            valuesBySession[session.id]?.waitingPlanDraft = nil
            // Text typed meanwhile, or another session's form, stays as it is.
            if app.selectedSessionID == session.id, planFields == fields {
                changePlanTitle = plan.title
                changePlanSummary = plan.summary
                changePlanStepsText = plan.steps.joined(separator: "\n")
            }
            app.status = "The plan was saved as awaiting review; writes are not authorized yet."
            app.refresh()
            if session.provider == .local { refreshLocalPreviews() }
        }
    }

    func approveChangePlan() {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let service = app.service, let session = app.selectedSession, let plan = session.changePlan else {
            app.errorMessage = "Save a work plan first."
            return
        }
        guard selectedChangePlanDraftMatchesSaved else {
            app.errorMessage = app.localized("Save your plan changes before review or approval.")
            return
        }
        do {
            // Approval covers the shared memory as it is when Core records it, so
            // memory that changed after the click must be approved again.
            let memory = plan.includesSharedMemory ? try service.sharedMemory(sessionID: session.id) : nil
            app.performSessionAction(on: session.id) { [self] in
                if let memory, try service.sharedMemory(sessionID: session.id) != memory {
                    throw AgentBridgeError.invalidChangePlan(app.localized("The shared memory changed before the plan was approved. Review it and approve the plan again."))
                }
                _ = try service.approveChangePlan(sessionID: session.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
                app.status = "Explicitly approved the plan shown; you can now run isolated changes."
                app.refresh()
                if session.provider == .local { refreshLocalPreviews() }
            }
        } catch {
            app.errorMessage = error.localizedDescription
        }
    }

    func restoreChangeFile(_ path: String) {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let service = app.service, let session = app.selectedSession else { return }
        app.performSessionAction(on: session.id) { [self] in
            try await service.restoreChangeFiles(sessionID: session.id, filePaths: [path])
            app.refreshSelectedEvents()
            app.refresh()
        }
    }

    /// Restoring everything cannot be undone, so it asks first.
    func askToRestoreAllChanges() {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let sessionID = app.selectedSessionID, let diff = changeDiff(for: sessionID), !diff.files.isEmpty else { return }
        restoreAllQuestion = RestoreAllQuestion(sessionID: sessionID, diffDigest: diff.digest, fileCount: diff.files.count)
    }

    func cancelRestoringAllChanges() { restoreAllQuestion = nil }

    /// Discards what the user was asked about and nothing else: another session
    /// is left alone, and Core refuses if the changes are different by now.
    func restoreAllChanges(_ question: RestoreAllQuestion) {
        restoreAllQuestion = nil
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let service = app.service, app.selectedSessionID == question.sessionID else { return }
        app.performSessionAction(on: question.sessionID) { [self] in
            try await service.restoreAllChanges(sessionID: question.sessionID, reviewedDiffDigest: question.diffDigest)
            app.refreshSelectedEvents()
            app.refresh()
        }
    }

    func exportChangePatch() {
        guard let service = app.service, let session = app.selectedSession else { return }
        app.performSessionAction(on: session.id) { [self] in
            let patch = try await service.exportChangePatch(sessionID: session.id)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "AgentBridge-\(session.id.uuidString.prefix(8)).patch"
            panel.allowedContentTypes = [.plainText]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try patch.write(to: url, options: .atomic)
            app.status = "Exported a \(patch.count)-byte patch."
            app.refreshSelectedEvents()
        }
    }

    func chooseCustomVerifier(for sessionID: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Executable"
        if panel.runModal() == .OK, let url = panel.url { self[sessionID].customVerifierPath = url.path }
    }

    func acceptChanges() {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let service = app.service, let session = app.selectedSession else { return }
        let confirmedDigest = self[session.id].partiallyShownFilesConfirmedDigest
        let shownDigest = changeDiff(for: session.id)?.digest
        app.performSessionAction(on: session.id) { [self] in
            _ = try await service.acceptChanges(
                sessionID: session.id,
                partiallyShownFilesConfirmedDigest: confirmedDigest,
                reviewedDiffDigest: shownDigest
            )
            app.status = "Accepted the currently verified diff; the source repository is still unchanged."
            app.refresh()
        }
    }

    func applyChangesToBranch() {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let service = app.service, let session = app.selectedSession else { return }
        let requestedBranchName = self[session.id].branchName
        let confirmedDigest = self[session.id].partiallyShownFilesConfirmedDigest
        let shownDigest = changeDiff(for: session.id)?.digest
        app.performSessionAction(on: session.id) { [self] in
            let result = try await service.applyChangesToLocalBranch(
                sessionID: session.id,
                branchName: requestedBranchName,
                partiallyShownFilesConfirmedDigest: confirmedDigest,
                reviewedDiffDigest: shownDigest
            )
            app.status = "Created an uncommitted worktree: \(result.worktreePath); no commit, push or merge was made."
            app.refresh()
        }
    }

    /// The state of the sheet's session. Without one it is empty, and writes are dropped.
    private var pullRequest: PullRequestSheetState {
        get { pullRequestSessionID.flatMap { pullRequestStates[$0] } ?? PullRequestSheetState() }
        set { if let id = pullRequestSessionID, pullRequestStates[id] != nil { pullRequestStates[id] = newValue } }
    }

    var pullRequestPreview: PullRequestPreview? { pullRequest.preview }
    var isLoadingPullRequestPreview: Bool { pullRequest.isLoading }
    var pullRequestRemote: String { pullRequest.remote }
    var pullRequestBase: String { get { pullRequest.base } set { pullRequest.base = newValue } }
    var pullRequestCommitMessage: String { get { pullRequest.commitMessage } set { pullRequest.commitMessage = newValue } }
    var pullRequestTitle: String { get { pullRequest.title } set { pullRequest.title = newValue } }
    var pullRequestBody: String { get { pullRequest.body } set { pullRequest.body = newValue } }
    var pullRequestDraft: Bool { get { pullRequest.draft } set { pullRequest.draft = newValue } }
    /// The steps are running for the session the sheet is for.
    var isOpeningPullRequest: Bool { pullRequest.isOpening }
    var pullRequestRunningStep: PullRequestStep? { pullRequest.runningStep }
    var pullRequestFailedStep: PullRequestStep? { pullRequest.failedStep }
    var pullRequestError: String? { pullRequest.error }

    /// One pull request is opened at a time, whichever session it is for.
    func isOpeningPullRequest(forSessionOtherThan sessionID: UUID) -> Bool {
        pullRequestStates.contains { $0.key != sessionID && $0.value.isOpening }
    }

    var pullRequestForm: PullRequestPresentation.Form {
        PullRequestPresentation.Form(remote: pullRequestRemote, base: pullRequestBase, commitMessage: pullRequestCommitMessage, title: pullRequestTitle)
    }

    var canStartPullRequest: Bool {
        guard let sessionID = pullRequestSessionID, pullRequestPreview?.sessionID == sessionID else { return false }
        return PullRequestPresentation.canStart(
            preview: pullRequestPreview,
            form: pullRequestForm,
            isRunning: isOpeningPullRequest || isLoadingPullRequestPreview || isOpeningPullRequest(forSessionOtherThan: sessionID)
        )
    }

    /// Opens the sheet with the proposed remote, base, message, title and body.
    /// Building the preview runs Git and `gh auth status` only. While the steps
    /// run for this session, it shows their progress instead of starting over.
    func showPullRequestSheet() {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let session = app.selectedSession, session.appliedBranchName != nil,
              !isOpeningPullRequest(forSessionOtherThan: session.id) else { return }
        app.localHelper.keepPullRequestText()
        pullRequestSessionID = session.id
        isShowingPullRequestSheet = true
        guard pullRequestStates[session.id]?.isOpening != true else { return }
        pullRequestStates[session.id] = PullRequestSheetState()
        loadPullRequestPreview(sessionID: session.id, remote: nil, fillText: true)
    }

    /// A different remote can have a different default branch, so the base is proposed again.
    func selectPullRequestRemote(_ remote: String) {
        guard remote != pullRequestRemote, let sessionID = pullRequestSessionID,
              pullRequestPreview?.sessionID == sessionID, !isOpeningPullRequest else { return }
        pullRequest.remote = remote
        loadPullRequestPreview(sessionID: sessionID, remote: remote, fillText: false)
    }

    /// Marks a new load of the session's preview. Only the newest may be applied,
    /// so a slow answer cannot replace what was loaded or chosen after it.
    private func newPullRequestLoad(for sessionID: UUID) -> UUID {
        let load = UUID()
        pullRequestStates[sessionID]?.load = load
        return load
    }

    private func loadPullRequestPreview(sessionID: UUID, remote: String?, fillText: Bool) {
        guard let service = app.service else { return }
        let load = newPullRequestLoad(for: sessionID)
        pullRequestStates[sessionID]?.isLoading = true
        Task { @MainActor [weak self, readPullRequestPreview] in
            let result: Result<PullRequestPreview, Error>
            do { result = .success(try await readPullRequestPreview(service, sessionID, remote, nil)) }
            catch { result = .failure(error) }
            self?.finishPullRequestLoad(load, sessionID: sessionID, fillText: fillText, result: result)
        }
    }

    private func finishPullRequestLoad(_ load: UUID, sessionID: UUID, fillText: Bool, result: Result<PullRequestPreview, Error>) {
        guard var state = pullRequestStates[sessionID], state.load == load else { return }
        state.isLoading = false
        switch result {
        case .success(let preview):
            state.preview = preview
            state.remote = preview.selectedRemote ?? ""
            state.base = preview.proposedBase ?? ""
            if fillText {
                state.commitMessage = preview.commitMessage
                state.title = preview.pullRequestTitle
                state.body = preview.pullRequestBody
            }
        case .failure(let error):
            state.error = error.localizedDescription
        }
        pullRequestStates[sessionID] = state
    }

    /// Runs the steps that are not done yet; after a failure the same button
    /// retries. Everything it reports goes to the session it was started for.
    func openPullRequest() {
        guard canStartPullRequest, let service = app.service, let sessionID = pullRequestSessionID else { return }
        let request = PullRequestRequest(
            remote: pullRequestRemote,
            base: pullRequestBase.trimmingCharacters(in: .whitespacesAndNewlines),
            commitMessage: pullRequestCommitMessage,
            title: pullRequestTitle,
            body: pullRequestBody,
            draft: pullRequestDraft
        )
        guard app.beginSessionAction(on: sessionID) else {
            pullRequest.error = "This session already has work in progress."
            return
        }
        pullRequest.isOpening = true
        pullRequest.failedStep = nil
        pullRequest.error = nil
        pullRequest.runningStep = .commit
        // The model lives as long as the App window, so holding it until a step reports is fine.
        let onStepStarted: @Sendable (PullRequestStep) -> Void = { [self] step in
            Task { @MainActor in
                if self.pullRequestStates[sessionID]?.isOpening == true { self.pullRequestStates[sessionID]?.runningStep = step }
            }
        }
        Task { @MainActor [weak self, app] in
            do {
                defer { app.endSessionAction(on: sessionID) }
                try await app.waitForChangeDiff(of: sessionID)
                let outcome = try await service.openPullRequest(sessionID: sessionID, request: request, onStepStarted: onStepStarted)
                self?.app.status = "Opened pull request \(outcome.pullRequestURL). Nothing was merged."
            } catch {
                self?.pullRequestStates[sessionID]?.failedStep = PullRequestPresentation.failedStep(of: error)
                self?.pullRequestStates[sessionID]?.error = error.localizedDescription
                // The sheet closed when another session was selected, so it cannot show this.
                if let self, !(self.isShowingPullRequestSheet && self.pullRequestSessionID == sessionID) {
                    self.app.errorMessage = error.localizedDescription
                }
            }
            guard let self else { return }
            self.pullRequestStates[sessionID]?.isOpening = false
            self.pullRequestStates[sessionID]?.runningStep = nil
            let load = self.newPullRequestLoad(for: sessionID)
            if let refreshed = try? await self.readPullRequestPreview(service, sessionID, request.remote, request.base),
               self.pullRequestStates[sessionID]?.load == load {
                self.pullRequestStates[sessionID]?.preview = refreshed
            }
            self.app.refreshSelectedEvents()
            self.app.refresh()
        }
    }

    /// Lines that name the issues imported into this session's change request and
    /// are not in the description yet. The user adds and edits them.
    var pullRequestIssueLines: [String] {
        guard let preview = pullRequestPreview, preview.pullRequestURL == nil, let sessionID = pullRequestSessionID else { return [] }
        let remoteURL = preview.remotes.first { $0.name == pullRequestRemote }?.pushURL ?? ""
        let present = Set(pullRequestBody.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) })
        return drafts.draft(for: sessionID).importedIssues.map { $0.pullRequestLine(remoteURL: remoteURL) }.filter { !present.contains($0) }
    }

    func addPullRequestIssueLine(_ line: String) {
        guard !isOpeningPullRequest, pullRequestIssueLines.contains(line) else { return }
        let body = pullRequestBody
        pullRequestBody = body.isEmpty ? line : body + (body.hasSuffix("\n\n") ? "" : body.hasSuffix("\n") ? "\n" : "\n\n") + line
    }

    func openPullRequestInBrowser(_ text: String?) {
        guard let url = PullRequestPresentation.browserURL(text) else { return }
        NSWorkspace.shared.open(url)
    }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("ChangeReviewModel outlived its AppModel.") }
        return owner
    }

    /// Connects this model to the `AppModel` that owns it; called once from `AppModel.init`.
    func attach(to app: AppModel) {
        owner = app
        drafts.attach { [weak app] in app?.service }
        checks.attach(to: app)
        update.attach(to: app)
        issues.attach(to: app)
    }
}
