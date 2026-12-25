import AgentBridgeCore
import AppKit
import Darwin
import SwiftUI
import UserNotifications
import XCTest
@testable import AgentBridgeApp

@MainActor
final class UsageLimitModelTests: XCTestCase {
    private struct Timeout: Error {}
    private struct Refused: LocalizedError { var errorDescription: String? { "The center is closed." } }

    /// Stands in for the macOS notification center.
    private final class Center: @unchecked Sendable {
        private let lock = NSLock()
        private var _pending: [String: UsageLimitReminder] = [:]
        private var _added = 0
        private var _removed: [String] = []
        private var _asked = false
        var grants = true
        /// Whether macOS has yet to ask the user.
        var isUndecided = false
        var questionError: Error?
        var addError: Error?
        /// While set, the permission question stays open.
        var holdsQuestion = false
        /// While set, the reminders of an earlier launch are not read yet.
        var holdsPending = false
        var earlier: [UUID: UsageLimitReminders.Scheduled] = [:]

        private func locked<T>(_ body: () -> T) -> T { lock.withLock(body) }
        var pending: [String: UsageLimitReminder] { locked { _pending } }
        var added: Int { locked { _added } }
        var removed: [String] { locked { _removed } }
        var asked: Bool { locked { _asked } }

        var closures: UsageLimitReminderCenter {
            UsageLimitReminderCenter(
                permissionIsUndecided: { self.isUndecided },
                requestPermission: {
                    self.locked { self._asked = true }
                    while self.holdsQuestion { try await Task.sleep(nanoseconds: 1_000_000) }
                    if let error = self.questionError { throw error }
                    return self.grants
                },
                add: { reminder in
                    if let error = self.addError { throw error }
                    self.locked {
                        self._added += 1
                        self._pending[UsageLimitReminder.identifier(for: reminder.profileID)] = reminder
                    }
                },
                remove: { id in self.locked { self._pending[id] = nil; self._removed.append(id) } },
                pending: {
                    while self.holdsPending { try? await Task.sleep(nanoseconds: 1_000_000) }
                    return self.earlier
                }
            )
        }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while try !condition() {
            guard Date() < deadline else { throw Timeout() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func record(_ provider: AgentProvider = .codex, repo: String = "/tmp/secret-client/acme-app", profileID: UUID? = nil) -> SessionRecord {
        SessionRecord(
            provider: provider, sourceRepositoryPath: repo, workspacePath: "/tmp/ws-\(UUID().uuidString)",
            snapshotCommit: String(repeating: "a", count: 40), sourceWasDirty: false, accountProfileID: profileID
        )
    }

    private func limit(_ provider: AgentProvider = .codex, resetsIn seconds: TimeInterval? = 3_600) -> AgentBridgeError {
        .usageLimitReached(ProviderUsageLimit(
            provider: provider, detail: "You've hit your usage limit. user@example.com",
            resetsAt: seconds.map { Date().addingTimeInterval($0) }
        ))
    }

    private func makeModel(_ sessions: [SessionRecord], center: Center = Center()) throws -> AppModel {
        let model = try makeTestAppModel(sessions: sessions)
        model.usageLimits.reminders = UsageLimitReminders(center: center.closures)
        return model
    }

    private func remind(_ session: SessionRecord, in model: AppModel) async throws {
        let notice = try XCTUnwrap(model.usageLimits.notice(for: session))
        await model.setUsageLimitReminder(for: .session(session.id), notice: notice)
    }

    private let codexAccount = AccountProfile.defaultID(for: .codex)

    // MARK: Notices

    func testTheNoticeAndAlertBelongToTheSessionThatRan() throws {
        let ran = record(), other = record(repo: "/tmp/other")
        let model = try makeModel([ran, other])
        model.usageLimits.visibleTarget = .session(ran.id)
        model.reportRunFailure(of: ran, error: limit())
        XCTAssertNil(model.errorMessage, "The banner on screen already says it.")
        XCTAssertNotNil(model.usageLimits.notice(for: ran))
        XCTAssertNil(model.usageLimits.notice(for: other))

        model.usageLimits.visibleTarget = .session(other.id)
        model.reportRunFailure(of: ran, error: limit())
        let alert = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(alert.hasPrefix("acme-app: The Codex account"), alert)
        XCTAssertTrue(alert.contains("The limit resets at"), alert)
        XCTAssertEqual(model.sessionForTryAnotherModel?.id, ran.id, "Another model can still be chosen for that session.")

        // Any other failure is shown as before, wherever it happened.
        model.usageLimits.visibleTarget = .session(ran.id)
        let failure = AgentBridgeError.providerFailed(.codex, "CLI exit code 1.")
        model.reportRunFailure(of: ran, error: failure)
        XCTAssertEqual(model.errorMessage, failure.localizedDescription)
        XCTAssertNotNil(model.usageLimits.notice(for: ran))
    }

    func testABannerLeavesAnUnreadAlertAlone() throws {
        let ran = record(), other = record(repo: "/tmp/other")
        let model = try makeModel([ran, other])
        model.chats.createDiscussion(provider: .codex, profileID: codexAccount)
        let chat = try XCTUnwrap(model.chats.selectedDiscussion)
        let unread = AgentBridgeError.providerFailed(.codex, "CLI exit code 1.")
        model.reportRunFailure(of: other, error: unread)

        model.usageLimits.visibleTarget = .session(ran.id)
        model.reportRunFailure(of: ran, error: limit())
        XCTAssertNotNil(model.usageLimits.notice(for: ran))
        XCTAssertEqual(model.errorMessage, unread.localizedDescription)
        XCTAssertEqual(model.sessionForTryAnotherModel?.id, other.id, "The alert is still about the other session.")

        model.usageLimits.visibleTarget = .chat(chat.id)
        model.reportTurnFailure(of: chat, profileID: codexAccount, error: limit())
        XCTAssertNotNil(model.usageLimits.notice(for: chat))
        XCTAssertEqual(model.errorMessage, unread.localizedDescription)
    }

    // MARK: Windows

    /// A window as the app makes it, with a model of its own; never on screen.
    private func openWindow(_ model: AppModel) async throws -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 780), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MainWindowView(model: model, mainArea: .conversation))
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await waitUntil { model.usageLimits.visibleTarget != nil }
        return window
    }

