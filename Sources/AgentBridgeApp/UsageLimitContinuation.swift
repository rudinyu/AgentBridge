import AgentBridgeCore
import AppKit
import Observation

/// A request that failed on a used-up usage limit, as it was sent. Its text and
/// images are in memory only.
struct UsageLimitRequest {
    enum Content {
        /// A project conversation's message. `typed` is the composer's text, which
        /// is empty when only images were sent.
        case message(typed: String, prompt: String, images: [PendingImageAttachment])
        case planDraft(request: String, images: [PendingImageAttachment], fieldsAtStart: ChangePlanDraftFill.Fields)
        case chat(sent: DiscussionDraft, message: String, isShareable: Bool)
    }

    /// What must still be the same when the request is sent again.
    struct Snapshot: Equatable {
        let provider: AgentProvider
        let profileID: UUID
        let model: String?
        let reasoningEffort: String?
        /// Every run, plan, verification or turn moves one of these on. The date
        /// is stored in whole seconds, so it is not enough alone.
        let updatedAt: Date
        let revision: Int
        let status: String
        let providerSessionID: String?
    }

    let content: Content
    let snapshot: Snapshot
}

/// Calls back once the wall clock reaches a date, also when the Mac slept past
/// it. Letting go of the returned object cancels it.
struct WallClock: Sendable {
    var now: @MainActor @Sendable () -> Date
    var schedule: @MainActor @Sendable (Date, @escaping @MainActor @Sendable () -> Void) -> AnyObject

    static let system = WallClock(now: { Date() }, schedule: { WallClockAlarm(date: $0, action: $1) })
}

/// One timer on the wall clock, which costs nothing while it waits. Waking the
/// Mac calls back too; the receiver looks at the time itself.
private final class WallClockAlarm {
    private let timer: DispatchSourceTimer
    private let wakeObserver: NSObjectProtocol

    @MainActor
    init(date: Date, action: @escaping @MainActor @Sendable () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: .main)
        let seconds = date.timeIntervalSince1970
        timer.schedule(wallDeadline: DispatchWallTime(timespec: timespec(tv_sec: Int(seconds.rounded(.up)), tv_nsec: 0)), leeway: .seconds(1))
        timer.setEventHandler { MainActor.assumeIsolated(action) }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated(action) }
        timer.activate()
    }

    deinit {
        timer.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
    }
}

/// Lets one automatic request of an account run at a time, in every window, and
/// remembers when an account last hit its limit, so the ones behind it stop.
@MainActor
final class UsageLimitContinuationLine {
    static let shared = UsageLimitContinuationLine()

    private var waiting: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var lastLimit: [UUID: Date] = [:]

    func enter(_ profileID: UUID) async {
        guard waiting[profileID] != nil else {
            waiting[profileID] = []
            return
        }
        await withCheckedContinuation { waiting[profileID]?.append($0) }
    }

    func leave(_ profileID: UUID) {
        guard var line = waiting[profileID], !line.isEmpty else {
            waiting[profileID] = nil
            return
        }
        let next = line.removeFirst()
        waiting[profileID] = line
        next.resume()
    }

    func noteLimit(of profileID: UUID, at date: Date) { lastLimit[profileID] = date }
    func reachedLimit(_ profileID: UUID, after date: Date) -> Bool { lastLimit[profileID].map { $0 > date } ?? false }
}

/// Sends a request that failed on a usage limit once more after the reset, when
/// the user asked for exactly that. One click is one attempt: if it hits the limit
/// again, the notice comes back and needs a new click. It works while the window
/// is open and is not kept across a restart. Change runs are never offered: a run
/// uses its approval up when it starts, and may have edited files before it stopped.
@MainActor
@Observable
final class UsageLimitContinuationModel {
    struct Pending: Equatable {
        fileprivate let id = UUID()
        let resetsAt: Date
        fileprivate(set) var date: Date
        /// Its time has come, and another request of the account is running.
        fileprivate(set) var isInLine = false
        fileprivate var wasDelayedAfterSleep = false
    }

    /// The CLI's time has no seconds, and the provider needs a moment.
    nonisolated static let margin: TimeInterval = 60
    /// After a sleep past the time, the network gets a moment to come back.
    nonisolated static let delayAfterSleep: TimeInterval = 20

