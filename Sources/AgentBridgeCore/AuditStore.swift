import Darwin
import Foundation

public final class AuditStore: @unchecked Sendable {
    public let rootURL: URL
    public let workspaceRootURL: URL?
    public let workspacesURL: URL
    public let sharedMemoryURL: URL
    public let managedWorkspaceRootURLs: [URL]
    private let sessionsURL: URL
    private let eventsURL: URL
    private let settingsURL: URL
    private let storeLockURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()
    private let maxFileSize = 10 * 1_024 * 1_024
    /// Past this size the session index is compacted before the next save, once it
    /// has also doubled since the last compaction (so data that cannot shrink is
    /// not rewritten on every save).
    private let sessionIndexCompactionSize = 2 * 1_024 * 1_024
    /// Guarded by `lock`, like every other piece of state here.
    private var compactedSessionIndexSize = 0
    private var sessionIndexCache: (signature: AuditCompaction.FileSignature, sessions: [UUID: SessionRecord])?
    private var eventsCache: (path: String, signature: AuditCompaction.FileSignature, events: [AuditEvent])?

    public convenience init(rootURL: URL, fileManager: FileManager = .default) throws {
        try self.init(
            rootURL: rootURL,
            workspaceRootURL: rootURL,
            managedWorkspaceRoots: [],
            fileManager: fileManager
        )
    }

    public init(
        rootURL: URL,
        workspaceRootURL: URL?,
        managedWorkspaceRoots: [URL],
        fileManager: FileManager = .default
    ) throws {
        self.rootURL = rootURL.standardizedFileURL
        self.workspaceRootURL = workspaceRootURL?.standardizedFileURL
        self.fileManager = fileManager
        let workspaceRoots = (workspaceRootURL.map { [$0] } ?? []) + managedWorkspaceRoots + [rootURL]
        var seenRoots = Set<String>()
        self.managedWorkspaceRootURLs = workspaceRoots.filter { seenRoots.insert($0.path).inserted }
        self.workspacesURL = (workspaceRootURL ?? rootURL).standardizedFileURL.appendingPathComponent("workspaces", isDirectory: true)
        self.sharedMemoryURL = (workspaceRootURL ?? rootURL).standardizedFileURL.appendingPathComponent("shared-memory", isDirectory: true)
        self.sessionsURL = self.rootURL.appendingPathComponent("sessions.jsonl")
        self.eventsURL = self.rootURL.appendingPathComponent("events", isDirectory: true)
        self.settingsURL = self.rootURL.appendingPathComponent("settings.json")
        self.storeLockURL = self.rootURL.appendingPathComponent(".store.lock")
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601

        try Self.createPrivateDirectory(self.rootURL, fileManager: fileManager)
        if let workspaceRootURL {
            try Self.requireDirectory(workspaceRootURL.standardizedFileURL)
            try Self.createPrivateDirectory(workspacesURL, fileManager: fileManager)
        }
        try Self.createPrivateDirectory(eventsURL, fileManager: fileManager)
        try Self.secureExistingFile(sessionsURL, fileManager: fileManager)
        try Self.secureExistingFile(storeLockURL, fileManager: fileManager)
    }

    public func loadSettings() throws -> BridgeSettings {
        try withStoreLock(exclusive: false) { try readSettingsFile() }
    }

    public func saveSettings(_ settings: BridgeSettings) throws {
        try withStoreLock(exclusive: true) { try writeSettingsFile(settings) }
    }

    /// Reads the saved settings, applies `change` and writes the result, all
    /// under one exclusive lock, so a field another process or window saved in
    /// the meantime is kept instead of being overwritten by a stale copy.
    @discardableResult
    public func updateSettings(_ change: (inout BridgeSettings) throws -> Void) throws -> BridgeSettings {
        try withStoreLock(exclusive: true) {
            var settings = try readSettingsFile()
            try change(&settings)
            try writeSettingsFile(settings)
            return settings
        }
    }

    private func readSettingsFile() throws -> BridgeSettings {
        guard fileManager.fileExists(atPath: settingsURL.path) else { return BridgeSettings() }
        try Self.requireRegularFile(settingsURL)
        let attributes = try fileManager.attributesOfItem(atPath: settingsURL.path)
        guard (attributes[.size] as? NSNumber)?.intValue ?? 0 <= 256_000 else {
            throw AgentBridgeError.persistence("The settings file exceeds the size limit.")
        }
        do {
            return try decoder.decode(BridgeSettings.self, from: Data(contentsOf: settingsURL))
        } catch {
            throw AgentBridgeError.persistence("The settings file is malformed.")
        }
    }