    func testEachWindowKnowsOnlyWhatItShows() async throws {
        let ran = record(), other = record(repo: "/tmp/other")
        let first = try makeModel([ran, other]), second = try makeModel([ran, other])
        selectSession(ran.id, in: first)
        selectSession(other.id, in: second)
        let firstWindow = try await openWindow(first)
        let secondWindow = try await openWindow(second)
        defer { firstWindow.contentView = nil }

        // The window opened last does not count for the first one's banner.
        first.reportRunFailure(of: ran, error: limit())
        XCTAssertNil(first.errorMessage)
        second.reportRunFailure(of: ran, error: limit())
        XCTAssertNotNil(second.errorMessage)

        // Nor does it take the first one's away by closing.
        secondWindow.contentView = nil
        secondWindow.close()
        try await Task.sleep(nanoseconds: 200_000_000)
        first.reportRunFailure(of: ran, error: limit())
        XCTAssertNil(first.errorMessage)

        // On another screen there is no banner, so the alert is needed.
        first.openedFinishedWork = .autonomousRun(UUID())
        try await waitUntil { first.usageLimits.visibleTarget == nil }
        first.reportRunFailure(of: ran, error: limit())
        XCTAssertNotNil(first.errorMessage)
    }

    func testANoticeGoesWithSuccessDismissalAndRemoval() throws {
        let session = record(), neighbour = record(.claude)
        let model = try makeModel([session, neighbour])
        func fail() {
            _ = model.usageLimits.runFailed(.session(session.id), profileID: codexAccount, error: limit())
            _ = model.usageLimits.runFailed(.session(neighbour.id), profileID: AccountProfile.defaultID(for: .claude), error: limit(.claude))
        }
        fail()
        // A paid call says nothing about the subscription.
        model.noteRunSucceeded(session, usedSubscription: false)
        XCTAssertNotNil(model.usageLimits.notice(for: session))
        model.noteRunSucceeded(session)
        XCTAssertNil(model.usageLimits.notice(for: session))
        XCTAssertNotNil(model.usageLimits.notice(for: neighbour))
        fail()
        model.usageLimits.dismiss(.session(session.id))
        XCTAssertNil(model.usageLimits.notice(for: session))
        fail()
        model.forgetRemovedSession(session.id)
        XCTAssertNil(model.usageLimits.notice(for: session))
        XCTAssertNotNil(model.usageLimits.notice(for: neighbour))
    }