    /// The last request of each session or chat that failed on a limit.
    private var failed: [WorkNotificationTarget: UsageLimitRequest] = [:]
    private(set) var pending: [WorkNotificationTarget: Pending] = [:]
    /// Why the last one was not sent, until the user dismisses it or sends something.
    private(set) var cancellations: [WorkNotificationTarget: UsageLimitContinuationCancellation] = [:]

    @ObservationIgnored private var alarm: AnyObject?
    @ObservationIgnored private let clock: WallClock
    @ObservationIgnored private let line: UsageLimitContinuationLine
    /// The place in the line for this window's chats, which work one at a time.
    @ObservationIgnored private let chats = UUID()

    init(clock: WallClock = .system, line: UsageLimitContinuationLine = .shared) {
        self.clock = clock
        self.line = line
    }

    // MARK: The failed request

    /// Keeps a request that a subscription run failed with. `target` is read again,
    /// as the failure itself was saved in it.
    func requestFailed(_ content: UsageLimitRequest.Content, target: WorkNotificationTarget, error: Error) {
        failed[target] = nil
        guard let limit = (error as? AgentBridgeError)?.usageLimit, limit.resetsAt != nil,
              case .found(let snapshot, _) = read(target), snapshot.provider == limit.provider else { return }
        failed[target] = UsageLimitRequest(content: content, snapshot: snapshot)
    }

    /// Any failure on a limit, also of a request this model did not send.
    func limitReached(by profileID: UUID) { line.noteLimit(of: profileID, at: clock.now()) }

    /// Something else starts in `target`, so the failed request is out of date.
    func workStarted(in target: WorkNotificationTarget) {
        failed[target] = nil
        cancellations[target] = nil
        cancel(target, because: .changedSince)
    }

    func forget(_ target: WorkNotificationTarget) {
        cancel(target, because: .removed)
        failed[target] = nil
        cancellations[target] = nil
    }

    /// Only for a window that really closes, as this cancels everything (see
    /// `WindowCloseObserver`). Its model can live on for a while, but nobody could see
    /// or cancel what it sends.
    func windowClosed() {
        for target in pending.keys { cancel(target, because: .windowClosed) }
        failed = [:]
    }

    // MARK: Asking for it

    /// When "Continue automatically" would send, or nil when it is not offered.
    func offeredDate(for target: WorkNotificationTarget, notice: UsageLimitNotice, now: Date? = nil) -> Date? {
        guard pending[target] == nil, let request = failed[target], request.snapshot.profileID == notice.profileID,
              app.settings.usageMode == .subscription, request.snapshot.provider != .local,
              let resetsAt = notice.limit.resetsAt, resetsAt > (now ?? clock.now()) else { return nil }
        return resetsAt.addingTimeInterval(Self.margin)
    }

    /// The user's click. It approves this one request, once.
    func schedule(_ target: WorkNotificationTarget, notice: UsageLimitNotice) {
        guard let date = offeredDate(for: target, notice: notice), let resetsAt = notice.limit.resetsAt else { return }
        cancellations[target] = nil
        if let blocker = blocker(for: target, onlyLasting: true) {
            // Already out of date, for example because another window sent something.
            cancellations[target] = blocker
            return
        }
        pending[target] = Pending(resetsAt: resetsAt, date: date)
        note(.scheduled(date), target)
        setAlarm()
    }

    func cancelByUser(_ target: WorkNotificationTarget) {
        cancel(target, because: .byUser)
        // The user knows why, so there is nothing to say.
        cancellations[target] = nil
    }

    /// The notice with the offer was dismissed. What was asked for already stays.
    func noticeDismissed(_ target: WorkNotificationTarget) {
        if pending[target] == nil { failed[target] = nil }
    }

    func dismissCancellation(_ target: WorkNotificationTarget) { cancellations[target] = nil }

    private func cancel(_ target: WorkNotificationTarget, because reason: UsageLimitContinuationCancellation) {
        guard pending.removeValue(forKey: target) != nil else { return }
        cancellations[target] = reason
        note(.cancelled(reason), target)
        setAlarm()
    }

