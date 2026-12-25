import AppKit
import AgentBridgeCore
import Observation

/// How a local model draft goes into fields the user may already have edited.
/// Kept apart from the views so it can be tested without SwiftUI.
enum LocalHelperFill {
    struct PullRequestFields: Equatable {
        var commitMessage: String
        var title: String
        var body: String
    }

    struct HandoffFields: Equatable {
        var done: String
        var next: String
        var prompt: String
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The sheet's text is replaced without asking while it is still what
    /// AgentBridge proposed, or empty; anything the user edited is asked about first.
    static func pullRequestNeedsConfirmation(current: PullRequestFields, proposed: PullRequestFields) -> Bool {
        current != proposed && !(isBlank(current.commitMessage) && isBlank(current.title) && isBlank(current.body))
    }

    /// The handoff fields start empty, so any text in them was typed by the user.
    static func handoffNeedsConfirmation(current: HandoffFields) -> Bool {
        !(isBlank(current.done) && isBlank(current.next) && isBlank(current.prompt))
    }

    static func fields(for draft: PullRequestDraftText) -> PullRequestFields {
        PullRequestFields(commitMessage: draft.commitMessage, title: draft.title, body: draft.body)
    }

    static func fields(for draft: LocalHelperHandoffDraft) -> HandoffFields {
        HandoffFields(done: draft.done, next: draft.next, prompt: draft.prompt)
    }

    /// The small notes shown after a request, in English for `localized`: why
    /// there is no draft, what was left out, and a long commit subject.
    static func notes<Draft>(for outcome: LocalHelperOutcome<Draft>) -> [String] {
        var notes: [String] = []
        if let reason = outcome.fallbackReason { notes.append(reason) }
        notes += outcome.preview?.truncationNotes ?? []
        if let text = outcome.draft as? PullRequestDraftText, text.commitSubjectIsLong {
            notes.append("The commit subject is longer than 72 characters.")
        }
        return notes
    }

    /// A text answer belongs to what it was asked about: the failure on screen, or the diff.
    struct Answer: Equatable {
        let sessionID: UUID
        let key: String
        let text: String
    }

    static func failureKey(_ result: VerificationResult) -> String {
        "\(result.exitCode.map(String.init) ?? "none"):\(result.durationSeconds):\(result.standardOutput.utf8.count):\(result.standardError.utf8.count)"
    }
}

/// The local model helper in the App: its switches, the guided Ollama setup, and
/// the four drafting tasks. Every result is a draft shown in place or filled into
/// a field after the user agrees; nothing is applied, saved or sent.
@MainActor
@Observable
final class LocalHelperModel {
    var isChangingSwitch = false
    var switchError: String?

    var running: Set<LocalHelperTask> = []
    /// What each session's last request of a task reported.
    private var notes: [UUID: [LocalHelperTask: [String]]] = [:]
    @ObservationIgnored private var cancellations: [LocalHelperTask: CancellationFlag] = [:]

    @ObservationIgnored private var pendingPullRequestDraft: (sessionID: UUID, draft: PullRequestDraftText)?
    var confirmReplacingPullRequestText = false
    /// Handoff drafts that would replace the user's text, by session, until the
    /// user answers. In memory only.
    private var waitingHandoffDrafts: [UUID: LocalHelperHandoffDraft] = [:]
    /// The session the "replace?" question on screen is about.
    var handoffQuestionSessionID: UUID?
    /// The newest handoff request. A draft for one that was dropped is ignored.
    @ObservationIgnored private var handoffRequest: (sessionID: UUID, id: UUID)?
    /// Asks the local model for a handoff draft. Tests replace it to answer late.
    @ObservationIgnored var requestHandoffDraft: @Sendable (BridgeService, UUID, CancellationFlag) async throws -> LocalHelperOutcome<LocalHelperHandoffDraft> = {
        try await $0.draftHandoffWithLocalModel(sessionID: $1, cancellation: $2)
    }
    var failureExplanation: LocalHelperFill.Answer?
    var changeSummary: LocalHelperFill.Answer?
    var confirmReplacingChangeRequest = false
    /// The explanation the question above is about. Another one may arrive, or
    /// another session may be selected, before the user answers.
    @ObservationIgnored private var pendingChangeRequest: LocalHelperFill.Answer?

