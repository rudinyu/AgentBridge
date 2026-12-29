import AgentBridgeCore
import SwiftUI

/// Which files of one session's diff show their lines. Every expanded file is a
/// text view of its own, and laying out a hundred of them at once blocks the
/// window for many seconds, so only the first ones are expanded up front.
struct DiffFileExpansion: Equatable {
    /// One batch: what is expanded up front, and what "Show more diffs" adds.
    static let fileLimit = 20
    static let lineLimit = 4_000

    private(set) var paths: Set<String> = []

    /// Fits the state to a loaded diff. Files that were expanded stay so, the
    /// first ones are added while there is room for them, and `needed` files,
    /// which hold comments, are always expanded. An equal diff changes nothing.
    mutating func update(for diff: WorkspaceChangeDiff, needed: Set<String>) {
        let files = Self.expandable(in: diff)
        let present = Set(files.map(\.path))
        paths.formIntersection(present)
        if paths.count < Self.fileLimit {
            addBatch(from: files, count: paths.count, lines: files.reduce(0) { $0 + (paths.contains($1.path) ? $1.patchLineCount : 0) })
        }
        paths.formUnion(needed.intersection(present))
    }

    mutating func show(_ path: String) { paths.insert(path) }

    /// The next files that are still collapsed, at least one.
    mutating func showMore(in diff: WorkspaceChangeDiff, needed: Set<String>) {
        paths.formUnion(needed)
        addBatch(from: Self.expandable(in: diff), count: 0, lines: 0)
    }

    func collapsedPaths(in diff: WorkspaceChangeDiff, needed: Set<String>) -> [String] {
        Self.expandable(in: diff).map(\.path).filter { !paths.contains($0) && !needed.contains($0) }
    }

    /// Binary and too long files say so in place of a diff, so they are never collapsed.
    static func expandable(in diff: WorkspaceChangeDiff) -> [ChangeFileDiff] {
        diff.files.filter(ReviewDraftModel.isCommentable)
    }

    private mutating func addBatch(from files: [ChangeFileDiff], count: Int, lines: Int) {
        var count = count, lines = lines
        for file in files where !paths.contains(file.path) {
            guard count < Self.fileLimit else { return }
            lines += file.patchLineCount
            // One file goes in whatever its length, or it could never be shown.
            guard count == 0 || lines <= Self.lineLimit else { return }
            paths.insert(file.path)
            count += 1
        }
    }
}

private extension ChangeFileDiff {
    var patchLineCount: Int { patch.utf8.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 } }
}

/// Every changed file with its restore button, and the diffs of the expanded ones.
struct ChangeFileList: View {
    let model: AppModel
    let sessionID: UUID
    let diff: WorkspaceChangeDiff
    let draft: SessionReviewDraft
    let review: ReviewDraftModel.Review?
    /// Given with the diff: read here, it would be empty for a moment when the
    /// diff is cleared, and every file would be expanded just to be removed.
    let collapsed: Set<String>
    let isInUse: Bool

    var body: some View {
        // Not a lazy stack: one hung the window while an assistive app read it.
        VStack(alignment: .leading, spacing: 8) {
            ForEach(diff.files, id: \.path) { file in
                ChangeFileRow(
                    model: model,
                    sessionID: sessionID,
                    file: file,
                    isCollapsed: collapsed.contains(file.path),
                    placed: review?.placed[file.path] ?? [],
                    outdated: review?.outdated[file.path] ?? [],
                    showsEditor: draft.editor?.path == file.path,
                    editorLines: draft.editor?.path == file.path ? review?.editorLines : nil,
                    isInUse: isInUse
                )
            }
        }
    }
}

/// The header and the diff are views of their own, so a session that starts or
/// stops being in use redraws the headers and none of the diffs.
private struct ChangeFileRow: View {
    let model: AppModel
    let sessionID: UUID
    let file: ChangeFileDiff
    let isCollapsed: Bool
    let placed: [ReviewDraftModel.Review.Placed]
    let outdated: [DiffReviewComment]
    let showsEditor: Bool
    let editorLines: ClosedRange<Int>?
    let isInUse: Bool

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                ChangeFileHeader(model: model, sessionID: sessionID, path: file.path, status: file.status, isCollapsed: isCollapsed, isInUse: isInUse)
                if file.isBinary {
                    Text("Binary diff; file content is represented as binary.")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if file.isTooLargeToDisplay {
                    Text("This file's diff is too long to show here, but it is still part of the change. Export the patch to review it.")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    if file.hasUndecodableText {
                        Text("This file is not UTF-8, so some characters are shown as �. The original bytes are kept in the patch.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if !isCollapsed {
                        DiffFileReview(
                            model: model,
                            sessionID: sessionID,
                            file: file,
                            patch: model.changes.drafts.patch(for: file),
                            placed: placed,
                            outdated: outdated,
                            showsEditor: showsEditor,
                            editorLines: editorLines
                        )
                    }
                }
            }
        }
    }
}

private struct ChangeFileHeader: View {
    let model: AppModel
    let sessionID: UUID
    let path: String
    let status: ChangeFileStatus
    let isCollapsed: Bool
    let isInUse: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if isCollapsed {
                // Selectable text is a view of its own that is slow to draw by the hundred.
                Text(path).font(.caption.monospaced())
            } else {
                Text(path).font(.caption.monospaced()).textSelection(.enabled)
            }
            Text(status.rawValue).font(.caption2).foregroundStyle(.secondary)
            Spacer()
            if isCollapsed {
                Button(model.localized("Show diff")) { model.changes.showDiff(of: path, for: sessionID) }
                    .accessibilityLabel(model.localizedFormat("Show the diff of %@", path))
            }
            Button("Reject / restore file", role: .destructive) { model.changes.restoreChangeFile(path) }
                .disabled(isInUse)
        }
    }
}

/// Says that some diffs are not shown yet. It is above the files and next to the
/// buttons that accept or apply them.
struct CollapsedDiffsNotice: View {
    let model: AppModel
    let sessionID: UUID
    let collapsed: Int
    let total: Int

    var body: some View {
        if collapsed > 0 {
            HStack(alignment: .firstTextBaseline) {
                Label(model.localizedFormat("Files whose diff is collapsed and not shown yet: %@ of %@. Accepting or applying includes them.", String(collapsed), String(total)), systemImage: "eye.slash")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button(model.localized("Show more diffs")) { model.changes.showMoreDiffs(for: sessionID) }
                    .controlSize(.small)
            }
        }
    }
}