    private func writeSettingsFile(_ settings: BridgeSettings) throws {
        if fileManager.fileExists(atPath: settingsURL.path) { try Self.requireRegularFile(settingsURL) }
        do {
            let data = try encoder.encode(settings)
            try data.write(to: settingsURL, options: .atomic)
            try Self.setPrivateFilePermissions(settingsURL, fileManager: fileManager)
        } catch let error as AgentBridgeError {
            throw error
        } catch {
            throw AgentBridgeError.persistence("Could not write the settings file.")
        }
    }

    public func saveSession(_ session: SessionRecord) throws {
        try withStoreLock(exclusive: true) {
            do {
                let data = try encoder.encode(session)
                try compactSessionIndexIfNeeded(incomingBytes: data.count + 1)
                try Self.appendJSONLine(data, to: sessionsURL, fileManager: fileManager, maximumSize: maxFileSize)
            } catch let error as AgentBridgeError {
                throw error
            } catch {
                throw AgentBridgeError.persistence("Could not write the session index.")
            }
        }
    }

    /// Appends several session records in one write, so a root migration
    /// repoints its sessions together or not at all.
    public func saveSessions(_ sessions: [SessionRecord]) throws {
        guard !sessions.isEmpty else { return }
        try withStoreLock(exclusive: true) {
            do {
                var data = Data()
                for (index, session) in sessions.enumerated() {
                    if index > 0 { data.append(0x0A) }
                    data.append(try encoder.encode(session))
                }
                try compactSessionIndexIfNeeded(incomingBytes: data.count + 1)
                try Self.appendJSONLine(data, to: sessionsURL, fileManager: fileManager, maximumSize: maxFileSize)
            } catch let error as AgentBridgeError {
                throw error
            } catch {
                throw AgentBridgeError.persistence("Could not write the session index.")
            }
        }
    }

