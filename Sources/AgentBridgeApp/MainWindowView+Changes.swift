import AppKit
import AgentBridgeCore
import SwiftUI

extension MainWindowView {
    func changeWorkflowPanel(_ session: SessionRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                GroupBox("Isolated changes · review before writing") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(session.provider == .local
                            ? "This session writes only in its isolated workspace. Local receives the approved plan, your request, and files you select; it has no tools. Review and verify every result."
                            : "This session writes only inside its isolated workspace. Each change run requires an editable plan, an explicit approval, and official CLI subscription mode. The source repository is not changed by the run.")
                            .font(.caption).foregroundStyle(.secondary)
                        changePlanDraftRequest(session)
                        Group {
                            TextField("Plan title", text: Bindable(model.changes).changePlanTitle)
                            TextField("Plan summary", text: Bindable(model.changes).changePlanSummary, axis: .vertical)
                                .lineLimit(2...4)
                            Text("Plan steps · one step per line")
                                .font(.caption.weight(.semibold))
                            TextEditor(text: Bindable(model.changes).changePlanStepsText)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minHeight: 70, maxHeight: 130)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                        }
                        // The draft fills these fields, so they wait until it is done.
                        .disabled(model.changes.isDraftingSelectedPlan)
                        if session.provider != .local {
                            Toggle("Include shared memory in the change run", isOn: Bindable(model.changes).changePlanIncludesSharedMemory)
                                .font(.caption)
                            Text("Off by default. Earlier runs write shared memory, and its folder can be synced, so a run that edits files sees it only when you include it. Approval covers the memory as it is then; if it changes, approve again.")
                                .font(.caption2).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Button("Save plan for review") { model.changes.saveChangePlan() }
                                .disabled(model.sessionIsInUse(session.id))
                            if let plan = session.changePlan {
                                Text("Plan digest · \(plan.reviewDigest.prefix(16))")
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                                Spacer()
                                if !model.changes.selectedChangePlanDraftMatchesSaved {
                                    Label("Unsaved plan edits. Save changes before review or approval.", systemImage: "pencil.line")
                                        .font(.caption).foregroundStyle(.orange)
                                } else if model.changes.selectedChangePlanIsApproved {
                                    Label(model.localized("value.approved"), systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(.green)
                                } else {
                                    Button("Approve this displayed plan") { model.changes.approveChangePlan() }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(model.sessionIsInUse(session.id))
                                }
                            }
                        }
                        if session.changePlan != nil,
                           model.changes.selectedChangePlanDraftMatchesSaved,
                           !model.changes.selectedChangePlanIsApproved {
                            Text("The saved plan is pending approval. Editing and saving it again clears any earlier approval.")
                                .font(.caption2).foregroundStyle(.orange)
                        }
                        runImagesNotice(session)
                    }
                }

                if session.provider == .local {
                    localChangeInputPanel(session)
                } else {
                    GroupBox("Run request") {
                        VStack(alignment: .leading, spacing: 8) {
                            runRequestEditor(session)
                            HStack {
                                Button("Run approved changes") { model.runApprovedChanges() }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.isSwitchingTarget || !model.canStartAnotherRun || !model.changes.drafts.draft(for: session.id).hasRunRequest || session.changePlan == nil || !model.changes.selectedChangePlanDraftMatchesSaved || !model.changes.selectedChangePlanIsApproved || model.settings.usageMode != .subscription)
                                if model.selectedSessionIsRunning { Button("Cancel this session") { model.cancelSession(session.id) } }
                                Spacer()
                            }
                        }
                    }
                }

                verificationPanel(session)
                if session.provider == .local, let result = model.changes[session.id].localChangeResult {
                    GroupBox("Local model change summary") {
                        Text(result.summary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                changeDiffPanel(session)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Asks the model for a plan that fills the fields below; saving stays the user's step.
    func changePlanDraftRequest(_ session: SessionRecord) -> some View {
        let draft = model.changes.drafts.draft(for: session.id)
        return VStack(alignment: .leading, spacing: 6) {
            ProjectRequestEditor(
                model: model,
                sessionID: session.id,
                field: .plan,
                placeholder: model.localized("What should change?"),
                // A long request scrolls, so that Draft plan stays in sight below it.
                heights: 32...80,
                isLocked: model.changes.isDraftingSelectedPlan
            )
            // A new field per session, so an unfinished input-method
            // composition cannot land in another session's request.
            .id(session.id)
            Text("Type @ to name a project file. Paste, drop or attach images.")
                .font(.caption2).foregroundStyle(.secondary)
            Text("Unsent text and comments are kept on this Mac, separately for each session, until you clear them or remove the session.")
                .font(.caption2).foregroundStyle(.secondary)
            ReviewDraftStorageNotice(model: model, draft: draft)
                .id(session.id)
            HStack {
                Button("Import GitHub Issue…") { model.changes.issues.begin(sessionID: session.id) }
                    .disabled(model.changes.isDraftingSelectedPlan)
                Text("Reads one issue with the GitHub CLI when you ask, and shows it before anything is added.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Draft plan") { model.changes.requestChangePlanDraft() }
                    .disabled(model.isSwitchingTarget || !model.canStartAnotherRun || draft.requestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (session.provider != .local && model.settings.usageMode != .subscription))
                if model.changes.isDraftingSelectedPlan {
                    ProgressView().controlSize(.small)
                    Text("Drafting…").font(.caption).foregroundStyle(.secondary)
                    Button("Cancel drafting") { model.cancelSession(session.id) }
                }
                Text("Sends one real read-only request to this session's provider. The draft is not saved, approved or run.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: Bindable(model.changes.issues).isShowing) {
            IssueImportSheet(model: model)
                .environment(\.locale, model.appLanguage.locale)
        }
        .alert(
            model.localized("Replace the plan fields with the draft?"),
            isPresented: Bindable(model.changes).confirmReplacingPlanFields
        ) {
            Button(model.localized("Replace"), role: .destructive) { model.changes.confirmReplacingPlanFieldsWithDraft() }
            Button(model.localized("Cancel"), role: .cancel) { model.changes.cancelReplacingPlanFields() }
        } message: {
            Text(model.localized("The title, summary and steps already have text. The draft replaces them; nothing is saved until you save the plan."))
        }
    }

    /// The change run's request, for Codex, Claude and Local alike.
    func runRequestEditor(_ session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProjectRequestEditor(
                model: model,
                sessionID: session.id,
                field: .run,
                placeholder: model.localized("Describe the change to run (type @ to name a project file)"),
                heights: 70...120,
                isLocked: false
            )
            .id(session.id)
            unreviewedHandoffNotice(model.changes.drafts.draft(for: session.id))
        }
    }

    /// Beside the approval: what goes with the run besides the plan and its text.
    @ViewBuilder
    func runImagesNotice(_ session: SessionRecord) -> some View {
        let count = model.changes.drafts.draft(for: session.id).runImages.count
        if count > 0 {
            Label(
                model.localizedFormat("Images attached to the run request: %@. They go along with the change run, which starts only after you approve the plan and run it. You can remove them there.", String(count)),
                systemImage: "photo"
            )
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    func localChangeInputPanel(_ session: SessionRecord) -> some View {
        GroupBox("Selected files for Local model") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Choose regular UTF-8 workspace files to send in full. Tracked and non-ignored untracked paths are listed; no files are sent until you select them.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Search workspace files", text: Bindable(model.changes).localFileSearchText)
                if model.changes.isLoadingLocalFileCandidates {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading workspace files…").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let error = model.changes.localFileCandidatesError {
                    HStack(alignment: .firstTextBaseline) {
                        Text(model.localized(error)).font(.caption).foregroundStyle(.orange)
                        Button("Retry file list") { model.changes.reloadLocalFileCandidates() }
                            .font(.caption)
                            .disabled(model.selectedSessionIsRunning)
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.changes.filteredLocalFileCandidates) { candidate in
                            Toggle(isOn: Binding(
                                get: { model.changes.selectedLocalPaths.contains(candidate.path) },
                                set: { selected in
                                    if selected { model.changes.selectedLocalPaths.insert(candidate.path) }
                                    else { model.changes.selectedLocalPaths.remove(candidate.path) }
                                }
                            )) {
                                HStack {
                                    Text(candidate.path).font(.system(.caption, design: .monospaced))
                                    Spacer()
                                    Text(candidate.byteCount.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? model.localized("Unavailable"))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .disabled(!candidate.isSelectable || model.selectedSessionIsRunning)
                        }
                    }
                }
                .frame(minHeight: 80, maxHeight: 180)
                Text("New file paths · one relative path per line")
                    .font(.caption.weight(.semibold))
                TextEditor(text: Bindable(model.changes).localNewFilePathsText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 38, maxHeight: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                if model.changes.localPreviewIsPaused {
                    Text("Preview is paused while the session is running.")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let error = model.changes.localChangePreviewError {
                    Text(model.localized(error)).font(.caption).foregroundStyle(.orange)
                } else if model.changes.localChangePreview == nil {
                    Text("Approve the current plan and select files to preview the Local input budget.")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let preview = model.changes.localChangePreview {
                    localChangeBudgetLines(preview, canSelectBatch: !model.selectedSessionIsRunning)
                    let named = preview.files.map(\.path).filter { !model.changes.selectedLocalPaths.contains($0) }
                    if !named.isEmpty {
                        Text(model.localizedFormat("Also sent, and may be changed, because the request names them with @: %@", named.joined(separator: ", ")))
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                runRequestEditor(session)
                    .onChange(of: model.changes.drafts.draft(for: session.id).runRequest) { _, _ in model.changes.refreshLocalPreviews() }
                HStack {
                    Button("Generate changes with Local model") { model.runApprovedChanges() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isSwitchingTarget || !model.canStartAnotherRun || !model.changes.drafts.draft(for: session.id).hasRunRequest || (model.changes.localChangePreview?.files.isEmpty != false && model.changes.localNewFilePaths.isEmpty) || !model.changes.selectedChangePlanDraftMatchesSaved || !model.changes.selectedChangePlanIsApproved || model.changes.localChangePreview?.fitsAllBudgets != true)
                    if model.selectedSessionIsRunning { Button("Cancel") { model.cancelSession(session.id) } }
                    if model.changes.isLoadingLocalChangePreview { ProgressView().controlSize(.small) }
                    Spacer()
                }
            }
        }
        .onChange(of: model.changes.selectedLocalPaths) { _, _ in model.changes.refreshLocalPreviews() }
        .onChange(of: model.changes.localNewFilePathsText) { _, _ in model.changes.refreshLocalPreviews() }
        .onChange(of: model.changes.localFixNote) { _, _ in model.changes.refreshLocalPreviews() }
    }

    /// Input and output-reserve accounting for a Local run or fix preview.
    @ViewBuilder
    func localChangeBudgetLines(_ preview: LocalChangeInputPreview, canSelectBatch: Bool = false) -> some View {
        Text(model.localizedFormat("Input: %@ / %@ bytes", String(preview.totalInputBytes), String(preview.budgetBytes)))
            .font(.caption.monospacedDigit())
        if preview.overBudgetBytes > 0 {
            Text(model.localizedFormat("Over budget by %@ bytes", String(preview.overBudgetBytes)))
                .font(.caption).foregroundStyle(.orange)
        }
        Text(model.localizedFormat("Output reserve: up to %@ / %@ bytes", String(preview.estimatedOutputBytes), String(preview.outputBudgetBytes)))
            .font(.caption.monospacedDigit())
        if preview.overOutputBudgetBytes > 0 {
            Text(model.localizedFormat("The output reserve is short by %@ bytes for returning the selected files in full. Select fewer or smaller files, or raise the output reserve.", String(preview.overOutputBudgetBytes)))
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !preview.suggestedBatches.isEmpty {
            Text(model.localizedFormat("Suggested split: %@ runs that each fit. Run them one at a time; each run needs the plan approved again.", String(preview.suggestedBatches.count)))
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(preview.suggestedBatches.enumerated()), id: \.offset) { index, batch in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(model.localizedFormat("Run %@:", String(index + 1)))
                        .font(.caption.monospacedDigit())
                    Text(batch.joined(separator: ", "))
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if canSelectBatch {
                        Button(model.localized("Select these files")) {
                            model.changes.selectedLocalPaths = Set(batch)
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        if !preview.filesTooLargeAlone.isEmpty {
            Text(model.localizedFormat("Too large to send even on their own (raise the context window or output reserve, or leave them out): %@", preview.filesTooLargeAlone.joined(separator: ", ")))
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func verificationPanel(_ session: SessionRecord) -> some View {
        GroupBox("Verification") {
            VStack(alignment: .leading, spacing: 8) {
                Text("The default runs the workspace’s .codex/ci.sh only after you select the button. A custom executable and its separate argv entries run only after you select the explicit approval button; no shell command string is constructed.")
                    .font(.caption2).foregroundStyle(.secondary)
                HStack {
                    Button("Run .codex/ci.sh") { model.runVerification() }
                        .disabled(!model.canStartAnotherRun || model.isSwitchingTarget || model.changes.changeDiff(for: session.id)?.files.isEmpty != false)
                    if model.selectedSessionIsRunning { Button("Cancel verification") { model.cancelSession(session.id) } }
                    if model.changes.verifiedCurrentDiff {
                        Label("Current diff verified", systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(.green)
                    } else {
                        Label("Verification must pass for this exact diff", systemImage: "exclamationmark.shield").font(.caption).foregroundStyle(.orange)
                    }
                }
                DisclosureGroup("Use an approved custom verifier") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TextField("Absolute executable path", text: Bindable(model.changes)[session.id].customVerifierPath)
                                .id(session.id)
                            Button("Choose…") { model.changes.chooseCustomVerifier(for: session.id) }
                        }
                        Text("Arguments · one argv item per line; spaces stay inside that argument")
                            .font(.caption2).foregroundStyle(.secondary)
                        TextEditor(text: Bindable(model.changes)[session.id].customVerifierArgumentsText)
                            .id(session.id)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 45, maxHeight: 85)
                        Button("Approve and run this executable with these arguments") { model.runVerification(custom: true) }
                            .disabled(model.changes[session.id].customVerifierPath.isEmpty || !model.canStartAnotherRun || model.changes.changeDiff(for: session.id)?.files.isEmpty != false)
                    }
                    .padding(.top, 4)
                }
                if let result = model.changes[session.id].verificationResult {
                    HStack(spacing: 10) {
                        Text("Exit: \(result.exitCode.map(String.init) ?? model.localized("value.notReported"))")
                        Text("Duration: \(String(format: "%.3f", result.durationSeconds))s")
                        Text(model.localized(result.succeeded ? "CLI reported success" : (result.skippedReason ?? (result.wasCancelled ? "Cancelled" : "Not successful"))))
                    }
                    .font(.caption.monospacedDigit())
                    if !result.standardOutput.isEmpty {
                        Text("Standard output").font(.caption.weight(.semibold))
                        Text(result.standardOutput).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !result.standardError.isEmpty {
                        Text("Standard error").font(.caption.weight(.semibold))
                        Text(result.standardError).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if session.provider == .local, !result.succeeded, !result.wasCancelled, result.skippedReason == nil {
                        TextField("Optional note for the Local fix", text: Bindable(model.changes).localFixNote, axis: .vertical)
                            .lineLimit(1...3)
                        Button("Fix with Local model") { model.fixLocalChanges() }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.isSwitchingTarget || !model.canStartAnotherRun || !model.changes.selectedChangePlanIsApproved || model.changes.localFixPreview?.fitsAllBudgets != true)
                        if model.changes.isLoadingLocalFixPreview {
                            ProgressView().controlSize(.small)
                        }
                        if model.changes.localPreviewIsPaused {
                            Text("Preview is paused while the session is running.")
                                .font(.caption2).foregroundStyle(.secondary)
                        } else if let error = model.changes.localFixPreviewError {
                            Text(model.localized(error)).font(.caption).foregroundStyle(.orange)
                        } else if let preview = model.changes.localFixPreview {
                            localChangeBudgetLines(preview)
                            if !preview.skippedChangedPaths.isEmpty {
                                Text(model.localizedFormat("Changed files left out of this fix (binary, over 256 KiB, ignored or not selectable; the model cannot change them this round): %@", preview.skippedChangedPaths.joined(separator: ", ")))
                                .font(.caption).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Text("Approve the current plan, choose any additional files above, then review and verify the result again.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if !result.succeeded, !result.wasCancelled, result.skippedReason == nil, model.localHelper.allows(.explainFailure) {
                        failureExplanation(session, result: result)
                    }
                }
            }
        }
    }

    /// The local model's explanation of a failed verification, shown here and never saved.
    func failureExplanation(_ session: SessionRecord, result: VerificationResult) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            LocalHelperRunButton(model: model, task: .explainFailure, title: "Explain this failure") {
                model.localHelper.explainFailure(session: session, result: result)
            }
            LocalHelperPreviewDisclosure(model: model, task: .explainFailure, session: session)
                .id(session.id)
            LocalHelperNotes(model: model, task: .explainFailure, sessionID: session.id)
            if let explanation = model.localHelper.explanation(for: session, result: result) {
                Text(model.localized("The local model's explanation. It may be wrong, and it is not saved."))
                    .font(.caption.weight(.semibold))
                Text(explanation)
                    .font(.caption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                Button(model.localized("Use as change request")) { model.localHelper.useExplanationAsChangeRequest() }
                    .help(model.localized("Copies the explanation into the change request field used by Draft plan. Nothing is sent."))
            }
        }
        .alert(
            model.localized("Replace the change request with the explanation?"),
            isPresented: Bindable(model.localHelper).confirmReplacingChangeRequest
        ) {
            Button(model.localized("Replace"), role: .destructive) { model.localHelper.copyExplanationIntoChangeRequest() }
            Button(model.localized("Cancel"), role: .cancel) { model.localHelper.cancelReplacingChangeRequest() }
        } message: {
            Text(model.localized("The change request field already has text. Nothing is sent until you choose Draft plan."))
        }
    }

    /// The local model's summary of the diff and things to check: an opinion, never saved.
    func changeSummary(_ session: SessionRecord, diff: WorkspaceChangeDiff) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            LocalHelperRunButton(model: model, task: .changeSummary, title: "Summarize with local model") {
                model.localHelper.summarizeChanges(session: session, diff: diff)
            }
            LocalHelperPreviewDisclosure(model: model, task: .changeSummary, session: session)
                .id(session.id)
            LocalHelperNotes(model: model, task: .changeSummary, sessionID: session.id)
            if let summary = model.localHelper.summary(for: session, diff: diff) {
                Label(model.localized("The local model's opinion. It is not a substitute for verification or your own review, and it is not saved."), systemImage: "exclamationmark.bubble")
                    .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Text(summary)
                    .font(.caption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    func changeDiffPanel(_ session: SessionRecord) -> some View {
        let shownDiff = model.changes.changeDiff(for: session.id)
        let isInUse = model.sessionIsInUse(session.id)
        let draft = model.changes.drafts.draft(for: session.id)
        let review = shownDiff.map { model.changes.drafts.review(of: draft, in: $0) }
        let collapsed = Set(model.changes.collapsedDiffPaths(for: session.id))
        return GroupBox("Full file diff") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if let shownDiff {
                        Text(model.localizedFormat("%@ changed files", String(shownDiff.files.count)))
                            .font(.caption.weight(.semibold))
                    }
                    Spacer()
                    Button("Refresh diff") { model.refreshSelectedEvents() }
                    Button("Export patch…") { model.changes.exportChangePatch() }
                        .disabled(isInUse || shownDiff?.files.isEmpty != false)
                    Button("Restore all", role: .destructive) {
                        model.changes.askToRestoreAllChanges()
                    }
                    .disabled(isInUse || shownDiff?.files.isEmpty != false)
                }
                if let diff = shownDiff, !diff.files.isEmpty, model.localHelper.allows(.changeSummary) {
                    changeSummary(session, diff: diff)
                }
                DiffCommentsBar(model: model, draft: draft, diff: shownDiff, review: review)
                    .id(session.id)
                if let diff = shownDiff, !diff.files.isEmpty {
                    CollapsedDiffsNotice(model: model, sessionID: session.id, collapsed: collapsed.count, total: shownDiff?.files.count ?? 0)
                    ChangeFileList(model: model, sessionID: session.id, diff: diff, draft: draft, review: review, collapsed: collapsed, isInUse: isInUse)
                        // The same path in another session is another file.
                        .id(session.id)
                } else {
                    ChangeDiffPlaceholder(state: model.changes.changeDiffState(for: session))
                        .frame(maxWidth: .infinity, minHeight: 90)
                }
                if let ignoredPaths = shownDiff?.ignoredPaths, !ignoredPaths.isEmpty {
                    Text("These Git-ignored paths are in the workspace but not in this diff. Verification does not see them, and they will not reach your branch.")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text(ignoredPaths.joined(separator: "\n"))
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(8)
                        .textSelection(.enabled)
                }
                if shownDiff?.partiallyShownFiles.isEmpty == false {
                    Toggle("I exported the patch and reviewed the files that are not fully shown above.", isOn: Bindable(model.changes)[partiallyShownFilesConfirmed: session.id])
                        .font(.caption)
                }
                CollapsedDiffsNotice(model: model, sessionID: session.id, collapsed: collapsed.count, total: shownDiff?.files.count ?? 0)
                let offersUpdate = PullRequestPresentation.offersUpdate(session, verifiedCurrentDiff: model.changes.verifiedCurrentDiff)
                if offersUpdate { pullRequestUpdateOffer(session) }
                HStack {
                    Button("Accept this verified diff") { model.changes.acceptChanges() }
                        .disabled(isInUse || !model.changes.verifiedCurrentDiff || shownDiff?.files.isEmpty != false || model.changes.awaitingPartiallyShownFilesConfirmation(for: session.id))
                    TextField("Local branch name", text: Bindable(model.changes)[session.id].branchName)
                        .id(session.id)
                        .frame(maxWidth: 240)
                    Button("Apply to branch as an uncommitted worktree") { model.changes.applyChangesToBranch() }
                        .disabled(isInUse || !model.changes.verifiedCurrentDiff || shownDiff?.files.isEmpty != false || model.changes.awaitingPartiallyShownFilesConfirmation(for: session.id) || model.changes[session.id].branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if session.pullRequestURL != nil {
                    Text("Applying to a new branch instead starts over and leads to another pull request; the open one stays as it is.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text("Applying checks the source base commit for conflicts and creates an uncommitted isolated worktree. AgentBridge commits, pushes or opens a pull request only when you confirm it below, and never merges.")
                    .font(.caption2).foregroundStyle(.secondary)
                appliedBranchSection(session)
            }
        }
        .alert(
            model.localized("Discard all changes of this session?"),
            isPresented: Binding(get: { model.changes.restoreAllQuestion != nil }, set: { if !$0 { model.changes.cancelRestoringAllChanges() } }),
            presenting: model.changes.restoreAllQuestion
        ) { question in
            Button(model.localized("Restore all"), role: .destructive) { model.changes.restoreAllChanges(question) }
            Button(model.localized("Cancel"), role: .cancel) { model.changes.cancelRestoringAllChanges() }
        } message: { question in
            Text(model.localizedFormat("Changed files that will be discarded from the isolated workspace: %@. AgentBridge cannot bring them back unless you exported the patch first. The source repository is not changed.", String(question.fileCount)))
        }
        .sheet(isPresented: Bindable(model.changes).isShowingPullRequestSheet) {
            PullRequestSheet(model: model)
                .environment(\.locale, model.appLanguage.locale)
                .interactiveDismissDisabled(model.changes.isOpeningPullRequest)
        }
        .sheet(isPresented: Bindable(model.changes.update).isShowingSheet) {
            PullRequestUpdateSheet(model: model)
                .environment(\.locale, model.appLanguage.locale)
                .interactiveDismissDisabled(model.changes.update.state?.isRunning == true)
        }
        .sheet(isPresented: Bindable(model.changes.checks).isShowingLog) {
            PullRequestCheckLogSheet(model: model)
                .environment(\.locale, model.appLanguage.locale)
        }
    }

    /// The next step once a pull request is open and the changes have moved on.
    private func pullRequestUpdateOffer(_ session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("Update Pull Request…") { model.changes.update.show() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.changes.update.canShow(for: session))
            Text(session.hasUnfinishedPullRequestUpdate
                ? model.localized("The last update of the pull request was not finished. Open it to continue. The current changes must be verified.")
                : model.localized("Adds the newly verified changes to the open pull request as one commit. Shows everything first; nothing leaves this Mac until you confirm."))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// The branch and worktree the verified changes were applied to, and the
    /// explicit way to commit, push and open a pull request from them.
    @ViewBuilder
    func appliedBranchSection(_ session: SessionRecord) -> some View {
        if let branch = session.appliedBranchName, let worktree = session.appliedWorktreePath {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Applied to a local branch").font(.caption.weight(.semibold))
                Text(model.localizedFormat("Branch: %@", branch)).font(.caption.monospaced()).textSelection(.enabled)
                Text(model.localizedFormat("Worktree: %@", worktree)).font(.caption.monospaced()).textSelection(.enabled)
                if let url = session.pullRequestURL {
                    HStack {
                        Text(model.localizedFormat("Pull request: %@", url)).font(.caption.monospaced()).textSelection(.enabled)
                        Button("Open in Browser") { model.changes.openPullRequestInBrowser(url) }
                    }
                    PullRequestChecksSection(model: model, session: session)
                } else if session.appliedCommit != nil {
                    Text("Some steps are done. Open the sheet to see them and continue.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Commit, Push and Open PR…") { model.changes.showPullRequestSheet() }
                        .disabled(model.changes.isOpeningPullRequest(forSessionOtherThan: session.id) || model.hasActiveAutonomousWorkflow || session.hasUnfinishedPullRequestUpdate)
                    Text("Shows everything first; nothing leaves this Mac until you confirm.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}
