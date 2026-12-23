import Darwin
import Foundation

/// The image formats a chat turn may carry. Every provider AgentBridge talks to
/// (Codex, Claude, Ollama, and OpenAI-compatible vision servers) accepts these.
public enum ChatImageMediaType: String, Codable, CaseIterable, Sendable {
    case png = "image/png"
    case jpeg = "image/jpeg"
    case gif = "image/gif"
    case webp = "image/webp"

    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .gif: "gif"
        case .webp: "webp"
        }
    }

    /// Identifies the format from the file's leading bytes. The name or the
    /// extension a file arrived with is never trusted.
    public static func sniff(_ data: Data) -> ChatImageMediaType? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) { return .gif }
        if bytes.count >= 12,
           bytes.starts(with: Array("RIFF".utf8)),
           Array(bytes[8..<12]) == Array("WEBP".utf8) {
            return .webp
        }
        return nil
    }
}

/// An image the user attached to a chat turn. The bytes live in the
/// discussion's private attachment folder; the transcript keeps only this record.
public struct ChatAttachment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let mediaType: ChatImageMediaType
    public let byteCount: Int

    public init(id: UUID = UUID(), mediaType: ChatImageMediaType, byteCount: Int) {
        self.id = id
        self.mediaType = mediaType
        self.byteCount = byteCount
    }

    /// The stored file name, derived only from the id and the sniffed type.
    public var fileName: String { "\(id.uuidString.lowercased()).\(mediaType.fileExtension)" }

    public var isValid: Bool {
        (1...ChatImagePayload.maximumBytes).contains(byteCount)
    }
}

/// Validated image bytes ready to send to a provider.
public struct ChatImagePayload: Equatable, Sendable {
    /// Stays under the 5 MB per-image limit providers apply to base64 images.
    public static let maximumBytes = 3_750_000
    public static let maximumImagesPerTurn = 4

    public let mediaType: ChatImageMediaType
    public let data: Data

    public init(data: Data) throws {
        guard !data.isEmpty else {
            throw AgentBridgeError.invalidInput("The attached image is empty.")
        }
        guard data.count <= Self.maximumBytes else {
            throw AgentBridgeError.invalidInput("Each attached image can be at most \(Self.maximumBytes / 1_000_000) MB; resize it and try again.")
        }
        guard let mediaType = ChatImageMediaType.sniff(data) else {
            throw AgentBridgeError.invalidInput("Only PNG, JPEG, GIF and WebP images can be attached.")
        }
        self.mediaType = mediaType
        self.data = data
    }

    public var base64: String { data.base64EncodedString() }
    public var dataURL: String { "data:\(mediaType.rawValue);base64,\(base64)" }

    public static func validateCount(_ count: Int) throws {
        guard count <= maximumImagesPerTurn else {
            throw AgentBridgeError.invalidInput("A message can carry at most \(maximumImagesPerTurn) images.")
        }
    }
}

/// Private on-disk storage for chat images: one folder per discussion, mode
/// 0700, each image a 0600 file named by its attachment id.
public struct ChatAttachmentStore: Sendable {
    public let rootURL: URL

    public init(rootURL: URL) throws {
        guard rootURL.isFileURL, rootURL.path.hasPrefix("/"), !rootURL.path.contains("\0") else {
            throw AgentBridgeError.invalidInput("Chat attachment storage requires an absolute local path.")
        }
        self.rootURL = rootURL.standardizedFileURL
        try AuditStore.createPrivateDirectory(self.rootURL)
    }