    /// The sessions, newest first. Removed sessions are left out unless
    /// `includingRemoved`, which only usage statistics need.
    public func loadSessions(includingRemoved: Bool = false) throws -> [SessionRecord] {
        try withStoreLock(exclusive: false) {
            try sessionIndex().values
                .filter { includingRemoved || $0.removedAt == nil }
                .sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    /// The session, or nil if there is none or it was removed.
    public func session(id: UUID) throws -> SessionRecord? {
        try withStoreLock(exclusive: false) {
            guard let session = try sessionIndex()[id], session.removedAt == nil else { return nil }
            return session
        }
    }

    /// The newest record of each session. The decoded index is reused until the
    /// file changes, which another process appending also does, so each lookup no
    /// longer parses the whole index. Callers hold the store lock.
    private func sessionIndex() throws -> [UUID: SessionRecord] {
        try Self.requireRegularFile(sessionsURL)
        guard let signature = AuditCompaction.signature(of: sessionsURL) else { return [:] }
        guard signature.size <= maxFileSize else {
            throw AgentBridgeError.persistence("The session index exceeds the size limit.")
        }
        if let cached = sessionIndexCache, cached.signature == signature { return cached.sessions }
        guard let data = try? Data(contentsOf: sessionsURL) else { return [:] }
        let sessions = AuditCompaction.latestSessions(in: data, decoder: decoder)
        sessionIndexCache = (signature, sessions)
        return sessions
    }

    /// Rewrites the index with one line per session when it has grown large. It
    /// otherwise only ever grew, and at the size limit no session could be saved.
    private func compactSessionIndexIfNeeded(incomingBytes: Int) throws {
        guard let signature = AuditCompaction.signature(of: sessionsURL) else { return }
        let wouldExceedLimit = signature.size + incomingBytes > maxFileSize
        let grown = signature.size > sessionIndexCompactionSize && signature.size > 2 * compactedSessionIndexSize
        guard wouldExceedLimit || grown else { return }
        try compactSessionIndex()
    }

    func compactSessionIndex() throws {
        guard fileManager.fileExists(atPath: sessionsURL.path) else { return }
        try Self.requireRegularFile(sessionsURL)
        try AuditCompaction.compactSessionIndex(at: sessionsURL, decoder: decoder, encoder: encoder)
        compactedSessionIndexSize = AuditCompaction.signature(of: sessionsURL)?.size ?? 0
        sessionIndexCache = nil
    }

    public func appendEvent(_ event: AuditEvent) throws {
        try withStoreLock(exclusive: true) {
            let path = eventsURL.appendingPathComponent("\(event.sessionID.uuidString.lowercased()).jsonl")
            do {
                let data = try encoder.encode(event)
                if let size = AuditCompaction.signature(of: path)?.size, size + data.count + 1 > maxFileSize {
                    try Self.requireRegularFile(path)
                    try AuditCompaction.trimOldOutputs(inEventsAt: path, decoder: decoder, encoder: encoder)
                }
                try Self.appendJSONLine(data, to: path, fileManager: fileManager, maximumSize: maxFileSize)
            } catch let error as AgentBridgeError {
                throw error
            } catch {
                throw AgentBridgeError.persistence("Could not write the audit event.")
            }
        }
    }

    /// The session's events. One without a file has none; a file that is there
    /// but cannot be read is an error, as usage limits count these events.
    public func events(sessionID: UUID) throws -> [AuditEvent] {
        try withStoreLock(exclusive: false) {
            let path = eventsURL.appendingPathComponent("\(sessionID.uuidString.lowercased()).jsonl")
            guard try Self.auditFileExists(path) else { return [] }
            guard let signature = AuditCompaction.signature(of: path) else {
                guard try Self.auditFileExists(path) else { return [] }
                throw Self.unreadableAuditFile(path)
            }
            guard signature.size <= maxFileSize else {
                throw AgentBridgeError.persistence("The audit file exceeds the size limit.")
            }
            if let cached = eventsCache, cached.path == path.path, cached.signature == signature { return cached.events }
            guard let data = try? Data(contentsOf: path) else {
                // It may have gone since it was checked.
                guard try Self.auditFileExists(path) else { return [] }
                throw Self.unreadableAuditFile(path)
            }
            let events = data.split(separator: 0x0A).compactMap { try? decoder.decode(AuditEvent.self, from: Data($0)) }
            eventsCache = (path.path, signature, events)
            return events
        }
    }

    public func cancellationRequestURL(for sessionID: UUID) -> URL {
        rootURL.appendingPathComponent("cancel-\(sessionID.uuidString.lowercased()).request")
    }

    public func requestCancellation(for sessionID: UUID) throws {
        guard let session = try session(id: sessionID), session.status == .running else {
            throw AgentBridgeError.sessionMismatch("This session has no running process.")
        }
        try requestCancellation(forRunID: sessionID)
    }

    /// Requests cancellation for any AgentBridge-managed run ID. Discussion
    /// runs share the existing cancellation channel without pretending to be
    /// Git-backed `SessionRecord`s.
    public func requestCancellation(forRunID runID: UUID) throws {
        do {
            let requestURL = cancellationRequestURL(for: runID)
            try Data("cancel".utf8).write(to: requestURL, options: .atomic)
            try Self.setPrivateFilePermissions(requestURL, fileManager: fileManager)
        } catch {
            throw AgentBridgeError.persistence("Could not create the cancellation request.")
        }
    }

    public func consumeCancellationRequest(for sessionID: UUID) -> Bool {
        let url = cancellationRequestURL(for: sessionID)
        guard fileManager.fileExists(atPath: url.path) else { return false }
        try? fileManager.removeItem(at: url)
        return true
    }

    /// How many provider runs may be in progress at once across the App, the CLI
    /// and autonomous workflows. It is counted with lock files in the private
    /// root, so it holds across processes and a crashed run frees its slot.
    public static let maximumConcurrentRuns = 3

    /// Locks the session against a second managed operation. Only a provider run
    /// passes `countsTowardRunLimit`; short operations such as viewing a diff,
    /// approving a plan or accepting changes must keep working while the limit is
    /// reached, so they take the session lock alone.
    public func acquireRunLease(for sessionID: UUID, countsTowardRunLimit: Bool = false) throws -> SessionRunLease {
        let descriptor = try lockSession(sessionID)
        guard countsTowardRunLimit else { return SessionRunLease(descriptor: descriptor, slotDescriptor: -1) }
        do {
            guard let slot = try tryAcquireRunSlot() else {
                throw AgentBridgeError.sessionMismatch("Up to \(Self.maximumConcurrentRuns) tasks can run at once; wait for one to finish.")
            }
            return SessionRunLease(descriptor: descriptor, slotDescriptor: slot)
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    /// For work approved as a whole, such as an autonomous workflow: waits for a free
    /// run slot instead of failing, so a chat started meanwhile cannot end the
    /// workflow. Waiting stops on cancellation, in this process or from another one.
    public func acquireRunLeaseWaitingForSlot(for sessionID: UUID, cancellation: CancellationFlag) async throws -> SessionRunLease {
        let descriptor = try lockSession(sessionID)
        var reportedWait = false
        do {
            while true {
                if let slot = try tryAcquireRunSlot() { return SessionRunLease(descriptor: descriptor, slotDescriptor: slot) }
                if !reportedWait {
                    reportedWait = true
                    try? appendEvent(AuditEvent(
                        sessionID: sessionID,
                        kind: "run.waiting_for_slot",
                        message: "All \(Self.maximumConcurrentRuns) run slots are in use; this run starts when one is free."
                    ))
                }
                if cancellation.isCancelled || Task.isCancelled
                    || fileManager.fileExists(atPath: cancellationRequestURL(for: sessionID).path) {
                    throw AgentBridgeError.processCancelled
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    private func lockSession(_ sessionID: UUID) throws -> Int32 {
        let url = rootURL.appendingPathComponent("session-\(sessionID.uuidString.lowercased()).run.lock")
        let descriptor = try openPrivateLockFile(at: url, failure: "Could not lock the session.")
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(descriptor)
            throw AgentBridgeError.sessionMismatch(AgentBridgeError.sessionBusyMessage)
        }
        return descriptor
    }

    /// A locked slot, or nil when every slot is taken.
    private func tryAcquireRunSlot() throws -> Int32? {
        for index in 0..<Self.maximumConcurrentRuns {
            let url = rootURL.appendingPathComponent("run-slot-\(index).lock")
            let descriptor = try openPrivateLockFile(at: url, failure: "Could not count the running tasks.")
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
            _ = close(descriptor)
        }
        return nil
    }

    private func openPrivateLockFile(at url: URL, failure: String) throws -> Int32 {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw AgentBridgeError.persistence(failure) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            _ = close(descriptor)
            throw AgentBridgeError.persistence("The lock file is not a secure regular file.")
        }
        return descriptor
    }

    public static func createPrivateDirectory(_ url: URL, fileManager: FileManager = .default) throws {
        do {
            if !fileManager.fileExists(atPath: url.path) {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            }
            try requireDirectory(url)
            guard chmod(url.path, mode_t(0o700)) == 0 else { throw AgentBridgeError.persistence("Could not set directory permissions.") }
        } catch {
            if let error = error as? AgentBridgeError { throw error }
            throw AgentBridgeError.persistence("Could not create a private directory.")
        }
    }

    private static func secureExistingFile(_ url: URL, fileManager: FileManager) throws {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw AgentBridgeError.persistence("Could not safely open the data file.") }
        defer { _ = close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw AgentBridgeError.persistence("The data file is not a secure regular file.")
        }
    }

    private static func setPrivateFilePermissions(_ url: URL, fileManager: FileManager) throws {
        do {
            try requireRegularFile(url)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw AgentBridgeError.persistence("Could not set private file permissions.")
        }
    }

    private static func appendJSONLine(_ data: Data, to url: URL, fileManager: FileManager, maximumSize: Int) throws {
        if fileManager.fileExists(atPath: url.path) { try requireRegularFile(url) }
        let oldSize = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard oldSize + data.count + 1 <= maximumSize else {
            throw AgentBridgeError.persistence("The audit file has reached its size limit.")
        }
        if !fileManager.fileExists(atPath: url.path) {
            guard fileManager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw AgentBridgeError.persistence("Could not create the audit file.")
            }
        }
        try setPrivateFilePermissions(url, fileManager: fileManager)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data + Data([0x0A]))
    }

    private func withStoreLock<T>(exclusive: Bool, _ operation: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try PrivateLockFile.withLock(at: storeLockURL, exclusive: exclusive, error: { failure in
            switch failure {
            case .unavailable: AgentBridgeError.persistence("Could not open the data lock file.")
            case .notPrivateFile: AgentBridgeError.persistence("The data lock file is not a secure regular file.")
            case .lockFailed: AgentBridgeError.persistence("Could not lock the data file.")
            }
        }, operation)
    }

    private static func requireDirectory(_ url: URL) throws {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFDIR else {
            throw AgentBridgeError.persistence("The directory path cannot be a symlink or a non-directory.")
        }
    }

    /// False only when there is no file. One that cannot be looked at, or that is
    /// not a regular file, throws.
    private static func auditFileExists(_ url: URL) throws -> Bool {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            guard errno == ENOENT else { throw unreadableAuditFile(url) }
            return false
        }
        try requireRegularFile(url)
        return true
    }

    private static func unreadableAuditFile(_ url: URL) -> AgentBridgeError {
        .persistence("Could not read the audit file \(url.lastPathComponent).")
    }

    private static func requireRegularFile(_ url: URL) throws {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG else {
            throw AgentBridgeError.persistence("The data file path cannot be a symlink or a non-regular file.")
        }
    }

}

public final class SessionRunLease: @unchecked Sendable {
    private let descriptor: Int32
    private let slotDescriptor: Int32
    fileprivate init(descriptor: Int32, slotDescriptor: Int32) {
        self.descriptor = descriptor
        self.slotDescriptor = slotDescriptor
    }
    deinit {
        if slotDescriptor >= 0 {
            _ = flock(slotDescriptor, LOCK_UN)
            _ = close(slotDescriptor)
        }
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }
}
