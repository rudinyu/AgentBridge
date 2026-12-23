import AppKit
import AgentBridgeCore
import SwiftUI
import UniformTypeIdentifiers

struct DiscussionChatView: View {
    @Bindable var model: AppModel
    let discussionID: UUID
    let onOpenProject: (SessionRecord) -> Void

    @State private var isShowingHandoffReview = false
    @State private var isShowingContextPreview = false
    @State private var isLoadingContextPreview = false
    @State private var contextPreview: ContextCompressionPreview?
    @State private var contextPreviewSettings: LocalModelSettings?
    @State private var handoffMode: DiscussionProjectMode = .createNew

    private var discussion: DiscussionRecord? {
        model.chats.discussions.first(where: { $0.id == discussionID })
    }

    /// The view is reused when another chat is selected, so what belongs to one
    /// chat is kept in its draft and not in `@State`.
    private var prompt: String { model.chats.draft(for: discussionID).text }
    private var pendingImages: [PendingImageAttachment] { model.chats.draft(for: discussionID).images }

    private var promptBinding: Binding<String> {
        Binding(
            get: { model.chats.draft(for: discussionID).text },
            set: { text in model.chats.updateDraft(for: discussionID) { $0.text = text } }
        )
    }

    private func isShareableBinding(_ discussion: DiscussionRecord) -> Binding<Bool> {
        Binding(
            get: { model.chats.nextTurnIsShareable(in: discussion) },
            set: { isShareable in model.chats.updateDraft(for: discussion.id) { $0.isKeptPrivate = !isShareable } }
        )
    }

    private var isRunning: Bool { model.chats.isDiscussionRunning(id: discussionID) }
    private var isBusy: Bool { isRunning || discussion?.status == .transitioning }

    private var currentProfileAllowsSharing: Bool {
        guard let discussion else { return false }
        return model.profileAllowsSharedMemory(provider: discussion.provider, profileID: discussion.accountProfileID)
    }

    private func isSourceProfileCurrentlyConsented(_ turn: DiscussionTurn) -> Bool {
        turn.sourceSharedMemoryConsent && turn.isShareable
            && model.profileAllowsSharedMemory(provider: turn.provider, profileID: turn.accountProfileID)
    }

    private func turnIsShareable(_ turn: DiscussionTurn) -> Bool {
        currentProfileAllowsSharing && isSourceProfileCurrentlyConsented(turn)
    }

    init(model: AppModel, discussionID: UUID, onOpenProject: @escaping (SessionRecord) -> Void) {
        self.model = model
        self.discussionID = discussionID
        self.onOpenProject = onOpenProject
    }

    var body: some View {
        Group {
            if let discussion {
                VStack(spacing: 12) {
                    header(discussion)
                    contextNotice(discussion)
                    transcript(discussion)
                    composer(discussion)
                }
            } else {
                ContentUnavailableView("Chat unavailable", systemImage: "bubble.left.and.bubble.right")
            }
        }
        .sheet(isPresented: $isShowingHandoffReview) {
            DiscussionHandoffReviewView(
                model: model,
                discussionID: discussionID,
                initialMode: handoffMode,
                onOpenProject: onOpenProject
            )
            .frame(minWidth: 760, minHeight: 640)
            .environment(\.locale, model.appLanguage.locale)
        }
        .sheet(isPresented: $isShowingContextPreview) {
            if let contextPreview {
                ContextPreviewSheet(model: model, preview: contextPreview, settings: contextPreviewSettings)
                    .frame(minWidth: 760, minHeight: 620)
                    .environment(\.locale, model.appLanguage.locale)
            }
        }
    }

