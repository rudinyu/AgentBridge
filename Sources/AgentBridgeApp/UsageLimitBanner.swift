import SwiftUI

/// Says that a session's or chat's account has used up its subscription limit and
/// offers what to do next. Every step is the user's: nothing here switches the
/// provider, and the request is sent again only after a click, once.
struct UsageLimitBanner: View {
    let model: AppModel
    let target: WorkNotificationTarget
    let notice: UsageLimitNotice
    /// Opens and shows the session's quick continue section; nil in a chat.
    var showQuickContinue: (() -> Void)?

    private var reminders: UsageLimitReminders { model.usageLimits.reminders }
    private var continuations: UsageLimitContinuationModel { model.usageLimits.continuations }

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
            if let date = continuations.offeredDate(for: target, notice: notice, now: now) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button(model.localizedFormat("Continue automatically at %@", model.formattedDate(date, date: .abbreviated, time: .shortened))) {
                        continuations.schedule(target, notice: notice)
                    }
                    .controlSize(.small)
                    Text("Sends this request once more after the reset, only while this window stays open.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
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

/// A request waiting to be sent once more, or why it was not. Apart from the
/// notice, so that dismissing that never hides something that will be sent.
struct UsageLimitContinuationNote: View {
    let model: AppModel
    let target: WorkNotificationTarget

    private var continuations: UsageLimitContinuationModel { model.usageLimits.continuations }

    var body: some View {
        if let pending = continuations.pending[target] {
            row(systemImage: "clock.arrow.circlepath") {
                VStack(alignment: .leading, spacing: 2) {
                    Text(pending.isInLine
                        ? model.localized("Waiting for another request of the same account to finish, then this one is sent.")
                        : model.localizedFormat("This request is sent once more at %@.", model.formattedDate(pending.date, date: .abbreviated, time: .shortened)))
                        .font(.callout.weight(.semibold))
                    Text("Works only while this window stays open; quitting AgentBridge cancels it. If the Mac is asleep then, it is sent soon after it wakes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } button: {
                Button("Cancel sending") { continuations.cancelByUser(target) }
            }
        } else if let reason = continuations.cancellations[target] {
            row(systemImage: "clock.badge.xmark") {
                Text(model.continuationCancellationText(reason)).font(.callout)
            } button: {
                Button("Dismiss") { continuations.dismissCancellation(target) }
            }
        }
    }

    private func row(systemImage: String, @ViewBuilder text: () -> some View, @ViewBuilder button: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage).accessibilityHidden(true)
            text().fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            button().controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .layoutPriority(1)
    }
}
