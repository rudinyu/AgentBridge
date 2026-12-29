import Darwin
import Foundation

/// What a user has written in a session and has not sent: the message or run
/// request, and for isolated changes the change request, the comments on the
/// diff, and the open editor.
public struct ReviewDraft: Codable, Equatable, Sendable {
    /// The comment being written or edited.
    public struct Editor: Codable, Equatable, Sendable {
        /// The comment being edited, or nil for a new one.
        public var commentID: UUID?
        public var path: String
        public var lines: [DiffLine]
        public var text: String

        public init(commentID: UUID? = nil, path: String, lines: [DiffLine], text: String = "") {
            self.commentID = commentID
            self.path = path
            self.lines = lines
            self.text = text
        }
    }

    /// The next message of a conversation, or the "Run request" of a change run.
    public var runRequest: String
    /// `runRequest` was filled from a handoff and the user has not edited it yet.
    public var runRequestIsHandoff: Bool
    /// The "What should change?" text.
    public var requestText: String
    /// The comments block last added to `requestText`, so adding again replaces it.
    public var insertedBlock: String?
    public var comments: [DiffReviewComment]
    public var editor: Editor?
    /// The issues added to the change request, so a pull request can offer to
    /// name them. Only which ones, not their text. Nil in older files.
    public var importedIssues: [GitHubIssueReference]?

    public init(
        runRequest: String = "",
        runRequestIsHandoff: Bool = false,
        requestText: String = "",
        insertedBlock: String? = nil,
        comments: [DiffReviewComment] = [],
        editor: Editor? = nil,
        importedIssues: [GitHubIssueReference]? = nil
    ) {
        self.runRequest = runRequest
        self.runRequestIsHandoff = runRequestIsHandoff
        self.requestText = requestText
        self.insertedBlock = insertedBlock
        self.comments = comments
        self.editor = editor
        self.importedIssues = importedIssues
    }

    /// An issue that is not valid is left out, so that it cannot cost the user the rest.
    private struct SavedIssue: Decodable {
        let reference: GitHubIssueReference?
        init(from decoder: Decoder) { reference = try? GitHubIssueReference(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runRequest = try container.decode(String.self, forKey: .runRequest)
        runRequestIsHandoff = try container.decode(Bool.self, forKey: .runRequestIsHandoff)
        requestText = try container.decode(String.self, forKey: .requestText)
        insertedBlock = try container.decodeIfPresent(String.self, forKey: .insertedBlock)
        comments = try container.decode([DiffReviewComment].self, forKey: .comments)
        editor = try container.decodeIfPresent(Editor.self, forKey: .editor)
        importedIssues = try container.decodeIfPresent([SavedIssue].self, forKey: .importedIssues)?.compactMap(\.reference)
    }

    /// Nothing the user would miss: an inserted block is only a note about the text.
    /// Imported issues outlast the request text, which is cleared long before the pull request.
    public var isEmpty: Bool {
        runRequest.isEmpty && requestText.isEmpty && comments.isEmpty && editor == nil && importedIssues?.isEmpty != false
    }
}

/// A saved draft and the revision it was read at.
public struct StoredReviewDraft: Equatable, Sendable {
    public let draft: ReviewDraft
    /// nil when nothing is saved.
    public let revision: UUID?

    public init(draft: ReviewDraft, revision: UUID?) {
        self.draft = draft
        self.revision = revision
    }
}

public enum ReviewDraftSaveOutcome: Equatable, Sendable {
    case saved
    /// Another window or process saved a draft this one has not seen. Nothing was written.
    case conflict
    /// The session was removed, so there is nothing to keep the draft for.
    case sessionRemoved
}

/// Unsent review drafts, one private file per session beside the session index.
/// They can hold quoted source code and the user's own words, so they stay out of the
/// workspace data folder, which can be synced, and out of audit events.
struct ReviewDraftStore {
    static let formatVersion = 1
    static let maximumFileSize = 8 * 1_024 * 1_024

    let directoryURL: URL

    init(storeRootURL: URL) {
        directoryURL = storeRootURL.appendingPathComponent("review-drafts", isDirectory: true)
    }

    private struct Version: Decodable {
        let version: Int
    }

    private struct File: Codable {
        let version: Int
        let sessionID: UUID
        let revision: UUID
        let draft: ReviewDraft
    }

    func fileURL(for sessionID: UUID) -> URL {
        directoryURL.appendingPathComponent("\(sessionID.uuidString.lowercased()).json")
    }

    /// The saved draft, or an empty one. Files are replaced by renaming, so a
    /// reader never sees half of one and needs no lock.
    func load(sessionID: UUID) throws -> StoredReviewDraft {
        guard let file = try read(sessionID: sessionID) else { return StoredReviewDraft(draft: ReviewDraft(), revision: nil) }
        return StoredReviewDraft(draft: file.draft, revision: file.revision)
    }

