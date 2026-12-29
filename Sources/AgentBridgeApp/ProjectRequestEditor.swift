import AgentBridgeCore
import AppKit
import SwiftUI

/// A text field of a project session with images and `@` file references. Give
/// it the session's identity, so that undo, unfinished input-method text and
/// the file list stay with the session they belong to.
struct ProjectRequestEditor: View {
    let model: AppModel
    let sessionID: UUID
    let field: SessionReviewDraft.Field
    let placeholder: String
    let heights: ClosedRange<CGFloat>
    let isLocked: Bool
    /// Over the text at the bottom of the window, so the text does not move.
    var listsFilesAbove = false

    @State private var completion = FileReferenceCompletion()

    private var draft: SessionReviewDraft { model.changes.drafts.draft(for: sessionID) }
    private var images: [PendingImageAttachment] { draft.images(in: field) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if listsFilesAbove { FileReferenceList(model: model, completion: completion) }
            VStack(alignment: .leading, spacing: 6) {
                if !images.isEmpty {
                    PendingImageStrip(images: images, isLocked: isLocked) { image in
                        draft.removeImages([image.id], from: field)
                    }
                }
                HStack(alignment: .bottom, spacing: 6) {
                    AttachImagesButton(model: model, attachedCount: images.count, isLocked: isLocked, onImages: addImages)
                        .padding(.bottom, 8)
                        .padding(.leading, 6)
                    ComposerTextView(
                        text: text,
                        placeholder: placeholder,
                        isEditable: !isLocked,
                        onImages: addImages,
                        onSubmit: nil,
                        completion: completion,
                        takesInitialFocus: false,
                        heights: heights
                    )
                    .frame(minHeight: heights.lowerBound, maxHeight: heights.upperBound)
                }
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(.quaternary))
            if !listsFilesAbove { FileReferenceList(model: model, completion: completion) }
            if !images.isEmpty {
                Text("Attached images are kept in memory only: a failed run keeps them, quitting AgentBridge does not.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            let service = model.service, id = sessionID
            completion.loadPaths = { try await service?.referenceableFilePaths(sessionID: id) ?? [] }
            completion.announce = { [weak model] path, position, count in
                guard let model, let window = NSApp.keyWindow else { return }
                NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                    .announcement: model.localizedFormat("%@, file %@ of %@", path, String(position), String(count)),
                    .priority: NSAccessibilityPriorityLevel.high.rawValue
                ])
            }
        }
    }

    private var text: Binding<String> {
        switch field {
        case .run: Bindable(draft).runRequest
        case .plan: Bindable(draft).requestText
        }
    }

    private func addImages(_ images: [PendingImageAttachment]) {
        model.addProjectImages(images, to: field, sessionID: sessionID)
    }
}

/// The files that match the `@…` being typed. The text field keeps the
/// keyboard, and a click or VoiceOver can choose a file as well.
private struct FileReferenceList: View {
    let model: AppModel
    let completion: FileReferenceCompletion

    var body: some View {
        if completion.isOpen {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(completion.matches.enumerated()), id: \.element) { index, path in
                    Button { completion.insert(path) } label: { row(path) }
                        .buttonStyle(.plain)
                        .background(index == completion.selectedIndex ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityLabel(Text(verbatim: path))
                        .accessibilityAddTraits(index == completion.selectedIndex ? .isSelected : [])
                }
                Text("Arrow keys choose, Return or Tab inserts, Esc closes.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 3)
            }
            .padding(4)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Matching project files")
        } else if completion.isLoading {
            Text("Loading project files…").font(.caption2).foregroundStyle(.secondary)
        } else if let problem = completion.problem {
            Text(model.localizedFormat("Project files could not be listed: %@", model.localized(problem)))
                .font(.caption2).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ path: String) -> some View {
        let name = (path as NSString).lastPathComponent
        let folder = (path as NSString).deletingLastPathComponent
        return HStack(spacing: 6) {
            Text(verbatim: name).font(.callout)
            Text(verbatim: folder).font(.caption).foregroundStyle(.secondary).truncationMode(.head)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}
