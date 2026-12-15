import AgentBridgeCore
import Foundation
import Observation

/// What the user has composed in one chat and not sent. It is kept in memory
/// only, so it survives switching chats but never reaches the disk.
struct DiscussionDraft: Equatable {
    var text = ""
    var images: [PendingImageAttachment] = []
    /// The user turned off sharing for the next turns of this chat.
    var isKeptPrivate = false
}

/// Chat-first discussions: the list, the selected chat, the target for a new
/// chat, sending and cancelling messages, and project handoffs. Settings,
/// account profiles and the project session stay on `AppModel`, read
/// through `app`.
@MainActor
@Observable
final class DiscussionModel {
    var discussions: [DiscussionRecord] = []
    var selectedDiscussionID: UUID?
    var discussionProgress: [UUID: String] = [:]
    var isPreparingDiscussionHandoff = false
    var isApplyingDiscussionHandoff = false
    var newDiscussionProvider: AgentProvider = .codex
    var newDiscussionProfileID: UUID?
    var discussionProfilePreferences: [AgentProvider: UUID] = [:]
    /// The chat the user asked to remove, waiting for confirmation.
    var discussionPendingRemoval: DiscussionRecord?
    private(set) var discussionDrafts: [UUID: DiscussionDraft] = [:]
    @ObservationIgnored private var discussionCancellationFlags: [UUID: CancellationFlag] = [:]
    @ObservationIgnored private var hasInitializedNewDiscussionTarget = false

    private static let newDiscussionProviderPreferenceKey = "discussion.newProvider"

    private static let discussionProfilePreferencesKey = "discussion.profilePreferences"

    var hasActiveDiscussionOperation: Bool {
        !discussionCancellationFlags.isEmpty || isPreparingDiscussionHandoff || isApplyingDiscussionHandoff
            || discussions.contains(where: { $0.status.isInFlight })
    }

    func isDiscussionRunning(id: UUID) -> Bool {
        discussionCancellationFlags[id] != nil
            || discussions.first(where: { $0.id == id })?.status == .running
    }

    var selectedDiscussion: DiscussionRecord? {
        discussions.first(where: { $0.id == selectedDiscussionID })
    }

    /// The start of the chat's first message, or a stand-in before there is one.
    func title(of discussion: DiscussionRecord) -> String {
        let text = discussion.turns.first?.userText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? app.localized("New conversation") : String(text.prefix(46))
    }

    func preferredDiscussionProfileID(for provider: AgentProvider) -> UUID? {
        discussionProfilePreferences[provider]
            ?? (newDiscussionProvider == provider ? newDiscussionProfileID : nil)
            ?? app.selectedProfileIDs[provider]
            ?? app.accountProfiles[provider]?.first?.id
    }

    func openDiscussion(_ id: UUID) {
        selectedDiscussionID = id
        app.isProjectConversationActive = false
    }

    func refreshDiscussions() {
        guard let service = app.service else {
            discussions = []
            return
        }
        applyDiscussions(Result { try service.discussions() })
    }

    /// Applies a read of the discussion list, made here or off the main thread.
    func applyDiscussions(_ result: Result<[DiscussionRecord], Error>) {
        app.reading(.discussions) {
            discussions = try result.get()
            let remainingIDs = Set(discussions.map(\.id))
            if discussionDrafts.keys.contains(where: { !remainingIDs.contains($0) }) {
                discussionDrafts = discussionDrafts.filter { remainingIDs.contains($0.key) }
            }
            if let selectedDiscussionID,
               !discussions.contains(where: { $0.id == selectedDiscussionID }) {
                self.selectedDiscussionID = nil
            }
        }
    }

    @discardableResult
    private func refreshDiscussion(id: UUID) -> DiscussionRecord? {
        guard let service = app.service else { return nil }
        do {
            let discussion = try service.discussion(id: id)
            if discussions.first(where: { $0.id == id }) != discussion {
                replaceDiscussion(discussion)
            }
            return discussion
        } catch {
            return nil
        }
    }

    func previewDiscussionContext(id: UUID, currentPrompt: String) async throws -> ContextCompressionPreview {
        guard let service = app.service else {
            throw AgentBridgeError.invalidInput(app.localized("Choose a workspace folder before previewing context."))
        }
        let localSettings = discussions.first(where: { $0.id == id })?.provider == .local ? app.settings.localModel : nil
        return try service.previewDiscussionContext(
            id: id,
            currentPrompt: currentPrompt,
            settings: localSettings,
            reportedLoadedContextTokens: localSettings == nil ? nil : app.detectedLocalLoadedContextTokens
        )
    }

