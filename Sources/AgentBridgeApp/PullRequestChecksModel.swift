import AgentBridgeCore
import Foundation
import Observation

/// The CI results of each session's pull request, read only when the user asks,
/// and the sheet with a failed check's log. Results and log text are in memory
/// only. Nothing here sends, runs or drafts anything.
@MainActor
@Observable
final class PullRequestChecksModel {
    enum Notice: Equatable {
        case added
        case alreadyThere
    }

    /// What is shown for one session. It is about one pull request address, and
    /// applying the changes again gives the session another or none.
    struct Results {
        let url: String
        /// The newest read; an older one that answers late is dropped.
        var load = UUID()
        var isLoading = true
        var report: PullRequestChecksReport?
        var error: String?
        var notice: Notice?
    }

    struct FailedLog {
        let id = UUID()
        let sessionID: UUID
        let check: PullRequestCheck
        var isLoading = true
        var log: PullRequestCheckLog?
        /// The excerpt as the user edits it.
        var text = ""
        var error: String?
    }

    private var results: [UUID: Results] = [:]
    /// The block last added to each session's request for each check, so that the
    /// check's log replaces it instead of being there twice.
    private var addedBlocks: [UUID: [String: String]] = [:]
    var isShowingLog = false {
        didSet { if !isShowingLog { logTask?.cancel() } }
    }
    /// It stays while the sheet closes.
    private(set) var failedLog: FailedLog?
    @ObservationIgnored private var logTask: Task<Void, Never>?

    /// Tests replace these to answer late or without `gh`.
    @ObservationIgnored var readChecks: @MainActor (BridgeService, UUID) async throws -> PullRequestChecksReport = {
        try await $0.pullRequestChecks(sessionID: $1)
    }
    @ObservationIgnored var readLog: @MainActor (BridgeService, UUID, PullRequestCheck, Int) async throws -> PullRequestCheckLog = {
        try await $0.pullRequestCheckLog(sessionID: $1, check: $2, maximumExcerptBytes: $3)
    }

    func results(for session: SessionRecord) -> Results? {
        results[session.id].flatMap { $0.url == session.pullRequestURL ? $0 : nil }
    }

    // MARK: Checks

    /// Reads once. It changes nothing, so it also works during an autonomous workflow.
    func check(sessionID: UUID) {
        guard let service = app.service, let session = session(sessionID), let url = session.pullRequestURL else { return }
        var new = results(for: session) ?? Results(url: url)
        new.load = UUID()
        new.isLoading = true
        new.error = nil
        new.notice = nil
        results[sessionID] = new
        Task { @MainActor [weak self, readChecks, load = new.load] in
            let result: Result<PullRequestChecksReport, Error>
            do { result = .success(try await readChecks(service, sessionID)) }
            catch { result = .failure(error) }
            self?.finish(load, sessionID: sessionID, result: result)
        }
    }

    private func finish(_ load: UUID, sessionID: UUID, result: Result<PullRequestChecksReport, Error>) {
        guard var current = results[sessionID], current.load == load else { return }
        current.isLoading = false
        switch result {
        case .success(let report):
            current.report = report
        case .failure(let error):
            current.error = error.localizedDescription
        }
        let isSamePullRequest = session(sessionID)?.pullRequestURL == current.url && (current.report?.url ?? current.url) == current.url
        results[sessionID] = isSamePullRequest ? current : nil
    }

    // MARK: Failed log

    func showLog(of check: PullRequestCheck, sessionID: UUID) {
        guard let service = app.service else { return }
        logTask?.cancel()
        results[sessionID]?.notice = nil
        let new = FailedLog(sessionID: sessionID, check: check)
        failedLog = new
        isShowingLog = true
        let maximumBytes = excerptBytes(for: check, sessionID: sessionID)
        logTask = Task { @MainActor [weak self, readLog] in
            let result: Result<PullRequestCheckLog, Error>
            do { result = .success(try await readLog(service, sessionID, check, maximumBytes)) }
            catch { result = .failure(error) }
            guard let self, self.failedLog?.id == new.id else { return }
            self.failedLog?.isLoading = false
            switch result {
            case .success(let log):
                self.failedLog?.log = log
                self.failedLog?.text = log.excerpt
            case .failure(let error):
                self.failedLog?.error = error.localizedDescription
            }
        }
    }

    private func key(of check: PullRequestCheck) -> String { check.link ?? check.name }

    private func addedBlock(for check: PullRequestCheck, sessionID: UUID) -> String? {
        addedBlocks[sessionID]?[key(of: check)]
    }

    /// What fits beside the request's other text, but never too little to be of use:
    /// the user can shorten either one.
    private func excerptBytes(for check: PullRequestCheck, sessionID: UUID) -> Int {
        let other = DiffReviewRequestText.otherBytes(in: app.changes.drafts.draft(for: sessionID).requestText, previousBlock: addedBlock(for: check, sessionID: sessionID))
        // The fence grows with the backticks in the log.
        let wrapper = PullRequestCheckRequest.block(for: check, excerpt: "").utf8.count + 32
        let free = BridgeService.maximumChangePlanRequestBytes - other - wrapper
        return min(max(free, 1_000), BridgeService.defaultCheckLogExcerptBytes)
    }

    var logText: String {
        get { failedLog?.text ?? "" }
        set { failedLog?.text = newValue }
    }

    /// The size the change request would have with the log as it is edited now.
    var requestBytesWithLog: Int {
        guard let failedLog else { return 0 }
        let previous = addedBlock(for: failedLog.check, sessionID: failedLog.sessionID)
        return app.changes.drafts.requestText(adding: block(of: failedLog), replacing: previous, sessionID: failedLog.sessionID).utf8.count
    }

    var canAddLog: Bool {
        guard isShowingLog, let failedLog, failedLog.log != nil, failedLog.sessionID == app.selectedSessionID,
              !failedLog.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !app.changes.isDrafting(failedLog.sessionID) else { return false }
        return requestBytesWithLog <= BridgeService.maximumChangePlanRequestBytes
    }

    /// Adds the log to the "What should change?" text of the session the sheet
    /// was opened for. A log that does not fit stays in the sheet as edited.
    func addLogToRequest() {
        guard canAddLog, let failedLog else { return }
        let sessionID = failedLog.sessionID, block = block(of: failedLog)
        let previous = addedBlock(for: failedLog.check, sessionID: sessionID)
        let wasAdded = app.changes.drafts.addToRequest(block, replacing: previous, sessionID: sessionID)
        addedBlocks[sessionID, default: [:]][key(of: failedLog.check)] = block
        results[sessionID]?.notice = wasAdded ? .added : .alreadyThere
        isShowingLog = false
    }

    private func block(of failedLog: FailedLog) -> String {
        PullRequestCheckRequest.block(for: failedLog.check, excerpt: failedLog.text)
    }

    // MARK: Sessions

    func forget(sessionID: UUID) {
        results[sessionID] = nil
        addedBlocks[sessionID] = nil
        if failedLog?.sessionID == sessionID {
            isShowingLog = false
            failedLog = nil
        }
    }

    /// The sheet is about the session it was opened for.
    func selectedSessionDidChange() {
        if isShowingLog, failedLog?.sessionID != app.selectedSessionID { isShowingLog = false }
    }

    private func session(_ id: UUID) -> SessionRecord? { app.sessions.first { $0.id == id } }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("PullRequestChecksModel outlived its AppModel.") }
        return owner
    }

    func attach(to app: AppModel) { owner = app }
}