    var setupStatus: OllamaSetupStatus?
    var isCheckingSetup = false
    var setupMessage: String?
    var pullModelName = ""
    var isPulling = false
    var pullProgress: OllamaPullProgress?
    @ObservationIgnored private var pullCancellation: CancellationFlag?

    func allows(_ task: LocalHelperTask) -> Bool {
        app.settings.localHelper.allows(task)
    }

    func isRunning(_ task: LocalHelperTask) -> Bool { running.contains(task) }

    func cancel(_ task: LocalHelperTask) {
        cancellations[task]?.cancel()
    }

    func notes(_ task: LocalHelperTask, for sessionID: UUID) -> [String] { notes[sessionID]?[task] ?? [] }

    private func setNotes(_ texts: [String]?, _ task: LocalHelperTask, for sessionID: UUID) {
        notes[sessionID, default: [:]][task] = texts
    }

    /// The questions on screen are about the session that was shown.
    func selectedSessionDidChange() {
        cancelReplacingChangeRequest()
        // A handoff draft stays with its session, which is asked about it again.
        handoffQuestionSessionID = app.selectedSessionID.flatMap { waitingHandoffDrafts[$0] == nil ? nil : $0 }
        keepPullRequestText()
    }

    func forget(sessionID: UUID) {
        dropHandoffDraft(sessionID: sessionID)
        notes[sessionID] = nil
        if failureExplanation?.sessionID == sessionID { failureExplanation = nil }
        if changeSummary?.sessionID == sessionID { changeSummary = nil }
    }

    // MARK: Switches

    /// Turning the helper on runs the Local connection test on the saved settings first.
    func setEnabled(_ enabled: Bool) {
        guard let service = app.service, !isChangingSwitch else { return }
        isChangingSwitch = true
        switchError = nil
        Task { @MainActor [weak self] in
            defer { self?.isChangingSwitch = false }
            do {
                let saved = try await service.setLocalHelperEnabled(enabled)
                self?.app.settings.localHelper = saved
            } catch {
                self?.switchError = error.localizedDescription
            }
        }
    }

    func setTask(_ task: LocalHelperTask, on: Bool) {
        guard let service = app.service else { return }
        do {
            app.settings.localHelper = try service.setLocalHelperTask(task, on: on)
            switchError = nil
        } catch {
            switchError = error.localizedDescription
        }
    }

    // MARK: Running

    private func run<Draft: Sendable & Equatable>(
        _ task: LocalHelperTask,
        sessionID: UUID,
        operation: @escaping @Sendable (BridgeService, CancellationFlag) async throws -> LocalHelperOutcome<Draft>,
        onDraft: @escaping @MainActor (Draft) -> Void
    ) {
        guard let service = app.service, !running.contains(task) else { return }
        let cancellation = CancellationFlag()
        cancellations[task] = cancellation
        running.insert(task)
        setNotes(nil, task, for: sessionID)
        Task { @MainActor [weak self] in
            do {
                let outcome = try await operation(service, cancellation)
                guard let self else { return }
                self.setNotes(LocalHelperFill.notes(for: outcome), task, for: sessionID)
                if let draft = outcome.draft { onDraft(draft) }
            } catch AgentBridgeError.processCancelled {
                self?.setNotes(["The local model request was cancelled."], task, for: sessionID)
            } catch {
                self?.setNotes([error.localizedDescription], task, for: sessionID)
            }
            self?.running.remove(task)
            self?.cancellations[task] = nil
        }
    }

    // MARK: 1. Commit and pull request text

    private var pullRequestFields: LocalHelperFill.PullRequestFields {
        LocalHelperFill.PullRequestFields(
            commitMessage: app.changes.pullRequestCommitMessage,
            title: app.changes.pullRequestTitle,
            body: app.changes.pullRequestBody
        )
    }

    func rewritePullRequestText() {
        guard let sessionID = app.changes.pullRequestPreview?.sessionID else { return }
        pendingPullRequestDraft = nil
        run(.commitText, sessionID: sessionID, operation: { service, cancellation in
            try await service.draftPullRequestTextWithLocalModel(sessionID: sessionID, cancellation: cancellation)
        }, onDraft: { [weak self] draft in
            self?.receivePullRequestDraft(draft, sessionID: sessionID)
        })
    }

