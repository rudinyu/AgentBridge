import Darwin
import XCTest
@testable import AgentBridgeCore

final class ProviderUsageLimitTests: XCTestCase {
    private let taipei = TimeZone(identifier: "Asia/Taipei")!
    private let newYork = TimeZone(identifier: "America/New_York")!

    private func date(_ text: String, _ zone: TimeZone) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)!
    }

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func codexFailure(_ message: String) -> String {
        [json(["type": "error", "message": message]), json(["type": "turn.failed", "error": ["message": message]])].joined(separator: "\n")
    }

    private func claudeFailure(_ message: String) -> String {
        json(["type": "result", "subtype": "success", "is_error": true, "result": message, "api_error_status": 429])
    }

    private func rateLimitEvent(_ status: String, resetsAt: Any) -> String {
        json(["type": "rate_limit_event", "rate_limit_info": ["status": status, "resetsAt": resetsAt]])
    }

    private func detect(_ provider: AgentProvider, _ output: String, stderr: String = "", now: Date = Date()) -> ProviderUsageLimit? {
        UsageLimitDetector.detect(provider: provider, standardOutput: Data(output.utf8), standardError: Data(stderr.utf8), now: now, timeZone: taipei)
    }

    // MARK: Messages

    func testUsageLimitMessagesOfBothCLIsAreRecognized() {
        for apostrophe in ["'", "’"] {
            for rest in ["usage limit.", "usage limit. Try again at 3:45 PM.", "usage limit for GPT-6-Codex. Try again later.",
                         "usage limit. Upgrade to Pro (https://example.invalid/pro), or try again at Dec 25th, 2026 3:45 PM."] {
                let message = "You\(apostrophe)ve hit your \(rest)"
                XCTAssertEqual(detect(.codex, codexFailure(message))?.detail, message)
            }
            for rest in ["session limit · resets 3:45pm", "weekly limit · resets Mon 12:00am", "Opus limit · resets 3:45pm",
                         "Sonnet limit · resets 3:45pm (Asia/Taipei)", "limit", "usage limit"] {
                let message = "You\(apostrophe)ve hit your \(rest)"
                XCTAssertEqual(detect(.claude, claudeFailure(message))?.detail, message)
            }
        }
    }

    func testOtherFailuresAreNotUsageLimits() {
        for message in [
            "Quota exceeded. Check your plan and billing details.",
            "Selected model is at capacity. Please try a different model.",
            "rate limit exceeded: too many requests",
            "exceeded retry limit, last status: 429 Too Many Requests",
            "Your workspace is out of credits. Add credits to continue.",
            "You hit your spend cap. Try again at 3:45 PM.",
            "Your workspace has reached its spend limit.",
            "To use Codex with your ChatGPT plan, upgrade to Plus.",
            "The user asked: You've hit your usage limit. Try again at 3:45 PM."
        ] { XCTAssertNil(detect(.codex, codexFailure(message)), message) }
        for message in [
            "You've hit your monthly spend limit · resets Jan 1",
            "You've hit your individual spend limit",
            "You've hit your team's shared budget",
            "You've hit your channel's monthly spend limit",
            "API Error: Server is temporarily limiting requests (not your usage limit)",
            "API Error: Request rejected (429) · You've hit your limit",
            "Credit balance is too low",
            "API Error: 529 Overloaded",
            "You've used 85% of your session limit · resets 3:45pm"
        ] { XCTAssertNil(detect(.claude, claudeFailure(message)), message) }
        XCTAssertNil(detect(.local, codexFailure("You've hit your usage limit.")))
    }

    func testOnlyTheFinalErrorOfTheRunCounts() {
        let limit = "You've hit your usage limit. Try again at 3:45 PM."
        let quoted = json(["type": "item.completed", "item": ["type": "agent_message", "text": limit]])
        XCTAssertNil(detect(.codex, quoted))
        XCTAssertNil(detect(.codex, quoted + "\n" + codexFailure("stream disconnected")))
        XCTAssertNil(detect(.codex, codexFailure(limit) + "\n" + codexFailure("stream disconnected")))
        let claudeText = json(["type": "assistant", "message": ["content": [["type": "text", "text": "You've hit your limit"]]]])
        XCTAssertNil(detect(.claude, claudeText))
        XCTAssertNil(detect(.claude, claudeText + "\n" + json(["type": "result", "subtype": "success", "is_error": false, "result": "You've hit your limit"])))
    }

    func testErrorOutputCountsOnlyWithoutAnErrorEventAndOnlyFromItsStart() {
        for prefix in ["", "Error: ", "ERROR: "] {
            let found = detect(.codex, "", stderr: "warning: x\n\(prefix)You’ve hit your usage limit. Try again later.\n\n")
            XCTAssertEqual(found?.detail, "You’ve hit your usage limit. Try again later.")
            XCTAssertNil(found?.resetsAt)
        }
        XCTAssertNil(detect(.codex, "", stderr: "tool said: You've hit your usage limit."))
        XCTAssertNil(detect(.codex, "", stderr: "You've hit your usage limit.\nanother problem"))
        XCTAssertNil(detect(.codex, codexFailure("stream disconnected"), stderr: "You've hit your usage limit."))
    }

    func testTheDetailIsRedactedAndBounded() throws {
        let secret = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"
        let detail = try XCTUnwrap(detect(.codex, codexFailure("You've hit your usage limit. \(secret) \(String(repeating: "x", count: 2_000)) Try again at 3:45 PM.")))
        XCTAssertFalse(detail.detail.contains(secret))
        XCTAssertEqual(detail.detail.count, 501)
        // The time is read before the text is shortened.
        XCTAssertNotNil(detail.resetsAt)
        let message = AgentBridgeError.usageLimitReached(detail).localizedDescription
        XCTAssertTrue(message.hasPrefix("codex run failed: the subscription usage limit was reached. The CLI reported: You've hit your usage limit."), message)
    }

    // MARK: Rate limit events

    func testARejectedEventGivesTheTimeInSecondsOrMilliseconds() {
        let now = date("2026-12-25 12:00:00", taipei)
        let reset = now.addingTimeInterval(5_025)
        let message = claudeFailure("You've hit your session limit · resets 1:23pm")
        for value in [reset.timeIntervalSince1970, reset.timeIntervalSince1970 * 1_000] {
            XCTAssertEqual(detect(.claude, rateLimitEvent("rejected", resetsAt: value) + "\n" + message, now: now)?.resetsAt, reset)
        }
        // The text is used when the event did not reject, or its time cannot be right.
        let fromText = date("2026-12-25 13:23:00", taipei)
        for event in [
            rateLimitEvent("allowed_warning", resetsAt: reset.timeIntervalSince1970),
            rateLimitEvent("rejected", resetsAt: now.addingTimeInterval(-600).timeIntervalSince1970),
            rateLimitEvent("rejected", resetsAt: now.addingTimeInterval(36 * 86_400).timeIntervalSince1970),
            rateLimitEvent("rejected", resetsAt: true), rateLimitEvent("rejected", resetsAt: "soon"), rateLimitEvent("rejected", resetsAt: 1e300)
        ] { XCTAssertEqual(detect(.claude, event + "\n" + message, now: now)?.resetsAt, fromText, event) }
    }

    func testAnEventAloneDoesNotMakeAFailureAUsageLimit() {
        let reset = Date().addingTimeInterval(600).timeIntervalSince1970
        for status in ["allowed", "allowed_warning", "rejected"] {
            let event = rateLimitEvent(status, resetsAt: reset)
            XCTAssertNil(detect(.claude, event))
            XCTAssertNil(detect(.claude, event + "\n" + claudeFailure("API Error: 529 Overloaded")))
        }
    }

    // MARK: Reset times

    private func assertReset(_ text: String, now: String, _ expected: String?, zone: TimeZone? = nil, line: UInt = #line) {
        let zone = zone ?? taipei
        XCTAssertEqual(
            UsageLimitDetector.resetTime(in: "You've hit your usage limit. " + text, now: date(now, zone), timeZone: zone),
            expected.map { date($0, zone) },
            text, line: line
        )
    }

    func testATimeAloneIsItsNextOccurrence() {
        assertReset("Try again at 3:45 PM.", now: "2026-12-25 12:00:00", "2026-12-25 15:45:00")
        assertReset("Upgrade, or try again at 3:45 PM.", now: "2026-12-25 12:00:00", "2026-12-25 15:45:00")
        assertReset("Try again at 3:45\u{202F}PM.", now: "2026-12-25 12:00:00", "2026-12-25 15:45:00")
        assertReset("· resets 3pm", now: "2026-12-25 12:00:00", "2026-12-25 15:00:00")
        assertReset("· resets 3:45pm", now: "2026-12-25 16:00:00", "2026-12-26 15:45:00")
        assertReset("· resets 12:00am", now: "2026-12-31 23:30:00", "2027-01-01 00:00:00")
        assertReset("· resets 12:30pm", now: "2026-12-25 12:00:00", "2026-12-25 12:30:00")
    }

    func testAResetThatJustPassedIsNotMovedToTheNextDay() {
        assertReset("· resets 3:45pm", now: "2026-12-25 15:45:30", "2026-12-25 15:45:00")
        assertReset("· resets 11:59pm", now: "2026-12-26 00:00:30", "2026-12-25 23:59:00")
        assertReset("· resets 3:45pm", now: "2026-12-25 15:47:30", "2026-12-26 15:45:00")
        assertReset("Try again at Dec 25th, 2026 3:45 PM.", now: "2026-12-25 15:46:00", "2026-12-25 15:45:00")
    }

    func testAWeekdayIsTheNextSuchDay() {
        // 2026-12-25 is a Friday.
        assertReset("· resets Mon 12:00am", now: "2026-12-25 12:00:00", "2026-12-28 00:00:00")
        assertReset("· resets Fri 3pm", now: "2026-12-25 12:00:00", "2026-12-25 15:00:00")
        assertReset("· resets Fri 11am", now: "2026-12-25 12:00:00", "2027-01-01 11:00:00")
    }

    func testAFullDateIsTakenAsGiven() {
        assertReset("Try again at Dec 26th, 2026 3:45 PM.", now: "2026-12-25 12:00:00", "2026-12-26 15:45:00")
        assertReset("Try again at Jan 1st, 2027 12:05 AM.", now: "2026-12-25 12:00:00", "2027-01-01 00:05:00")
        assertReset("Try again at Jan 2nd, 2027 1:00 AM.", now: "2026-12-25 12:00:00", "2027-01-02 01:00:00")
        assertReset("· resets Jan 3, 3pm", now: "2026-12-25 12:00:00", "2027-01-03 15:00:00")
        // Past, too far ahead, or no such day.
        assertReset("Try again at Dec 24th, 2026 3:45 PM.", now: "2026-12-25 12:00:00", nil)
        assertReset("Try again at Feb 25th, 2027 3:45 PM.", now: "2026-12-25 12:00:00", nil)
        assertReset("Try again at Feb 30th, 2027 3:45 PM.", now: "2027-02-20 12:00:00", nil)
    }

    func testANamedZoneIsUsedAndAnUnknownOneIsNotGuessed() {
        let now = date("2026-12-25 12:00:00", newYork)
        func reset(_ text: String) -> Date? { UsageLimitDetector.resetTime(in: text, now: now, timeZone: newYork) }
        XCTAssertEqual(reset("resets 3:45am (Asia/Taipei)"), date("2026-12-26 03:45:00", taipei))
        XCTAssertEqual(reset("resets Mon 12:00am (Asia/Taipei)"), date("2026-12-28 00:00:00", taipei))
        XCTAssertNil(reset("resets 3:45am (Nowhere/City)"))
    }

    func testClockChanges() {
        // The clocks go from 2:00 to 3:00 on 2027-03-14 and from 2:00 back to 1:00 on 2026-11-01.
        assertReset("Try again at 9:00 AM.", now: "2027-03-13 22:00:00", "2027-03-14 09:00:00", zone: newYork)
        assertReset("Try again at 2:30 AM.", now: "2027-03-13 22:00:00", "2027-03-14 03:00:00", zone: newYork)
        let secondHalfPastOne = date("2026-11-01 00:00:00", newYork).addingTimeInterval(2.5 * 3_600)
        XCTAssertEqual(
            UsageLimitDetector.resetTime(in: "resets 1:30am", now: secondHalfPastOne.addingTimeInterval(-1_800), timeZone: newYork),
            secondHalfPastOne
        )
    }

    func testATimeThatCannotBeReadIsUnknown() {
        for text in ["Try again later.", "Try again at 25:00 PM.", "Try again at 3:75 PM.", "Try again at 15:45.", "· resets soon",
                     "· resets 3:45pm tomorrow", "· resets in 3 hours", "Try again at .", ""] {
            assertReset(text, now: "2026-12-25 12:00:00", nil)
        }
    }

    // MARK: Runs

    private func makeCLI(output: String, exitCode: Int) throws -> (directory: URL, executable: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentbridge-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let answer = root.appendingPathComponent("answer")
        try Data((output + "\n").utf8).write(to: answer)
        let executable = root.appendingPathComponent("cli")
        try Data("#!/bin/sh\n/bin/cat > /dev/null\n/bin/cat '\(answer.path)'\nexit \(exitCode)\n".utf8).write(to: executable)
        XCTAssertEqual(chmod(executable.path, 0o700), 0)
        return (root, executable)
    }

    private enum Run: CaseIterable { case readOnly, discussion, changes, paidAPI }

    /// The error of one adapter run against a CLI that prints `output`, or nil.
    private func failure(_ run: Run, _ provider: AgentProvider, output: String, exitCode: Int) async throws -> AgentBridgeError? {
        let cli = try makeCLI(output: output, exitCode: exitCode)
        let session = SessionRecord(provider: provider, sourceRepositoryPath: cli.directory.path, workspacePath: cli.directory.path, snapshotCommit: String(repeating: "a", count: 40), sourceWasDirty: false)
        let adapter = ProviderAdapter()
        let environment = ["PATH": "/usr/bin:/bin"]
        do {
            switch run {
            case .readOnly, .paidAPI:
                _ = try await adapter.runReadOnly(
                    provider: provider, session: session, prompt: "x", executableURL: cli.executable, environment: environment,
                    cancellationRequestURL: nil, apiBudgetUSD: run == .paidAPI ? 1 : nil, stateless: true
                )
            case .discussion:
                _ = try await adapter.runDiscussion(
                    provider: provider, discussionWorkspaceURL: cli.directory, prompt: "x", executableURL: cli.executable,
                    environment: environment, cancellationRequestURL: nil
                )
            case .changes:
                _ = try await adapter.runChanges(
                    provider: provider, session: session, prompt: "x", executableURL: cli.executable, environment: environment,
                    cancellationRequestURL: nil
                )
            }
            return nil
        } catch let error as AgentBridgeError {
            return error
        }
    }

    func testEveryKindOfSubscriptionRunReportsTheLimit() async throws {
        let codex = "You’ve hit your usage limit. Try again later."
        let claude = "You've hit your weekly limit · resets Mon 12:00am"
        for run in [Run.readOnly, .discussion, .changes] {
            // Claude can mark only its result as an error and exit with 0.
            for exitCode in [0, 1] {
                let codexError = try await failure(run, .codex, output: codexFailure(codex), exitCode: exitCode)
                XCTAssertEqual(codexError?.usageLimit, ProviderUsageLimit(provider: .codex, detail: codex, resetsAt: nil), "\(run) \(exitCode)")
                let claudeError = try await failure(run, .claude, output: claudeFailure(claude), exitCode: exitCode)
                XCTAssertEqual(claudeError?.usageLimit?.detail, claude, "\(run) \(exitCode)")
                XCTAssertNotNil(claudeError?.usageLimit?.resetsAt, "\(run) \(exitCode)")
            }
        }
    }

    func testOtherOutcomesOfARunAreUnchanged() async throws {
        let overloaded = try await failure(.readOnly, .claude, output: claudeFailure("API Error: 529 Overloaded"), exitCode: 1)
        XCTAssertEqual(overloaded, .providerFailed(.claude, "CLI exit code 1. The CLI reported: API Error: 529 Overloaded"))
        let sessionError = try await failure(.readOnly, .claude, output: claudeFailure("API Error: 529 Overloaded"), exitCode: 0)
        XCTAssertEqual(sessionError, .providerFailed(.claude, "The service reported a session error."))
        // A successful answer that quotes a limit is an answer.
        let answer = [
            json(["type": "item.completed", "item": ["type": "agent_message", "text": "You've hit your usage limit."]]), json(["type": "turn.completed"])
        ].joined(separator: "\n")
        let success = try await failure(.readOnly, .codex, output: answer, exitCode: 0)
        XCTAssertNil(success)
    }

    func testAPaidAPICallKeepsItsError() async throws {
        let message = "You've hit your limit · resets 3:45pm"
        let nonZero = try await failure(.paidAPI, .claude, output: claudeFailure(message), exitCode: 1)
        XCTAssertEqual(nonZero, .providerFailed(.claude, "CLI exit code 1. The CLI reported: \(message)"))
        let zero = try await failure(.paidAPI, .claude, output: claudeFailure(message), exitCode: 0)
        XCTAssertEqual(zero, .providerFailed(.claude, "The service reported a session error."))
    }
}
