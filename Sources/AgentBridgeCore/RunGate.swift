import Foundation

/// The last check before a provider process starts: per-account run limits and
/// API spend reservations. It holds no state of its own; the usage statistics
/// and spend ledger it reads come from the service that owns them.
struct RunGate {
    let store: AuditStore
    let usageControlStore: UsageControlStore
    let monthlyAPILimitUSD: Double
    let loadStatistics: (AgentProvider, UUID, UUID, Date) throws -> UsageStatisticsSnapshot
    let ledger: (UUID) throws -> APISpendLedger

    func authorizeManagedRun(
        runID: UUID,
        profile: AccountProfile,
        usageMode: UsageMode,
        requestedAPIUSD: Double? = nil,
        now: Date = Date()
    ) throws {
        try usageControlStore.withRunAuthorization(provider: profile.provider, accountProfileID: profile.id) { controls in
            do {
                // Reading the statistics fails if any audit file of the account
                // cannot be read, so an account without such a limit skips it.
                let limits = activityLimits(for: usageMode, controls: controls)
                let statistics = limits.isEmpty ? nil : try loadStatistics(profile.provider, profile.id, runID, now)
                if usageMode == .api {
                    guard profile.provider == .claude else { throw AgentBridgeError.unsupportedAPIUsage }
                    guard !controls.disableFutureAPI else { throw UsageControlError.apiDisabled(profile.id) }
                    let spendLimits = try apiSpendLimits(for: profile.id, controls: controls)
                    let ledger = try ledger(profile.id)
                    let budget = try ledger.budgetSnapshot(monthlyLimitUSD: spendLimits.monthlyUSD, now: now)
                    guard budget.reservedUSD == 0 else { throw APICostLedgerError.unresolvedCall }
                    guard budget.usedUSD < budget.monthlyLimitUSD else {
                        throw UsageControlError.apiMonthlyLimitReached
                    }
                    if let requestedAPIUSD {
                        try ledger.checkReservation(sessionID: runID, requestedUSD: requestedAPIUSD, limits: spendLimits, now: now)
                    }
                }
                if let statistics {
                    for limit in limits { try enforce(limit, statistics) }
                }
                if usageMode == .subscription {
                    try store.appendEvent(AuditEvent(
                        sessionID: runID,
                        kind: "usage.subscription.reserved",
                        message: "account_profile_id=\(profile.id.uuidString.lowercased()); AgentBridge local usage preflight passed. This run attempt was added to the local count."
                    ))
                } else {
                    try store.appendEvent(AuditEvent(
                        sessionID: runID,
                        kind: "usage.api.reserved",
                        message: "AgentBridge local Claude API usage preflight passed. This paid run attempt was added to the local count."
                    ))
                }
            } catch let error as UsageControlError {
                try? store.appendEvent(AuditEvent(
                    sessionID: runID,
                    kind: "usage.run.blocked",
                    message: error.localizedDescription
                ))
                throw error
            } catch let error as APICostLedgerError {
                try? store.appendEvent(AuditEvent(
                    sessionID: runID,
                    kind: "usage.run.blocked",
                    message: error.localizedDescription
                ))
                throw error
            } catch let error as BudgetLedgerError {
                try? store.appendEvent(AuditEvent(
                    sessionID: runID,
                    kind: "usage.run.blocked",
                    message: error.localizedDescription
                ))
                throw error
            }
        }
    }

    func authorizeLocalModelRun(
        runID: UUID,
        profile: AccountProfile,
        settings: LocalModelSettings,
        now: Date = Date()
    ) throws {
        guard profile.provider == .local else {
            throw AccountProfileError.providerMismatch(profile.id, .local)
        }
        try usageControlStore.withRunAuthorization(provider: .local, accountProfileID: profile.id) { _ in
            do {
                let usage = try loadStatistics(.local, profile.id, runID, now)
                try enforceRunLimit(
                    used: usage.localDailyRuns,
                    limit: LocalModelClient.defaultDailyRunLimit,
                    window: .rolling24Hours
                )
                try enforceRunLimit(
                    used: usage.localSessionRuns,
                    limit: LocalModelClient.defaultSessionRunLimit,
                    window: .currentSession
                )
                try store.appendEvent(AuditEvent(
                    sessionID: runID,
                    kind: "local.run.started",
                    message: "account_profile_id=\(profile.id.uuidString.lowercased()); backend=\(settings.backend.rawValue); model=\(OutputRedactor.redact(settings.model)); local-only request passed AgentBridge local run limits."
                ))
            } catch let error as UsageControlError {
                try? store.appendEvent(AuditEvent(sessionID: runID, kind: "usage.run.blocked", message: error.localizedDescription))
                throw error
            }
        }
    }

