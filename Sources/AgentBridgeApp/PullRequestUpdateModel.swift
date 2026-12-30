import AgentBridgeCore
import Foundation
import Observation

/// Updating the pull request a session already opened: the preview, the commit
/// message and the commit and push. Nothing runs until the sheet's confirm button.
@MainActor
@Observable
final class PullRequestUpdateModel {
    /// What the sheet shows for one session.
    struct State {
        /// The diff on screen when the sheet was opened, which is what was reviewed.
        let reviewedDiffDigest: String
        /// The newest load of `preview`; an older one that answers late is dropped.
        var load = UUID()
        var isLoading = true
        var preview: PullRequestUpdatePreview?
        var commitMessage = ""
        var isRunning = false
        var isDone = false
        var runningStep: PullRequestStep?
        var failedStep: PullRequestStep?
        var error: String?
    }

    var isShowingSheet = false
    /// The session the sheet is for. It stays while the sheet closes.
    private(set) var sessionID: UUID?
    private var states: [UUID: State] = [:]

    /// Tests replace these to answer late or without Git and `gh`.
    @ObservationIgnored var readPreview: @MainActor (BridgeService, UUID) async throws -> PullRequestUpdatePreview = {
        try await $0.pullRequestUpdatePreview(sessionID: $1)
    }
    @ObservationIgnored var runUpdate: @MainActor (
        BridgeService, UUID, PullRequestUpdateRequest, @escaping @Sendable (PullRequestStep) -> Void
    ) async throws -> PullRequestOutcome = {
        try await $0.updatePullRequest(sessionID: $1, request: $2, onStepStarted: $3)
    }

    var state: State? { sessionID.flatMap { states[$0] } }

    var commitMessage: String {
        get { state?.commitMessage ?? "" }
        set { if let sessionID { states[sessionID]?.commitMessage = newValue } }
    }

    var canStart: Bool {
        guard let sessionID, let state, state.preview?.sessionID == sessionID else { return false }
        return PullRequestPresentation.canStartUpdate(
            preview: state.preview, commitMessage: state.commitMessage,
            isBusy: state.isLoading || state.isRunning || state.isDone || isRunning(forSessionOtherThan: sessionID)
        )
    }

    /// One update runs at a time, whichever session it is for.
    func isRunning(forSessionOtherThan sessionID: UUID) -> Bool {
        states.contains { $0.key != sessionID && $0.value.isRunning }
    }

    /// Whether the panel's button can open the sheet for the selected session.
    func canShow(for session: SessionRecord) -> Bool {
        states[session.id]?.isRunning == true
            || (app.changes.verifiedCurrentDiff && !app.sessionIsInUse(session.id) && !app.hasActiveAutonomousWorkflow
                && !app.changes.awaitingPartiallyShownFilesConfirmation(for: session.id) && !isRunning(forSessionOtherThan: session.id))
    }

    /// Opens the sheet and checks the pull request, the remote branch and the apply
    /// worktree. While an update runs for this session, it shows its progress instead.
    func show() {
        guard !app.hasActiveAutonomousWorkflow else {
            app.errorMessage = app.localized("Changes are locked while an autonomous workflow is active.")
            return
        }
        guard let session = app.selectedSession, session.pullRequestURL != nil, canShow(for: session) else { return }
        if states[session.id]?.isRunning != true {
            guard let digest = app.changes.changeDiff(for: session.id)?.digest else { return }
            states[session.id] = State(reviewedDiffDigest: digest)
            load(sessionID: session.id, fillsMessage: true)
        }
        sessionID = session.id
        isShowingSheet = true
    }

    private func load(sessionID: UUID, fillsMessage: Bool) {
        guard let service = app.service else { return }
        let load = UUID()
        states[sessionID]?.load = load
        states[sessionID]?.isLoading = true
        Task { @MainActor [weak self, readPreview] in
            let result: Result<PullRequestUpdatePreview, Error>
            do { result = .success(try await readPreview(service, sessionID)) }
            catch { result = .failure(error) }
            self?.finish(load, sessionID: sessionID, fillsMessage: fillsMessage, result: result)
        }
    }

    private func finish(_ load: UUID, sessionID: UUID, fillsMessage: Bool, result: Result<PullRequestUpdatePreview, Error>) {
        guard var state = states[sessionID], state.load == load else { return }
        state.isLoading = false
        switch result {
        case .success(let preview) where preview.verifiedDiffDigest == state.reviewedDiffDigest:
            state.preview = preview
            if fillsMessage { state.commitMessage = preview.commitMessage }
        case .success:
            state.preview = nil
            state.error = "The changes are no longer the ones that were shown. Review the current diff and try again."
        case .failure(let error):
            state.preview = nil
            // After a failed step, that step's reason says more than a check repeated after it.
            if state.error == nil { state.error = error.localizedDescription }
        }
        states[sessionID] = state
    }

    /// Commits and pushes what was previewed; after a failure the same button goes
    /// on from the step that is left. It reports to the session it was started for.
    func start() {
        guard canStart, let service = app.service, let sessionID, let state = states[sessionID] else { return }
        guard app.beginSessionAction(on: sessionID) else {
            states[sessionID]?.error = "This session already has work in progress."
            return
        }
        let request = PullRequestUpdateRequest(
            commitMessage: state.commitMessage,
            reviewedDiffDigest: state.reviewedDiffDigest,
            partiallyShownFilesConfirmedDigest: app.changes[sessionID].partiallyShownFilesConfirmedDigest
        )
        states[sessionID]?.isRunning = true
        states[sessionID]?.failedStep = nil
        states[sessionID]?.error = nil
        states[sessionID]?.runningStep = .commit
        let onStepStarted: @Sendable (PullRequestStep) -> Void = { [weak self] step in
            Task { @MainActor in
                if self?.states[sessionID]?.isRunning == true { self?.states[sessionID]?.runningStep = step }
            }
        }
        Task { @MainActor [weak self, app, runUpdate] in
            let result: Result<PullRequestOutcome, Error>
            do {
                defer { app.endSessionAction(on: sessionID) }
                try await app.waitForChangeDiff(of: sessionID)
                result = .success(try await runUpdate(service, sessionID, request, onStepStarted))
            } catch { result = .failure(error) }
            self?.states[sessionID]?.isRunning = false
            self?.states[sessionID]?.runningStep = nil
            switch result {
            case .success(let outcome):
                self?.states[sessionID]?.isDone = true
                app.status = "Updated pull request \(outcome.pullRequestURL). Nothing was merged."
            case .failure(let error):
                self?.states[sessionID]?.failedStep = PullRequestPresentation.failedStep(of: error)
                self?.states[sessionID]?.error = error.localizedDescription
                // The sheet closed when another session was selected, so it cannot show this.
                if let self, !(self.isShowingSheet && self.sessionID == sessionID) { app.errorMessage = error.localizedDescription }
                self?.load(sessionID: sessionID, fillsMessage: false)
            }
            app.refreshSelectedEvents()
            app.refresh()
        }
    }

    // MARK: Sessions

    func forget(sessionID: UUID) {
        states[sessionID] = nil
        if self.sessionID == sessionID {
            isShowingSheet = false
            self.sessionID = nil
        }
    }

    /// The sheet is about the session it was opened for. Steps already confirmed go on.
    func selectedSessionDidChange() {
        if sessionID != app.selectedSessionID { isShowingSheet = false }
    }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("PullRequestUpdateModel outlived its AppModel.") }
        return owner
    }

    func attach(to app: AppModel) { owner = app }
}