    func testAChatShowsTheLimitOnlyForTheAccountItUses() throws {
        let model = try makeModel([])
        model.chats.createDiscussion(provider: .codex, profileID: codexAccount)
        let chat = try XCTUnwrap(model.chats.selectedDiscussion)
        model.usageLimits.visibleTarget = .chat(chat.id)
        model.reportTurnFailure(of: chat, profileID: codexAccount, error: limit())
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.usageLimits.notice(for: chat))
        model.usageLimits.visibleTarget = nil
        model.reportTurnFailure(of: chat, profileID: codexAccount, error: limit())
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).hasPrefix("New conversation: "))

        model.chats.setDiscussionProvider(id: chat.id, provider: .claude)
        XCTAssertNil(model.usageLimits.notice(for: try XCTUnwrap(model.chats.selectedDiscussion)))
        model.chats.confirmDiscussionRemoval(chat)
        XCTAssertNil(model.usageLimits.notice(for: chat))
    }

    func testTheResetTextSaysWhatIsKnown() throws {
        let model = try makeModel([])
        let now = Date()
        func text(_ seconds: TimeInterval?) throws -> String {
            let notice = UsageLimitNotice(limit: try XCTUnwrap(limit(resetsIn: seconds).usageLimit), profileID: codexAccount)
            XCTAssertEqual(notice.shouldHaveReset(at: now), (seconds ?? 1) < 0)
            return model.usageLimitResetText(notice, now: now)
        }
        XCTAssertEqual(try text(nil), "The reset time was not reported.")
        XCTAssertTrue(try text(600).hasPrefix("The limit resets at "))
        XCTAssertTrue(try text(-60).hasSuffix("You can try again."))
    }

    // MARK: Reminders

    func testTwoSessionsOfOneAccountGiveOneReminder() async throws {
        let work = UUID()
        let a = record(), b = record(repo: "/tmp/b"), elsewhere = record(repo: "/tmp/c", profileID: work)
        let center = Center()
        let model = try makeModel([a, b, elsewhere], center: center)
        for session in [a, b, elsewhere] { model.reportRunFailure(of: session, error: limit()) }
        try await remind(a, in: model)
        XCTAssertNotNil(model.usageLimits.reminders.scheduledDate(for: codexAccount))
        XCTAssertNil(model.usageLimits.reminders.scheduledDate(for: work))
        try await remind(b, in: model)
        XCTAssertEqual(center.pending.count, 1)
        try await remind(elsewhere, in: model)
        XCTAssertEqual(center.pending.count, 2)

        // The reminder was last set from b. That a works does not mean b does: its
        // limit can be that of another model.
        model.noteRunSucceeded(a)
        XCTAssertNil(model.usageLimits.notice(for: a))
        XCTAssertNotNil(model.usageLimits.notice(for: b))
        XCTAssertEqual(center.pending.count, 2)
        XCTAssertNotNil(model.usageLimits.reminders.scheduledDate(for: codexAccount))
        model.noteRunSucceeded(b)
        XCTAssertEqual(Array(center.pending.keys), [UsageLimitReminder.identifier(for: work)])
        XCTAssertNil(model.usageLimits.reminders.scheduledDate(for: codexAccount))
        // Removing the session the reminder opens cancels it too.
        model.forgetRemovedSession(elsewhere.id)
        XCTAssertEqual(center.pending.count, 0)
    }

    func testDismissingKeepsTheReminderAndCancellingRemovesIt() async throws {
        let session = record(), center = Center()
        let model = try makeModel([session], center: center)
        model.reportRunFailure(of: session, error: limit())
        try await remind(session, in: model)
        model.usageLimits.dismiss(.session(session.id))
        XCTAssertEqual(center.pending.count, 1)
        model.usageLimits.reminders.cancel(for: codexAccount)
        XCTAssertEqual(center.pending.count, 0)
        XCTAssertNil(model.usageLimits.reminders.scheduledDate(for: codexAccount))
    }

    func testAReminderThatCouldNotBeSetIsNotShownAsSet() async throws {
        let session = record(), center = Center()
        let model = try makeModel([session], center: center)
        let reminders = model.usageLimits.reminders
        model.reportRunFailure(of: session, error: limit())
        center.grants = false
        try await remind(session, in: model)
        XCTAssertEqual(reminders.problems[codexAccount], UsageLimitReminders.refusedMessage)
        XCTAssertNil(reminders.scheduledDate(for: codexAccount))
        XCTAssertEqual(center.added, 0)

        center.grants = true
        center.addError = Refused()
        try await remind(session, in: model)
        XCTAssertEqual(reminders.problems[codexAccount], "The reminder could not be set: The center is closed.")
        XCTAssertNil(reminders.scheduledDate(for: codexAccount))

        center.addError = nil
        try await remind(session, in: model)
        XCTAssertNil(reminders.problems[codexAccount])
        XCTAssertNotNil(reminders.scheduledDate(for: codexAccount))
    }

    func testDeniedNotificationsAreARefusalAlsoWhenMacOSThrows() async throws {
        let denied = UNError(.notificationsNotAllowed), other = UNError(.notificationInvalidNoDate)
        for whileAsking in [true, false] {
            for error in [denied, other] {
                let session = record(), center = Center()
                if whileAsking { center.questionError = error } else { center.addError = error }
                let model = try makeModel([session], center: center)
                model.reportRunFailure(of: session, error: limit())
                try await remind(session, in: model)
                let reminders = model.usageLimits.reminders
                XCTAssertEqual(
                    reminders.problems[codexAccount],
                    error.code == denied.code ? UsageLimitReminders.refusedMessage : "The reminder could not be set: \(other.localizedDescription)",
                    "while asking: \(whileAsking)"
                )
                XCTAssertNil(reminders.scheduledDate(for: codexAccount))
                XCTAssertFalse(reminders.isWaitingForPermission(for: codexAccount))
            }
        }
    }

    func testNothingIsSetForAResetThatPassedOrIsNotKnown() async throws {
        let session = record(), center = Center()
        let model = try makeModel([session], center: center)
        for seconds in [-30, nil] as [TimeInterval?] {
            model.reportRunFailure(of: session, error: limit(resetsIn: seconds))
            try await remind(session, in: model)
        }
        XCTAssertEqual(center.added, 0)
        XCTAssertNil(model.usageLimits.reminders.scheduledDate(for: codexAccount))
    }

    func testWhatHappensToTheSessionWhileMacOSAsksIsHeeded() async throws {
        let session = record(), other = record(repo: "/tmp/b")
        let cases: [(String, Bool, @MainActor (AppModel) -> Void)] = [
            ("removed", false, { $0.forgetRemovedSession(session.id) }),
            ("succeeded", false, { $0.noteRunSucceeded(session) }),
            ("another succeeded", true, { $0.noteRunSucceeded(other) })
        ]
        for (name, isSet, event) in cases {
            let center = Center()
            let model = try makeModel([session, other], center: center)
            model.reportRunFailure(of: session, error: limit())
            center.holdsQuestion = true
            let setting = Task { try await self.remind(session, in: model) }
            try await waitUntil { center.asked }
            XCTAssertTrue(model.usageLimits.reminders.isBeingSet(for: codexAccount), name)
            event(model)
            center.holdsQuestion = false
            try await setting.value
            XCTAssertEqual(center.pending.count, isSet ? 1 : 0, name)
            XCTAssertFalse(model.usageLimits.reminders.isBeingSet(for: codexAccount), name)
            XCTAssertEqual(model.usageLimits.reminders.scheduledDate(for: codexAccount) != nil, isSet, name)
        }
    }

    func testTheBannerSaysItWaitsOnlyWhileMacOSAsks() async throws {
        for (undecided, grants) in [(true, true), (true, false), (false, true)] {
            let session = record(), center = Center()
            center.isUndecided = undecided
            center.grants = grants
            center.holdsQuestion = true
            let model = try makeModel([session], center: center)
            let reminders = model.usageLimits.reminders
            _ = model.usageLimits.runFailed(.session(session.id), profileID: codexAccount, error: limit())
            XCTAssertFalse(reminders.isWaitingForPermission(for: codexAccount))
            let setting = Task { try await remind(session, in: model) }
            try await waitUntil { center.asked }
            XCTAssertTrue(reminders.isBeingSet(for: codexAccount))
            XCTAssertEqual(reminders.isWaitingForPermission(for: codexAccount), undecided, "A decided permission asks nothing.")
            XCTAssertFalse(reminders.isWaitingForPermission(for: UUID()))
            center.holdsQuestion = false
            try await setting.value
            XCTAssertFalse(reminders.isWaitingForPermission(for: codexAccount))
            XCTAssertEqual(reminders.scheduledDate(for: codexAccount) != nil, grants)
        }
    }

    func testAReminderOfAnEarlierLaunchIsKnownAgain() async throws {
        let session = record(), center = Center()
        center.earlier = [codexAccount: .init(date: Date().addingTimeInterval(600), target: .session(session.id))]
        let reminders = UsageLimitReminders(center: center.closures)
        try await waitUntil { reminders.scheduledDate(for: codexAccount) != nil }
        reminders.cancel(opening: .session(session.id))
        XCTAssertNil(reminders.scheduledDate(for: codexAccount))
    }

    func testASuccessCancelsAnEarlierLaunchsReminderOnlyForItsOwnSession() async throws {
        let session = record(), other = record(repo: "/tmp/b")
        let id = UsageLimitReminder.identifier(for: codexAccount)
        for beforeLoading in [true, false] {
            for (succeeding, isKept) in [(other, true), (session, false)] {
                let center = Center()
                center.earlier = [codexAccount: .init(date: Date().addingTimeInterval(600), target: .session(session.id))]
                center.holdsPending = beforeLoading
                let model = try makeModel([session, other], center: center)
                let reminders = model.usageLimits.reminders
                if !beforeLoading { try await waitUntil { reminders.scheduledDate(for: codexAccount) != nil } }
                model.noteRunSucceeded(succeeding)
                center.holdsPending = false
                try await waitUntil { isKept ? reminders.scheduledDate(for: codexAccount) != nil : center.removed == [id] }
                XCTAssertEqual(center.removed, isKept ? [] : [id])
                XCTAssertEqual(reminders.scheduledDate(for: codexAccount) != nil, isKept)
            }
        }
    }

    func testAReminderCancelledBeforeItIsReadIsNotShownAsSet() async throws {
        let other = record(repo: "/tmp/b", profileID: UUID()), center = Center()
        center.earlier = [codexAccount: .init(date: Date().addingTimeInterval(600), target: .session(UUID()))]
        center.holdsPending = true
        let model = try makeModel([other], center: center)
        let reminders = model.usageLimits.reminders
        reminders.cancel(for: codexAccount)
        XCTAssertEqual(center.removed, [UsageLimitReminder.identifier(for: codexAccount)])
        center.holdsPending = false
        // Setting one for another account waits for the read to end.
        model.reportRunFailure(of: other, error: limit())
        try await remind(other, in: model)
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertNil(reminders.scheduledDate(for: codexAccount))
    }

    func testCancellingOrSettingBeforeTheEarlierRemindersAreReadIsNotUndone() async throws {
        let session = record(), center = Center()
        let earlier = Date().addingTimeInterval(600)
        center.earlier = [codexAccount: .init(date: earlier, target: .session(UUID()))]
        center.holdsPending = true
        let model = try makeModel([session], center: center)
        let reminders = model.usageLimits.reminders
        reminders.cancel(for: codexAccount)
        model.reportRunFailure(of: session, error: limit())
        let setting = Task { try await self.remind(session, in: model) }
        try await waitUntil { reminders.isBeingSet(for: codexAccount) }
        XCTAssertFalse(center.asked)
        center.holdsPending = false
        try await setting.value
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(reminders.scheduledDate(for: codexAccount)), earlier)
    }

    func testTheNotificationNamesOnlyTheProviderAndFolder() throws {
        let session = record(), chatID = UUID()
        let notice = UsageLimitNotice(limit: try XCTUnwrap(limit().usageLimit), profileID: codexAccount)
        let date = Date().addingTimeInterval(60)
        func make(_ target: WorkNotificationTarget, _ path: String?, _ language: AppLanguage) -> UsageLimitReminder {
            .make(for: notice, resetsAt: date, target: target, repositoryPath: path, language: language)
        }
        let english = make(.session(session.id), session.sourceRepositoryPath, .english)
        XCTAssertEqual(english.title, "Codex usage limit should have reset")
        XCTAssertEqual(english.body, "You can try again in acme-app.")
        XCTAssertEqual(make(.chat(chatID), nil, .english).body, "You can try again in your chat.")
        let chinese = make(.session(session.id), session.sourceRepositoryPath, .traditionalChinese)
        XCTAssertNotEqual(chinese.title, english.title)
        for reminder in [english, chinese] {
            for leak in ["secret-client", "example.com", "hit your", "login"] {
                XCTAssertFalse((reminder.title + reminder.body).contains(leak), leak)
            }
        }
        for target in [WorkNotificationTarget.session(session.id), .chat(chatID)] {
            XCTAssertEqual(target.userInfo.count, 1)
            XCTAssertEqual(WorkNotificationTarget(userInfo: target.userInfo), target)
        }
    }

    func testOnlyAReminderShowsWhileTheAppIsInFront() {
        XCTAssertEqual(
            WorkNotificationDelegate.foregroundPresentation(forIdentifier: UsageLimitReminder.identifier(for: codexAccount)),
            [.banner, .list, .sound]
        )
        // Finished work and usage alerts use a bare UUID.
        XCTAssertEqual(WorkNotificationDelegate.foregroundPresentation(forIdentifier: UUID().uuidString), [])
    }

    func testAClickOnAChatReminderOpensTheChat() throws {
        let model = try makeModel([record()])
        model.chats.createDiscussion(provider: .codex, profileID: codexAccount)
        let id = try XCTUnwrap(model.chats.selectedDiscussionID)
        model.chats.selectedDiscussionID = nil
        XCTAssertFalse(model.openFinishedWork(.chat(UUID())))
        XCTAssertTrue(model.openFinishedWork(.chat(id)))
        XCTAssertEqual(model.chats.selectedDiscussionID, id)
    }

    // MARK: Whole runs

    /// Runs, change runs, plan drafts and chat turns against a stand-in `codex`
    /// that is out of usage until `works` exists.
    func testEveryKindOfRunSetsAndClearsTheNotice() async throws {
        let center = Center()
        let model = try makeModel([], center: center)
        let service = try XCTUnwrap(model.service)
        model.changes.drafts.saveDelayNanoseconds = 0
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("UsageLimitModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        try Data("original\n".utf8).write(to: source.appendingPathComponent("source.txt"))
        try runFixtureGit(["init", "-q", source.path])
        try runFixtureGit(["-C", source.path, "add", "source.txt"])
        try runFixtureGit(["-C", source.path, "commit", "-q", "-m", "initial"])
        let codex = service.store.rootURL.appendingPathComponent("codex")
        let works = service.store.rootURL.appendingPathComponent("works")
        try Data(#"""
        #!/bin/sh
        if [ "$*" = "login status" ]; then echo 'Logged in using ChatGPT'; exit 0; fi
        cat > /dev/null
        if [ ! -e '\#(works.path)' ]; then
          echo '{"type":"turn.failed","error":{"message":"You’ve hit your usage limit. Try again later."}}'
          exit 1
        fi
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"{\"title\":\"T\",\"summary\":\"S\",\"steps\":[\"One\"]}"}}'
        echo '{"type":"turn.completed"}'
        """#.utf8).write(to: codex)
        XCTAssertEqual(chmod(codex.path, 0o700), 0)
        var settings = try service.settings()
        settings.codexBinaryPath = codex.path
        settings.usageMode = .subscription
        try service.saveSettings(settings)
        let readOnly = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .readOnly)
        let changes = try await service.createSession(sourcePath: source.path, provider: .codex, accessMode: .isolatedChanges)

        let runs: [(String, SessionRecord, SessionRecord, @MainActor () -> Void)] = [
            ("run", readOnly, changes, { model.runPrompt() }),
            ("change run", changes, readOnly, { model.runApprovedChanges() }),
            ("plan draft", changes, readOnly, { model.draftChangePlan() })
        ]
        for (name, session, other, start) in runs {
            for succeeds in [false, true] {
                if succeeds { try Data().write(to: works) }
                // Loading a diff holds the session's run lease.
                try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
                // An approval is used up by the run, also by one that fails.
                let plan = try service.createChangePlan(sessionID: changes.id, title: "Update", summary: "Edit it.", steps: ["Edit."])
                _ = try service.approveChangePlan(sessionID: changes.id, planID: plan.id, reviewedDigest: plan.reviewDigest)
                model.refresh()
                selectSession(session.id, in: model)
                try await waitUntil { model.changeDiffLoadsInFlight.isEmpty }
                let draft = model.changes.drafts.draft(for: session.id)
                draft.runRequest = "Do it"
                draft.requestText = "Do it"
                start()
                XCTAssertTrue(model.isRunning, "\(name): \(model.errorMessage ?? "")")
                // Another session is selected by the time the run ends.
                selectSession(other.id, in: model)
                model.usageLimits.visibleTarget = .session(other.id)
                try await waitUntil { !model.isRunning }
                XCTAssertEqual(model.usageLimits.notice(for: session) == nil, succeeds, name)
                XCTAssertNil(model.usageLimits.notice(for: other), name)
                XCTAssertEqual(model.errorMessage?.hasPrefix(source.lastPathComponent + ": "), succeeds ? nil : true, "\(name): \(model.errorMessage ?? "")")
            }
            try FileManager.default.removeItem(at: works)
        }
        let events = try service.events(sessionID: changes.id).map(\.message)
        XCTAssertTrue(events.contains("codex run failed: the subscription usage limit was reached. The CLI reported: You’ve hit your usage limit. Try again later."))

        model.chats.createDiscussion(provider: .codex, profileID: codexAccount)
        let chat = try XCTUnwrap(model.chats.selectedDiscussion)
        for succeeds in [false, true] {
            if succeeds { try Data().write(to: works) }
            var finished: Bool?
            model.chats.sendDiscussionMessage(id: chat.id, prompt: "Hello", isShareable: false) { finished = $0 }
            try await waitUntil { finished != nil }
            XCTAssertEqual(finished, succeeds)
            XCTAssertEqual(model.usageLimits.notice(for: chat) == nil, succeeds)
            XCTAssertEqual(model.errorMessage?.hasPrefix("Hello: The Codex account"), succeeds ? nil : true)
            try await waitUntil { !model.chats.hasActiveDiscussionOperation }
        }
        XCTAssertFalse(center.asked, "Nothing asks for permission unless the user wants a reminder.")
    }
}