    private func receivePullRequestDraft(_ draft: PullRequestDraftText, sessionID: UUID) {
        guard let preview = app.changes.pullRequestPreview, preview.sessionID == sessionID, preview.appliedCommit == nil else { return }
        let proposed = LocalHelperFill.PullRequestFields(commitMessage: preview.commitMessage, title: preview.pullRequestTitle, body: preview.pullRequestBody)
        if LocalHelperFill.pullRequestNeedsConfirmation(current: pullRequestFields, proposed: proposed) {
            pendingPullRequestDraft = (sessionID, draft)
            confirmReplacingPullRequestText = true
        } else {
            fillPullRequest(with: draft, sessionID: sessionID)
        }
    }

    func confirmReplacingPullRequest() {
        confirmReplacingPullRequestText = false
        if let pending = pendingPullRequestDraft, app.changes.pullRequestSessionID == pending.sessionID {
            fillPullRequest(with: pending.draft, sessionID: pending.sessionID)
        }
        pendingPullRequestDraft = nil
    }

    func keepPullRequestText() {
        confirmReplacingPullRequestText = false
        pendingPullRequestDraft = nil
    }

    private func fillPullRequest(with draft: PullRequestDraftText, sessionID: UUID) {
        let fields = LocalHelperFill.fields(for: draft)
        app.changes.pullRequestCommitMessage = fields.commitMessage
        app.changes.pullRequestTitle = fields.title
        app.changes.pullRequestBody = fields.body
        notes[sessionID, default: [:]][.commitText, default: []].insert("The fields hold the local model's draft. Read and edit them before you confirm.", at: 0)
    }

    // MARK: 2. Explain a failed verification

    func explainFailure(session: SessionRecord, result: VerificationResult) {
        let failure = LocalHelperVerificationFailure(result: result, workspacePath: session.workspacePath)
        let key = LocalHelperFill.failureKey(result)
        let shownDiff = app.changes.changeDiff(for: session.id)
        failureExplanation = nil
        run(.explainFailure, sessionID: session.id, operation: { [weak self] service, cancellation in
            var diff = shownDiff
            if diff == nil { diff = try await self?.loadedDiff(for: session.id, cancellation: cancellation) }
            return try await service.explainVerificationFailureWithLocalModel(sessionID: session.id, failure: failure, diff: diff, cancellation: cancellation)
        }, onDraft: { [weak self] text in
            self?.failureExplanation = LocalHelperFill.Answer(sessionID: session.id, key: key, text: text)
        })
    }

    func explanation(for session: SessionRecord, result: VerificationResult) -> String? {
        guard let answer = failureExplanation, answer.sessionID == session.id, answer.key == LocalHelperFill.failureKey(result) else { return nil }
        return answer.text
    }

    /// Copies the explanation into the "What should change?" field of the session
    /// it explains, asking first when that field has text. Nothing is sent.
    func useExplanationAsChangeRequest() {
        guard let answer = failureExplanation, app.sessions.contains(where: { $0.id == answer.sessionID }) else { return }
        if app.changes.drafts.draft(for: answer.sessionID).requestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fillChangeRequest(with: answer)
        } else {
            pendingChangeRequest = answer
            confirmReplacingChangeRequest = true
        }
    }

    func cancelReplacingChangeRequest() {
        confirmReplacingChangeRequest = false
        pendingChangeRequest = nil
    }

    /// The user agreed to replace the text of the session they were looking at.
    func copyExplanationIntoChangeRequest() {
        let answer = pendingChangeRequest
        cancelReplacingChangeRequest()
        guard let answer, app.selectedSessionID == answer.sessionID else { return }
        fillChangeRequest(with: answer)
    }

    private func fillChangeRequest(with answer: LocalHelperFill.Answer) {
        app.changes.drafts.draft(for: answer.sessionID).requestText = String(answer.text.prefix(BridgeService.maximumChangePlanRequestBytes / 4))
        app.status = app.localized("The explanation is in the change request field. Edit it, then choose Draft plan when you are ready.")
    }

    // MARK: 3. Handoff summary

    private static let handoffWaitingNote = "The local model's draft is ready. Your text stays until you choose whether to replace it."

