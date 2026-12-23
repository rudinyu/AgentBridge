import Darwin
import Foundation

public final class BridgeService: @unchecked Sendable {
    public let store: AuditStore
    public let workspaceManager: WorkspaceManager
    let runner: SafeProcessRunner
    let adapter: ProviderAdapter
    let localModelClient = LocalModelClient()
    let baseEnvironment: [String: String]
    let monthlyAPILimitUSD: Double
    let spendLedgers = SpendLedgerRegistry()
    let accountProfileStore: AccountProfileStore
    let sharedMemoryStore: SharedMemoryStore
    let projectMemoryStore: ProjectMemoryStore
    let discussionStore: DiscussionStore
    let chatAttachmentStore: ChatAttachmentStore
    let parallelTaskBoard: ParallelTaskBoard
    let extensionPolicyStore: ExtensionPolicyStore
    let activeExtensionRuntimeStore: ActiveExtensionRuntimeStore
    let usageControlStore: UsageControlStore
    let providerUsageReportStore: ProviderUsageReportStore
    let runtimeProxyExecutableURL: URL?
    /// Where `gh` is looked for after the PATH; tests clear it.
    var gitHubCLISearchDirectories = BridgeService.gitHubCLIFallbackDirectories
    /// How long a local model helper request may take; tests shorten it.
    var localHelperTimeout: TimeInterval = 180
    /// Where `ollama` and the Ollama app are looked for after the PATH, and the
    /// program that opens an app; tests replace them.
    var ollamaExecutableCandidates = BridgeService.ollamaFallbackExecutables
    var ollamaAppBundleCandidates = BridgeService.ollamaFallbackAppBundles
    var openExecutablePath = "/usr/bin/open"

    public init(
        store: AuditStore,
        runner: SafeProcessRunner = SafeProcessRunner(),
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        monthlyAPILimitUSD: Double = 140,
        runtimeProxyExecutableURL: URL? = nil
    ) throws {
        guard let workspaceRootURL = store.workspaceRootURL else {
            throw AgentBridgeError.invalidInput("No workspace data root is set. Choose a folder in the app, or run `agentbridge workspace set /absolute/path/to/root` first.")
        }
        self.store = store
        self.runner = runner
        self.runtimeProxyExecutableURL = runtimeProxyExecutableURL
        self.adapter = ProviderAdapter(runner: runner)
        self.baseEnvironment = baseEnvironment
        self.workspaceManager = WorkspaceManager(store: store, runner: runner, baseEnvironment: baseEnvironment)
        self.monthlyAPILimitUSD = monthlyAPILimitUSD
        self.accountProfileStore = try AccountProfileStore(rootURL: store.rootURL)
        self.sharedMemoryStore = try SharedMemoryStore(rootURL: store.sharedMemoryURL)
        self.projectMemoryStore = try ProjectMemoryStore(
            rootURL: store.sharedMemoryURL.appendingPathComponent("project-handoffs", isDirectory: true)
        )
        self.discussionStore = try DiscussionStore(
            rootURL: workspaceRootURL.appendingPathComponent("discussions", isDirectory: true)
        )
        self.chatAttachmentStore = try ChatAttachmentStore(
            rootURL: workspaceRootURL.appendingPathComponent("discussion-attachments", isDirectory: true)
        )
        let userDataRoot = workspaceRootURL
        self.parallelTaskBoard = try ParallelTaskBoard(
            rootURL: userDataRoot.appendingPathComponent("task-board", isDirectory: true)
        )
        // Extension grants and execution consent stay in private app data;
        // earlier releases kept them in the user root, so import once.
        self.extensionPolicyStore = try ExtensionPolicyStore(
            rootURL: store.rootURL.appendingPathComponent("extension-policy", isDirectory: true)
        )
        try extensionPolicyStore.importLegacyDocument(
            from: userDataRoot.appendingPathComponent("extension-policy", isDirectory: true)
        )
        self.activeExtensionRuntimeStore = try ActiveExtensionRuntimeStore(
            rootURL: store.rootURL.appendingPathComponent("extension-runtime", isDirectory: true)
        )
        try activeExtensionRuntimeStore.importLegacyDocument(
            from: userDataRoot.appendingPathComponent("extension-runtime", isDirectory: true)
        )
        self.usageControlStore = try UsageControlStore(rootURL: store.rootURL)
        self.providerUsageReportStore = try ProviderUsageReportStore(
            rootURL: store.rootURL.appendingPathComponent("usage-reports", isDirectory: true)
        )
    }