    private func note(_ event: UsageLimitContinuationEvent, _ target: WorkNotificationTarget) {
        guard let id = target.workID else { return }
        try? app.service?.recordUsageLimitContinuation(event, targetID: id)
        app.refreshSelectedEvents()
    }

    // MARK: Waiting

    private func setAlarm() {
        alarm = pending.values.filter { !$0.isInLine }.map(\.date).min().map { date in
            clock.schedule(date) { [weak self] in self?.sendWhatIsDue() }
        }
    }

    private func sendWhatIsDue() {
        let now = clock.now()
        let due = pending.filter { !$0.value.isInLine && $0.value.date <= now }.sorted { $0.value.date < $1.value.date }
        for (target, entry) in due {
            guard let profileID = failed[target]?.snapshot.profileID else {
                // Its request is gone, so nothing could ever send it.
                cancel(target, because: .removed)
                app.reportCancelledContinuation(of: target, .removed)
                continue
            }
            if !entry.wasDelayedAfterSleep, now.timeIntervalSince(entry.date) > Self.delayAfterSleep {
                pending[target]?.wasDelayedAfterSleep = true
                pending[target]?.date = now.addingTimeInterval(Self.delayAfterSleep)
                continue
            }
            pending[target]?.isInLine = true
            // Without the window, its turn passes and nothing is sent.
            Task { @MainActor [weak self, line] in
                await line.enter(profileID)
                defer { line.leave(profileID) }
                guard case .chat = target, let chats = self?.chats else {
                    await self?.send(target, entry)
                    return
                }
                await line.enter(chats)
                defer { line.leave(chats) }
                await self?.send(target, entry)
            }
        }
        setAlarm()
    }

    private func send(_ target: WorkNotificationTarget, _ entry: Pending) async {
        guard pending[target]?.id == entry.id, let request = failed[target] else { return }
        let reason = line.reachedLimit(request.snapshot.profileID, after: entry.resetsAt) ? .limitedAgain : blocker(for: target)
        if let reason {
            cancel(target, because: reason)
            failed[target] = nil
            app.reportCancelledContinuation(of: target, reason)
            return
        }
        // From here on it is an ordinary run, and nothing can send it a second time.
        pending[target] = nil
        failed[target] = nil
        note(.sent, target)
        await withCheckedContinuation { ended in
            app.sendAgain(request.content, in: target) { ended.resume() }
        }
    }

    // MARK: Checks

    private enum Reading {
        case found(UsageLimitRequest.Snapshot, isBusy: Bool)
        case missing(UsageLimitContinuationCancellation)
    }

