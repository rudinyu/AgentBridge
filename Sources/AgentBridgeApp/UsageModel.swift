import AgentBridgeCore
import Foundation
import Observation
import UserNotifications

/// Local usage controls, Claude API ledger views, manual settlement and
/// threshold alerts for the selected account. Settings, account selection
/// and the selected session stay on `AppModel`, read through `app`.
@MainActor
@Observable
final class UsageModel {
    var localModelUsageStatistics: UsageStatisticsSnapshot?
    var usageStatistics: UsageStatisticsSnapshot?
    private var controlsForm: ControlsForm?
    private var controlsStatus: (accountID: UUID?, text: String) = (nil, "")
    private var apiUsage: APIUsage?
    var apiReconciliationSessionID: UUID?
    var apiReconciliationActualUSD = ""
    var apiReconciliationConfirmed = false
    /// The status the view shows in a calm color; any other status is a prompt or an error.
    static let reconciliationSettledMessage = "Cost settled manually."
    var apiReconciliationStatus = ""
    /// Asks macOS for permission to notify. Tests replace it to answer without a prompt.
    @ObservationIgnored var requestNotificationPermission: (@escaping @Sendable (Bool, Error?) -> Void) -> Void = {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound], completionHandler: $0)
    }
    @ObservationIgnored private var refreshedUsageStatisticsScopeKey: String?
    @ObservationIgnored private var lastUsageStatisticsRefresh: Date?
    /// Why the last read failed. It is given again until the next read is due, as
    /// a read goes through the events of every session of the account.
    @ObservationIgnored private var usageStatisticsFailure: Error?
    @ObservationIgnored private var localModelUsageFailure: Error?
    @ObservationIgnored private var refreshedLocalModelUsageScopeKey: String?
    @ObservationIgnored private var lastLocalModelUsageRefresh: Date?
    @ObservationIgnored private var lastAPIReconciliationRefresh: Date?

    /// The settings stored for one account, and the edits of them not saved yet.
    private struct ControlsForm {
        let accountID: UUID
        var saved: UsageControlSettings
        var controls: UsageControlSettings
        var monthlyLimitInput: String
        var dailyLimitInput: String
        var sessionLimitInput: String
        var alerts: [String] = []

        init(accountID: UUID, saved: UsageControlSettings) {
            func text(_ limit: Double?) -> String { limit.map { String(format: "%.2f", $0) } ?? "" }
            self.accountID = accountID
            self.saved = saved
            controls = saved
            monthlyLimitInput = text(saved.apiMonthlyLimitUSD)
            dailyLimitInput = text(saved.apiDailyLimitUSD)
            sessionLimitInput = text(saved.apiSessionLimitUSD)
        }
    }

    /// What was last read about one account's Claude API use.
    private struct APIUsage {
        let accountID: UUID
        /// Without a budget, whether there is no limit or it could not be read.
        var budgetWasRead = false
        var budget: BudgetSnapshot?
        var costSessionID: UUID?
        var costs: APICostControlSnapshot?
        var candidates: [APIReconciliationCandidate] = []
    }

    private var selectedAccountID: UUID? { app.selectedProfileIDs[app.settings.defaultProvider] }

    /// The form, if it is the selected account's. Everything about the limits
    /// goes through it, so another account's are never shown or saved.
    private var selectedForm: ControlsForm? {
        get { controlsForm?.accountID == selectedAccountID ? controlsForm : nil }
        set { if selectedForm != nil { controlsForm = newValue } }
    }

    /// "Not loaded" is not "no limits": nothing can be edited or saved then.
    var usageControlsAreLoaded: Bool { selectedForm != nil }

    var usageControls: UsageControlSettings {
        get { selectedForm?.controls ?? UsageControlSettings() }
        set { selectedForm?.controls = newValue }
    }
    var apiMonthlyLimitInput: String {
        get { selectedForm?.monthlyLimitInput ?? "" }
        set { selectedForm?.monthlyLimitInput = newValue }
    }
    var apiDailyLimitInput: String {
        get { selectedForm?.dailyLimitInput ?? "" }
        set { selectedForm?.dailyLimitInput = newValue }
    }
    var apiSessionLimitInput: String {
        get { selectedForm?.sessionLimitInput ?? "" }
        set { selectedForm?.sessionLimitInput = newValue }
    }
    var usageAlerts: [String] { selectedForm?.alerts ?? [] }
    private(set) var usageControlStatus: String {
        get { controlsStatus.accountID == selectedAccountID ? controlsStatus.text : "" }
        set { controlsStatus = (selectedAccountID, newValue) }
    }

    private var selectedAPIUsage: APIUsage? {
        apiUsage?.accountID == app.selectedProfileIDs[.claude] ? apiUsage : nil
    }
    var budgetSnapshot: BudgetSnapshot? { selectedAPIUsage?.budget }
    var budgetWasRead: Bool { selectedAPIUsage?.budgetWasRead ?? false }
    var apiCostSnapshot: APICostControlSnapshot? {
        selectedAPIUsage?.costSessionID == app.selectedSessionID ? selectedAPIUsage?.costs : nil
    }
    var apiReconciliationCandidates: [APIReconciliationCandidate] { selectedAPIUsage?.candidates ?? [] }

    /// Reloads usage controls, ledgers, reconciliation candidates and run
    /// statistics for the selected account; called from `AppModel.refresh`.
    func refresh(service: BridgeService, force forceUsageStatistics: Bool) {
        refreshUsageControlsIfNeeded(service: service)
        app.setupWizard.loadUsageControlsIfNeeded()
        // The statistics come first, as the API thresholds are checked against them.
        refreshStatistics(service: service, force: forceUsageStatistics)
        app.reading(.apiUsage) { try refreshAPIUsage(service: service, force: forceUsageStatistics) }
    }

    /// Reloads the run and token statistics, and reports a failure of either.
    func refreshStatistics(service: BridgeService, force: Bool) {
        app.reading(.usageStatistics) { try refreshUsageStatisticsIfNeeded(service: service, force: force) }
        app.reading(.localUsageStatistics) { try refreshLocalModelUsageStatisticsIfNeeded(service: service, force: force) }
    }

    private func refreshAPIUsage(service: BridgeService, force: Bool) throws {
        let accountID = app.settings.defaultProvider == .claude ? app.selectedProfileIDs[.claude] : nil
        if apiUsage?.accountID != accountID {
            apiUsage = accountID.map { APIUsage(accountID: $0) }
            apiReconciliationSessionID = nil
            apiReconciliationActualUSD = ""
            apiReconciliationConfirmed = false
            apiReconciliationStatus = ""
            lastAPIReconciliationRefresh = nil
        }
        guard let accountID else { return }
        apiUsage?.budgetWasRead = false
        do {
            apiUsage?.budget = try service.budgetSnapshot(profileID: accountID)
        } catch UsageControlError.apiMonthlyLimitRequired {
            apiUsage?.budget = nil
        }
        apiUsage?.budgetWasRead = true
        if let session = app.selectedSession,
           session.provider == .claude,
           (session.accountProfileID ?? AccountProfile.defaultID(for: .claude)) == accountID {
            apiUsage?.costs = try service.apiCostControlSnapshot(profileID: accountID, sessionID: session.id)
            apiUsage?.costSessionID = session.id
        } else {
            apiUsage?.costs = nil
        }
        try refreshAPIReconciliationCandidatesIfNeeded(service: service, profileID: accountID, force: force)
        if app.settings.usageMode == .api { evaluateAPIBudgetThresholds(accountID: accountID) }
    }

    private var localUsageProfileID: UUID? {
        if let discussion = app.chats.selectedDiscussion, discussion.provider == .local {
            return discussion.accountProfileID
        }
        if let session = app.selectedSession, session.provider == .local {
            return session.accountProfileID ?? AccountProfile.defaultID(for: .local)
        }
        if app.chats.newDiscussionProvider == .local, let newDiscussionProfileID = app.chats.newDiscussionProfileID {
            return newDiscussionProfileID
        }
        return app.selectedProfileIDs[.local]
    }

    private func refreshUsageControlsIfNeeded(service: BridgeService) {
        let provider = app.settings.defaultProvider
        guard let accountID = selectedAccountID else { return }
        app.reading(.usageControls) {
            guard !usageControlsAreLoaded else { return }
            let saved = try service.usageControlSettings(provider: provider, profileID: accountID)
            controlsForm = ControlsForm(accountID: accountID, saved: saved)
            usageControlStatus = ""
        }
    }

    /// Drops the form, so that the next refresh reads the stored settings again.
    func discardUsageControls() { controlsForm = nil }

    func refreshUsageStatisticsIfNeeded(service: BridgeService, force: Bool) throws {
        let provider = app.settings.defaultProvider
        guard let profileID = app.selectedProfileIDs[provider] else { return }
        let scopeKey = "\(provider.rawValue):\(profileID.uuidString.lowercased()):\(app.selectedSessionID?.uuidString ?? "none")"
        let now = Date()
        if !force, refreshedUsageStatisticsScopeKey == scopeKey,
           let lastUsageStatisticsRefresh,
           now.timeIntervalSince(lastUsageStatisticsRefresh) < 30 {
            if let usageStatisticsFailure { throw usageStatisticsFailure }
            return
        }
        // After a failure, another account's or session's numbers are not shown.
        if refreshedUsageStatisticsScopeKey != scopeKey { usageStatistics = nil }
        refreshedUsageStatisticsScopeKey = scopeKey
        lastUsageStatisticsRefresh = now
        let result = Result {
            try service.usageStatistics(provider: provider, profileID: profileID, selectedSessionID: app.selectedSessionID, now: now)
        }
        usageStatisticsFailure = result.failure
        let snapshot = try result.get()
        usageStatistics = snapshot
        if provider != .local {
            evaluateSubscriptionThresholds(snapshot: snapshot)
            evaluateTokenThresholds(snapshot: snapshot)
        }
    }

    func refreshLocalModelUsageStatisticsIfNeeded(service: BridgeService, force: Bool) throws {
        guard let profileID = localUsageProfileID else {
            localModelUsageStatistics = nil
            return
        }
        let currentLocalRunID: UUID?
        if let discussion = app.chats.selectedDiscussion, discussion.provider == .local,
           discussion.accountProfileID == profileID {
            currentLocalRunID = discussion.id
        } else if let session = app.selectedSession, session.provider == .local,
                  (session.accountProfileID ?? AccountProfile.defaultID(for: .local)) == profileID {
            currentLocalRunID = session.id
        } else {
            currentLocalRunID = nil
        }
        let scopeKey = "local:\(profileID.uuidString.lowercased()):\(currentLocalRunID?.uuidString.lowercased() ?? "none")"
        let now = Date()
        if !force, refreshedLocalModelUsageScopeKey == scopeKey,
           let lastLocalModelUsageRefresh,
           now.timeIntervalSince(lastLocalModelUsageRefresh) < 30 {
            if let localModelUsageFailure { throw localModelUsageFailure }
            return
        }
        if refreshedLocalModelUsageScopeKey != scopeKey { localModelUsageStatistics = nil }
        refreshedLocalModelUsageScopeKey = scopeKey
        lastLocalModelUsageRefresh = now
        let result = Result {
            try service.usageStatistics(provider: .local, profileID: profileID, selectedSessionID: currentLocalRunID, now: now)
        }
        localModelUsageFailure = result.failure
        localModelUsageStatistics = try result.get()
    }

    private func refreshAPIReconciliationCandidatesIfNeeded(
        service: BridgeService,
        profileID: UUID,
        force: Bool
    ) throws {
        let now = Date()
        if !force, let lastAPIReconciliationRefresh,
           now.timeIntervalSince(lastAPIReconciliationRefresh) < 30 {
            return
        }
        apiUsage?.candidates = try service.unresolvedAPICalls(profileID: profileID)
        if !apiReconciliationCandidates.contains(where: { $0.session.id == apiReconciliationSessionID }) {
            apiReconciliationSessionID = apiReconciliationCandidates.first?.session.id
        }
        lastAPIReconciliationRefresh = now
    }

    /// The status after an attempt to change limits that are not loaded.
    static let controlsNotLoadedMessage = "The limits of this account are not loaded, so nothing was saved. Try again once they load."

    func updateUsageControls(_ update: (inout UsageControlSettings) -> Void) {
        update(&usageControls)
    }

    func saveUsageControlSettings() {
        guard let service = app.service, let profile = app.selectedAccountProfile else {
            usageControlStatus = "The currently selected account settings could not be found."
            return
        }
        guard let form = selectedForm, form.accountID == profile.id else {
            usageControlStatus = Self.controlsNotLoadedMessage
            return
        }
        var updated = form.controls
        if profile.provider == .claude, profile.id != AccountProfile.defaultID(for: .claude) {
            let rawLimit = apiMonthlyLimitInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawLimit.isEmpty {
                updated.apiMonthlyLimitUSD = nil
            } else if let limit = Double(rawLimit), limit.isFinite {
                updated.apiMonthlyLimitUSD = limit
            } else {
                usageControlStatus = "Enter a valid Claude API monthly limit."
                return
            }
        }
        var dailyLimit: Double?
        var sessionLimit: Double?
        guard parseOptionalDollarLimit(apiDailyLimitInput, into: &dailyLimit),
              parseOptionalDollarLimit(apiSessionLimitInput, into: &sessionLimit) else {
            usageControlStatus = "Daily and session API USD limits must be positive numbers, or left empty for no limit."
            return
        }
        updated.apiDailyLimitUSD = dailyLimit
        updated.apiSessionLimitUSD = sessionLimit
        if profile.provider != .claude { updated.apiMonthlyLimitUSD = nil }
        do {
            try service.saveUsageControlSettings(updated, provider: profile.provider, profileID: profile.id)
            var saved = ControlsForm(accountID: profile.id, saved: updated)
            saved.alerts = form.alerts
            controlsForm = saved
            usageControlStatus = "Local usage controls were saved."
            app.refresh(forceUsageStatistics: true)
        } catch {
            usageControlStatus = error.localizedDescription
        }
    }

    var selectedAPIReconciliationCandidate: APIReconciliationCandidate? {
        apiReconciliationCandidates.first(where: { $0.session.id == apiReconciliationSessionID })
    }

    /// Fills the amount with the selected call's full reservation, a
    /// conservative settlement for when the bill is not yet available.
    func useReservedAmountForSelectedAPICost() {
        guard let candidate = selectedAPIReconciliationCandidate else {
            apiReconciliationStatus = "Select an unsettled API session for this Claude account."
            return
        }
        apiReconciliationActualUSD = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), candidate.reservedUSD)
        apiReconciliationStatus = ""
    }

    func reconcileSelectedAPICost() {
        guard let service = app.service, let profile = app.selectedAccountProfile,
              profile.provider == .claude,
              let candidate = selectedAPIReconciliationCandidate else {
            apiReconciliationStatus = "Select an unsettled API session for this Claude account."
            return
        }
        let rawAmount = apiReconciliationActualUSD.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let actualUSD = Double(rawAmount), actualUSD.isFinite, actualUSD >= 0 else {
            apiReconciliationStatus = "Enter a valid actual USD amount from the provider bill."
            return
        }
        guard apiReconciliationConfirmed else {
            apiReconciliationStatus = "Confirm that the amount has been checked against the provider bill before settling."
            return
        }
        do {
            try service.reconcileAPIUsageFromProviderBill(
                profileID: profile.id,
                sessionID: candidate.session.id,
                actualUSD: actualUSD,
                explicitlyConfirmed: true
            )
            apiReconciliationStatus = Self.reconciliationSettledMessage
            apiReconciliationActualUSD = ""
            apiReconciliationConfirmed = false
            lastAPIReconciliationRefresh = nil
            app.refresh(forceUsageStatistics: true)
        } catch {
            apiReconciliationStatus = error.localizedDescription
            lastAPIReconciliationRefresh = nil
            app.refresh(forceUsageStatistics: true)
        }
    }

    private func parseOptionalDollarLimit(_ rawValue: String, into output: inout Double?) -> Bool {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            output = nil
            return true
        }
        guard let number = Double(value), number.isFinite else { return false }
        output = number
        return true
    }

    func setMacOSUsageNotificationsEnabled(_ enabled: Bool) {
        guard let profile = app.selectedAccountProfile else { return }
        guard selectedForm?.accountID == profile.id else {
            usageControlStatus = Self.controlsNotLoadedMessage
            return
        }
        guard enabled else { return storeNotificationChoice(false, for: profile) }
        requestNotificationPermission { [weak self] granted, error in
            DispatchQueue.main.async { [weak self] in
                self?.storeNotificationChoice(granted, for: profile, permissionError: error, refused: !granted)
            }
        }
    }

    /// The answer about permission can arrive after another account was selected,
    /// whose status is then left alone.
    private func storeNotificationChoice(_ enabled: Bool, for profile: AccountProfile, permissionError: Error? = nil, refused: Bool = false) {
        var status = enabled
            ? "macOS threshold notifications are enabled. Alerts will also remain in the app."
            : "macOS notifications are disabled. Threshold alerts will still remain in the app."
        do {
            try updateStoredUsageControls(for: profile) { $0.macOSNotificationsEnabled = enabled }
        } catch {
            status = error.localizedDescription
        }
        if let permissionError {
            status = "Could not enable macOS notifications: \(permissionError.localizedDescription)"
        } else if refused {
            status = "macOS notification permission was not granted. Alerts will still appear in the app."
        }
        if selectedAccountID == profile.id { usageControlStatus = status }
    }

    /// Changes only what `change` does in the account's stored settings. Edits in
    /// the form that are not saved yet stay there, unsaved.
    /// `change` runs on both, so it must do the same each time.
    func updateStoredUsageControls(for profile: AccountProfile, _ change: (inout UsageControlSettings) -> Void) throws {
        guard let service = app.service else { return }
        var stored = try service.usageControlSettings(provider: profile.provider, profileID: profile.id)
        change(&stored)
        try service.saveUsageControlSettings(stored, provider: profile.provider, profileID: profile.id)
        guard var form = controlsForm, form.accountID == profile.id else { return }
        form.saved = stored
        change(&form.controls)
        controlsForm = form
    }

    /// Thresholds are checked against what is stored, not against unsaved edits.
    private func savedUsageControls(for accountID: UUID) -> UsageControlSettings? {
        selectedForm?.accountID == accountID ? selectedForm?.saved : nil
    }

    private func evaluateSubscriptionThresholds(snapshot: UsageStatisticsSnapshot) {
        guard let limits = savedUsageControls(for: snapshot.accountProfileID) else { return }
        let profileKey = "\(snapshot.provider.rawValue):\(snapshot.accountProfileID.uuidString.lowercased())"
        evaluateThreshold(
            title: "Local Runs in the Last 5 Hours",
            used: snapshot.subscriptionFiveHourRuns,
            limit: limits.subscriptionFiveHourRunLimit,
            key: "\(profileKey):subscription-5h:\(usageAlertPeriodID(duration: 5 * 60 * 60, at: snapshot.generatedAt))"
        )
        evaluateThreshold(
            title: "Local Runs in the Last 24 Hours",
            used: snapshot.subscriptionDailyRuns,
            limit: limits.subscriptionDailyRunLimit,
            key: "\(profileKey):subscription-24h:\(usageAlertPeriodID(duration: 24 * 60 * 60, at: snapshot.generatedAt))"
        )
        evaluateThreshold(
            title: "Local Runs in the Last 7 Days",
            used: snapshot.subscriptionSevenDayRuns,
            limit: limits.subscriptionWeeklyRunLimit,
            key: "\(profileKey):subscription-7d:\(usageAlertPeriodID(duration: 7 * 24 * 60 * 60, at: snapshot.generatedAt))"
        )
        evaluateThreshold(
            title: "Local Runs in the Current Session",
            used: snapshot.subscriptionSessionRuns,
            limit: limits.subscriptionSessionRunLimit,
            key: "\(profileKey):subscription-session:\(app.selectedSessionID?.uuidString ?? "none")"
        )
    }

    private func evaluateTokenThresholds(snapshot: UsageStatisticsSnapshot) {
        guard let limits = savedUsageControls(for: snapshot.accountProfileID) else { return }
        let profileKey = "\(snapshot.provider.rawValue):\(snapshot.accountProfileID.uuidString.lowercased())"
        evaluateThreshold(
            title: "Tokens in the Last 5 Hours",
            used: snapshot.fiveHourTokens.totalTokens,
            limit: limits.fiveHourTokenLimit,
            key: "\(profileKey):tokens-5h:\(usageAlertPeriodID(duration: 5 * 60 * 60, at: snapshot.generatedAt))"
        )
        evaluateThreshold(
            title: "Tokens in the Last 24 Hours",
            used: snapshot.dailyTokens.totalTokens,
            limit: limits.dailyTokenLimit,
            key: "\(profileKey):tokens-24h:\(usageAlertPeriodID(duration: 24 * 60 * 60, at: snapshot.generatedAt))"
        )
        evaluateThreshold(
            title: "Tokens in the Last 7 Days",
            used: snapshot.sevenDayTokens.totalTokens,
            limit: limits.weeklyTokenLimit,
            key: "\(profileKey):tokens-7d:\(usageAlertPeriodID(duration: 7 * 24 * 60 * 60, at: snapshot.generatedAt))"
        )
        evaluateThreshold(
            title: "Tokens in the Current Session",
            used: snapshot.sessionTokens.totalTokens,
            limit: limits.sessionTokenLimit,
            key: "\(profileKey):tokens-session:\(app.selectedSessionID?.uuidString ?? "none")"
        )
    }

    private func usageAlertPeriodID(duration: TimeInterval, at date: Date) -> Int64 {
        Int64(floor(date.timeIntervalSince1970 / duration))
    }

    private func evaluateAPIBudgetThresholds(accountID profileID: UUID) {
        guard let budgetSnapshot, let limits = savedUsageControls(for: profileID) else { return }
        let consumed = budgetSnapshot.usedUSD + budgetSnapshot.reservedUSD
        let ratio = consumed / budgetSnapshot.monthlyLimitUSD
        for threshold in [50, 75, 90, 100] {
            let key = "api:\(profileID.uuidString.lowercased()):\(budgetSnapshot.month):\(threshold)"
            if ratio >= Double(threshold) / 100 {
                recordUsageAlert(
                    key: key,
                    message: String(format: "Claude API local monthly budget reached %d%% (used and reserved total US$%.2f / US$%.2f).", threshold, consumed, budgetSnapshot.monthlyLimitUSD)
                )
            }
        }
        if let activity = usageStatistics {
            evaluateThreshold(
                title: "Claude API Runs in the Last 24 Hours",
                used: activity.apiDailyRuns,
                limit: limits.apiDailyRunLimit,
                key: "api-count-24h:\(profileID.uuidString.lowercased()):\(ISO8601DateFormatter().string(from: Date()).prefix(10))"
            )
            evaluateThreshold(
                title: "Claude API Runs in the Current Session",
                used: activity.apiSessionRuns,
                limit: limits.apiSessionRunLimit,
                key: "api-count-session:\(profileID.uuidString.lowercased()):\(app.selectedSessionID?.uuidString ?? "none")"
            )
        }
        if let costs = apiCostSnapshot {
            let day = ISO8601DateFormatter().string(from: Date()).prefix(10)
            evaluateDollarThreshold(
                title: "Claude API UTC Daily USD Limit",
                used: costs.dailyUsedUSD + costs.dailyReservedUSD,
                limit: limits.apiDailyLimitUSD,
                key: "api-usd-day:\(profileID.uuidString.lowercased()):\(day)"
            )
            evaluateDollarThreshold(
                title: "Claude API Session USD Limit",
                used: costs.sessionUsedUSD + costs.sessionReservedUSD,
                limit: limits.apiSessionLimitUSD,
                key: "api-usd-session:\(profileID.uuidString.lowercased()):\(app.selectedSessionID?.uuidString ?? "none")"
            )
        }
    }

    private func evaluateThreshold(title: String, used: Int, limit: Int?, key: String) {
        guard let limit, limit > 0 else { return }
        for threshold in [50, 75, 90, 100] {
            let alertKey = "\(key):\(threshold)"
            if Double(used) / Double(limit) >= Double(threshold) / 100 {
                recordUsageAlert(key: alertKey, message: "\(title)reached the local limit of \(threshold)% (\(used)/\(limit)).")
            }
        }
    }

    private func evaluateDollarThreshold(title: String, used: Double, limit: Double?, key: String) {
        guard let limit, limit > 0 else { return }
        for threshold in [50, 75, 90, 100] {
            let alertKey = "\(key):\(threshold)"
            if used / limit >= Double(threshold) / 100 {
                recordUsageAlert(
                    key: alertKey,
                    message: String(format: "%@reached the local limit of %d%% (US$%.2f / US$%.2f).", title, threshold, used, limit)
                )
            }
        }
    }

    private func recordUsageAlert(key: String, message: String) {
        guard let form = selectedForm, let profile = app.selectedAccountProfile, profile.id == form.accountID else { return }
        if !form.alerts.contains(message) {
            selectedForm?.alerts = Array(([message] + form.alerts).prefix(5))
        }
        guard form.saved.notifiedThresholds[key] == nil else { return }
        let now = Date()
        do {
            try updateStoredUsageControls(for: profile) { settings in
                settings.notifiedThresholds[key] = now
                let kept = settings.notifiedThresholds.sorted { $0.value > $1.value }.prefix(48)
                settings.notifiedThresholds = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
            }
        } catch {
            // Not noted as sent, so it would be sent again on every check.
            return
        }
        guard form.saved.macOSNotificationsEnabled else { return }
        let notificationTitle = app.localized("AgentBridge Usage Alert")
        let notificationBody = app.localized(message)
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = notificationTitle
            content.body = notificationBody
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    @ObservationIgnored private weak var owner: AppModel?

    private var app: AppModel {
        guard let owner else { preconditionFailure("UsageModel outlived its AppModel.") }
        return owner
    }

    /// Connects the usage model to the model that owns it; called once from `AppModel.init`.
    func attach(to app: AppModel) {
        owner = app
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