    func createDiscussion(provider: AgentProvider? = nil, profileID: UUID? = nil) {
        guard let service = app.service else { return }
        let targetProvider = provider ?? newDiscussionProvider
        let preferredProfileID = profileID
            ?? (targetProvider == newDiscussionProvider ? newDiscussionProfileID : nil)
            ?? discussionProfilePreferences[targetProvider]
            ?? app.selectedProfileIDs[targetProvider]
            ?? app.accountProfiles[targetProvider]?.first?.id
        guard let targetProfileID = preferredProfileID
            ?? (targetProvider == .local ? try? service.selectedAccountProfile(provider: .local).id : nil) else {
            app.errorMessage = app.localized("No account profile is available for this provider.")
            return
        }
        do {
            let discussion = try service.createDiscussion(
                provider: targetProvider,
                accountProfileID: targetProfileID,
                modelChoice: targetProvider == .local ? nil : app.newModelChoice(for: targetProvider)
            )
            app.newModelDrafts[targetProvider] = nil
            discussions = try service.discussions()
            discussionProfilePreferences[targetProvider] = targetProfileID
            persistDiscussionProfilePreferences()
            selectedDiscussionID = discussion.id
            app.isProjectConversationActive = false
            discussionProgress.removeValue(forKey: discussion.id)
            app.errorMessage = nil
        } catch {
            app.errorMessage = error.localizedDescription
        }
    }

    func setDiscussionTarget(id: UUID, provider: AgentProvider, profileID: UUID) {
        guard !hasActiveDiscussionOperation else {
            app.errorMessage = app.localized("A discussion request or project handoff is already in progress.")
            return
        }
        if let discussion = discussions.first(where: { $0.id == id }), discussion.status.isInFlight {
            app.errorMessage = app.localized("A discussion request or project handoff is already in progress.")
            return
        }
        guard let service = app.service,
              app.accountProfiles[provider]?.contains(where: { $0.id == profileID }) == true else {
            app.errorMessage = app.localized("Choose an available account profile.")
            return
        }
        do {
            let discussion = try service.setDiscussionTarget(id: id, provider: provider, accountProfileID: profileID)
            replaceDiscussion(discussion)
            // Another account has its own sharing consent to start from.
            updateDraft(for: id) { $0.isKeptPrivate = false }
            discussionProfilePreferences[provider] = profileID
            persistDiscussionProfilePreferences()
            discussionProgress.removeValue(forKey: id)
            app.errorMessage = nil
        } catch {
            app.errorMessage = error.localizedDescription
        }
    }

    func setDiscussionProvider(id: UUID, provider: AgentProvider) {
        guard let profileID = preferredDiscussionProfileID(for: provider) else {
            app.errorMessage = app.localized("No account profile is available for this provider.")
            return
        }
        setDiscussionTarget(id: id, provider: provider, profileID: profileID)
    }

