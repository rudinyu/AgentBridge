import AgentBridgeCore
import SwiftUI

/// The CI results of the pull request the session opened, below its address.
struct PullRequestChecksSection: View {
    let model: AppModel
    let session: SessionRecord

    private var checks: PullRequestChecksModel { model.changes.checks }

    var body: some View {
        let results = checks.results(for: session)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(results?.report == nil ? "Check CI Results" : "Check Again") { checks.check(sessionID: session.id) }
                    .disabled(results?.isLoading == true)
                if results?.isLoading == true {
                    ProgressView().controlSize(.small)
                    Text("Reading CI results…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Reads them from GitHub once with the GitHub CLI. Nothing is run or changed.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let error = results?.error {
                Text(model.localized(error))
                    .font(.caption).foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let report = results?.report { content(report) }
            if let notice = results?.notice {
                Label(model.localized(PullRequestPresentation.message(for: notice)), systemImage: "checkmark.circle")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func content(_ report: PullRequestChecksReport) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(model.localized(report.summary.message)).font(.caption.weight(.semibold))
            Text(model.localizedFormat("Read at %@", model.formattedDate(report.readAt, date: .abbreviated, time: .standard)))
                .font(.caption2).foregroundStyle(.secondary)
        }
        ForEach(PullRequestPresentation.notes(for: report), id: \.self) { note in
            Text(model.localized(note))
                .font(.caption2).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(Array(report.checks.enumerated()), id: \.offset) { row($0.element) }
        if report.totalCheckCount > report.checks.count {
            Text(model.localizedFormat("Showing %@ of %@ checks, failures first.", String(report.checks.count), String(report.totalCheckCount)))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func row(_ check: PullRequestCheck) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label(model.localized(PullRequestPresentation.title(of: check.bucket)), systemImage: PullRequestPresentation.symbol(of: check.bucket))
                .foregroundStyle(color(of: check.bucket))
                .frame(width: 110, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: check.name).textSelection(.enabled)
                let origin = [check.workflow, check.event].filter { !$0.isEmpty }.joined(separator: " · ")
                if !origin.isEmpty { Text(verbatim: origin).font(.caption2).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            if check.offersLog {
                Button("Show Failing Log…") { checks.showLog(of: check, sessionID: session.id) }
                    .accessibilityLabel(model.localizedFormat("Show the failing log of %@", check.name))
            } else if let link = check.link {
                Button("Open in Browser") { model.changes.openPullRequestInBrowser(link) }
                    .help(link)
                    .accessibilityLabel(model.localizedFormat("Open %@ in the browser", check.name))
            }
        }
        .font(.caption)
        .controlSize(.small)
    }

    private func color(of bucket: PullRequestCheckBucket) -> AnyShapeStyle {
        switch bucket {
        case .fail: AnyShapeStyle(.red)
        case .cancel, .unknown: AnyShapeStyle(.orange)
        case .pass: AnyShapeStyle(.green)
        case .pending, .skipping: AnyShapeStyle(.secondary)
        }
    }
}

/// A failed check's log, to edit and add to the "What should change?" text.
struct PullRequestCheckLogSheet: View {
    let model: AppModel

    private var checks: PullRequestChecksModel { model.changes.checks }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Failing CI Log").font(.title3.weight(.semibold))
            if let failedLog = checks.failedLog {
                Text(verbatim: [failedLog.check.name, failedLog.check.workflow].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption.weight(.semibold))
                    .textSelection(.enabled)
                if failedLog.isLoading {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Reading the log…").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let error = failedLog.error {
                    Text(model.localized(error))
                        .font(.caption).foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let log = failedLog.log {
                    editor(log)
                }
                Spacer(minLength: 0)
                HStack {
                    if let link = failedLog.check.link {
                        Button("Open in Browser") { model.changes.openPullRequestInBrowser(link) }
                    }
                    Spacer()
                    Button("Cancel") { checks.isShowingLog = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Add to Change Request") { checks.addLogToRequest() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!checks.canAddLog)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 480)
    }

    @ViewBuilder
    private func editor(_ log: PullRequestCheckLog) -> some View {
        note("This text comes from CI and may contain text written by other people. Check it for secrets before you add it, and remove what does not matter.")
        if log.endIsMissing {
            note("The log was too long to read to its end, so its last part is missing here.", isWarning: true)
        }
        if log.leftOutLineCount > 0 {
            Text(model.localizedFormat("%@ lines of the log are left out. Open the check in the browser to read all of it.", String(log.leftOutLineCount)))
                .font(.caption2).foregroundStyle(.secondary)
        }
        TextEditor(text: Bindable(checks).logText)
            .font(.system(.caption, design: .monospaced))
            .frame(minHeight: 220)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            .accessibilityLabel(model.localized("Failing CI Log"))
        let bytes = checks.requestBytesWithLog
        let limit = BridgeService.maximumChangePlanRequestBytes
        Text(model.localizedFormat("The change request with this log: %@ of %@ bytes", String(bytes), String(limit)))
            .font(.caption.monospacedDigit())
            .foregroundStyle(bytes > limit ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        if bytes > limit {
            Text(model.localizedFormat("This is %@ bytes too long to add. Shorten the log here, or the text already in “What should change?”.", String(bytes - limit)))
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.changes.isDraftingSelectedPlan {
            note("A plan is being drafted. You can add the log when that is done.", isWarning: true)
        }
        note("Adding only fills “What should change?”. Nothing is sent, and the plan still needs your review and approval.")
    }

    private func note(_ text: String, isWarning: Bool = false) -> some View {
        Text(model.localized(text))
            .font(.caption2)
            .foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}
