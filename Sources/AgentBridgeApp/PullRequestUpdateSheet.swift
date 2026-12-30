import AgentBridgeCore
import SwiftUI

/// Confirms, then runs, the commit of the newly verified changes on the open pull
/// request's branch and its push.
struct PullRequestUpdateSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var update: PullRequestUpdateModel { model.changes.update }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Update Pull Request")
                .font(.title3.weight(.semibold))
            if let preview = update.state?.preview {
                content(preview)
            } else if update.state?.isLoading == true {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking the pull request, the remote branch and the apply worktree…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = update.state?.error {
                VStack(alignment: .leading, spacing: 4) {
                    if let step = update.state?.failedStep {
                        Text(model.localizedFormat("Failed at: %@", model.localized(PullRequestPresentation.title(of: step))))
                            .font(.caption.weight(.semibold))
                    }
                    Text(model.localized(error))
                        .font(.caption)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(update.state?.isDone == true ? "Close" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(update.state?.isRunning == true)
                if update.state?.isDone != true {
                    Button(model.localized(PullRequestPresentation.updateButtonTitle(preview: update.state?.preview, failedStep: update.state?.failedStep))) { update.start() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!update.canStart)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 600, idealWidth: 680, minHeight: 380)
    }

    private func content(_ preview: PullRequestUpdatePreview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(model.localizedFormat("Pull request: %@", preview.pullRequestURL)).font(.caption.monospaced()).textSelection(.enabled)
                    Button("Open in Browser") { model.changes.openPullRequestInBrowser(preview.pullRequestURL) }
                }
                Text(model.localizedFormat("Branch: %@", preview.branchName)).font(.caption.monospaced()).textSelection(.enabled)
                Text(model.localizedFormat("Remote: %@", "\(preview.remote.name) · \(preview.remote.pushURL)")).font(.caption.monospaced()).textSelection(.enabled)
                Text(model.localizedFormat("Files changed since the last pushed commit %@:", String(preview.pushedCommit.prefix(12))))
                    .font(.caption.weight(.semibold))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(preview.changedFiles, id: \.path) { file in
                            HStack(spacing: 6) {
                                Text(model.localized(PullRequestPresentation.title(of: file.status))).foregroundStyle(.secondary)
                                Text(verbatim: file.path).textSelection(.enabled)
                            }
                            .font(.caption.monospaced())
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                if let commit = preview.existingCommit {
                    Text(model.localizedFormat("These changes are already committed as %@. Only the push is left.", String(commit.prefix(12))))
                        .font(.caption)
                } else {
                    Text("Commit message").font(.caption.weight(.semibold))
                    TextEditor(text: Bindable(update).commitMessage)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 70, maxHeight: 120)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                        .disabled(update.state?.isRunning == true || update.state?.isDone == true)
                }
                Text(model.localizedFormat(
                    "This adds one commit to the pull request's branch and pushes it to %@ without force. Your code leaves this Mac. Nothing is merged.",
                    preview.remote.pushURL
                ))
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                PullRequestStepList(model: model, states: PullRequestPresentation.updateStepStates(
                    preview: preview, running: update.state?.runningStep, failed: update.state?.failedStep, isDone: update.state?.isDone == true
                ))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The steps of opening or updating a pull request with how far each one is.
struct PullRequestStepList: View {
    let model: AppModel
    let states: [(step: PullRequestStep, state: PullRequestPresentation.StepState)]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(states, id: \.step) { item in
                HStack(spacing: 6) {
                    switch item.state {
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .running: ProgressView().controlSize(.small)
                    case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                    case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
                    }
                    Text(model.localized(PullRequestPresentation.title(of: item.step))).font(.caption)
                }
            }
        }
    }
}
