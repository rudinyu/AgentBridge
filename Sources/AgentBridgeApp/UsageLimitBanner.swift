import SwiftUI

/// Says that a session's or chat's account has used up its subscription limit and
/// offers what to do next. Every step is the user's: nothing here switches the
/// provider or runs again.
struct UsageLimitBanner: View {
    let model: AppModel
    let target: WorkNotificationTarget
    let notice: UsageLimitNotice
    /// Opens and shows the session's quick continue section; nil in a chat.
    var showQuickContinue: (() -> Void)?

    private var reminders: UsageLimitReminders { model.usageLimits.reminders }

    var body: some View {
        // Nothing else redraws the banner when the reset passes.
        TimelineView(.periodic(from: .now, by: 20)) { context in
            content(now: max(context.date, Date()))
        }
        // After the memory panel, which its button opens, and before everything else.
        .layoutPriority(1)
    }

    private func content(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(model.usageLimitTitle(notice), systemImage: notice.shouldHaveReset(at: now) ? "clock.badge.checkmark" : "hourglass")
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            // The smallest window has no room for every line, but the buttons stay in sight.
            ShrinkingScrollView(minHeight: 40) { details(now: now) }
            HStack(spacing: 8) {
                if let showQuickContinue {
                    Button("Continue in another provider…") { showQuickContinue() }
                }
                if reminders.scheduledDate(for: notice.profileID) != nil {
                    Button("Cancel reminder") { reminders.cancel(for: notice.profileID) }
                } else if let resetsAt = notice.limit.resetsAt, resetsAt > now {
                    Button("Remind me when it resets") {
                        Task { @MainActor in await model.setUsageLimitReminder(for: target, notice: notice) }
                    }
                    .disabled(reminders.isBeingSet(for: notice.profileID))
                }
                Spacer(minLength: 0)
                Button("Dismiss") { model.usageLimits.dismiss(target) }
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.localized("Usage limit notice"))
    }

    /// What the user has to know comes first, as the rest may need scrolling.
    private func details(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.usageLimitResetText(notice, now: now)).font(.caption)
            if let date = reminders.scheduledDate(for: notice.profileID) {
                Label(
                    model.localizedFormat("macOS will remind you at %@.", model.formattedDate(date, date: .abbreviated, time: .shortened)),
                    systemImage: "bell"
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            if reminders.isWaitingForPermission(for: notice.profileID) {
                Text("Waiting for your answer to the macOS notification permission request.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let problem = reminders.problems[notice.profileID] {
                Text(model.localized(problem))
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Which limit it is, such as one of a single model, is in the CLI's words.
            Text(verbatim: notice.limit.detail)
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(3).textSelection(.enabled)
            if showQuickContinue == nil {
                Text("To go on now, choose another provider or account at the top of this chat.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