    private func header(_ discussion: DiscussionRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: discussion.provider == .codex ? "sparkle" : (discussion.provider == .local ? "desktopcomputer" : "message"))
                    .font(.title3).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chat")
                        .font(.headline)
                    Text(model.localizedFormat(
                        "%@ · %@ turns",
                        model.formattedDate(discussion.updatedAt, date: .abbreviated, time: .shortened),
                        String(discussion.turns.count)
                    ))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                statusLabel(discussion)
                if isRunning {
                    Button("Cancel") { model.chats.cancelDiscussion(id: discussion.id) }
                        .buttonStyle(.bordered)
                }
            }

            HStack(spacing: 10) {
                Picker("Provider", selection: Binding(
                    get: { discussion.provider },
                    set: { provider in
                        model.chats.setDiscussionProvider(id: discussion.id, provider: provider)
                    }
                )) {
                    Text("Codex").tag(AgentProvider.codex)
                    Text("Claude").tag(AgentProvider.claude)
                    Text("Local").tag(AgentProvider.local)
                }
                .pickerStyle(.menu)
                .frame(width: 150)
                .disabled(isBusy || model.chats.hasActiveDiscussionOperation)

                Picker(discussion.provider == .local ? "Memory account" : "Account", selection: Binding(
                    get: { discussion.accountProfileID },
                    set: { profileID in
                        model.chats.setDiscussionTarget(id: discussion.id, provider: discussion.provider, profileID: profileID)
                    }
                )) {
                    ForEach(model.accountProfiles[discussion.provider] ?? []) { profile in
                        Text(model.displayName(of: profile)).tag(profile.id)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 240)
                .disabled(isBusy || model.chats.hasActiveDiscussionOperation)

                if discussion.provider == .local {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(model.localizedFormat("Local model · %@", model.settings.localModel.model.isEmpty
                            ? model.localized("No model selected")
                            : model.settings.localModel.model), systemImage: "desktopcomputer")
                            .font(.caption)
                        Text(model.settings.localModel.endpoint)
                            .font(.caption2.monospaced()).foregroundStyle(.secondary)
                        Text(model.localized(model.localModelStatus))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Official CLI subscription", systemImage: "checkmark.shield")
                            .font(.caption).foregroundStyle(.secondary)
                        if let modelLabel = model.modelLabel(for: discussion) {
                            Label(modelLabel, systemImage: "cpu")
                                .font(.caption).foregroundStyle(.secondary)
                                .help(model.localized("The model and reasoning effort are fixed when the chat is created. Switching to another provider clears them."))
                        }
                    }
                }
                Spacer(minLength: 4)
                Button("Create Git Project…") { presentHandoffReview(.createNew) }
                    .disabled(isBusy || model.chats.hasActiveDiscussionOperation)
                Button("Link Existing Project…") { presentHandoffReview(.attachExisting) }
                    .disabled(isBusy || model.chats.hasActiveDiscussionOperation)
            }

            Text(discussion.provider == .local
                ? "Changing provider or account updates this chat only. Local mode uses the configured loopback model and does not use API keys, provider subscriptions, or cloud fallback."
                : "Changing provider or account updates this chat only. Discussions use official CLI subscription sign-in and never use Claude API billing.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func statusLabel(_ discussion: DiscussionRecord) -> some View {
        if isRunning {
            Label("Responding", systemImage: "ellipsis.bubble")
                .font(.caption).foregroundStyle(.tint)
        } else {
            switch discussion.status {
            case .ready:
                Label("Ready", systemImage: "circle")
                    .font(.caption).foregroundStyle(.secondary)
            case .running:
                Label("Responding", systemImage: "ellipsis.bubble")
                    .font(.caption).foregroundStyle(.tint)
            case .transitioning:
                Label("Creating project session", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundStyle(.tint)
            case .completed:
                Label("Complete", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            case .failed:
                Label("Failed", systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
            case .cancelled:
                Label("Cancelled", systemImage: "stop.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func contextNotice(_ discussion: DiscussionRecord) -> some View {
        if !currentProfileAllowsSharing {
            Label("This account has not enabled shared memory. New turns remain in this transcript and will not be loaded into future provider context or included in a project handoff.", systemImage: "lock.fill")
                .font(.caption).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        } else if discussion.transcriptWasTruncated {
            Label("This transcript was shortened to stay within the local storage limit.", systemImage: "text.badge.minus")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func transcript(_ discussion: DiscussionRecord) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if discussion.turns.isEmpty {
                        ContentUnavailableView(
                            "What would you like to discuss?",
                            systemImage: "bubble.left",
                            description: Text("This conversation is independent of any Git project. You can review a handoff before creating or linking a project.")
                        )
                        .frame(maxWidth: .infinity, minHeight: 230)
                    }
                    ForEach(discussion.turns) { turn in
                        turnBubble(turn)
                    }
                    if isBusy, let progress = model.chats.discussionProgress[discussion.id], !progress.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(model.localized(progress))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .id("discussion-progress")
                    }
                    Color.clear.frame(height: 1).id("discussion-bottom")
                }
                .padding(.vertical, 8)
            }
            .onChange(of: discussion.turns.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("discussion-bottom", anchor: .bottom) }
            }
            .onChange(of: discussion.updatedAt) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("discussion-bottom", anchor: .bottom) }
            }
            .onChange(of: model.chats.discussionProgress[discussion.id]) { _, value in
                if value != nil {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("discussion-bottom", anchor: .bottom) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func turnBubble(_ turn: DiscussionTurn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Spacer(minLength: 80)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("You").font(.caption.weight(.semibold))
                        Spacer()
                        Text(model.formattedDate(turn.timestamp, date: .omitted, time: .shortened))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    if !turn.attachments.isEmpty {
                        attachedImages(turn)
                    }
                    Text(turn.userText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Label(
                        turnIsShareable(turn) ? "Available for future context and handoff" : "Transcript only",
                        systemImage: turnIsShareable(turn) ? "arrow.triangle.2.circlepath" : "lock"
                    )
                    .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(12)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(model.localizedFormat(
                            "%@ · %@",
                            turn.provider.rawValue.capitalized,
                            model.profileName(for: turn.provider, profileID: turn.accountProfileID)
                        ))
                            .font(.caption.weight(.semibold))
                        Spacer()
                    }
                    if let assistantText = turn.assistantText {
                        MarkdownView(text: assistantText)
                    } else if isBusy, discussion?.turns.last?.id == turn.id {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Waiting for the response…").foregroundStyle(.secondary)
                        }
                    } else {
                        Label("No completed response was saved for this turn.", systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.54), in: RoundedRectangle(cornerRadius: 12))
                Spacer(minLength: 80)
            }
        }
    }

    private func attachedImages(_ turn: DiscussionTurn) -> some View {
        HStack(spacing: 6) {
            ForEach(turn.attachments) { attachment in
                if let url = model.chats.attachmentURL(discussionID: discussionID, attachment: attachment) {
                    StoredImageThumbnail(url: url)
                }
            }
        }
    }

    private var composerIsLocked: Bool {
        isBusy || model.chats.hasActiveDiscussionOperation || isLoadingContextPreview
    }

    private var hasSomethingToSend: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty
    }

    private func addImages(_ images: [PendingImageAttachment]) {
        model.chats.addDraftImages(images, to: discussionID)
    }

    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ImageAttachmentEncoder.readableTypes
        guard panel.runModal() == .OK else { return }
        let images = panel.urls.compactMap(ImageAttachmentEncoder.attachment(fromFile:))
        if images.count < panel.urls.count {
            model.errorMessage = model.localized("Some images could not be read or made small enough to attach.")
        }
        addImages(images)
    }

    private func composer(_ discussion: DiscussionRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                if !pendingImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(pendingImages) { image in
                                ZStack(alignment: .topTrailing) {
                                    Image(nsImage: image.thumbnail)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 64, height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                                    Button {
                                        model.chats.updateDraft(for: discussionID) { draft in
                                            draft.images.removeAll { $0.id == image.id }
                                        }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .black.opacity(0.6))
                                    }
                                    .buttonStyle(.plain)
                                    .padding(3)
                                    .help("Remove image")
                                    .disabled(composerIsLocked)
                                }
                            }
                        }
                        .padding([.top, .horizontal], 6)
                    }
                }
                HStack(alignment: .bottom, spacing: 6) {
                    Button(action: chooseImages) {
                        Image(systemName: "paperclip")
                    }
                    .buttonStyle(.borderless)
                    .help("Attach images (you can also paste or drag them in)")
                    .disabled(composerIsLocked || pendingImages.count >= ChatImagePayload.maximumImagesPerTurn)
                    .padding(.bottom, 8)
                    .padding(.leading, 6)
                    ComposerTextView(
                        text: promptBinding,
                        placeholder: model.localized("Message (Return to send, Shift-Return for a new line)"),
                        isEditable: !composerIsLocked,
                        onImages: addImages,
                        onSubmit: {
                            guard !composerIsLocked, hasSomethingToSend,
                                  discussion.provider != .local || !model.localModelSettingsAreDirty else { return }
                            submitMessage(discussion)
                        }
                    )
                    // A new text view per chat, so undo and unfinished
                    // input-method text stay with the chat they belong to.
                    .id(discussionID)
                    .frame(minHeight: 60, maxHeight: 150)
                }
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
            .accessibilityLabel("Message")

            HStack(alignment: .center, spacing: 10) {
                Toggle("Use this turn in future context and project handoff", isOn: isShareableBinding(discussion))
                    .font(.caption)
                    .disabled(!currentProfileAllowsSharing || isBusy || model.chats.hasActiveDiscussionOperation)
                if !currentProfileAllowsSharing {
                    Text("Profile consent required")
                        .font(.caption2).foregroundStyle(.orange)
                }
                Spacer()
                Button {
                    loadContextPreview(for: prompt, discussion: discussion, showEvenWhenSafe: true)
                } label: {
                    if isLoadingContextPreview { ProgressView().controlSize(.small) }
                    else { Label("Preview context", systemImage: "text.magnifyingglass") }
                }
                .disabled(isBusy || model.chats.hasActiveDiscussionOperation || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoadingContextPreview || (discussion.provider == .local && model.localModelSettingsAreDirty))
                if let progress = model.chats.discussionProgress[discussion.id], !progress.isEmpty, !isBusy {
                    Text(model.localized(progress))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Button {
                    submitMessage(discussion)
                } label: {
                    Label("Send", systemImage: "arrow.up.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(composerIsLocked || !hasSomethingToSend || (discussion.provider == .local && model.localModelSettingsAreDirty))
            }
        }
    }

    private func loadContextPreview(for prompt: String, discussion: DiscussionRecord, showEvenWhenSafe: Bool) {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isLoadingContextPreview = true
        Task { @MainActor in
            defer { isLoadingContextPreview = false }
            do {
                let preview = try await model.chats.previewDiscussionContext(id: discussion.id, currentPrompt: prompt)
                guard model.chats.selectedDiscussionID == discussion.id else { return }
                contextPreview = preview
                contextPreviewSettings = discussion.provider == .local ? model.settings.localModel : nil
                if showEvenWhenSafe || preview.requiresReview {
                    isShowingContextPreview = true
                }
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
    }

    private func submitMessage(_ discussion: DiscussionRecord) {
        guard !isLoadingContextPreview else { return }
        guard discussion.provider != .local || !model.localModelSettingsAreDirty else {
            model.errorMessage = model.localized("Save local model settings before sending.")
            return
        }
        let draft = model.chats.draft(for: discussion.id)
        let message = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !draft.images.isEmpty
            ? model.localized("Please look at the attached image.")
            : draft.text
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isLoadingContextPreview = true
        Task { @MainActor in
            defer { isLoadingContextPreview = false }
            do {
                let preview = try await model.chats.previewDiscussionContext(id: discussion.id, currentPrompt: message)
                if preview.requiresReview {
                    guard model.chats.selectedDiscussionID == discussion.id else { return }
                    contextPreview = preview
                    contextPreviewSettings = discussion.provider == .local ? model.settings.localModel : nil
                    isShowingContextPreview = true
                    return
                }
                model.chats.sendDraft(draft, as: message, in: discussion.id)
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
    }

    private func presentHandoffReview(_ mode: DiscussionProjectMode) {
        handoffMode = mode
        isShowingHandoffReview = true
    }
}

/// A stored chat image, shown small in the transcript; click to open it in
/// the default viewer.
struct StoredImageThumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 96, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.open(url) }
        .help("Open image")
        .task(id: url) {
            let url = url
            let data = await Task.detached(priority: .utility) { try? Data(contentsOf: url) }.value
            image = data.flatMap(NSImage.init(data:))
        }
    }
}
