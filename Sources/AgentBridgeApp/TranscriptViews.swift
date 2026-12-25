import AgentBridgeCore
import SwiftUI

/// The newest turns of a conversation, with a button for the earlier ones.
///
/// Transcripts must not use `LazyVStack`: while an assistive app reads the window,
/// SwiftUI can lay a lazy stack out forever when its height or scroll position
/// changes, which hangs the app. Laying out every turn of a long conversation at
/// once is slow, so only a page of them is shown.
struct RecentTurns<Turn: Identifiable, Row: View>: View {
    let model: AppModel
    let turns: [Turn]
    let spacing: CGFloat
    let proxy: ScrollViewProxy
    @ViewBuilder let row: (Turn) -> Row
    @State private var limit = Self.pageSize

    static var pageSize: Int { 20 }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if turns.count > limit {
                Button(model.localizedFormat("Show earlier messages (%@)", String(turns.count - limit))) { showEarlier() }
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }
            ForEach(turns.suffix(limit)) { turn in
                VStack(alignment: .leading, spacing: spacing) { row(turn) }.id(turn.id)
            }
        }
    }

    private func showEarlier() {
        let first = turns.suffix(limit).first?.id
        limit += Self.pageSize
        // What was being read stays in place; the earlier turns are above it.
        DispatchQueue.main.async { proxy.scrollTo(first, anchor: .top) }
    }
}

/// A chat's messages.
struct DiscussionTranscript: View {
    let model: AppModel
    let discussionID: UUID

    private var discussion: DiscussionRecord? { model.chats.discussions.first { $0.id == discussionID } }
    private var isBusy: Bool { model.chats.isDiscussionRunning(id: discussionID) || discussion?.status == .transitioning }

    private func isSourceProfileCurrentlyConsented(_ turn: DiscussionTurn) -> Bool {
        turn.sourceSharedMemoryConsent && turn.isShareable
            && model.profileAllowsSharedMemory(provider: turn.provider, profileID: turn.accountProfileID)
    }

    private func turnIsShareable(_ turn: DiscussionTurn) -> Bool {
        guard let discussion,
              model.profileAllowsSharedMemory(provider: discussion.provider, profileID: discussion.accountProfileID) else { return false }
        return isSourceProfileCurrentlyConsented(turn)
    }

    var body: some View {
        // Keeps layout changes elsewhere, such as typing in the composer, from
        // measuring every message again.
        GeometryReader { _ in
            if let discussion { transcript(discussion) }
        }
    }

    private func transcript(_ discussion: DiscussionRecord) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if discussion.turns.isEmpty {
                        ContentUnavailableView(
                            "What would you like to discuss?",
                            systemImage: "bubble.left",
                            description: Text("This conversation is independent of any Git project. You can review a handoff before creating or linking a project.")
                        )
                        .frame(maxWidth: .infinity, minHeight: 230)
                    }
                    RecentTurns(model: model, turns: discussion.turns, spacing: 14, proxy: proxy) { turnBubble($0) }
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
}

/// A project session's messages, from its shared memory.
struct ProjectTranscript: View {
    let model: AppModel

    var body: some View {
        // As in a chat's transcript.
        GeometryReader { _ in transcript }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let turns = model.memorySnapshot?.turns, !turns.isEmpty {
                        RecentTurns(model: model, turns: turns, spacing: 12, proxy: proxy) { turn in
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

    private func messageBubble(label: String, text: String, alignment: HorizontalAlignment, color: Color, id: String, rendersMarkdown: Bool = false) -> some View {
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
}