    func selectNewDiscussionProvider(_ provider: AgentProvider) {
        newDiscussionProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: Self.newDiscussionProviderPreferenceKey)
        let profileID = discussionProfilePreferences[provider]
            ?? app.selectedProfileIDs[provider]
            ?? app.accountProfiles[provider]?.first?.id
        newDiscussionProfileID = profileID
        if let profileID {
            discussionProfilePreferences[provider] = profileID
            persistDiscussionProfilePreferences()
        }
    }

    func selectNewDiscussionProfile(_ profileID: UUID) {
        guard app.accountProfiles[newDiscussionProvider]?.contains(where: { $0.id == profileID }) == true else { return }
        newDiscussionProfileID = profileID
        discussionProfilePreferences[newDiscussionProvider] = profileID
        persistDiscussionProfilePreferences()
    }

    func draft(for id: UUID) -> DiscussionDraft {
        discussionDrafts[id] ?? DiscussionDraft()
    }

    /// Changes the draft of chat `id`, whichever chat is selected. A chat that
    /// has been removed gets no new draft.
    func updateDraft(for id: UUID, _ change: (inout DiscussionDraft) -> Void) {
        guard discussions.contains(where: { $0.id == id }) else { return }
        var draft = draft(for: id)
        change(&draft)
        discussionDrafts[id] = draft == DiscussionDraft() ? nil : draft
    }

    /// Adds images to the draft of chat `id`, up to the limit per message.
    func addDraftImages(_ images: [PendingImageAttachment], to id: UUID) {
        let fitting = app.imagesThatFit(images, beside: draft(for: id).images.count)
        updateDraft(for: id) { $0.images.append(contentsOf: fitting) }
    }

    /// Whether the next turn of `discussion` may be shared: the account has to
    /// allow it and the user must not have turned it off in this chat.
    func nextTurnIsShareable(in discussion: DiscussionRecord) -> Bool {
        !draft(for: discussion.id).isKeptPrivate
            && app.profileAllowsSharedMemory(provider: discussion.provider, profileID: discussion.accountProfileID)
    }

    /// Sends `sent`, the draft of chat `id` when the user pressed Send, as
    /// `message`. On success what was sent leaves that chat's draft, even when
    /// another chat is selected by then; on failure the draft is kept.
    func sendDraft(
        _ sent: DiscussionDraft,
        as message: String,
        in id: UUID,
        onCompletion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        sendDiscussionMessage(
            id: id,
            prompt: message,
            images: sent.images.map(\.data),
            isShareable: !sent.isKeptPrivate,
            sent: sent
        ) { [weak self] succeeded in
            if succeeded { self?.clearSentDraft(sent, in: id) }
            onCompletion(succeeded)
        }
    }

    /// Sends a turn that failed on a usage limit once more. `isShareable` is what it
    /// was then: an account's sharing turned on since does not cover it.
    func sendAgain(_ sent: DiscussionDraft, as message: String, isShareable: Bool, in id: UUID, onEnd: @escaping @MainActor () -> Void) {
        sendDiscussionMessage(
            id: id, prompt: message, images: sent.images.map(\.data), isShareable: isShareable, sent: sent, isAutomatic: true
        ) { [weak self] succeeded in
            if succeeded { self?.clearSentDraft(sent, in: id) }
            onEnd()
        }
    }

    /// Takes what was sent out of the draft of chat `id`, keeping text or
    /// images that were changed or added since.
    private func clearSentDraft(_ sent: DiscussionDraft, in id: UUID) {
        let sentImageIDs = Set(sent.images.map(\.id))
        updateDraft(for: id) { draft in
            if draft.text == sent.text { draft.text = "" }
            draft.images.removeAll { sentImageIDs.contains($0.id) }
        }
    }

    func sendDiscussionMessage(
        id: UUID,
        prompt: String,
        images: [Data] = [],
        isShareable: Bool,
        sent: DiscussionDraft? = nil,
        isAutomatic: Bool = false,
        onCompletion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let service = app.service,
              let discussion = discussions.first(where: { $0.id == id }) else {
            onCompletion(false)
            return
        }
        let message = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            onCompletion(false)
            return
        }
        guard !hasActiveDiscussionOperation, !discussion.status.isInFlight,
              discussionCancellationFlags[id] == nil else {
            onCompletion(false)
            return
        }

        let hasConsent = app.profileAllowsSharedMemory(provider: discussion.provider, profileID: discussion.accountProfileID)
        let cancellation = CancellationFlag()
        app.usageLimits.continuations.workStarted(in: .chat(id))
        discussionCancellationFlags[id] = cancellation
        discussionProgress[id] = app.localized(discussion.provider == .local
            ? "Sending to the configured local model…"
            : "Sending with the official CLI subscription sign-in…")
        if !isAutomatic { app.errorMessage = nil }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let startingRevision = discussion.revision
            let refreshTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self, self.discussionCancellationFlags[id] != nil else { return }
                    if let latest = self.refreshDiscussion(id: id),
                       latest.revision != startingRevision || latest.status.isInFlight {
                        return
                    }
                    do {
                        try await Task.sleep(nanoseconds: 250_000_000)
                    } catch {
                        return
                    }
                }
            }
            defer {
                refreshTask.cancel()
                self.discussionCancellationFlags.removeValue(forKey: id)
                self.refreshDiscussions()
                if discussion.provider == .local {
                    try? self.app.usage.refreshLocalModelUsageStatisticsIfNeeded(service: service, force: true)
                }
            }
            do {
                _ = try await service.sendDiscussionMessage(
                    id: id,
                    prompt: message,
                    images: images,
                    isShareable: isShareable && hasConsent,
                    cancellation: cancellation
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.refreshDiscussion(id: id)
                        guard self.selectedDiscussionID == id else { return }
                        self.discussionProgress[id] = progress
                    }
                }
                _ = self.refreshDiscussion(id: id)
                self.discussionProgress[id] = self.app.localized("Response complete.")
                if discussion.provider != .local {
                    self.app.usageLimits.runSucceeded(.chat(id))
                }
                onCompletion(true)
            } catch {
                let persistedDiscussion = self.refreshDiscussion(id: id)
                if cancellation.isCancelled || persistedDiscussion?.status == .cancelled {
                    self.discussionProgress[id] = self.app.localized("Cancellation requested…")
                } else {
                    self.discussionProgress[id] = error.localizedDescription
                    self.app.reportTurnFailure(of: persistedDiscussion ?? discussion, profileID: discussion.accountProfileID, error: error)
                    if let sent {
                        self.app.usageLimits.continuations.requestFailed(
                            .chat(sent: sent, message: message, isShareable: isShareable && hasConsent), target: .chat(id), error: error
                        )
                    }
                }
                onCompletion(false)
            }
        }
    }

    func cancelDiscussion(id: UUID) {
        guard let service = app.service else { return }
        let cancellation = discussionCancellationFlags[id]
        cancellation?.cancel()

        guard let latest = refreshDiscussion(id: id) else {
            if cancellation != nil {
                discussionProgress[id] = app.localized("Cancellation requested…")
            }
            return
        }
        guard latest.status == .running else {
            if latest.status == .completed {
                discussionProgress[id] = app.localized("Response complete.")
            } else if cancellation != nil {
                discussionProgress[id] = app.localized("Cancellation requested…")
            }
            return
        }

        do {
            try service.cancelDiscussion(id: id)
            discussionProgress[id] = app.localized("Cancellation requested…")
            refreshDiscussion(id: id)
        } catch {
            let updated = refreshDiscussion(id: id)
            if updated?.status == .completed {
                discussionProgress[id] = app.localized("Response complete.")
            } else if updated?.status == .cancelled || cancellation != nil {
                discussionProgress[id] = app.localized("Cancellation requested…")
            } else if updated?.status == .running {
                discussionProgress[id] = error.localizedDescription
            }
        }
    }

    func prepareDiscussionProjectHandoff(
        discussionID: UUID,
        destinationPath: String,
        mode: DiscussionProjectMode,
        targetProvider: AgentProvider,
        targetProfileID: UUID,
        selectedTurnIDs: Set<UUID>,
        accessMode: AccessMode = .readOnly
    ) async throws -> DiscussionProjectHandoff {
        guard let service = app.service else { throw AgentBridgeError.persistence("The workspace data root is not ready.") }
        isPreparingDiscussionHandoff = true
        defer { isPreparingDiscussionHandoff = false }
        let handoff = try await service.prepareDiscussionProjectHandoff(
            discussionID: discussionID,
            destinationPath: destinationPath,
            mode: mode,
            targetProvider: targetProvider,
            targetProfileID: targetProfileID,
            selectedTurnIDs: selectedTurnIDs,
            accessMode: accessMode
        )
        refreshDiscussions()
        return handoff
    }

    func createOrAttachProjectFromDiscussion(
        handoffID: UUID,
        reviewedDigest: String
    ) async throws -> SessionRecord {
        guard let service = app.service else { throw AgentBridgeError.persistence("The workspace data root is not ready.") }
        isApplyingDiscussionHandoff = true
        defer { isApplyingDiscussionHandoff = false }
        let session = try await service.createOrAttachProjectFromDiscussion(
            handoffID: handoffID,
            reviewedDigest: reviewedDigest,
            explicitConfirmation: true
        )
        app.refresh()
        refreshDiscussions()
        selectedDiscussionID = nil
        app.isProjectConversationActive = true
        app.selectedSessionID = session.id
        return session
    }

    /// A chat can be removed unless a turn or handoff of it is in progress.
    func canRemoveDiscussion(_ discussion: DiscussionRecord) -> Bool {
        !isDiscussionRunning(id: discussion.id) && !discussion.status.isInFlight
    }

    /// Asks to confirm removing the chat, unless it is running.
    func reviewDiscussionRemoval(_ id: UUID) {
        guard let discussion = discussions.first(where: { $0.id == id }) else { return }
        guard canRemoveDiscussion(discussion) else {
            app.errorMessage = "This chat is running. Stop it before removing it."
            return
        }
        discussionPendingRemoval = discussion
    }

    func cancelDiscussionRemoval() {
        discussionPendingRemoval = nil
    }

    /// Removes `discussion`, the chat the confirmation was shown for. It is
    /// passed in rather than read back, since dismissing the alert clears it.
    func confirmDiscussionRemoval(_ discussion: DiscussionRecord) {
        guard let service = app.service else { return }
        discussionPendingRemoval = nil
        do {
            try service.removeDiscussion(id: discussion.id)
            if selectedDiscussionID == discussion.id { selectedDiscussionID = nil }
            discussionProgress[discussion.id] = nil
            discussionDrafts[discussion.id] = nil
            discussionCancellationFlags[discussion.id] = nil
            app.usageLimits.forget(.chat(discussion.id))
            app.status = "Removed the chat. Project sessions made from it are kept."
        } catch {
            app.errorMessage = error.localizedDescription
        }
        refreshDiscussions()
    }

    /// What the confirmation says removing `discussion` does.
    func chatRemovalMessage(for discussion: DiscussionRecord) -> String {
        var message = discussion.turns.count == 1
            ? app.localized("This deletes the chat and its 1 turn. It cannot be undone.")
            : app.localizedFormat("This deletes the chat and its %@ turns. It cannot be undone.", String(discussion.turns.count))
        switch discussion.linkedSessionIDs.count {
        case 0: break
        case 1:
            message += "\n\n" + app.localized("The project session made from it, and the turns already copied into its shared memory, are kept.")
        case let count:
            message += "\n\n" + app.localizedFormat(
                "The %@ project sessions made from it, and the turns already copied into their shared memory, are kept.",
                String(count)
            )
        }
        return message
    }

    private func replaceDiscussion(_ discussion: DiscussionRecord) {
        if let index = discussions.firstIndex(where: { $0.id == discussion.id }) {
            discussions[index] = discussion
        } else {
            discussions.insert(discussion, at: 0)
        }
        discussions.sort { $0.updatedAt > $1.updatedAt }
    }

    func reconcileNewDiscussionTarget() {
        if !hasInitializedNewDiscussionTarget {
            if UserDefaults.standard.string(forKey: Self.newDiscussionProviderPreferenceKey) == nil {
                newDiscussionProvider = app.settings.defaultProvider
            }
            hasInitializedNewDiscussionTarget = true
        }
        let availableProfiles = app.accountProfiles[newDiscussionProvider] ?? []
        if let newDiscussionProfileID,
           availableProfiles.contains(where: { $0.id == newDiscussionProfileID }) { return }
        let preferredProfileID = discussionProfilePreferences[newDiscussionProvider]
        let selectedProfileID = app.selectedProfileIDs[newDiscussionProvider]
        newDiscussionProfileID = [preferredProfileID, selectedProfileID, availableProfiles.first?.id]
            .compactMap { $0 }
            .first(where: { id in availableProfiles.contains(where: { $0.id == id }) })
        if let newDiscussionProfileID {
            discussionProfilePreferences[newDiscussionProvider] = newDiscussionProfileID
            persistDiscussionProfilePreferences()
        }
    }

    private func persistDiscussionProfilePreferences() {
        let values = Dictionary(uniqueKeysWithValues: discussionProfilePreferences.map {
            ($0.key.rawValue, $0.value.uuidString.lowercased())
        })
        UserDefaults.standard.set(values, forKey: Self.discussionProfilePreferencesKey)
    }

    /// Restores the saved provider and account choices for new chats.
    func loadSavedPreferences() {
        if let savedProvider = UserDefaults.standard.string(forKey: Self.newDiscussionProviderPreferenceKey)
            .flatMap(AgentProvider.init(rawValue:)) {
            newDiscussionProvider = savedProvider
        }
        if let savedProfiles = UserDefaults.standard.dictionary(forKey: Self.discussionProfilePreferencesKey) as? [String: String] {
            for (providerRawValue, profileRawValue) in savedProfiles {
                guard let provider = AgentProvider(rawValue: providerRawValue),
                      let profileID = UUID(uuidString: profileRawValue) else { continue }
                discussionProfilePreferences[provider] = profileID
            }
        }
        newDiscussionProfileID = discussionProfilePreferences[newDiscussionProvider]
    }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("DiscussionModel outlived its AppModel.") }
        return owner
    }

    /// Connects this model to the `AppModel` that owns it; called once from `AppModel.init`.
    func attach(to app: AppModel) {
        owner = app
    }
}

extension DiscussionModel {
    func attachmentURL(discussionID: UUID, attachment: ChatAttachment) -> URL? {
        app.service?.discussionAttachmentURL(discussionID: discussionID, attachment: attachment)
    }
}