    /// A local model helper request counts like any other Local request: against
    /// the Local profile's rolling 24-hour limit, and against the per-session
    /// limit for the session it helps with. Its attempt is recorded in the helper
    /// usage stream, marked with the profile and that session.
    func authorizeLocalHelperRun(
        profile: AccountProfile,
        settings: LocalModelSettings,
        sourceID: UUID,
        task: LocalHelperTask,
        now: Date = Date()
    ) throws {
        guard profile.provider == .local else {
            throw AccountProfileError.providerMismatch(profile.id, .local)
        }
        let stream = LocalModelHelper.usageStreamID
        let profileMarker = "account_profile_id=\(profile.id.uuidString.lowercased());"
        let sourceMarker = "source_id=\(sourceID.uuidString.lowercased());"
        try usageControlStore.withRunAuthorization(provider: .local, accountProfileID: profile.id) { _ in
            do {
                let usage = try loadStatistics(.local, profile.id, stream, now)
                try enforceRunLimit(
                    used: usage.localDailyRuns,
                    limit: LocalModelClient.defaultDailyRunLimit,
                    window: .rolling24Hours
                )
                let sourceRuns = try store.events(sessionID: stream).filter {
                    $0.kind == "local.run.started" && $0.message.contains(profileMarker) && $0.message.contains(sourceMarker)
                }.count
                try enforceRunLimit(
                    used: sourceRuns,
                    limit: LocalModelClient.defaultSessionRunLimit,
                    window: .currentSession
                )
                try store.appendEvent(AuditEvent(
                    timestamp: now,
                    sessionID: stream,
                    kind: "local.run.started",
                    message: "\(profileMarker) \(sourceMarker) local_helper=\(task.rawValue); backend=\(settings.backend.rawValue); model=\(OutputRedactor.redact(settings.model)); local-only helper request passed AgentBridge local run limits."
                ))
            } catch let error as UsageControlError {
                try? store.appendEvent(AuditEvent(
                    sessionID: sourceID,
                    kind: "usage.run.blocked",
                    message: error.localizedDescription
                ))
                throw error
            }
        }
    }

    /// A limit on runs or tokens, and the statistic it is compared with.
    private struct ActivityLimit {
        enum Unit { case runs, tokens }
        let unit: Unit
        let used: KeyPath<UsageStatisticsSnapshot, Int>
        let limit: Int
        let window: UsageLimitWindow

        /// Nil when the user set no limit.
        init?(_ unit: Unit, _ used: KeyPath<UsageStatisticsSnapshot, Int>, _ limit: Int?, _ window: UsageLimitWindow) {
            guard let limit else { return nil }
            self.unit = unit
            self.used = used
            self.limit = limit
            self.window = window
        }
    }

    /// The limits set for a provider run in this mode, in the order they are
    /// checked. All that need the statistics belong here, as the statistics are
    /// read only when there is one.
    private func activityLimits(for usageMode: UsageMode, controls: UsageControlSettings) -> [ActivityLimit] {
        let runs: [ActivityLimit?] = switch usageMode {
        case .subscription: [
            ActivityLimit(.runs, \.subscriptionFiveHourRuns, controls.subscriptionFiveHourRunLimit, .fiveHours),
            ActivityLimit(.runs, \.subscriptionDailyRuns, controls.subscriptionDailyRunLimit, .rolling24Hours),
            ActivityLimit(.runs, \.subscriptionSevenDayRuns, controls.subscriptionWeeklyRunLimit, .rollingSevenDays),
            ActivityLimit(.runs, \.subscriptionSessionRuns, controls.subscriptionSessionRunLimit, .currentSession)
        ]
        case .api: [
            ActivityLimit(.runs, \.apiDailyRuns, controls.apiDailyRunLimit, .rolling24Hours),
            ActivityLimit(.runs, \.apiSessionRuns, controls.apiSessionRunLimit, .currentSession)
        ]
        }
        // Tokens count in every usage mode, so one set of limits covers both.
        let tokens: [ActivityLimit?] = [
            ActivityLimit(.tokens, \.fiveHourTokens.totalTokens, controls.fiveHourTokenLimit, .fiveHours),
            ActivityLimit(.tokens, \.dailyTokens.totalTokens, controls.dailyTokenLimit, .rolling24Hours),
            ActivityLimit(.tokens, \.sevenDayTokens.totalTokens, controls.weeklyTokenLimit, .rollingSevenDays),
            ActivityLimit(.tokens, \.sessionTokens.totalTokens, controls.sessionTokenLimit, .currentSession)
        ]
        return (runs + tokens).compactMap { $0 }
    }

    private func enforce(_ limit: ActivityLimit, _ statistics: UsageStatisticsSnapshot) throws {
        let used = statistics[keyPath: limit.used]
        switch limit.unit {
        case .runs:
            try enforceRunLimit(used: used, limit: limit.limit, window: limit.window)
        case .tokens:
            guard used >= limit.limit else { return }
            throw UsageControlError.tokenLimitReached(window: limit.window, used: used, limit: limit.limit)
        }
    }

    private func enforceRunLimit(used: Int, limit: Int?, window: UsageLimitWindow) throws {
        guard let limit, used >= limit else { return }
        throw UsageControlError.runLimitReached(window: window, used: used, limit: limit)
    }

    /// The monthly cap comes from local controls; the built-in profile falls
    /// back to the historical cap, and other profiles must configure one.
    func apiSpendLimits(for profileID: UUID, controls: UsageControlSettings) throws -> APISpendLimits {
        let monthlyLimit = controls.apiMonthlyLimitUSD
            ?? (profileID == AccountProfile.defaultID(for: .claude) ? self.monthlyAPILimitUSD : nil)
        guard let monthlyLimit else { throw UsageControlError.apiMonthlyLimitRequired(profileID) }
        return APISpendLimits(
            monthlyUSD: monthlyLimit,
            dailyUSD: controls.apiDailyLimitUSD,
            sessionUSD: controls.apiSessionLimitUSD
        )
    }
}
