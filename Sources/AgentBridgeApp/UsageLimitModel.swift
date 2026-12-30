import AgentBridgeCore
import Foundation
import Observation

/// A run that failed on a used-up subscription limit, and the account it ran with.
struct UsageLimitNotice: Equatable {
    let limit: ProviderUsageLimit
    let profileID: UUID

    /// Whether the limit should be usable again; false when the reset is not known.
    func shouldHaveReset(at now: Date) -> Bool { limit.resetsAt.map { $0 <= now } ?? false }
}

/// The latest usage-limit failure of each session and chat, in memory only. It
/// tells the user and offers what they can do; it never switches the provider, and
/// only `continuations` runs again, once for each time the user asks.
@MainActor
@Observable
final class UsageLimitModel {
    /// Keyed by the session or chat that ran, not the one selected when it ended.
    private var notices: [WorkNotificationTarget: UsageLimitNotice] = [:]
    /// What the window shows now, set by the window. Its banner takes the place
    /// of the error alert. One is enough: each window has its own `AppModel`, so
    /// its runs, notices and alert are its own too.
    @ObservationIgnored var visibleTarget: WorkNotificationTarget?
    var reminders: UsageLimitReminders
    /// Requests the user wants sent once more after the reset.
    let continuations: UsageLimitContinuationModel

    init(reminders: UsageLimitReminders, continuations: UsageLimitContinuationModel = UsageLimitContinuationModel()) {
        self.reminders = reminders
        self.continuations = continuations
    }

    func notice(for session: SessionRecord) -> UsageLimitNotice? { notices[.session(session.id)] }

    /// The limit belongs to an account, so a chat moved to another account or
    /// provider shows none.
    func notice(for discussion: DiscussionRecord) -> UsageLimitNotice? {
        notices[.chat(discussion.id)].flatMap { $0.profileID == discussion.accountProfileID ? $0 : nil }
    }

    /// Keeps the limit `error` reports, if it does. Returns nil when it is about
    /// something else, which leaves an earlier notice as it is.
    func runFailed(_ target: WorkNotificationTarget, profileID: UUID, error: Error) -> UsageLimitNotice? {
        guard let limit = (error as? AgentBridgeError)?.usageLimit else { return nil }
        let notice = UsageLimitNotice(limit: limit, profileID: profileID)
        notices[target] = notice
        continuations.limitReached(by: profileID)
        reminders.forgetProblem(for: profileID)
        return notice
    }

    /// A subscription run of `target` worked, so a reminder to try it again is no
    /// longer needed. One set from elsewhere on the same account stays: a limit can
    /// be that of one model, and a run started before the limit can end after it.
    func runSucceeded(_ target: WorkNotificationTarget) {
        notices[target] = nil
        reminders.cancel(opening: target)
    }

    /// Hides the notice. A reminder or a request to continue stays.
    func dismiss(_ target: WorkNotificationTarget) {
        notices[target] = nil
        continuations.noticeDismissed(target)
    }

    /// Drops what is held for a session or chat that was removed.
    func forget(_ target: WorkNotificationTarget) {
        continuations.forget(target)
        notices[target] = nil
        reminders.cancel(opening: target)
    }
}

extension AppModel {
    private func usageLimitProfileID(of session: SessionRecord) -> UUID {
        session.accountProfileID ?? AccountProfile.defaultID(for: session.provider)
    }

    /// `usedSubscription` is false for a paid API call, which says nothing about
    /// the subscription's limit.
    func noteRunSucceeded(_ session: SessionRecord, usedSubscription: Bool = true) {
        guard usedSubscription, session.provider != .local else { return }
        usageLimits.runSucceeded(.session(session.id))
    }

    /// Shows why a run of `session` failed: a used-up usage limit in the session's
    /// banner, and in the alert only when that banner is not on screen; anything
    /// else in the alert. The banner leaves an alert that is still open alone.
    func reportRunFailure(of session: SessionRecord, error: Error) {
        guard let alert = usageLimitAlert(
            for: .session(session.id),
            name: URL(fileURLWithPath: session.sourceRepositoryPath).lastPathComponent,
            profileID: usageLimitProfileID(of: session),
            error: error
        ) else { return }
        errorMessage = alert
        noteRunFailure(sessionID: session.id, error: error, shownAs: alert)
    }

    /// The same for a chat; `profileID` is the account the turn was sent with.
    func reportTurnFailure(of discussion: DiscussionRecord, profileID: UUID, error: Error) {
        guard let alert = usageLimitAlert(for: .chat(discussion.id), name: chats.title(of: discussion), profileID: profileID, error: error) else { return }
        errorMessage = alert
    }

    /// The alert text for a failure, or nil when the banner on screen says it. It
    /// names the session or chat, as another one is being looked at.
    private func usageLimitAlert(for target: WorkNotificationTarget, name: String, profileID: UUID, error: Error) -> String? {
        guard let notice = usageLimits.runFailed(target, profileID: profileID, error: error) else { return error.localizedDescription }
        guard usageLimits.visibleTarget != target else { return nil }
        return "\(name): \(usageLimitTitle(notice)) \(usageLimitResetText(notice, now: Date()))"
    }

    func usageLimitTitle(_ notice: UsageLimitNotice) -> String {
        let provider = notice.limit.provider
        return localizedFormat(
            "The %@ account “%@” reached its subscription usage limit.",
            provider.rawValue.capitalized,
            profileName(for: provider, profileID: notice.profileID)
        )
    }

    func usageLimitResetText(_ notice: UsageLimitNotice, now: Date) -> String {
        guard let resetsAt = notice.limit.resetsAt else { return localized("The reset time was not reported.") }
        let time = formattedDate(resetsAt, date: .abbreviated, time: .shortened)
        return localizedFormat(
            notice.shouldHaveReset(at: now) ? "The limit should have reset at %@. You can try again." : "The limit resets at %@.",
            time
        )
    }

    /// Asks macOS to remind the user when the account's limit resets.
    func setUsageLimitReminder(for target: WorkNotificationTarget, notice: UsageLimitNotice) async {
        guard let resetsAt = notice.limit.resetsAt else { return }
        var repositoryPath: String?
        if case .session(let id) = target { repositoryPath = sessions.first(where: { $0.id == id })?.sourceRepositoryPath }
        await usageLimits.reminders.set(.make(
            for: notice,
            resetsAt: resetsAt,
            target: target,
            repositoryPath: repositoryPath,
            language: appLanguage
        ))
    }
}
