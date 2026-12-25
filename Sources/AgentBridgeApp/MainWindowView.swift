import AppKit
import AgentBridgeCore
import Combine
import SwiftUI

/// The memory panel's quick continue section, which the usage-limit banner can show.
@MainActor
@Observable
final class QuickContinueSection {
    var isExpanded = false
    /// Counted, so that a request made while the section is already open is noticed too.
    private(set) var showRequests = 0

    func show() {
        isExpanded = true
        showRequests += 1
    }
}

struct MainWindowView: View {
    @Bindable var model: AppModel
    @State var mainArea: MainArea = .chats
    @State var isProjectSidebarVisible = true
    @State var isProjectConfigurationExpanded = false
    @State var quickContinue = QuickContinueSection()
    @State var contextPreview: ContextCompressionPreview?
    @State var contextPreviewSettings: LocalModelSettings?
    @State var isShowingContextPreview = false
    @State var isLoadingContextPreview = false

    enum MainArea: String, CaseIterable, Identifiable {
        case chats
        case conversation
        case autonomous
        case extensions

        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if !model.workspaceRootIsConfigured {
                workspaceRootSetup
            } else {
                VStack(spacing: 0) {
                    header
                    mainAreaPicker
                    Divider()
                    HStack(spacing: 0) {
                        if mainArea == .chats {
                            chatsSidebar
                            Divider()
                        } else if mainArea == .conversation {
                            if isProjectSidebarVisible {
                                projectSidebar
                                Divider()
                            }
                        } else {
                            projectSidebar
                            Divider()
                        }
                        mainAreaContent
                    }
                    if !model.setupWizard.isPresented, let launch = model.terminal.terminalLaunch {
                        EmbeddedTerminalPanel(model: model, launch: launch)
                    }
                    Divider()
                    statusBar
                }
                .disabled(model.isChangingWorkspaceRoot)
            }
        }
        .frame(minWidth: 1160, minHeight: 780)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, model.appLanguage.locale)
        .sheet(isPresented: Bindable(model.setupWizard).isPresented) {
            SetupWizardView(model: model, wizard: model.setupWizard)
                .environment(\.locale, model.appLanguage.locale)
                .interactiveDismissDisabled(!model.workspaceRootIsConfigured || model.isChangingWorkspaceRoot || model.terminal.terminalLaunch != nil)
        }
        .alert(model.localized("AgentBridge"), isPresented: Binding(get: { model.errorMessage != nil && !model.setupWizard.isPresented }, set: { if !$0 { model.errorMessage = nil } })) {
            if let failedSession = model.sessionForTryAnotherModel {
                Button(model.localized("Try Another Model…")) {
                    model.errorMessage = nil
                    // Open the sheet once the alert has gone.
                    Task { @MainActor in model.reviewNewSessionLike(failedSession.id) }
                }
            }
            Button(model.localized("OK"), role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.localized(model.errorMessage ?? ""))
        }
        .sheet(item: Binding(get: { model.sessionCopyDraft }, set: { if $0 == nil { model.cancelNewSessionLike() } })) { draft in
            SessionCopySheet(model: model, draft: draft) { sessionID in
                openProjectConversation(sessionID)
            }
            .environment(\.locale, model.appLanguage.locale)
            .interactiveDismissDisabled(model.isCreatingSessionCopy)
        }
        .alert(
            model.localized("Remove this session?"),
            isPresented: Binding(get: { model.sessionRemovalPreview != nil }, set: { if !$0 { model.cancelSessionRemoval() } }),
            presenting: model.sessionRemovalPreview
        ) { _ in
            Button(model.localized("Remove Session"), role: .destructive) { model.confirmSessionRemoval() }
            Button(model.localized("Cancel"), role: .cancel) { model.cancelSessionRemoval() }
        } message: { preview in
            Text(model.sessionRemovalMessage(preview))
        }
        .sheet(item: $model.bulkSessionRemovalReview) { review in
            SessionBulkRemovalSheet(model: model, review: review)
                .environment(\.locale, model.appLanguage.locale)
        }
        .alert(
            model.localized("Remove this chat?"),
            isPresented: Binding(get: { model.chats.discussionPendingRemoval != nil }, set: { if !$0 { model.chats.cancelDiscussionRemoval() } }),
            presenting: model.chats.discussionPendingRemoval
        ) { discussion in
            Button(model.localized("Remove Chat"), role: .destructive) { model.chats.confirmDiscussionRemoval(discussion) }
            Button(model.localized("Cancel"), role: .cancel) { model.chats.cancelDiscussionRemoval() }
        } message: { discussion in
            Text(model.chats.chatRemovalMessage(for: discussion))
        }
        .alert(model.localized("Clear shared memory and same-commit handoff for this project?"), isPresented: $model.confirmClearMemory) {
            Button(model.localized("Clear Memory and Handoff"), role: .destructive) { model.clearSharedMemory() }
            Button(model.localized("Cancel"), role: .cancel) { model.confirmClearMemory = false }
        } message: {
            Text(model.localized("This clears chat turns, notes, and the saved same-commit provider handoff Markdown for this canonical repository and pinned commit. It does not change provider sessions or separate cross-commit handoff records."))
        }
        .onChange(of: model.selectedSessionID) { _, _ in model.selectedSessionDidChange() }
        .onChange(of: model.isLocalProviderContext) { _, isLocal in
            if isLocal && (mainArea == .autonomous || mainArea == .extensions) { mainArea = .chats }
        }
        .onChange(of: model.setupWizard.isPresented) { _, isPresented in
            if !isPresented { model.errorMessage = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: TerminalModel.didReturnToConversationNotification)) { notification in
            guard (notification.object as? TerminalModel) === model.terminal else { return }
            selectMainArea(.conversation)
        }
        .onChange(of: visibleRunTarget, initial: true) { _, target in model.usageLimits.visibleTarget = target }
        .onChange(of: model.openedFinishedWork) { _, _ in showOpenedFinishedWork() }
        .onAppear {
            model.refresh()
            // A notification click can open work before this window first appears.
            showOpenedFinishedWork()
        }
        // The window's model goes away with it, so save what was typed last.
        .onDisappear { model.changes.drafts.saveNowAndWait() }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in model.refreshInBackground() }
    }

    var workspaceRootSetup: some View {
        VStack(spacing: 18) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("Choose workspace data root")
                .font(.title2.weight(.semibold))
            Text("Choose or create a folder before first use. AgentBridge stores isolated workspaces and shared memory there; app settings, dedicated CLI profile folders for separate accounts, and usage ledgers stay in Application Support. Built-in accounts continue to use their provider CLI's existing login folder.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 520)
            Button("Choose or create data root…") { model.chooseWorkspaceRoot() }
                .buttonStyle(.borderedProminent)
                .disabled(model.isChangingWorkspaceRoot)
            if model.isChangingWorkspaceRoot {
                ProgressView("Safely copying existing workspaces and shared memory…")
            }
            Text(model.localized(model.status))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.title2.weight(.semibold)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("AgentBridge").font(.headline)
                Text("Start with a chat; hand off to Git when you’re ready.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Language", selection: $model.appLanguage) {
                Text("English").tag(AppLanguage.english)
                Text("Traditional Chinese").tag(AppLanguage.traditionalChinese)
            }
            .pickerStyle(.menu)
            if mainArea == .conversation {
                Button {
                    isProjectSidebarVisible.toggle()
                } label: {
                    Label(
                        model.localized(isProjectSidebarVisible ? "Hide Sidebar" : "Show Sidebar"),
                        systemImage: "sidebar.left"
                    )
                }
                .accessibilityLabel(model.localized(isProjectSidebarVisible ? "Hide Project Sidebar" : "Show Project Sidebar"))
                .accessibilityHint(model.localized("Show or hide the project settings and navigation sidebar."))
            }
            Button(model.localized("Setup Wizard")) { model.setupWizard.open() }
                .disabled(!model.canPresentSetupWizard)
            if let session = model.selectedSession {
                if model.isProjectConversationActive {
                    Text("\(session.provider.rawValue.capitalized) · \(model.selectedSessionProfileName)")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.quaternary, in: Capsule())
                }
            }
            if model.chats.selectedDiscussionID == nil && !model.isLocalProviderContext {
                Button("Check Sign-in and Plan") { model.checkAuthentication() }
                    .disabled(model.hasActiveAutonomousWorkflow || model.chats.hasActiveDiscussionOperation)
            }
            Button("Refresh") { model.refresh() }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        // Clear the window buttons now that the title bar is hidden.
        .padding(.top, 20)
    }

    var mainAreaPicker: some View {
        HStack(spacing: 8) {
            mainAreaButton(.chats, title: "Chats", symbol: "bubble.left.and.bubble.right")
            mainAreaButton(.conversation, title: "Project Conversations", symbol: "text.bubble")
            if !model.isLocalProviderContext {
                mainAreaButton(.autonomous, title: "Autonomous Workflow", symbol: "point.3.connected.trianglepath.dotted")
                mainAreaButton(.extensions, title: "Skills & MCP", symbol: "puzzlepiece.extension")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    func mainAreaButton(_ area: MainArea, title: String, symbol: String) -> some View {
        Button {
            selectMainArea(area)
        } label: {
            Label(model.localized(title), systemImage: symbol)
                .font(.callout.weight(mainArea == area ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(mainArea == area ? Color.accentColor.opacity(0.14) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(mainArea == area ? .isSelected : [])
    }

    private func selectMainArea(_ area: MainArea, focusProjectConversation: Bool = false) {
        let isEnteringProjectConversations = area == .conversation && mainArea != .conversation
        mainArea = area
        switch area {
        case .chats:
            model.isProjectConversationActive = false
        case .conversation:
            model.chats.selectedDiscussionID = nil
            model.isProjectConversationActive = model.selectedSessionID != nil
            if focusProjectConversation || isEnteringProjectConversations {
                isProjectSidebarVisible = model.selectedSessionID == nil
            }
        case .autonomous, .extensions:
            model.chats.selectedDiscussionID = nil
            model.isProjectConversationActive = model.selectedSessionID != nil
        }
    }

    /// The session or chat whose conversation, and so whose usage-limit banner, is shown.
    private var visibleRunTarget: WorkNotificationTarget? {
        switch mainArea {
        case .chats: model.chats.selectedDiscussionID.map { .chat($0) }
        case .conversation: model.selectedSessionID.map { .session($0) }
        case .autonomous, .extensions: nil
        }
    }

    /// Switches to the area that shows the work a clicked notification opened.
    private func showOpenedFinishedWork() {
        guard let target = model.openedFinishedWork else { return }
        model.openedFinishedWork = nil
        switch target {
        case .session: selectMainArea(.conversation, focusProjectConversation: true)
        case .chat: selectMainArea(.chats)
        case .autonomousRun: selectMainArea(.autonomous)
        }
    }

    func openProjectConversation(_ sessionID: UUID) {
        model.openProjectSession(sessionID)
        selectMainArea(.conversation, focusProjectConversation: true)
    }

    @ViewBuilder
    var mainAreaContent: some View {
        switch mainArea {
        case .chats:
            chatsPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(14)
        case .conversation:
            conversationPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(14)
        case .autonomous:
            if model.isLocalProviderContext {
                ContentUnavailableView("Not available for local models", systemImage: "desktopcomputer", description: Text("Local mode supports read-only chat and plan-approved isolated changes. Autonomy, terminal, Skills, and MCP are unavailable for this local session."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AutonomousWorkflowView(model: model) { sessionID in
                    openProjectConversation(sessionID)
                }
            }
        case .extensions:
            if model.isLocalProviderContext {
                ContentUnavailableView("Not available for local models", systemImage: "desktopcomputer", description: Text("Skills and MCP are unavailable for local sessions."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    ActiveExtensionsView(model: model)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    var statusBar: some View {
        HStack(spacing: 8) {
            if model.isRunning || model.isSwitchingTarget || model.terminal.terminalRunning { ProgressView().controlSize(.small) }
            Text(model.localized(model.status)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Text(appVersionFooterText).font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
    }

    var appVersionFooterText: String {
        let version = appBundleMetadata("CFBundleShortVersionString")
        let build = appBundleMetadata("CFBundleVersion")

        switch (version, build) {
        case let (.some(version), .some(build)):
            return model.localizedFormat("AgentBridge %@ · Build %@", version, build)
        case let (.some(version), .none):
            return model.localizedFormat("AgentBridge %@", version)
        case let (.none, .some(build)):
            return model.localizedFormat("AgentBridge · Build %@", build)
        case (.none, .none):
            return model.localized("AgentBridge")
        }
    }

    func appBundleMetadata(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedValue.isEmpty ? nil : trimmedValue
    }
}