    /// Reads the session or chat from the store, which other windows and the CLI change too.
    private func read(_ target: WorkNotificationTarget) -> Reading {
        guard let service = app.service else { return .missing(.removed) }
        switch target {
        case .session(let id):
            guard app.sessions.contains(where: { $0.id == id }),
                  let session = try? service.sessions().first(where: { $0.id == id }) else { return .missing(.removed) }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: session.workspacePath, isDirectory: &isDirectory), isDirectory.boolValue else {
                return .missing(.workspaceGone)
            }
            return .found(UsageLimitRequest.Snapshot(
                provider: session.provider, profileID: session.accountProfileID ?? AccountProfile.defaultID(for: session.provider),
                model: session.model, reasoningEffort: session.reasoningEffort, updatedAt: session.updatedAt, revision: 0,
                status: session.status.rawValue, providerSessionID: session.providerSessionID
            ), isBusy: session.status == .running || app.sessionIsInUse(id))
        case .chat(let id):
            guard app.chats.discussions.contains(where: { $0.id == id }), let chat = try? service.discussion(id: id) else { return .missing(.removed) }
            return .found(UsageLimitRequest.Snapshot(
                provider: chat.provider, profileID: chat.accountProfileID,
                model: chat.model, reasoningEffort: chat.reasoningEffort, updatedAt: chat.updatedAt, revision: chat.revision,
                status: chat.status.rawValue, providerSessionID: nil
            ), isBusy: chat.status.isInFlight || app.chats.isDiscussionRunning(id: id))
        case .autonomousRun:
            return .missing(.autonomousWorkflow)
        }
    }

    /// Why the request must not be sent now. `onlyLasting` leaves out what can be
    /// over by the time it is due.
    private func blocker(for target: WorkNotificationTarget, onlyLasting: Bool = false) -> UsageLimitContinuationCancellation? {
        guard let service = app.service, let expected = failed[target]?.snapshot else { return .removed }
        // Settings are read again too: the CLI or another window can turn API mode on.
        guard let settings = try? service.settings() else { return .appBusy }
        guard settings.usageMode == .subscription, app.settings.usageMode == .subscription else { return .apiMode }
        let current: UsageLimitRequest.Snapshot
        let isBusy: Bool
        switch read(target) {
        case .missing(let reason): return reason
        case .found(let snapshot, let busy): (current, isBusy) = (snapshot, busy)
        }
        if isBusy, !onlyLasting { return .busy }
        guard current.provider == expected.provider, current.profileID == expected.profileID, current.model == expected.model,
              current.reasoningEffort == expected.reasoningEffort,
              (try? service.accountProfiles(provider: expected.provider))?.contains(where: { $0.id == expected.profileID }) == true else {
            return .targetChanged
        }
        guard current == expected else { return .changedSince }
        if case .session = target, (try? service.selectedAccountProfile(provider: expected.provider))?.id != expected.profileID { return .targetChanged }
        if onlyLasting { return nil }
        if app.terminal.terminalRunning || app.terminal.terminalLaunch != nil { return .terminalOpen }
        if app.hasActiveAutonomousWorkflow { return .autonomousWorkflow }
        if app.isSwitchingTarget || app.isChangingWorkspaceRoot || app.extensions.isTestingMCPRuntime { return .appBusy }
        if app.runningTaskCount >= 3 { return .runLimit }
        // One chat works at a time in a window.
        if case .chat = target, app.chats.hasActiveDiscussionOperation { return .appBusy }
        return nil
    }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("UsageLimitContinuationModel outlived its AppModel.") }
        return owner
    }

    func attach(to app: AppModel) { owner = app }
}

extension WorkNotificationTarget {
    /// The session or chat whose events tell about it.
    var workID: UUID? {
        switch self {
        case .session(let id), .chat(let id): id
        case .autonomousRun: nil
        }
    }
}

extension AppModel {
    /// Says it in an alert when the session or chat is not on screen, where its
    /// own note is. An alert that is open already stays.
    func reportCancelledContinuation(of target: WorkNotificationTarget, _ reason: UsageLimitContinuationCancellation) {
        guard usageLimits.visibleTarget != target, errorMessage == nil else { return }
        let name: String?
        switch target {
        case .session(let id):
            name = sessions.first { $0.id == id }.map { URL(fileURLWithPath: $0.sourceRepositoryPath).lastPathComponent }
        case .chat(let id): name = chats.discussions.first { $0.id == id }.map(chats.title(of:))
        case .autonomousRun: name = nil
        }
        errorMessage = (name.map { "\($0): " } ?? "") + continuationCancellationText(reason)
    }

    func continuationCancellationText(_ reason: UsageLimitContinuationCancellation) -> String {
        localizedFormat("The request was not sent automatically: %@", localized(reason.message))
    }

    /// Sends a failed request once more, as an ordinary run. `onEnd` is called once.
    fileprivate func sendAgain(_ content: UsageLimitRequest.Content, in target: WorkNotificationTarget, onEnd: @escaping @MainActor () -> Void) {
        switch (target, content) {
        case (.session(let id), .message(let typed, let prompt, let images)):
            guard let session = sessions.first(where: { $0.id == id }) else { return onEnd() }
            sendProjectPrompt(prompt, typed: typed, images: images, session: session, apiRequest: nil, isAutomatic: true, onEnd: onEnd)
        case (.session(let id), .planDraft(let request, let images, let fieldsAtStart)):
            guard let session = sessions.first(where: { $0.id == id }) else { return onEnd() }
            sendPlanDraft(request, images: images, fieldsAtStart: fieldsAtStart, session: session, isAutomatic: true, onEnd: onEnd)
        case (.chat(let id), .chat(let sent, let message, let isShareable)):
            chats.sendAgain(sent, as: message, isShareable: isShareable, in: id, onEnd: onEnd)
        default:
            onEnd()
        }
    }
}