    func draftHandoff(session: SessionRecord) {
        guard app.service != nil, !isRunning(.handoffSummary) else { return }
        dropHandoffDraft(sessionID: session.id)
        let request = UUID()
        handoffRequest = (session.id, request)
        run(.handoffSummary, sessionID: session.id, operation: { [requestHandoffDraft] service, cancellation in
            try await requestHandoffDraft(service, session.id, cancellation)
        }, onDraft: { [weak self] draft in
            guard let self else { return }
            guard self.handoffRequest?.id == request else {
                self.setNotes(nil, .handoffSummary, for: session.id)
                return
            }
            if !LocalHelperFill.handoffNeedsConfirmation(current: self.app[continuation: session.id]) {
                self.fillHandoff(with: draft, sessionID: session.id)
            } else {
                self.waitingHandoffDrafts[session.id] = draft
                self.notes[session.id, default: [:]][.handoffSummary, default: []].insert(Self.handoffWaitingNote, at: 0)
                if self.app.selectedSessionID == session.id { self.handoffQuestionSessionID = session.id }
            }
        })
    }

    func hasWaitingHandoffDraft(for sessionID: UUID) -> Bool { waitingHandoffDrafts[sessionID] != nil }

    /// Asks about the selected session's waiting draft again, for when the
    /// question was not shown or went away without an answer.
    func askAboutWaitingHandoffDraft() {
        handoffQuestionSessionID = nil
        Task { @MainActor [weak self] in
            guard let self, let sessionID = self.app.selectedSessionID, self.hasWaitingHandoffDraft(for: sessionID) else { return }
            self.handoffQuestionSessionID = sessionID
        }
    }

    /// An answer counts only for the session it was asked about, while it is shown.
    private func takeAnsweredHandoffDraft(for sessionID: UUID) -> LocalHelperHandoffDraft? {
        guard app.selectedSessionID == sessionID, let draft = waitingHandoffDrafts.removeValue(forKey: sessionID) else { return nil }
        if handoffQuestionSessionID == sessionID { handoffQuestionSessionID = nil }
        notes[sessionID]?[.handoffSummary]?.removeAll { $0 == Self.handoffWaitingNote }
        return draft
    }

    func replaceHandoffText(for sessionID: UUID) {
        guard let draft = takeAnsweredHandoffDraft(for: sessionID) else { return }
        fillHandoff(with: draft, sessionID: sessionID)
    }

    func keepHandoffText(for sessionID: UUID) {
        guard takeAnsweredHandoffDraft(for: sessionID) != nil else { return }
        notes[sessionID, default: [:]][.handoffSummary, default: []].insert("You kept your text, so the local model's draft was discarded.", at: 0)
    }

    /// Drops the session's draft, waiting or still being written, and what was
    /// said about it: a new request, a saved handoff or removal replaced it.
    func dropHandoffDraft(sessionID: UUID) {
        waitingHandoffDrafts[sessionID] = nil
        if handoffQuestionSessionID == sessionID { handoffQuestionSessionID = nil }
        setNotes(nil, .handoffSummary, for: sessionID)
        if handoffRequest?.sessionID == sessionID {
            handoffRequest = nil
            if isRunning(.handoffSummary) { cancel(.handoffSummary) }
        }
    }

    private func fillHandoff(with draft: LocalHelperHandoffDraft, sessionID: UUID) {
        app[continuation: sessionID] = LocalHelperFill.fields(for: draft)
        notes[sessionID, default: [:]][.handoffSummary, default: []].insert("The fields hold the local model's draft. Read and edit them before you continue.", at: 0)
    }

    // MARK: 4. Summarize changes

    func summarizeChanges(session: SessionRecord, diff: WorkspaceChangeDiff) {
        changeSummary = nil
        run(.changeSummary, sessionID: session.id, operation: { service, cancellation in
            try await service.summarizeChangesWithLocalModel(sessionID: session.id, diff: diff, cancellation: cancellation)
        }, onDraft: { [weak self] text in
            self?.changeSummary = LocalHelperFill.Answer(sessionID: session.id, key: diff.digest, text: text)
        })
    }

    func summary(for session: SessionRecord, diff: WorkspaceChangeDiff) -> String? {
        guard let answer = changeSummary, answer.sessionID == session.id, answer.key == diff.digest else { return nil }
        return answer.text
    }