    public func settings() throws -> BridgeSettings { try store.loadSettings() }
    /// Replaces every saved setting with `settings`. Prefer `updateSettings`,
    /// which changes only the fields it sets and keeps what other windows or
    /// the CLI saved since `settings` was read.
    public func saveSettings(_ settings: BridgeSettings) throws {
        try store.saveSettings(try Self.checkedSettings(settings))
    }

    /// Reads the latest saved settings, applies `change` and saves the result
    /// atomically. Only the fields `change` sets are changed.
    @discardableResult
    public func updateSettings(_ change: (inout BridgeSettings) throws -> Void) throws -> BridgeSettings {
        try store.updateSettings { settings in
            try change(&settings)
            settings = try Self.checkedSettings(settings)
        }
    }

    private static func checkedSettings(_ settings: BridgeSettings) throws -> BridgeSettings {
        try LocalModelClient.validateSettings(settings.localModel)
        var checked = settings
        for provider in [AgentProvider.codex, .claude] {
            checked.setModelDefaults(try settings.modelDefaults(for: provider).validated(for: provider), for: provider)
        }
        return checked
    }
    public func localModels(settings: LocalModelSettings? = nil) async throws -> [LocalModelDescriptor] {
        let localSettings = try settings ?? store.loadSettings().localModel
        return try await localModelClient.models(settings: localSettings)
    }

    /// Reads what the local server reports about the selected model's context.
    public func localModelContextInfo(settings: LocalModelSettings? = nil) async throws -> LocalModelContextInfo {
        let localSettings = try settings ?? store.loadSettings().localModel
        return try await localModelClient.contextInfo(settings: localSettings)
    }

    @discardableResult
    public func testLocalModelConnection(settings: LocalModelSettings? = nil) async throws -> Bool {
        let localSettings = try settings ?? store.loadSettings().localModel
        return try await localModelClient.testConnection(settings: localSettings)
    }
    public func sessions() throws -> [SessionRecord] {
        try? recoverInterruptedSessions()
        return try store.loadSessions()
    }

    /// Marks failed a session left `.running` by a process that stopped, such as one
    /// that crashed or was killed. A live run holds the session's lease, so a lease
    /// that can be taken means nothing is running the session any more.
    func recoverInterruptedSessions() throws {
        for session in try store.loadSessions() where session.status == .running {
            guard let lease = try? store.acquireRunLease(for: session.id) else { continue }
            defer { withExtendedLifetime(lease) {} }
            guard var current = try store.session(id: session.id), current.status == .running else { continue }
            current.status = .failed
            current.updatedAt = Date()
            try store.saveSession(current)
            try store.appendEvent(AuditEvent(
                sessionID: session.id,
                kind: "session.interrupted_run_recovered",
                message: "The process running this session stopped before the run finished, so the session was marked failed."
            ))
        }
    }
    public func events(sessionID: UUID) throws -> [AuditEvent] { try store.events(sessionID: sessionID) }

    public func taskRecords(sessionID: UUID? = nil) throws -> [ParallelTaskRecord] {
        try parallelTaskBoard.list(sessionID: sessionID)
    }

    public func updateTaskProgress(taskID: UUID, summary: String) throws -> ParallelTaskRecord {
        try parallelTaskBoard.updateProgress(taskID: taskID, summary: OutputRedactor.redact(summary))
    }

    @discardableResult
    public func createTaskRecord(sessionID: UUID, progressSummary: String = "Queued; provider process has not started.") throws -> ParallelTaskRecord {
        _ = try loadSession(sessionID)
        return try parallelTaskBoard.create(sessionID: sessionID, progressSummary: OutputRedactor.redact(progressSummary))
    }

    @discardableResult
    public func transitionTaskRecord(taskID: UUID, to status: ParallelTaskStatus) throws -> ParallelTaskRecord {
        try parallelTaskBoard.transition(taskID: taskID, to: status)
    }

    @discardableResult
    public func setTaskApproval(taskID: UUID, to approval: ParallelTaskApprovalState) throws -> ParallelTaskRecord {
        try parallelTaskBoard.setApproval(taskID: taskID, to: approval)
    }

    @discardableResult
    public func addTaskReference(taskID: UUID, kind: ParallelTaskReferenceKind, value: String) throws -> ParallelTaskRecord {
        try parallelTaskBoard.addReference(taskID: taskID, kind: kind, value: OutputRedactor.redact(value))
    }

    public func cancel(sessionID: UUID) throws { try store.requestCancellation(for: sessionID) }

    public func accountProfiles(provider: AgentProvider) throws -> [AccountProfile] {
        try accountProfileStore.profiles(provider: provider)
    }

