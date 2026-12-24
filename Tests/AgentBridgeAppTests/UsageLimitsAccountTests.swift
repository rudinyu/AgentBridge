import AgentBridgeCore
import XCTest
@testable import AgentBridgeApp

/// Usage limits and API numbers belong to the account they were read for. They
/// are never shown for, or saved to, another account.
@MainActor
final class UsageLimitsAccountTests: XCTestCase {
    private struct Fixture {
        let model: AppModel
        let service: BridgeService
        let a: AccountProfile
        let b: AccountProfile

        func stored(_ profile: AccountProfile) throws -> UsageControlSettings {
            try service.usageControlSettings(provider: profile.provider, profileID: profile.id)
        }

        func store(_ profile: AccountProfile, _ change: (inout UsageControlSettings) -> Void) throws {
            var settings = try stored(profile)
            change(&settings)
            try service.saveUsageControlSettings(settings, provider: profile.provider, profileID: profile.id)
        }

        func setReadable(_ readable: Bool, _ path: String = ".usage-controls.json") throws {
            let file = service.store.rootURL.appendingPathComponent(path)
            try FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0o000], ofItemAtPath: file.path)
        }
    }

    private static let notLoaded = "The limits of this account are not loaded, so nothing was saved. Try again once they load."

    /// Two accounts of the default provider, with `a` selected and limits stored for both.
    private func makeFixture(_ provider: AgentProvider = .codex, _ usageMode: UsageMode = .subscription) throws -> Fixture {
        let model = try makeTestAppModel()
        model.setupWizard.isPresented = false
        let service = try XCTUnwrap(model.service)
        var settings = try service.settings()
        settings.defaultProvider = provider
        settings.usageMode = usageMode
        try service.saveSettings(settings)
        let a = try service.createAccountProfile(name: "A", provider: provider, allowsSharedMemory: true)
        let b = try service.createAccountProfile(name: "B", provider: provider, allowsSharedMemory: true)
        try service.selectAccountProfile(id: a.id, provider: provider)
        let fixture = Fixture(model: model, service: service, a: a, b: b)
        try fixture.store(a) { settings in
            settings.subscriptionDailyRunLimit = 7
            settings.disableFutureAPI = true
            if provider == .claude { settings.apiMonthlyLimitUSD = 25; settings.apiDailyLimitUSD = 11 }
        }
        try fixture.store(b) { settings in
            settings.subscriptionDailyRunLimit = 50
            if provider == .claude { settings.apiMonthlyLimitUSD = 40 }
        }
        model.refresh()
        XCTAssertEqual(model.usage.usageControls.subscriptionDailyRunLimit, 7)
        XCTAssertNil(model.errorMessage)
        return fixture
    }

    /// Lets the main queue run what a permission answer put on it.
    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<500 where try !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(try condition())
    }

    private func addRuns(_ count: Int, to profile: AccountProfile, _ service: BridgeService) throws {
        let session = SessionRecord(
            provider: profile.provider,
            sourceRepositoryPath: "/tmp/usage-limits-repository",
            workspacePath: "/tmp/usage-limits-workspace",
            snapshotCommit: String(repeating: "a", count: 40),
            sourceWasDirty: false,
            accountProfileID: profile.id
        )
        try service.store.saveSession(session)
        for _ in 0..<count { try service.store.appendEvent(AuditEvent(sessionID: session.id, kind: "run.started", message: "run")) }
    }

    // MARK: Main window

    func testLimitsOfThePreviousAccountAreNeitherShownNorSavedAfterAFailedRead() throws {
        let fixture = try makeFixture()
        let model = fixture.model, usage = model.usage
        // Enough runs for an alert against A's limit of 7, but not against B's of 50.
        try addRuns(6, to: fixture.b, fixture.service)
        try fixture.setReadable(false)
        model.selectAccountProfile(fixture.b.id)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(usage.usageControlsAreLoaded)
        XCTAssertEqual(usage.usageControls, UsageControlSettings())
        XCTAssertEqual(usage.usageAlerts, [])

        // The file can be read again, but no refresh has read it yet.
        try fixture.setReadable(true)
        usage.updateUsageControls { $0.subscriptionDailyRunLimit = 3 }
        usage.apiDailyLimitInput = "5"
        usage.requestNotificationPermission = { _ in XCTFail("Permission was asked for limits that are not loaded.") }
        let changes: [() -> Void] = [
            { usage.saveUsageControlSettings() },
            { usage.setMacOSUsageNotificationsEnabled(true) },
            { usage.setMacOSUsageNotificationsEnabled(false) }
        ]
        for save in changes {
            save()
            XCTAssertEqual(usage.usageControlStatus, Self.notLoaded)
        }
        usage.refreshStatistics(service: fixture.service, force: true)
        var expected = UsageControlSettings()
        expected.subscriptionDailyRunLimit = 50
        XCTAssertEqual(try fixture.stored(fixture.b), expected)

        model.errorMessage = nil
        model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(usage.usageControlsAreLoaded)
        XCTAssertEqual(usage.usageControls, expected)
        XCTAssertEqual(usage.usageControlStatus, "")
        usage.updateUsageControls { $0.subscriptionDailyRunLimit = 60 }
        usage.saveUsageControlSettings()
        XCTAssertEqual(usage.usageControlStatus, "Local usage controls were saved.")
        XCTAssertEqual(try fixture.stored(fixture.b).subscriptionDailyRunLimit, 60)
        XCTAssertEqual(try fixture.stored(fixture.a).subscriptionDailyRunLimit, 7)
    }

    func testAnAccountSelectedElsewhereNeverGetsTheFormBeforeARefresh() throws {
        let fixture = try makeFixture()
        let usage = fixture.model.usage
        usage.saveUsageControlSettings()
        XCTAssertNotEqual(usage.usageControlStatus, "")
        fixture.model.selectedProfileIDs[.codex] = fixture.b.id
        XCTAssertFalse(usage.usageControlsAreLoaded)
        XCTAssertEqual(usage.usageControls, UsageControlSettings())
        XCTAssertEqual(usage.usageControlStatus, "", "The status is about the other account.")
        usage.saveUsageControlSettings()
        XCTAssertEqual(try fixture.stored(fixture.b).subscriptionDailyRunLimit, 50)
    }

    func testAnAlertUsesTheSavedLimitsAndSavesNoUnsavedEdit() throws {
        let fixture = try makeFixture()
        let model = fixture.model, usage = model.usage
        usage.updateUsageControls { settings in
            settings.subscriptionDailyRunLimit = 5
            settings.fiveHourTokenLimit = 99_000
        }
        usage.apiDailyLimitInput = "3"
        try addRuns(4, to: fixture.a, fixture.service)
        model.refresh(forceUsageStatistics: true)
        XCTAssertEqual(usage.usageAlerts.count, 1, "\(usage.usageAlerts)")
        let stored = try fixture.stored(fixture.a)
        XCTAssertEqual(stored.notifiedThresholds.count, 1)
        XCTAssertEqual(stored.subscriptionDailyRunLimit, 7)
        XCTAssertNil(stored.fiveHourTokenLimit)
        XCTAssertEqual(usage.usageControls.subscriptionDailyRunLimit, 5)
        XCTAssertEqual(usage.usageControls.fiveHourTokenLimit, 99_000)
        XCTAssertEqual(usage.apiDailyLimitInput, "3")

        // Saving the form keeps the note of the alert, so it is not sent again.
        usage.apiDailyLimitInput = ""
        usage.saveUsageControlSettings()
        let first = try XCTUnwrap(stored.notifiedThresholds.first)
        // Coding a date loses less than a microsecond; an alert noted again would be later.
        let kept = try XCTUnwrap(fixture.stored(fixture.a).notifiedThresholds[first.key])
        XCTAssertEqual(kept.timeIntervalSince(first.value), 0, accuracy: 0.00001)
        XCTAssertEqual(try fixture.stored(fixture.a).notifiedThresholds.count, 2, "The lower limit now saved reaches one more threshold.")
        XCTAssertEqual(try fixture.stored(fixture.a).fiveHourTokenLimit, 99_000)
    }

    func testTheNotificationChoiceSavesOnlyItselfAndGoesToItsOwnAccount() async throws {
        let fixture = try makeFixture()
        let model = fixture.model, usage = model.usage
        var answer: ((Bool, Error?) -> Void)?
        usage.requestNotificationPermission = { answer = $0 }
        usage.updateUsageControls { $0.subscriptionDailyRunLimit = 1_000 }
        usage.setMacOSUsageNotificationsEnabled(true)
        try XCTUnwrap(answer)(true, nil)
        try await waitUntil { try fixture.stored(fixture.a).macOSNotificationsEnabled }
        XCTAssertEqual(try fixture.stored(fixture.a).subscriptionDailyRunLimit, 7)
        XCTAssertTrue(usage.usageControls.macOSNotificationsEnabled)
        XCTAssertEqual(usage.usageControls.subscriptionDailyRunLimit, 1_000)
        usage.setMacOSUsageNotificationsEnabled(false)
        XCTAssertFalse(try fixture.stored(fixture.a).macOSNotificationsEnabled)
        XCTAssertEqual(try fixture.stored(fixture.a).subscriptionDailyRunLimit, 7)

        // Asked for A, and answered after B was selected.
        usage.setMacOSUsageNotificationsEnabled(true)
        model.selectAccountProfile(fixture.b.id)
        let form = usage.usageControls
        try XCTUnwrap(answer)(true, nil)
        try await waitUntil { try fixture.stored(fixture.a).macOSNotificationsEnabled }
        XCTAssertFalse(try fixture.stored(fixture.b).macOSNotificationsEnabled)
        XCTAssertEqual(usage.usageControls, form)
        XCTAssertEqual(usage.usageControlStatus, "")
    }

    // MARK: Claude API

    func testAnotherAccountsBudgetAndCallsAreNotShownAfterAFailedRead() throws {
        let fixture = try makeFixture(.claude, .api)
        let model = fixture.model, usage = model.usage
        func addReservedCall(_ profile: AccountProfile) throws -> SessionRecord {
            try addRuns(0, to: profile, fixture.service)
            let session = try XCTUnwrap(fixture.service.sessions().first { $0.accountProfileID == profile.id })
            let ledger = try APISpendLedger(rootURL: fixture.service.store.rootURL.appendingPathComponent("api-spend/\(profile.id.uuidString.lowercased())"))
            _ = try ledger.reserve(sessionID: session.id, requestedUSD: 2, explicitlyAuthorized: true, limits: APISpendLimits(monthlyUSD: profile.id == fixture.a.id ? 25 : 40))
            return session
        }
        let session = try addReservedCall(fixture.a)
        _ = try addReservedCall(fixture.b)
        model.selectedSessionID = session.id
        model.refresh(forceUsageStatistics: true)
        XCTAssertEqual(usage.budgetSnapshot?.monthlyLimitUSD, 25)
        XCTAssertNotNil(usage.apiCostSnapshot)
        XCTAssertEqual(usage.selectedAPIReconciliationCandidate?.session.id, session.id)

        let ledger = "api-spend/\(fixture.b.id.uuidString.lowercased())/api-spend-ledger.json"
        try fixture.setReadable(false, ledger)
        try fixture.service.selectAccountProfile(id: fixture.b.id, provider: .claude)
        model.refresh(forceUsageStatistics: true)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(usage.usageControlsAreLoaded)
        XCTAssertNil(usage.budgetSnapshot)
        XCTAssertFalse(usage.budgetWasRead, "This is not an account without a limit.")
        XCTAssertNil(usage.apiCostSnapshot)
        XCTAssertTrue(usage.apiReconciliationCandidates.isEmpty)
        XCTAssertNil(usage.apiReconciliationSessionID)

        try fixture.setReadable(true, ledger)
        model.refresh(forceUsageStatistics: true)
        XCTAssertEqual(usage.budgetSnapshot?.monthlyLimitUSD, 40)
        XCTAssertEqual(usage.apiReconciliationCandidates.count, 1)

        // The numbers of the same account stay after a failed read.
        try fixture.setReadable(false, ledger)
        model.refresh(forceUsageStatistics: true)
        XCTAssertEqual(usage.budgetSnapshot?.monthlyLimitUSD, 40)
        try fixture.setReadable(true, ledger)
    }

    func testAnAccountWithoutAMonthlyLimitIsToldApartFromAnUnreadBudget() throws {
        let fixture = try makeFixture(.claude, .api)
        let c = try fixture.service.createAccountProfile(name: "C", provider: .claude, allowsSharedMemory: true)
        fixture.model.refresh()
        fixture.model.selectAccountProfile(c.id)
        XCTAssertNil(fixture.model.usage.budgetSnapshot)
        XCTAssertTrue(fixture.model.usage.budgetWasRead)
    }

    // MARK: Setup

    func testSetupSavesNothingUntilTheLimitsOfItsAccountAreLoaded() throws {
        let fixture = try makeFixture()
        let model = fixture.model, wizard = model.setupWizard
        let savedStep = wizard.currentStep, savedProvider = wizard.provider
        defer {
            wizard.isPresented = false
            wizard.currentStep = savedStep
            wizard.provider = savedProvider
        }
        wizard.provider = .codex
        wizard.currentStep = .usage
        wizard.isPresented = true
        try fixture.setReadable(false)
        wizard.loadUsageControls()
        XCTAssertFalse(wizard.usageControlsAreLoaded)
        XCTAssertNotEqual(wizard.usageStatus, "")
        try fixture.setReadable(true)
        model.usage.requestNotificationPermission = { _ in XCTFail("Permission was asked for limits that are not loaded.") }
        wizard.updateUsageControls { $0.subscriptionDailyRunLimit = 1 }
        let changes: [() -> Void] = [{ wizard.saveUsageControls() }, { wizard.setNotificationsEnabled(true) }]
        for save in changes {
            save()
            XCTAssertEqual(wizard.usageStatus, model.localized(Self.notLoaded))
        }
        XCTAssertEqual(try fixture.stored(fixture.a).subscriptionDailyRunLimit, 7)

        // The next refresh loads them, and saving keeps what this step does not edit.
        model.refresh()
        XCTAssertEqual(wizard.usageControls.subscriptionDailyRunLimit, 7)
        try fixture.store(fixture.a) { $0.fiveHourTokenLimit = 500_000 }
        wizard.updateUsageControls { $0.subscriptionDailyRunLimit = 9 }
        wizard.saveUsageControls()
        let stored = try fixture.stored(fixture.a)
        XCTAssertEqual(stored.subscriptionDailyRunLimit, 9)
        XCTAssertEqual(stored.fiveHourTokenLimit, 500_000)
        XCTAssertTrue(stored.disableFutureAPI)
        XCTAssertEqual(model.usage.usageControls.subscriptionDailyRunLimit, 9)

        // The account changed since the load.
        model.selectedProfileIDs[.codex] = fixture.b.id
        XCTAssertEqual(wizard.usageControls, UsageControlSettings())
        wizard.saveUsageControls()
        XCTAssertEqual(try fixture.stored(fixture.b).subscriptionDailyRunLimit, 50)
    }

    func testTheMessagesAreTranslated() {
        for message in [
            Self.notLoaded,
            "The limits of this account could not be loaded, so they are not shown and cannot be changed. They appear here once they can be read.",
            "The local API budget of this account could not be read, so its limit and spending are not shown."
        ] {
            XCTAssertNotEqual(AppLocalization.display(message, language: .traditionalChinese), message)
        }
    }
}
