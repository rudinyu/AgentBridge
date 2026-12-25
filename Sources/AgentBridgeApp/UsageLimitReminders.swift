import AgentBridgeCore
import Foundation
import Observation
import UserNotifications

/// One "the limit should have reset" notification, already in the app language.
struct UsageLimitReminder: Equatable, Sendable {
    let profileID: UUID
    let date: Date
    let target: WorkNotificationTarget
    let title: String
    let body: String

    /// One per account, so macOS replaces an earlier reminder instead of adding one.
    static func identifier(for profileID: UUID) -> String { identifierPrefix + profileID.uuidString.lowercased() }
    private static let identifierPrefix = "agentbridge.usage-limit-reset."

    static func profileID(fromIdentifier identifier: String) -> UUID? {
        guard identifier.hasPrefix(identifierPrefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(identifierPrefix.count)))
    }

    /// Notifications show on the lock screen, so this names only the provider and
    /// the repository folder, never an account, a prompt or what the CLI said.
    static func make(
        for notice: UsageLimitNotice,
        resetsAt: Date,
        target: WorkNotificationTarget,
        repositoryPath: String?,
        language: AppLanguage
    ) -> UsageLimitReminder {
        func format(_ key: String, _ value: String) -> String {
            String(format: AppLocalization.display(key, language: language), locale: language.locale, arguments: [value])
        }
        let folder = repositoryPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        return UsageLimitReminder(
            profileID: notice.profileID,
            date: resetsAt,
            target: target,
            title: format("%@ usage limit should have reset", notice.limit.provider.rawValue.capitalized),
            body: folder.map { format("You can try again in %@.", $0) }
                ?? AppLocalization.display("You can try again in your chat.", language: language)
        )
    }
}

/// The parts of the macOS notification center the reminders use. Tests pass their own.
struct UsageLimitReminderCenter: Sendable {
    /// Whether the user has yet to answer macOS's permission question.
    var permissionIsUndecided: @Sendable () async -> Bool
    var requestPermission: @Sendable () async throws -> Bool
    var add: @Sendable (UsageLimitReminder) async throws -> Void
    var remove: @Sendable (_ identifier: String) -> Void
    /// Reminders that macOS still has from an earlier launch.
    var pending: @Sendable () async -> [UUID: UsageLimitReminders.Scheduled]

    static let none = UsageLimitReminderCenter(permissionIsUndecided: { false }, requestPermission: { false }, add: { _ in }, remove: { _ in }, pending: { [:] })

    /// `UNUserNotificationCenter` stops the process when it is not running from
    /// an app bundle, as with `swift run`.
    static var system: UsageLimitReminderCenter {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return .none }
        return UsageLimitReminderCenter(
            permissionIsUndecided: { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined },
            requestPermission: { try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) },
            add: { reminder in
                let content = UNMutableNotificationContent()
                content.title = reminder.title
                content.body = reminder.body
                content.sound = .default
                content.userInfo = reminder.target.userInfo
                // A date with its zone, so it stays the same moment if the user travels.
                let date = Calendar(identifier: .gregorian).dateComponents(
                    [.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: reminder.date
                )
                try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                    identifier: UsageLimitReminder.identifier(for: reminder.profileID),
                    content: content,
                    trigger: UNCalendarNotificationTrigger(dateMatching: date, repeats: false)
                ))
            },
            remove: { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [$0]) },
            pending: {
                var scheduled: [UUID: UsageLimitReminders.Scheduled] = [:]
                for request in await UNUserNotificationCenter.current().pendingNotificationRequests() {
                    guard let profileID = UsageLimitReminder.profileID(fromIdentifier: request.identifier),
                          let date = (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate(),
                          let target = WorkNotificationTarget(userInfo: request.content.userInfo) else { continue }
                    scheduled[profileID] = .init(date: date, target: target)
                }
                return scheduled
            }
        )
    }
}

/// The reminders the user asked for, at most one per account. macOS keeps them
/// when the app quits, and accounts are app-wide, so one instance serves every window.
@MainActor
@Observable
final class UsageLimitReminders {
    struct Scheduled: Equatable, Sendable {
        let date: Date
        let target: WorkNotificationTarget
    }

    static let shared = UsageLimitReminders(center: .system)

    private var scheduled: [UUID: Scheduled] = [:]
    /// Why an account's last reminder could not be set, in English; shown localized.
    private(set) var problems: [UUID: String] = [:]
    /// Reminders being set, while macOS may be asking for permission. Nil once
    /// cancelled, so that the answer then sets nothing.
    private var beingSet: [UUID: WorkNotificationTarget?] = [:]