    /// Saves `draft` as `revision` if the file still holds a revision in
    /// `replacing`, or is not there. An empty draft deletes the file. A file that
    /// cannot be read is left alone and reported.
    ///
    /// `sessionExists` is asked under the lock that removal also takes after it
    /// marked the session removed, so a late save cannot bring the file back.
    func save(
        _ draft: ReviewDraft,
        sessionID: UUID,
        revision: UUID,
        replacing: Set<UUID>,
        sessionExists: () throws -> Bool
    ) throws -> ReviewDraftSaveOutcome {
        let data: Data
        do {
            data = try JSONEncoder().encode(File(version: Self.formatVersion, sessionID: sessionID, revision: revision, draft: draft))
        } catch {
            throw AgentBridgeError.persistence("Could not write the review drafts.")
        }
        guard data.count <= Self.maximumFileSize else {
            throw AgentBridgeError.persistence("The review drafts are too large to save.")
        }
        try AuditStore.createPrivateDirectory(directoryURL)
        return try withLock {
            guard try sessionExists() else { return .sessionRemoved }
            let current = try read(sessionID: sessionID)
            if let current, !replacing.contains(current.revision) { return .conflict }
            if draft.isEmpty {
                if current != nil { try delete(sessionID: sessionID) }
            } else {
                try write(data, to: fileURL(for: sessionID))
            }
            return .saved
        }
    }

    /// Deletes the session's file whatever it holds.
    func remove(sessionID: UUID) throws {
        var metadata = stat()
        // Without the folder there is no draft, and none is created just to look.
        guard lstat(directoryURL.path, &metadata) == 0 else { return }
        try AuditStore.createPrivateDirectory(directoryURL)
        try withLock { try delete(sessionID: sessionID) }
    }

    private func delete(sessionID: UUID) throws {
        guard unlink(fileURL(for: sessionID).path) == 0 || errno == ENOENT else {
            throw AgentBridgeError.persistence("Could not delete the review drafts.")
        }
    }

    private func read(sessionID: UUID) throws -> File? {
        var directory = stat()
        guard lstat(directoryURL.path, &directory) == 0 else { return nil }
        guard (directory.st_mode & S_IFMT) == S_IFDIR else {
            throw AgentBridgeError.persistence("The saved review drafts are not in a private regular file.")
        }
        let descriptor = open(fileURL(for: sessionID).path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw AgentBridgeError.persistence("The saved review drafts are not in a private regular file.")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == getuid(), metadata.st_nlink <= 1 else {
            throw AgentBridgeError.persistence("The saved review drafts are not in a private regular file.")
        }
        guard metadata.st_size <= off_t(Self.maximumFileSize) else {
            throw AgentBridgeError.persistence("The saved review drafts exceed the size limit.")
        }
        let data: Data
        do {
            data = try handle.read(upToCount: Self.maximumFileSize) ?? Data()
        } catch {
            throw AgentBridgeError.persistence("The saved review drafts could not be read.")
        }
        // The version first: a newer format may not decode as this one.
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else {
            throw AgentBridgeError.persistence("The saved review drafts are damaged.")
        }
        guard version.version <= Self.formatVersion else {
            throw AgentBridgeError.persistence("The saved review drafts are from a newer version of AgentBridge.")
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.version == Self.formatVersion, file.sessionID == sessionID else {
            throw AgentBridgeError.persistence("The saved review drafts are damaged.")
        }
        return file
    }

    private func write(_ data: Data, to url: URL) throws {
        let failure = AgentBridgeError.persistence("Could not write the review drafts.")
        let temporaryURL = directoryURL.appendingPathComponent(".draft-\(UUID().uuidString.lowercased()).tmp")
        let descriptor = open(temporaryURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw failure }
        defer { _ = unlink(temporaryURL.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            throw failure
        }
        guard rename(temporaryURL.path, url.path) == 0 else { throw failure }
    }

    private func withLock<T>(_ operation: () throws -> T) throws -> T {
        try PrivateLockFile.withLock(
            at: directoryURL.appendingPathComponent(".lock"),
            error: { _ in AgentBridgeError.persistence("Could not lock the review drafts.") },
            operation
        )
    }
}

extension BridgeService {
    /// The unsent review draft saved for a session. Reading it sends nothing.
    public func reviewDraft(sessionID: UUID) throws -> StoredReviewDraft {
        try ReviewDraftStore(storeRootURL: store.rootURL).load(sessionID: sessionID)
    }

    /// Saves a review draft unless another window or process saved a revision not
    /// in `replacing`. Its content is never written to audit events.
    public func saveReviewDraft(
        _ draft: ReviewDraft,
        sessionID: UUID,
        revision: UUID,
        replacing: Set<UUID>
    ) throws -> ReviewDraftSaveOutcome {
        try ReviewDraftStore(storeRootURL: store.rootURL).save(draft, sessionID: sessionID, revision: revision, replacing: replacing) {
            try store.session(id: sessionID) != nil
        }
    }

    /// Deletes a session's saved review draft, readable or not.
    public func deleteReviewDraft(sessionID: UUID) throws {
        try ReviewDraftStore(storeRootURL: store.rootURL).remove(sessionID: sessionID)
    }
}