    public func selectedAccountProfile(provider: AgentProvider) throws -> AccountProfile {
        try accountProfileStore.selected(provider: provider)
    }

    public func createAccountProfile(name: String, provider: AgentProvider, allowsSharedMemory: Bool = true) throws -> AccountProfile {
        try accountProfileStore.create(name: name, provider: provider, allowsSharedMemory: allowsSharedMemory)
    }

    public func selectAccountProfile(id: UUID, provider: AgentProvider) throws {
        try accountProfileStore.select(id: id, provider: provider)
    }

    public func setAccountSharedMemoryAllowed(id: UUID, allowed: Bool) throws {
        try accountProfileStore.setSharedMemoryAllowed(id: id, allowed: allowed)
    }

    public func accountProfile(id: UUID) throws -> AccountProfile {
        for provider in AgentProvider.allCases {
            if let profile = try accountProfileStore.profiles(provider: provider).first(where: { $0.id == id }) {
                return profile
            }
        }
        throw AccountProfileError.profileNotFound(id)
    }

    public func createSession(
        sourcePath: String,
        provider: AgentProvider,
        accessMode: AccessMode = .readOnly,
        snapshotCommit: String? = nil,
        accountProfileID: UUID? = nil,
        modelChoice: ProviderModelChoice? = nil
    ) async throws -> SessionRecord {
        let settings = try store.loadSettings()
        // Like the account, the model and effort are fixed when the session is
        // created. Without an explicit choice the saved new-session defaults apply.
        let boundModelChoice = try (modelChoice ?? settings.modelDefaults(for: provider)).validated(for: provider)
        guard settings.usageMode != .api || provider == .claude || provider == .local else {
            throw AgentBridgeError.sessionMismatch("API mode supports Claude only. Switch to subscription sign-in mode to use Codex.")
        }
        guard provider != .local || accessMode != .interactiveManualApproval else {
            throw AgentBridgeError.sessionMismatch("Local models do not support native interactive terminal sessions; no workspace was created.")
        }
        let selectedProfile: AccountProfile
        if let accountProfileID {
            selectedProfile = try accountProfile(id: accountProfileID)
            guard selectedProfile.provider == provider else {
                throw AccountProfileError.providerMismatch(accountProfileID, provider)
            }
        } else {
            selectedProfile = try accountProfileStore.selected(provider: provider)
        }
        return try await workspaceManager.createSnapshot(
            sourcePath: sourcePath,
            provider: provider,
            accessMode: accessMode,
            accountProfileID: selectedProfile.id,
            snapshotCommit: snapshotCommit,
            modelChoice: boundModelChoice
        )
    }

    func loadSession(_ id: UUID) throws -> SessionRecord {
        guard let session = try store.session(id: id) else { throw AgentBridgeError.sessionNotFound(id) }
        return session
    }

    func makePrivateTemporaryDirectory(label: String) throws -> URL {
        let url = store.rootURL.appendingPathComponent("tmp/\(label)", isDirectory: true)
        try AuditStore.createPrivateDirectory(url)
        return url
    }

    func makeFreshPrivateTemporaryDirectory(label: String) throws -> URL {
        let root = store.rootURL.appendingPathComponent("tmp", isDirectory: true)
        try AuditStore.createPrivateDirectory(root)
        let url = root.appendingPathComponent("\(label)-\(UUID().uuidString.lowercased())", isDirectory: true)
        guard mkdir(url.path, mode_t(0o700)) == 0 else {
            throw AgentBridgeError.persistence("Could not create a new private usage TUI working directory.")
        }
        guard chmod(url.path, mode_t(0o700)) == 0 else {
            try? FileManager.default.removeItem(at: url)
            throw AgentBridgeError.persistence("Could not set permissions on the usage TUI working directory.")
        }
        return url
    }

    func safeProviderSessionID(_ value: String?) -> String? {
        guard let value, value.count <= 200, let uuid = UUID(uuidString: value) else { return nil }
        return uuid.uuidString.lowercased()
    }
}

final class ProgressEmitter: @unchecked Sendable {
    private let sessionID: UUID
    private let store: AuditStore
    private let callback: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var previous: String?

    init(sessionID: UUID, store: AuditStore, callback: (@Sendable (String) -> Void)?) {
        self.sessionID = sessionID
        self.store = store
        self.callback = callback
    }

    func emit(_ message: String) {
        lock.lock()
        let isNew = previous != message
        previous = message
        lock.unlock()
        guard isNew else { return }
        try? store.appendEvent(AuditEvent(sessionID: sessionID, kind: "run.progress", message: message))
        callback?(message)
    }
}