    /// The session's diff on screen, once a load in progress has ended. Without one
    /// Core reads the diff itself, which needs the lease that load holds.
    private func loadedDiff(for sessionID: UUID, cancellation: CancellationFlag? = nil) async throws -> WorkspaceChangeDiff? {
        if app.changes.changeDiff(for: sessionID) == nil {
            try await app.waitForChangeDiff(of: sessionID, cancellation: cancellation)
        }
        return app.changes.changeDiff(for: sessionID)
    }

    // MARK: Previews

    /// What a task would send now, for the "What will be sent" disclosure. Sends nothing.
    func preview(_ task: LocalHelperTask, session: SessionRecord) async throws -> LocalHelperPreview {
        guard let service = app.service else { throw AgentBridgeError.invalidInput(app.localized("Choose a workspace folder before previewing context.")) }
        switch task {
        case .commitText:
            return try await service.localHelperPullRequestPreview(sessionID: session.id)
        case .explainFailure:
            guard let result = app.changes[session.id].verificationResult else { throw AgentBridgeError.invalidInput("There is no failed verification to explain.") }
            return try await service.localHelperFailurePreview(
                sessionID: session.id,
                failure: LocalHelperVerificationFailure(result: result, workspacePath: session.workspacePath),
                diff: try await loadedDiff(for: session.id)
            )
        case .handoffSummary:
            return try await service.localHelperHandoffPreview(sessionID: session.id)
        case .changeSummary:
            return try await service.localHelperChangeSummaryPreview(sessionID: session.id, diff: try await loadedDiff(for: session.id))
        }
    }

    // MARK: Guided Ollama setup

    func checkSetup() {
        guard let service = app.service, !isCheckingSetup else { return }
        isCheckingSetup = true
        setupMessage = nil
        Task { @MainActor [weak self] in
            let status = await service.ollamaSetupStatus()
            guard let self else { return }
            self.setupStatus = status
            if self.pullModelName.trimmingCharacters(in: .whitespaces).isEmpty {
                self.pullModelName = status.recommendation.model
            }
            self.isCheckingSetup = false
        }
    }

    /// Opens the official download page in the browser; the user installs Ollama.
    func openDownloadPage() {
        NSWorkspace.shared.open(OllamaSetup.downloadPageURL)
    }

    func startOllama() {
        guard let service = app.service else { return }
        setupMessage = nil
        Task { @MainActor [weak self] in
            do {
                try await service.startOllamaApp()
                self?.setupMessage = "Opened the Ollama app. Check again once it has started."
            } catch {
                self?.setupMessage = error.localizedDescription
            }
        }
    }

    /// Runs `ollama pull` for the typed name, only from this click; afterwards the
    /// Local settings use the model and the connection test runs.
    func pullModel() {
        let name = pullModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let service = app.service, !isPulling else { return }
        do { _ = try OllamaSetup.pullArguments(model: name) } catch {
            setupMessage = error.localizedDescription
            return
        }
        let cancellation = CancellationFlag()
        pullCancellation = cancellation
        isPulling = true
        pullProgress = nil
        setupMessage = nil
        let report: @Sendable (OllamaPullProgress) -> Void = { [weak self] progress in
            Task { @MainActor in self?.pullProgress = progress }
        }
        Task { @MainActor [weak self] in
            do {
                try await service.pullOllamaModel(name, cancellation: cancellation, onProgress: report)
                guard let self else { return }
                self.isPulling = false
                self.useDownloadedModel(name)
            } catch AgentBridgeError.processCancelled {
                self?.isPulling = false
                self?.setupMessage = "The download was cancelled."
            } catch {
                self?.isPulling = false
                self?.setupMessage = error.localizedDescription
            }
            self?.pullCancellation = nil
        }
    }

    func cancelPull() {
        pullCancellation?.cancel()
    }

    private func useDownloadedModel(_ name: String) {
        if app.settings.localModel.backend != .ollama {
            app.settings.localModel.backend = .ollama
            app.settings.localModel.endpoint = setupStatus?.endpoint ?? LocalModelSettings().endpoint
        }
        app.settings.localModel.model = name
        app.saveLocalModelSettings()
        app.testLocalModelConnectionFromUI()
        setupMessage = "The model was downloaded and saved as the Local model. Testing the connection…"
        checkSetup()
    }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("LocalHelperModel outlived its AppModel.") }
        return owner
    }

    /// Connects this model to the `AppModel` that owns it; called once from `AppModel.init`.
    func attach(to app: AppModel) {
        owner = app
    }
}
