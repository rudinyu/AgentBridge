import AgentBridgeCore
import Foundation
import Observation

/// Reads a GitHub issue when the user asks, lets them edit it, and adds it to
/// the "What should change?" text. The issue is in memory only until it is
/// added. Nothing here sends, runs or drafts anything.
@MainActor
@Observable
final class IssueImportModel {
    private struct Import {
        let sessionID: UUID
        var isLoading = false
        /// The newest read; an older one that answers late is dropped.
        var load = UUID()
        var issue: GitHubIssue?
        var title = ""
        var text = ""
        var error: String?
    }

    /// Issue number or address, as typed.
    var query = ""
    /// Off each time the sheet opens.
    var includesComments = false
    var isShowing = false {
        didSet { if !isShowing { loadTask?.cancel() } }
    }
    /// It stays while the sheet closes.
    private var current: Import?
    /// The block last added to each session's request for each issue, so that
    /// adding the issue again replaces it.
    private var addedBlocks: [UUID: [GitHubIssueReference: String]] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    /// Tests replace this to answer late or without `gh`.
    @ObservationIgnored var readIssue: @MainActor (BridgeService, UUID, String, Bool) async throws -> GitHubIssue = {
        try await $0.gitHubIssue(sessionID: $1, $2, includesComments: $3)
    }

    var isLoading: Bool { current?.isLoading == true }
    var issue: GitHubIssue? { current?.issue }
    var error: String? { current?.error }
    var title: String {
        get { current?.title ?? "" }
        set { current?.title = newValue }
    }
    var text: String {
        get { current?.text ?? "" }
        set { current?.text = newValue }
    }

    func begin(sessionID: UUID) {
        loadTask?.cancel()
        query = ""
        includesComments = false
        current = Import(sessionID: sessionID)
        isShowing = true
    }

    var canRead: Bool {
        isShowing && !isLoading && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Reads once. What was read before, with its edits, goes.
    func read() {
        guard canRead, let service = app.service, let sessionID = current?.sessionID else { return }
        var new = Import(sessionID: sessionID)
        new.isLoading = true
        current = new
        loadTask = Task { @MainActor [weak self, readIssue, query, includesComments, load = new.load] in
            let result: Result<GitHubIssue, Error>
            do { result = .success(try await readIssue(service, sessionID, query, includesComments)) }
            catch { result = .failure(error) }
            guard let self, self.current?.load == load else { return }
            self.current?.isLoading = false
            switch result {
            case .success(let issue):
                self.current?.issue = issue
                self.current?.title = issue.title
                self.current?.text = issue.text
            case .failure(let error):
                self.current?.error = error.localizedDescription
            }
        }
    }

    // MARK: Adding

    /// The size the change request would have with the issue as it is edited now.
    var requestBytesWithIssue: Int {
        guard let current, let issue = current.issue else { return 0 }
        return app.changes.drafts.requestText(
            adding: block(of: current, issue), replacing: addedBlocks[current.sessionID]?[issue.reference], sessionID: current.sessionID
        ).utf8.count
    }

    var canAdd: Bool {
        guard isShowing, let current, current.issue != nil, current.sessionID == app.selectedSessionID,
              !(current.title + current.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !app.changes.isDrafting(current.sessionID) else { return false }
        return requestBytesWithIssue <= BridgeService.maximumChangePlanRequestBytes
    }

    /// Adds the issue after the text of the session the sheet was opened for.
    /// An issue that does not fit stays in the sheet as edited.
    func add() {
        guard canAdd, let current, let issue = current.issue else { return }
        let block = block(of: current, issue)
        _ = app.changes.drafts.addToRequest(block, replacing: addedBlocks[current.sessionID]?[issue.reference], sessionID: current.sessionID)
        addedBlocks[current.sessionID, default: [:]][issue.reference] = block
        app.changes.drafts.noteImportedIssue(issue.reference, sessionID: current.sessionID)
        isShowing = false
    }

    private func block(of current: Import, _ issue: GitHubIssue) -> String {
        GitHubIssueRequest.block(for: issue.reference, title: current.title, text: current.text)
    }

    // MARK: Sessions

    func forget(sessionID: UUID) {
        addedBlocks[sessionID] = nil
        if current?.sessionID == sessionID {
            isShowing = false
            current = nil
        }
    }

    /// The sheet is about the session it was opened for.
    func selectedSessionDidChange() {
        if isShowing, current?.sessionID != app.selectedSessionID { isShowing = false }
    }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("IssueImportModel outlived its AppModel.") }
        return owner
    }

    func attach(to app: AppModel) { owner = app }
}