    /// Accounts whose reminder waits for the user to answer macOS, whose question is
    /// a notification that is easy to miss.
    private var waitingForPermission: Set<UUID> = []

    /// Reads the reminders of an earlier launch. Until it ends their targets are not
    /// known, so what is cancelled meanwhile is noted and applied to what was read.
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var cancelledBeforeLoading: (accounts: Set<UUID>, targets: Set<WorkNotificationTarget>) = ([], [])

    @ObservationIgnored private let center: UsageLimitReminderCenter
    @ObservationIgnored private let now: @MainActor () -> Date

    init(center: UsageLimitReminderCenter, now: @escaping @MainActor () -> Date = { Date() }) {
        self.center = center
        self.now = now
        loading = Task { @MainActor [weak self] in
            let pending = await center.pending()
            self?.finishLoading(pending)
        }
    }

    private func finishLoading(_ pending: [UUID: Scheduled]) {
        isLoaded = true
        for (profileID, reminder) in pending where !cancelledBeforeLoading.accounts.contains(profileID) {
            if cancelledBeforeLoading.targets.contains(reminder.target) {
                center.remove(UsageLimitReminder.identifier(for: profileID))
            } else {
                scheduled[profileID] = reminder
            }
        }
        cancelledBeforeLoading = ([], [])
    }

    /// When the account's reminder will show, or nil when none is waiting.
    func scheduledDate(for profileID: UUID) -> Date? {
        guard let date = scheduled[profileID]?.date, date > now() else { return nil }
        return date
    }

    func isBeingSet(for profileID: UUID) -> Bool { beingSet.keys.contains(profileID) }

    func isWaitingForPermission(for profileID: UUID) -> Bool { waitingForPermission.contains(profileID) }

    static let refusedMessage = "macOS notification permission was not granted, so no reminder was set. You can allow notifications for AgentBridge in System Settings."

    func set(_ reminder: UsageLimitReminder) async {
        let id = reminder.profileID
        guard !isBeingSet(for: id) else { return }
        beingSet.updateValue(reminder.target, forKey: id)
        problems[id] = nil
        defer { beingSet.removeValue(forKey: id) }
        // So that a reminder from an earlier launch is replaced, not read back over this one.
        await loading?.value
        do {
            if await center.permissionIsUndecided() { waitingForPermission.insert(id) }
            defer { waitingForPermission.remove(id) }
            let granted = try await center.requestPermission()
            waitingForPermission.remove(id)
            guard !wasCancelledWhileBeingSet(id) else { return }
            guard granted else {
                problems[id] = Self.refusedMessage
                return
            }
            // The question can stay open past the reset; the banner then says so.
            guard reminder.date > now() else { return }
            try await center.add(reminder)
            guard !wasCancelledWhileBeingSet(id) else {
                center.remove(UsageLimitReminder.identifier(for: id))
                return
            }
            scheduled[id] = Scheduled(date: reminder.date, target: reminder.target)
        } catch {
            guard !wasCancelledWhileBeingSet(id) else { return }
            // macOS throws this instead of answering false once notifications are denied.
            let isRefused = (error as? UNError)?.code == .notificationsNotAllowed
            problems[id] = isRefused ? Self.refusedMessage : "The reminder could not be set: \(error.localizedDescription)"
        }
    }

    private func wasCancelledWhileBeingSet(_ profileID: UUID) -> Bool { beingSet[profileID] == .some(nil) }

    func forgetProblem(for profileID: UUID) { problems[profileID] = nil }

    /// Also asks macOS when no reminder is known here, as one from an earlier
    /// launch may not have been read yet.
    func cancel(for profileID: UUID) {
        if !isLoaded { cancelledBeforeLoading.accounts.insert(profileID) }
        if isBeingSet(for: profileID) { beingSet.updateValue(nil, forKey: profileID) }
        scheduled[profileID] = nil
        problems[profileID] = nil
        center.remove(UsageLimitReminder.identifier(for: profileID))
    }

    /// Cancels the reminder that would open `target`, set or being set, because it
    /// works again or is being removed. Reminders that open something else stay.
    func cancel(opening target: WorkNotificationTarget) {
        if !isLoaded { cancelledBeforeLoading.targets.insert(target) }
        let waiting = scheduled.filter { $0.value.target == target }.keys
        let starting = beingSet.filter { $0.value == target }.keys
        for profileID in Set(waiting).union(starting) { cancel(for: profileID) }
    }
}
