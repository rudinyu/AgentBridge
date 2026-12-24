import AppKit
import AgentBridgeCore
import SwiftUI

extension MainWindowView {
    var conversationPanel: some View {
        VStack(spacing: 10) {
            if let session = model.selectedSession {
                conversationHeader(session)
                memoryPanel(session)
                if session.policy.accessMode == .isolatedChanges {
                    changeWorkflowPanel(session)
                    activityTimeline
                } else if session.provider == .local {
                    chatTimeline
                    composer(session)
                    activityTimeline
                } else if session.policy.accessMode == .readOnly {
                    chatTimeline
                    composer(session)
                    activityTimeline
                } else {
                    interactivePanel(session)
                    activityTimeline
                }
            } else {
                ContentUnavailableView("Select or Create a Session", systemImage: "bubble.left.and.bubble.right", description: Text("Choose a Git repository first, then start a project conversation pinned to a commit."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func conversationHeader(_ session: SessionRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: session.provider == .codex ? "sparkle" : (session.provider == .local ? "desktopcomputer" : "message"))
                .font(.title3).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(session.provider.rawValue.capitalized) · \(model.profileName(for: session))")
                    .font(.headline)
                Text("\(URL(fileURLWithPath: session.sourceRepositoryPath).lastPathComponent) · \(session.snapshotCommit.prefix(12))")
                    .font(.caption).foregroundStyle(.secondary)
                if let modelLabel = model.modelLabel(for: session) {
                    Label(modelLabel, systemImage: "cpu")
                        .font(.caption).foregroundStyle(.secondary)
                        .help(model.localized("The model and reasoning effort are fixed when the session is created."))
                }
            }
            Spacer()
            if session.status == .failed, SessionCopyPresentation.canTryAnotherModel(session) {
                Button(model.localized("Try Another Model…")) { model.reviewNewSessionLike(session.id) }
                    .help(model.localized("Create a new session for the same task with another model, effort or account."))
                    .disabled(model.isCreatingSessionCopy || model.hasActiveAutonomousWorkflow)
            }
            if let assessment = model.selectedSessionAuthentication {
                Label(model.localized(assessment.message), systemImage: assessment.confirmedSubscription ? "checkmark.seal" : "exclamationmark.shield")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if session.provider == .local {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.settings.localModel.model.isEmpty ? model.localized("No model selected") : model.settings.localModel.model)
                        .font(.caption.weight(.medium))
                    Text(model.settings.localModel.endpoint)
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                    Text(model.localized(model.localModelStatus))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Button("Local Terminal") { model.terminal.openLocalShell() }
                    .disabled(model.terminal.terminalLaunch != nil)
            }
            if session.provider != .local && session.policy.accessMode == .interactiveManualApproval {
                Button("Open Embedded Terminal") { model.terminal.openEmbeddedInteractiveTerminal() }
                    .disabled(model.terminal.terminalRunning)
                if session.status == .running { Button("Cancel Session") { model.cancelSession(session.id) } }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10))
    }

    func memoryPanel(_ session: SessionRecord) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label("Shared Project Memory", systemImage: "brain.head.profile")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let memory = model.memorySnapshot {
                        Text(String(format: model.localized("Revision %@ · %@ turns%@"),
                                    String(memory.revision),
                                    String(memory.turns.count),
                                    memory.wasTruncated ? model.localized(" · showing recent content") : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let memory = model.memorySnapshot {
                    Text(String(format: model.localized("Source %@ · Pinned commit %@"),
                                URL(fileURLWithPath: memory.scope.repositoryPath).lastPathComponent,
                                String(memory.scope.snapshotCommit.prefix(12))))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                if let profile = model.boundProfile(for: session), !profile.allowsSharedMemory {
                    Label("This account has not consented to sharing memory with assistants. Enable “Allow this account to load and save shared project memory” on the left to share it.", systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                if model.localHelper.hasWaitingHandoffDraft(for: session.id) {
                    HStack(spacing: 8) {
                        Label(model.localized("A local model draft of the handoff details is waiting for your answer."), systemImage: "sparkles")
                            .font(.caption).foregroundStyle(.secondary)
                        Button(model.localized("Review Draft…")) { model.localHelper.askAboutWaitingHandoffDraft() }
                            .controlSize(.small)
                    }
                }
                DisclosureGroup("Memory Notes and Terminal Handoff") {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("AgentBridge automatically saves successfully completed turns from app chats. TUI content in the embedded terminal is not imported. Use these notes for general shared context; use Quick continue in another provider to save a cross-provider handoff.")
                            .font(.caption).foregroundStyle(.secondary)
                        if model.memoryNotesAreLoaded {
                            TextEditor(text: $model.memoryNotes)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minHeight: 54, maxHeight: 90)
                        } else {
                            Label("The notes for this project and commit are not loaded. You can edit and save them once they load.", systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange)
                                .frame(minHeight: 54, alignment: .leading)
                        }
                        HStack {
                            Button("Save Notes") { model.saveMemoryNotes() }
                                .disabled(!model.memoryNotesAreLoaded)
                            Button("Clear Memory for This Commit…", role: .destructive) { model.confirmClearMemory = true }
                            Spacer()
                        }
                    }
                    .padding(.top, 5)
                }
                DisclosureGroup("Quick continue in another provider") {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Quick continuation does not call the source model or API, so it works when the source provider quota is exhausted. Select a target provider and account, and allow shared project memory for that account. Optional handoff details can be skipped; AgentBridge will create a conservative prompt locally without asking either model. Managed AgentBridge App and CLI chats load the saved entry only with bound-account consent. Native Codex and Claude TUI require manual copy and paste, and their transcripts are not read.")
                            .font(.caption2).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Picker("Target provider", selection: Binding(
                                get: { model.selectedProviderHandoffTarget },
                                set: { model.continuationTargetProvider = $0 }
                            )) {
                                ForEach(model.providerHandoffTargetOptions, id: \.self) { provider in
                                    Text(model.localized(provider.rawValue.capitalized)).tag(provider)
                                }
                            }
                            Picker("Target account", selection: Binding<UUID?>(
                                get: { model.selectedProviderHandoffTargetProfile?.id },
                                set: { if let profileID = $0 { model.selectProviderHandoffTargetAccount(profileID) } }
                            )) {
                                Text("Choose an account").tag(UUID?.none)
                                ForEach(model.accountProfiles[model.selectedProviderHandoffTarget] ?? []) { profile in
                                    Text(model.displayName(of: profile)).tag(Optional(profile.id))
                                }
                            }
                        }
                        if let profile = model.selectedProviderHandoffTargetProfile {
                            Toggle("Allow this target account to load and save shared project memory", isOn: Binding(
                                get: { profile.allowsSharedMemory },
                                set: { model.setProviderHandoffTargetMemorySharing($0) }
                            ))
                            .font(.caption2)
                            .disabled(model.isSavingProviderHandoff || model.isSwitchingTarget)
                            if !profile.allowsSharedMemory {
                                Label("Enable shared project memory for this target account to continue.", systemImage: "lock.fill")
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                        } else if model.selectedProviderHandoffTargetProfile == nil {
                            Label("No target account is available for this provider.", systemImage: "exclamationmark.triangle")
                                .font(.caption2).foregroundStyle(.orange)
                        }
                        if model.terminal.terminalRunning || model.terminal.terminalLaunch != nil {
                            Label("Close the active provider terminal before saving a handoff and switching sessions.", systemImage: "exclamationmark.triangle")
                                .font(.caption2).foregroundStyle(.orange)
                        }
                        if model.canCopyProviderHandoffForCurrentSession,
                           let document = model.providerHandoffDocument {
                            HStack(spacing: 8) {
                                Text(document.fileURL.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(document.fileURL.path)
                                Button("Reveal saved handoff in Finder") { model.revealProviderHandoffFile() }
                            }
                        }
                        DisclosureGroup("Optional handoff details") {
                            VStack(alignment: .leading, spacing: 7) {
                                Text("Add what you know. Blank fields use a conservative local fallback that asks the next assistant to inspect shared memory, repository files, the current worktree and Git state; continue without repeating completed work; and ask you if the original intent is unclear.")
                                    .font(.caption2).foregroundStyle(.secondary)
                                if model.localHelper.allows(.handoffSummary), let source = model.selectedSession {
                                    handoffDraftWithLocalModel(source)
                                }
                                Text("What is done? (optional)").font(.caption.weight(.semibold))
                                TextEditor(text: $model[continuation: session.id].done)
                                    .id(session.id)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(minHeight: 42, maxHeight: 72)
                                Text("What should happen next? (optional)").font(.caption.weight(.semibold))
                                TextEditor(text: $model[continuation: session.id].next)
                                    .id(session.id)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(minHeight: 42, maxHeight: 72)
                                Text("Suggested next prompt (optional; never sent automatically)").font(.caption.weight(.semibold))
                                TextEditor(text: $model[continuation: session.id].prompt)
                                    .id(session.id)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(minHeight: 64, maxHeight: 120)
                            }
                            .padding(.top, 5)
                        }
                        .padding(.top, 2)
                        Text("Switching to another provider session does not copy uncommitted files from this source session’s workspace.")
                            .font(.caption2).foregroundStyle(.orange)
                        HStack {
                            Button("Switch and continue") { model.quickContinueAndSwitch() }
                                .disabled(model.selectedProviderHandoffTargetProfile == nil
                                    || !model.selectedProviderHandoffTargetAllowsMemory
                                    || model.terminal.terminalRunning
                                    || model.terminal.terminalLaunch != nil
                                    || model.selectedSessionIsRunning
                                    || model.isSavingProviderHandoff
                                    || model.isSwitchingTarget)
                            Button("Copy saved suggested next prompt") { model.copyProviderHandoffPrompt() }
                                .disabled(!model.canCopyProviderHandoffForCurrentSession)
                            Button("Copy complete handoff for terminal") { model.copyProviderHandoffForTerminal() }
                                .disabled(!model.canCopyProviderHandoffForCurrentSession)
                        }
                    }
                    .padding(.top, 5)
                }
                DisclosureGroup("Explicit handoff to another commit") {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Only the App chat turns and notes you select are copied. The target session’s bound account must allow shared memory. The handoff records its source and target commits and is added to the target prompt as explicit untrusted historical context.")
                            .font(.caption2).foregroundStyle(.secondary)
                        if model.memoryHandoffTargets.isEmpty {
                            Text("Choose another session for the same repository at a different commit.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Picker("Target session", selection: $model.memoryHandoffTargetSessionID) {
                                Text("Choose a target").tag(UUID?.none)
                                ForEach(model.memoryHandoffTargets) { target in
                                    Text("\(target.provider.rawValue.capitalized) · \(target.snapshotCommit.prefix(12)) · \(model.profileName(for: target))")
                                        .tag(Optional(target.id))
                                }
                            }
                            if model.memoryHandoffTargetSessionID != nil && !model.selectedMemoryTargetCanReceiveHandoff {
                                Label("Select the target session’s bound account and allow shared memory before creating this handoff.", systemImage: "lock.fill")
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                            if let turns = model.memorySnapshot?.turns, !turns.isEmpty {
                                Text("Select conversation turns to carry forward")
                                    .font(.caption.weight(.semibold))
                                ForEach(turns) { turn in
                                    Toggle(isOn: Binding(
                                        get: { model.selectedMemoryTurnIDs.contains(turn.id) },
                                        set: { selected in
                                            if selected { model.selectedMemoryTurnIDs.insert(turn.id) }
                                            else { model.selectedMemoryTurnIDs.remove(turn.id) }
                                        }
                                    )) {
                                        Text("\(turn.provider.rawValue.capitalized) · \(model.formattedDate(turn.timestamp, date: .abbreviated, time: .shortened)) · \(turn.userText.prefix(72))")
                                            .font(.caption2).lineLimit(2)
                                    }
                                }
                            }
                            Toggle("Include the currently saved project notes", isOn: $model.includeMemoryNotes)
                                .font(.caption)
                                .disabled(!model.memoryNotesAreLoaded && !model.includeMemoryNotes)
                            Button("Create explicit memory handoff") { model.carryForwardSelectedMemory() }
                                .disabled(model.memoryHandoffTargetSessionID == nil || !model.selectedMemoryTargetCanReceiveHandoff || (model.selectedMemoryTurnIDs.isEmpty && !model.includeMemoryNotes))
                        }
                        if !model.projectMemoryHandoffs.isEmpty {
                            Divider()
                            Text("Handoffs for this repository")
                                .font(.caption.weight(.semibold))
                            ForEach(model.projectMemoryHandoffs.prefix(5)) { handoff in
                                Text("\(handoff.sourceCommit.prefix(12)) → \(handoff.targetCommit.prefix(12)) · \(handoff.turns.count) turns · \(model.formattedDate(handoff.createdAt, date: .abbreviated, time: .shortened))")
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.top, 5)
                }
            }
            .padding(.vertical, 2)
        }
        // On the panel itself, because the handoff details may be collapsed.
        .alert(
            model.localized("Replace the handoff details with the local model's draft?"),
            isPresented: Binding(
                get: { model.localHelper.handoffQuestionSessionID != nil },
                set: { if !$0 { model.localHelper.handoffQuestionSessionID = nil } }
            ),
            presenting: model.localHelper.handoffQuestionSessionID
        ) { sessionID in
            Button(model.localized("Replace"), role: .destructive) { model.localHelper.replaceHandoffText(for: sessionID) }
            Button(model.localized("Keep my text"), role: .cancel) { model.localHelper.keepHandoffText(for: sessionID) }
        } message: { _ in
            Text(model.localized("What is done, what should happen next and the suggested prompt already have text. The draft replaces all three."))
        }
    }

    var activityTimeline: some View {
        GroupBox("Activity timeline") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Ordered, redacted audit events. Progress, responses, and claims show what the underlying CLI reported; verification includes the process exit code and elapsed time.")
                    .font(.caption2).foregroundStyle(.secondary)
                if model.events.isEmpty {
                    Text("No activity recorded yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 7) {
                            ForEach(model.events.sorted(by: { $0.timestamp < $1.timestamp }).suffix(80)) { event in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(event.kind).font(.caption.weight(.semibold).monospaced())
                                        Spacer()
                                        Text(model.formattedDate(event.timestamp, date: .abbreviated, time: .standard))
                                            .font(.caption2).foregroundStyle(.tertiary)
                                    }
                                    Text(model.localized(event.message)).font(.caption2).textSelection(.enabled)
                                }
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }
        }
    }

    var taskBoardPanel: some View {
        GroupBox("Parallel session task records") {
            VStack(alignment: .leading, spacing: 6) {
                Text("These records track individual session launches. Autonomous Workflow creates a separate approved plan, coordinates several role profiles, and has its own review and cancellation state.")
                    .font(.caption2).foregroundStyle(.secondary)
                if model.taskRecords.isEmpty {
                    Text("No run records yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(model.taskRecords.prefix(12)) { task in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(model.localized(task.status.rawValue)).font(.caption.weight(.semibold))
                                Text(model.localized("value.approval." + task.approvalState.rawValue)).font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                if task.status == .inProgress {
                                    Button("Cancel") { model.cancelSession(task.sessionID) }
                                }
                            }
                            Text(model.localized(task.progressSummary)).font(.caption2).textSelection(.enabled)
                            Text(model.localizedFormat("value.session %@", task.sessionID.uuidString.lowercased()))
                                .font(.system(size: 8, design: .monospaced)).foregroundStyle(.tertiary)
                            ForEach(task.references, id: \.self) { reference in
                                Text("\(reference.kind.rawValue): \(reference.value)")
                                    .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    var chatTimeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let turns = model.memorySnapshot?.turns, !turns.isEmpty {
                        ForEach(turns) { turn in
                            messageBubble(label: model.localized("You"), text: turn.userText, alignment: .trailing, color: Color.accentColor.opacity(0.12), id: "user-\(turn.id)")
                            messageBubble(label: turn.provider.rawValue.capitalized, text: turn.assistantText, alignment: .leading, color: Color(nsColor: .controlBackgroundColor), id: "assistant-\(turn.id)", rendersMarkdown: true)
                        }
                    } else {
                        ContentUnavailableView("Start a Project Conversation", systemImage: "text.bubble", description: Text("Successfully completed conversations are saved to shared memory for this source repository and pinned commit."))
                            .frame(maxWidth: .infinity, minHeight: 180)
                    }
                    if model.selectedSessionIsRunning {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(model.localized(model.status)).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .id("running-indicator")
                    }
                }
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: model.memorySnapshot?.revision) { _, _ in
                if let last = model.memorySnapshot?.turns.last {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("assistant-\(last.id)", anchor: .bottom) }
                }
            }
        }
    }

    func messageBubble(label: String, text: String, alignment: HorizontalAlignment, color: Color, id: String, rendersMarkdown: Bool = false) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            Text(label.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Group {
                if rendersMarkdown {
                    MarkdownView(text: text)
                } else {
                    Text(text).textSelection(.enabled)
                }
            }
                .frame(maxWidth: 720, alignment: alignment == .leading ? .leading : .trailing)
                .padding(12)
                .background(color, in: RoundedRectangle(cornerRadius: 12))
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .trailing)
        .id(id)
    }

    func composer(_ session: SessionRecord) -> some View {
        let draft = model.changes.drafts.draft(for: session.id)
        return VStack(alignment: .leading, spacing: 8) {
            if model.isClaudeAPIRunContext {
                Label("Claude API calls incur charges; enter a budget and confirm every run.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                HStack {
                    TextField("Budget for This Run (USD)", text: $model.apiBudget).frame(width: 160)
                    SecureField("Anthropic API Key (held in memory only)", text: $model.apiKey)
                    Toggle("Confirm This Paid Call", isOn: $model.confirmAPIRun).toggleStyle(.checkbox)
                }
                if let reservedUSD = model.apiReservationPreviewUSD {
                    Text(String(format: model.localized("Reserves US$%.2f (twice this run's budget) before launch; the difference is released when the actual cost is settled."), reservedUSD))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text("Cancelling a run cannot reverse Anthropic charges that have already accrued.")
                    .font(.caption2).foregroundStyle(.orange)
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextEditor(text: Bindable(draft).runRequest)
                    // A new field per session, so an unfinished input-method
                    // composition cannot land in another session's message.
                    .id(session.id)
                    .font(.system(.body, design: .rounded))
                    .frame(minHeight: 78, maxHeight: 118)
                    .padding(5)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(.quaternary))
                    .disabled(isLoadingContextPreview || model.selectedSessionIsRunning)
                VStack(spacing: 7) {
                    Button {
                        loadProjectContextPreview(session, showEvenWhenSafe: true)
                    } label: {
                        if isLoadingContextPreview { ProgressView().controlSize(.small) }
                        else { Label(model.localized("Preview context"), systemImage: "text.magnifyingglass") }
                    }
                    .disabled(!model.canStartAnotherRun || model.isSwitchingTarget || !draft.hasRunRequest || (session.provider == .local && model.localModelSettingsAreDirty) || isLoadingContextPreview)
                    Button(model.localized(model.isClaudeAPIRunContext ? "Run Claude API" : (session.provider == .local ? "Send to local model" : "Send"))) {
                        submitProjectPrompt(session)
                    }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canStartAnotherRun || model.isSwitchingTarget || isLoadingContextPreview || !draft.hasRunRequest || (model.settings.usageMode == .api && session.provider != .local && (!model.isClaudeAPIRunContext || model.usage.budgetSnapshot == nil)) || (model.isClaudeAPIRunContext && model.usage.usageControls.disableFutureAPI) || (session.provider == .local && model.localModelSettingsAreDirty))
                    if model.selectedSessionIsRunning { Button("Cancel") { model.cancelRun() } }
                }
            }
            if draft.isUnreviewedHandoff {
                Label("This handoff prompt is untrusted historical context. Review and edit it before sending.", systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(.orange)
            }
            Text(model.localized(session.provider == .local
                ? "Prompts and responses are stored in shared memory only after a successful turn. Context compression preserves recent turns and the exact current request."
                : "Prompts and responses enter shared memory only after a successful completion. The key is not saved."))
                .font(.caption2).foregroundStyle(.secondary)
            Text("Unsent text is kept on this Mac, separately for each session, until you send it, clear it or remove the session.")
                .font(.caption2).foregroundStyle(.secondary)
            ReviewDraftStorageNotice(model: model, draft: draft)
                .id(session.id)
            if session.provider == .local && model.localModelSettingsAreDirty {
                Label(model.localized("Save local model settings before sending."), systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(.orange)
            }
            if session.sourceWasDirty {
                Text("The source has uncommitted changes. This conversation's pinned workspace does not include them.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $isShowingContextPreview) {
            if let contextPreview {
                ContextPreviewSheet(model: model, preview: contextPreview, settings: contextPreviewSettings)
                    .frame(minWidth: 760, minHeight: 620)
                    .environment(\.locale, model.appLanguage.locale)
            }
        }
    }

    func loadProjectContextPreview(_ session: SessionRecord, showEvenWhenSafe: Bool) {
        let currentPrompt = model.changes.drafts.draft(for: session.id).runRequest
        guard !currentPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isLoadingContextPreview = true
        Task { @MainActor in
            defer { isLoadingContextPreview = false }
            do {
                let preview = try await model.previewProjectContext(sessionID: session.id, currentPrompt: currentPrompt)
                // The user may have switched sessions or edited the text meanwhile.
                guard model.runRequestIsCurrent(currentPrompt, sessionID: session.id) else { return }
                contextPreview = preview
                contextPreviewSettings = session.provider == .local ? model.settings.localModel : nil
                if showEvenWhenSafe || preview.requiresReview { isShowingContextPreview = true }
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
    }

    func submitProjectPrompt(_ session: SessionRecord) {
        guard model.changes.drafts.draft(for: session.id).hasRunRequest else { return }
        guard session.provider != .local || !model.localModelSettingsAreDirty else {
            model.errorMessage = model.localized("Save local model settings before sending.")
            return
        }
        let currentPrompt = model.changes.drafts.draft(for: session.id).runRequest
        isLoadingContextPreview = true
        Task { @MainActor in
            defer { isLoadingContextPreview = false }
            do {
                let preview = try await model.previewProjectContext(sessionID: session.id, currentPrompt: currentPrompt)
                // The user may have switched sessions or edited the text meanwhile.
                guard model.runRequestIsCurrent(currentPrompt, sessionID: session.id) else { return }
                if preview.requiresReview {
                    contextPreview = preview
                    contextPreviewSettings = session.provider == .local ? model.settings.localModel : nil
                    isShowingContextPreview = true
                    return
                }
                model.runPrompt()
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
    }

    func interactivePanel(_ session: SessionRecord) -> some View {
        VStack(spacing: 8) {
            ContentUnavailableView("Interactive Session", systemImage: "terminal", description: Text("This session uses the provider's native interactive terminal. TUI conversations are not imported automatically; write key points in the shared memory notes above."))
                .frame(maxHeight: 200)
            HStack {
                Text("Approved commands may access files outside the workspace or the network.")
                    .font(.caption).foregroundStyle(.orange)
                Spacer()
                Button("Open Embedded Terminal") { model.terminal.openEmbeddedInteractiveTerminal() }
                    .disabled(model.terminal.terminalRunning)
                if session.status == .running { Button("Cancel Session") { model.cancelSession(session.id) } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Asks the local model helper for the three fields from the conversation's
    /// recent saved turns; text already typed is replaced only after the user agrees.
    func handoffDraftWithLocalModel(_ source: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LocalHelperRunButton(model: model, task: .handoffSummary, title: "Draft with local model") {
                model.localHelper.draftHandoff(session: source)
            }
            Text(model.localized("Sends this conversation's recent saved turns to the local model. Its draft fills the three fields below for you to edit; nothing is saved until you switch."))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LocalHelperPreviewDisclosure(model: model, task: .handoffSummary, session: source)
                .id(source.id)
            LocalHelperNotes(model: model, task: .handoffSummary, sessionID: source.id)
        }
    }
}