    /// Reads the images of another data root without creating or changing
    /// anything there.
    private init(readingFrom rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    public func directoryURL(discussionID: UUID) -> URL {
        rootURL.appendingPathComponent(discussionID.uuidString.lowercased(), isDirectory: true)
    }

    public func fileURL(for attachment: ChatAttachment, discussionID: UUID) -> URL {
        directoryURL(discussionID: discussionID).appendingPathComponent(attachment.fileName, isDirectory: false)
    }

    /// Writes each image as a new private file. Nothing is overwritten; if a
    /// write fails, the files already written for this call are removed.
    public func save(_ payloads: [ChatImagePayload], discussionID: UUID) throws -> [ChatAttachment] {
        try ChatImagePayload.validateCount(payloads.count)
        guard !payloads.isEmpty else { return [] }
        let directory = directoryURL(discussionID: discussionID)
        try AuditStore.createPrivateDirectory(directory)
        var saved: [ChatAttachment] = []
        do {
            for payload in payloads {
                let attachment = ChatAttachment(mediaType: payload.mediaType, byteCount: payload.data.count)
                try Self.writeNewPrivateFile(payload.data, to: fileURL(for: attachment, discussionID: discussionID))
                saved.append(attachment)
            }
        } catch {
            remove(saved, discussionID: discussionID)
            throw error
        }
        return saved
    }

    /// Reads an image back and checks it is still the file that was saved.
    public func load(_ attachment: ChatAttachment, discussionID: UUID) throws -> ChatImagePayload {
        let url = fileURL(for: attachment, discussionID: discussionID)
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw AgentBridgeError.persistence("An attached image is missing or is a symbolic link.")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == getuid(),
              Int(info.st_size) == attachment.byteCount else {
            throw AgentBridgeError.persistence("An attached image changed on disk and will not be sent.")
        }
        let data = try handle.readToEnd() ?? Data()
        let payload = try ChatImagePayload(data: data)
        guard payload.mediaType == attachment.mediaType, data.count == attachment.byteCount else {
            throw AgentBridgeError.persistence("An attached image changed on disk and will not be sent.")
        }
        return payload
    }

    public func remove(_ attachments: [ChatAttachment], discussionID: UUID) {
        for attachment in attachments {
            try? FileManager.default.removeItem(at: fileURL(for: attachment, discussionID: discussionID))
        }
    }

    public func removeAll(discussionID: UUID) {
        try? FileManager.default.removeItem(at: directoryURL(discussionID: discussionID))
    }

    /// Copies `attachments` of one discussion from the attachment folder of
    /// another data root, which is only read. An image already missing there is
    /// skipped, so it cannot block moving the root; a link or a changed file is
    /// an error. An identical copy already here is kept, so a retry works; a
    /// different one is an error and is not replaced.
    func importImages(_ attachments: [ChatAttachment], discussionID: UUID, from sourceRootURL: URL) throws {
        let source = ChatAttachmentStore(readingFrom: sourceRootURL)
        guard !attachments.isEmpty, source.rootURL.path != rootURL.path else { return }
        for folder in [source.rootURL, source.directoryURL(discussionID: discussionID)] {
            guard let type = try Self.fileType(at: folder) else { return }
            guard type == mode_t(S_IFDIR) else { throw Self.unsafeSourceImage }
        }
        let directory = directoryURL(discussionID: discussionID)
        for attachment in attachments {
            guard let type = try Self.fileType(at: source.fileURL(for: attachment, discussionID: discussionID)) else { continue }
            guard type == mode_t(S_IFREG),
                  let payload = try? source.load(attachment, discussionID: discussionID) else {
                throw Self.unsafeSourceImage
            }
            try AuditStore.createPrivateDirectory(directory)
            let destination = fileURL(for: attachment, discussionID: discussionID)
            if let existingType = try Self.fileType(at: destination) {
                guard existingType == mode_t(S_IFREG),
                      (try? load(attachment, discussionID: discussionID))?.data == payload.data else {
                    throw AgentBridgeError.persistence("The destination data root already has a different chat image \(attachment.fileName); the source is unchanged. Resolve the conflict first.")
                }
                continue
            }
            // Written under another name first, so an interrupted copy never
            // leaves a partial image that a retry would report as different.
            let temporary = directory.appendingPathComponent(".migration-\(UUID().uuidString.lowercased()).tmp", isDirectory: false)
            try Self.writeNewPrivateFile(payload.data, to: temporary)
            defer { _ = unlink(temporary.path) }
            guard link(temporary.path, destination.path) == 0 else {
                throw AgentBridgeError.persistence("Could not write the attached image.")
            }
        }
    }

    private static var unsafeSourceImage: AgentBridgeError {
        .persistence("A chat image in the old data root was changed or is not a regular file; source data is unchanged.")
    }

    /// The type of what is at `url`, not following a link; nil when nothing is there.
    private static func fileType(at url: URL) throws -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw AgentBridgeError.persistence("Could not safely inspect a chat image; source data is unchanged.")
        }
        return info.st_mode & mode_t(S_IFMT)
    }

    static func writeNewPrivateFile(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else {
            throw AgentBridgeError.persistence("Could not create a private file for the attached image.")
        }
        var succeeded = false
        defer {
            _ = close(descriptor)
            if !succeeded { _ = unlink(url.path) }
        }
        let written = data.withUnsafeBytes { buffer -> Bool in
            guard var pointer = buffer.baseAddress else { return true }
            var remaining = buffer.count
            while remaining > 0 {
                let count = write(descriptor, pointer, remaining)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                remaining -= count
                pointer = pointer.advanced(by: count)
            }
            return true
        }
        guard written, fsync(descriptor) == 0 else {
            throw AgentBridgeError.persistence("Could not write the attached image.")
        }
        succeeded = true
    }
}
