import AgentBridgeCore
import SwiftUI

/// Reads a GitHub issue, to edit and add to the "What should change?" text.
struct IssueImportSheet: View {
    let model: AppModel

    private var issues: IssueImportModel { model.changes.issues }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import GitHub Issue").font(.title3.weight(.semibold))
            HStack {
                TextField("Issue number or address", text: Bindable(issues).query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { issues.read() }
                Button("Read Issue") { issues.read() }
                    .disabled(!issues.canRead)
            }
            .disabled(issues.isLoading)
            Toggle("Include comments", isOn: Bindable(issues).includesComments)
                .font(.caption)
                .disabled(issues.isLoading)
            note("Reads the issue once with your GitHub CLI sign-in. A number means an issue of this session's repository. Nothing on GitHub is changed.")
            if issues.isLoading {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Reading the issue…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = issues.error {
                Text(model.localized(error))
                    .font(.caption).foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let issue = issues.issue { review(issue) }
            Spacer(minLength: 0)
            HStack {
                if let issue = issues.issue {
                    Button("Open in Browser") { model.changes.openPullRequestInBrowser(issue.reference.url) }
                }
                Spacer()
                Button("Cancel") { issues.isShowing = false }
                    .keyboardShortcut(.cancelAction)
                Button("Add to Change Request") { issues.add() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!issues.canAdd)
            }
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 520)
    }

    @ViewBuilder
    private func review(_ issue: GitHubIssue) -> some View {
        Divider()
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: issue.reference.text).font(.caption.weight(.semibold)).textSelection(.enabled)
            Text(model.localized(state(of: issue))).font(.caption).foregroundStyle(.secondary)
            if !issue.author.isEmpty {
                Text(model.localizedFormat("Opened by %@", issue.author)).font(.caption).foregroundStyle(.secondary)
            }
        }
        if !issue.labels.isEmpty {
            Text(model.localizedFormat("Labels: %@", issue.labels.joined(separator: ", ")))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !issue.isInSessionRepository {
            Label(
                issue.sessionRepository.map {
                    model.localizedFormat("This issue is in %@, not in this session's repository %@.", issue.reference.repositoryName, $0)
                } ?? model.localizedFormat("This issue is in %@. This session's repository has no remote on GitHub.", issue.reference.repositoryName),
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.callout.weight(.semibold)).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
        note("This text was written by other people. Check it before you add it, and remove what does not matter.")
        if issue.textWasShortened {
            note("Part of the text is left out here because it is long. Open the issue in the browser to read all of it.", isWarning: true)
        }
        if issue.leftOutCommentCount > 0 {
            Text(model.localizedFormat("%@ earlier comments are left out.", String(issue.leftOutCommentCount)))
                .font(.caption2).foregroundStyle(.secondary)
        }
        TextField("Issue title", text: Bindable(issues).title)
            .textFieldStyle(.roundedBorder)
        TextEditor(text: Bindable(issues).text)
            .font(.system(.caption, design: .monospaced))
            .frame(minHeight: 200)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            .accessibilityLabel(model.localized("Issue text"))
        let bytes = issues.requestBytesWithIssue
        let limit = BridgeService.maximumChangePlanRequestBytes
        Text(model.localizedFormat("The change request with this issue: %@ of %@ bytes", String(bytes), String(limit)))
            .font(.caption.monospacedDigit())
            .foregroundStyle(bytes > limit ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        if bytes > limit {
            Text(model.localizedFormat("This is %@ bytes too long to add. Shorten the issue here, or the text already in “What should change?”.", String(bytes - limit)))
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        note("Adding only fills “What should change?”. Nothing is sent, and the plan still needs your review and approval.")
    }

    private func state(of issue: GitHubIssue) -> String {
        switch issue.state {
        case .open: "Open issue"
        case .closed: "Closed issue"
        case .unknown: "Unknown state"
        }
    }

    private func note(_ text: String, isWarning: Bool = false) -> some View {
        Text(model.localized(text))
            .font(.caption2)
            .foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}
