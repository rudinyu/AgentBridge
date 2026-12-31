import CryptoKit
import Foundation

public enum AgentProvider: String, Codable, CaseIterable, Sendable {
    case codex
    case claude
    case local
}

public enum LocalModelBackend: String, Codable, CaseIterable, Sendable {
    case ollama
    case openAICompatible
}

/// Connection settings for a model server running on this Mac. The endpoint is
/// validated again at every use and is never sent to a cloud provider.
public struct LocalModelSettings: Codable, Equatable, Sendable {
    public var backend: LocalModelBackend
    public var endpoint: String
    public var model: String
    public var contextWindowTokens: Int
    public var maxOutputTokens: Int
    /// OpenAI-compatible local servers may support request-scoped reasoning
    /// effort. Nil leaves the server's own default in effect. Ollama ignores
    /// this setting because its native API has no equivalent.
    public var reasoningEffort: String?
    /// How long Ollama keeps the model loaded after a request, in minutes:
    /// nil leaves Ollama's own default (5 minutes), and
    /// `keepLoadedUntilStopped` keeps it loaded until Ollama stops or unloads it.
    /// A model that stays loaded keeps its cache, so the next request starts
    /// sooner, but it holds its memory while idle. OpenAI-compatible servers
    /// manage this themselves and are sent nothing.
    public var keepAliveMinutes: Int?

    /// `keepAliveMinutes` value that keeps the model loaded until Ollama stops.
    public static let keepLoadedUntilStopped = -1
    /// The longest timed keep-alive, one week.
    public static let keepAliveMinutesRange = 1...10_080

    public init(
        backend: LocalModelBackend = .ollama,
        endpoint: String = "http://127.0.0.1:11434",
        model: String = "",
        contextWindowTokens: Int = 8_192,
        maxOutputTokens: Int = 1_024,
        keepAliveMinutes: Int? = nil,
        reasoningEffort: String? = nil
    ) {
        self.backend = backend
        self.endpoint = endpoint
        self.model = model
        self.contextWindowTokens = contextWindowTokens
        self.maxOutputTokens = maxOutputTokens
        self.keepAliveMinutes = keepAliveMinutes
        self.reasoningEffort = reasoningEffort
    }

    /// Levels shown when the endpoint does not advertise its own supported
    /// choices. The server default remains the initial selection.
    /// Conservative choices known to be useful with local reasoning templates.
    /// Other values can be entered manually when the server does not advertise
    /// capabilities; that choice is explicitly marked as unverified in the UI.
    public static let commonReasoningEfforts = ["low", "high", "xhigh"]

    /// Turns thinking off. llama.cpp's server handles this value itself, so it
    /// works whether or not the model's chat template lists it as a level.
    public static let reasoningEffortOff = "none"

    /// Reasoning effort is a single short ASCII token so it can be safely
    /// validated before it reaches a loopback server.
    public static func isValidReasoningEffort(_ effort: String?) -> Bool {
        guard let effort else { return true }
        let bytes = Array(effort.utf8)
        return (1...64).contains(bytes.count) && bytes.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122) || byte == 45 || byte == 95 || byte == 46
        }
    }

    /// Whether `keepAliveMinutes` is unset, `keepLoadedUntilStopped`, or a
    /// whole number of minutes in `keepAliveMinutesRange`.
    public static func isValidKeepAlive(_ minutes: Int?) -> Bool {
        guard let minutes else { return true }
        return minutes == keepLoadedUntilStopped || keepAliveMinutesRange.contains(minutes)
    }

    public func validate() throws {
        guard endpoint.utf8.count <= 2_048, !endpoint.contains("\0"),
              model.utf8.count <= 256, !model.contains("\0"),
              (1_024...131_072).contains(contextWindowTokens),
              (1...32_768).contains(maxOutputTokens),
              contextWindowTokens - maxOutputTokens > 512,
              Self.isValidKeepAlive(keepAliveMinutes) else {
            throw AgentBridgeError.invalidInput("Local model settings are invalid. Check the endpoint, model name, context window, and output limit.")
        }
        guard Self.isValidReasoningEffort(reasoningEffort) else {
            throw AgentBridgeError.invalidInput("The reasoning effort must be 1–64 letters, digits, hyphens, underscores or periods, without spaces.")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case backend, endpoint, model, contextWindowTokens, maxOutputTokens, keepAliveMinutes, reasoningEffort
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        backend = try values.decode(LocalModelBackend.self, forKey: .backend)
        endpoint = try values.decode(String.self, forKey: .endpoint)
        model = try values.decode(String.self, forKey: .model)
        contextWindowTokens = try values.decode(Int.self, forKey: .contextWindowTokens)
        maxOutputTokens = try values.decode(Int.self, forKey: .maxOutputTokens)
        keepAliveMinutes = try values.decodeIfPresent(Int.self, forKey: .keepAliveMinutes)
        reasoningEffort = try values.decodeIfPresent(String.self, forKey: .reasoningEffort)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(backend, forKey: .backend)
        try values.encode(endpoint, forKey: .endpoint)
        try values.encode(model, forKey: .model)
        try values.encode(contextWindowTokens, forKey: .contextWindowTokens)
        try values.encode(maxOutputTokens, forKey: .maxOutputTokens)
        try values.encodeIfPresent(keepAliveMinutes, forKey: .keepAliveMinutes)
        try values.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
    }
}

/// What a local server reports about the selected model's context. Each value
/// is nil when the server does not report it.
public struct LocalModelContextInfo: Equatable, Sendable {
    /// The most context the model supports (trained or advertised maximum).
    public let modelMaximumTokens: Int?
    /// The context the server loaded the model with. For an OpenAI-compatible
    /// server such as LM Studio this is the context requests actually get.
    public let loadedTokens: Int?
    /// Whether the model is loaded now; nil when the server does not say.
    public let isLoaded: Bool?
    /// The exact reasoning-effort choices advertised by the server's chat
    /// template. Nil means the server did not report this capability; an empty
    /// array means it explicitly reported no selectable levels.
    public let reasoningEffortLevels: [String]?

    public init(
        modelMaximumTokens: Int?,
        loadedTokens: Int?,
        isLoaded: Bool?,
        reasoningEffortLevels: [String]? = nil
    ) {
        self.modelMaximumTokens = modelMaximumTokens
        self.loadedTokens = loadedTokens
        self.isLoaded = isLoaded
        self.reasoningEffortLevels = reasoningEffortLevels
    }

    /// What can be selected when the server reports its levels: those levels,
    /// and turning thinking off. Nil when it reports none of this.
    public var reasoningEffortChoices: [String]? {
        guard let levels = reasoningEffortLevels else { return nil }
        let off = LocalModelSettings.reasoningEffortOff
        return [off] + levels.filter { $0 != off }
    }

    public var reportsAnything: Bool {
        modelMaximumTokens != nil || loadedTokens != nil || reasoningEffortLevels != nil
    }

    public var reportsContext: Bool { modelMaximumTokens != nil || loadedTokens != nil }

    /// The largest context the App accepts.
    public static let settingsRange = 1_024...131_072

    /// A context window that fits this Mac's memory. Larger contexts need more
    /// memory for the model's cache, so the suggestion stays modest unless the
    /// Mac has room for more.
    public static func memoryCap(physicalMemoryBytes: UInt64) -> Int {
        let gibibytes = physicalMemoryBytes / (1_024 * 1_024 * 1_024)
        switch gibibytes {
        case ..<12: return 8_192
        case ..<24: return 16_384
        case ..<48: return 32_768
        default: return 65_536
        }
    }

    /// The context window to suggest, or nil when nothing was reported.
    ///
    /// An OpenAI-compatible server keeps the context it loaded the model with,
    /// so a loaded value is suggested as it is. Ollama applies the context sent
    /// with each request, so the suggestion is the model's maximum, held to what
    /// this Mac's memory can carry.
    public func suggestedContextWindow(backend: LocalModelBackend, physicalMemoryBytes: UInt64) -> Int? {
        let cap = Self.memoryCap(physicalMemoryBytes: physicalMemoryBytes)
        let value: Int
        if backend == .openAICompatible, let loadedTokens {
            value = loadedTokens
        } else if let modelMaximumTokens {
            value = min(modelMaximumTokens, cap)
        } else if let loadedTokens {
            value = min(loadedTokens, cap)
        } else {
            return nil
        }
        guard value >= Self.settingsRange.lowerBound else { return nil }
        return min(value, Self.settingsRange.upperBound)
    }
}

extension LocalModelSettings {
    /// These settings with `contextWindow` applied. The output reserve is
    /// lowered to a quarter of the window when it would otherwise leave no room
    /// for input, so the result stays valid.
    public func applyingContextWindow(_ contextWindow: Int) -> LocalModelSettings {
        var copy = self
        copy.contextWindowTokens = contextWindow
        if contextWindow - copy.maxOutputTokens <= 512 {
            copy.maxOutputTokens = max(1, min(32_768, contextWindow / 4))
        }
        return copy
    }
}

public struct LocalModelDescriptor: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let contextWindowTokens: Int?

    public init(id: String, name: String, contextWindowTokens: Int? = nil) {
        self.id = id
        self.name = name
        self.contextWindowTokens = contextWindowTokens
    }
}

/// A deterministic view of the exact historical context prepared for one
/// request. A nil prompt means the compressor refused to send it safely.
public struct ContextCompressionPreview: Equatable, Sendable {
    public let compressedPrompt: String?
    public let report: ContextCompressionReport
    public let sections: [ContextCompressionSection]
    /// This digest is informational so callers can detect a stale preview; it
    /// is not an authorization token and never bypasses a compression refusal.
    public let previewDigest: String

    public var requiresReview: Bool { report.refusalReason != nil }

    public init(compressedContext: CompressedContext, stalenessToken: String = "") {
        self.compressedPrompt = compressedContext.prompt
        self.report = compressedContext.report
        self.sections = compressedContext.sections
        let payload = [stalenessToken, compressedContext.prompt ?? "<refused>", compressedContext.report.readableLabel]
            .map { "\($0.utf8.count):\($0)" }
            .joined()
        self.previewDigest = SHA256.hash(data: Data(payload.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

public enum UsageMode: String, Codable, CaseIterable, Sendable {
    case subscription
    case api
}

public enum SessionStatus: String, Codable, Sendable {
    case created
    case running
    case completed
    case failed
    case cancelled
}

public enum AccessMode: String, Codable, Sendable {
    case readOnly
    case interactiveManualApproval
    case isolatedChanges
}

public struct BridgeSettings: Codable, Equatable, Sendable {
    public var defaultProvider: AgentProvider
    public var usageMode: UsageMode
    public var codexBinaryPath: String?
    public var claudeBinaryPath: String?
    public var localModel: LocalModelSettings
    /// What new Codex and Claude sessions and chats start with. Nil means the
    /// CLI default; existing sessions keep the choice they were created with.
    public var codexModelDefaults: ProviderModelChoice?
    public var claudeModelDefaults: ProviderModelChoice?
    /// The local model helper switches. Nil means everything is off, which is
    /// how a settings file written before the helper existed reads.
    public var localModelHelper: LocalModelHelperSettings?

    public init(
        defaultProvider: AgentProvider = .codex,
        usageMode: UsageMode = .subscription,
        codexBinaryPath: String? = nil,
        claudeBinaryPath: String? = nil,
        localModel: LocalModelSettings = LocalModelSettings(),
        codexModelDefaults: ProviderModelChoice? = nil,
        claudeModelDefaults: ProviderModelChoice? = nil,
        localModelHelper: LocalModelHelperSettings? = nil
    ) {
        self.defaultProvider = defaultProvider
        self.usageMode = usageMode
        self.codexBinaryPath = codexBinaryPath
        self.claudeBinaryPath = claudeBinaryPath
        self.localModel = localModel
        self.codexModelDefaults = codexModelDefaults
        self.claudeModelDefaults = claudeModelDefaults
        self.localModelHelper = localModelHelper
    }

    /// The helper switches, all off when none are saved. Setting them back to all
    /// off stores nothing, so the settings file is written exactly as before.
    public var localHelper: LocalModelHelperSettings {
        get { localModelHelper ?? LocalModelHelperSettings() }
        set { localModelHelper = newValue == LocalModelHelperSettings() ? nil : newValue }
    }

    public func modelDefaults(for provider: AgentProvider) -> ProviderModelChoice {
        switch provider {
        case .codex: codexModelDefaults ?? .cliDefault
        case .claude: claudeModelDefaults ?? .cliDefault
        case .local: .cliDefault
        }
    }

    /// Stores nothing for "CLI default", so a settings file without a choice is
    /// written exactly as before. Autonomous plans digest a copy of the settings.
    public mutating func setModelDefaults(_ choice: ProviderModelChoice, for provider: AgentProvider) {
        let stored = choice.isCLIDefault ? nil : choice
        switch provider {
        case .codex: codexModelDefaults = stored
        case .claude: claudeModelDefaults = stored
        case .local: break
        }
    }

    public func binaryPath(for provider: AgentProvider) -> String? {
        switch provider {
        case .codex: codexBinaryPath
        case .claude: claudeBinaryPath
        case .local: nil
        }
    }

    public mutating func setBinaryPath(_ path: String?, for provider: AgentProvider) {
        switch provider {
        case .codex: codexBinaryPath = path
        case .claude: claudeBinaryPath = path
        case .local: break
        }
    }

    private enum CodingKeys: String, CodingKey {
        case defaultProvider
        case usageMode
        case codexBinaryPath
        case claudeBinaryPath
        case localModel
        case codexModelDefaults
        case claudeModelDefaults
        case localModelHelper
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        defaultProvider = try values.decodeIfPresent(AgentProvider.self, forKey: .defaultProvider) ?? .codex
        usageMode = try values.decodeIfPresent(UsageMode.self, forKey: .usageMode) ?? .subscription
        codexBinaryPath = try values.decodeIfPresent(String.self, forKey: .codexBinaryPath)
        claudeBinaryPath = try values.decodeIfPresent(String.self, forKey: .claudeBinaryPath)
        localModel = try values.decodeIfPresent(LocalModelSettings.self, forKey: .localModel) ?? LocalModelSettings()
        codexModelDefaults = try values.decodeIfPresent(ProviderModelChoice.self, forKey: .codexModelDefaults)
        claudeModelDefaults = try values.decodeIfPresent(ProviderModelChoice.self, forKey: .claudeModelDefaults)
        localModelHelper = try values.decodeIfPresent(LocalModelHelperSettings.self, forKey: .localModelHelper)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(defaultProvider, forKey: .defaultProvider)
        try values.encode(usageMode, forKey: .usageMode)
        try values.encodeIfPresent(codexBinaryPath, forKey: .codexBinaryPath)
        try values.encodeIfPresent(claudeBinaryPath, forKey: .claudeBinaryPath)
        try values.encode(localModel, forKey: .localModel)
        try values.encodeIfPresent(codexModelDefaults, forKey: .codexModelDefaults)
        try values.encodeIfPresent(claudeModelDefaults, forKey: .claudeModelDefaults)
        try values.encodeIfPresent(localModelHelper, forKey: .localModelHelper)
    }
}

public struct SessionPolicy: Codable, Equatable, Sendable {
    public let accessMode: AccessMode
    public let workspaceReadOnly: Bool
    public let apiModeAllowed: Bool

    public init(accessMode: AccessMode = .readOnly, workspaceReadOnly: Bool = true, apiModeAllowed: Bool = false) {
        self.accessMode = accessMode
        self.workspaceReadOnly = workspaceReadOnly
        self.apiModeAllowed = apiModeAllowed
    }
}

public struct SessionRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public var updatedAt: Date
    public let provider: AgentProvider
    public let sourceRepositoryPath: String
    public var workspacePath: String
    public let snapshotCommit: String
    public let sourceWasDirty: Bool
    public var providerSessionID: String?
    public let accountProfileID: UUID?
    /// The model and reasoning effort chosen when the session was created. Nil
    /// means the provider CLI's default, which is what sessions created before
    /// this choice existed use.
    public let model: String?
    public let reasoningEffort: String?
    public var status: SessionStatus
    public let policy: SessionPolicy
    public var changePlan: ChangePlan?
    public var approvedChangePlanDigest: String?
    /// The shared memory approved with a plan that includes it. A change run uses
    /// memory only while it still matches, because memory can change after approval.
    public var approvedChangePlanMemoryDigest: String?
    public var lastChangeRunAt: Date?
    public var verificationPassed: Bool?
    public var verificationDiffDigest: String?
    public var verificationCompletedAt: Date?
    public var changesAcceptedAt: Date?
    /// When the session was removed. A removed session is left out of the session
    /// list and cannot be loaded or run; its record and audit events are kept so
    /// usage statistics still count its runs.
    public var removedAt: Date?
    /// What the last successful verification ran, as shown in a commit message:
    /// `.codex/ci.sh`, a path inside the workspace, or a custom program's file name.
    public var verificationCommandLabel: String?
    /// The local branch and worktree that the verified changes were last applied to.
    public var appliedBranchName: String?
    public var appliedWorktreePath: String?
    /// Progress of the user-confirmed commit, push and pull request from that worktree.
    /// Each is set once its step succeeds, so a retry continues from the first step
    /// that is not done. All of these stay out of records that never used them.
    public var appliedCommit: String?
    public var pushedRemote: String?
    public var pushedAt: Date?
    public var pullRequestURL: String?
    /// The digest of the verified diff that `appliedCommit` holds. Nil in records of
    /// a commit made before it was kept.
    public var appliedDiffDigest: String?
    /// The commit the remote branch was last pushed to. Records from before pull
    /// requests could be updated lack it; there it is `appliedCommit`.
    public var pushedCommit: String?
    /// The commit an update of the pull request is about to put on the branch. It is
    /// saved before the apply worktree is touched, so that after a crash the commit
    /// is recognized as AgentBridge's own and never made twice.
    public var pendingUpdateCommit: String?

    /// The commit the remote branch has as far as this record knows.
    public var lastPushedCommit: String? { pushedRemote == nil ? nil : pushedCommit ?? appliedCommit }

    /// An update of the pull request was started and its commit is not pushed yet.
    public var hasUnfinishedPullRequestUpdate: Bool {
        pullRequestURL != nil && (pendingUpdateCommit != nil || lastPushedCommit != appliedCommit)
    }

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        provider: AgentProvider,
        sourceRepositoryPath: String,
        workspacePath: String,
        snapshotCommit: String,
        sourceWasDirty: Bool,
        providerSessionID: String? = nil,
        status: SessionStatus = .created,
        policy: SessionPolicy = SessionPolicy(),
        accountProfileID: UUID? = nil,
        changePlan: ChangePlan? = nil,
        approvedChangePlanDigest: String? = nil,
        lastChangeRunAt: Date? = nil,
        verificationPassed: Bool? = nil,
        verificationDiffDigest: String? = nil,
        verificationCompletedAt: Date? = nil,
        changesAcceptedAt: Date? = nil,
        removedAt: Date? = nil,
        model: String? = nil,
        reasoningEffort: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.provider = provider
        self.sourceRepositoryPath = sourceRepositoryPath
        self.workspacePath = workspacePath
        self.snapshotCommit = snapshotCommit
        self.sourceWasDirty = sourceWasDirty
        self.providerSessionID = providerSessionID
        self.accountProfileID = accountProfileID
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.status = status
        self.policy = policy
        self.changePlan = changePlan
        self.approvedChangePlanDigest = approvedChangePlanDigest
        self.lastChangeRunAt = lastChangeRunAt
        self.verificationPassed = verificationPassed
        self.verificationDiffDigest = verificationDiffDigest
        self.verificationCompletedAt = verificationCompletedAt
        self.changesAcceptedAt = changesAcceptedAt
        self.removedAt = removedAt
    }
}

/// What removing a session would delete, found before anything is deleted.
/// Removal deletes the session's isolated workspace, so anything that exists
/// only there is lost.
public struct SessionRemovalPreview: Equatable, Sendable {
    public static let maximumListedPaths = 50

    public let sessionID: UUID
    public let workspacePath: String
    public let workspaceExists: Bool
    /// Files that differ from the newest commit the source repository also has:
    /// uncommitted edits and untracked files. At most `maximumListedPaths`.
    public let changedPaths: [String]
    public let changedPathCount: Int
    /// Ignored files and folders. Git does not keep them, so they exist only in
    /// the workspace. At most `maximumListedPaths`.
    public let ignoredPaths: [String]
    public let ignoredPathCount: Int
    /// Branches, tags, notes and stash entries whose commits exist only in the
    /// workspace.
    public let unsavedReferences: [String]
    /// Why parts of the workspace could not be checked, if any could not.
    public let inspectionProblems: [String]

    public init(
        sessionID: UUID,
        workspacePath: String,
        workspaceExists: Bool,
        changedPaths: [String] = [],
        changedPathCount: Int? = nil,
        ignoredPaths: [String] = [],
        ignoredPathCount: Int? = nil,
        unsavedReferences: [String] = [],
        inspectionProblems: [String] = []
    ) {
        self.sessionID = sessionID
        self.workspacePath = workspacePath
        self.workspaceExists = workspaceExists
        self.changedPaths = changedPaths.prefix(Self.maximumListedPaths).map(Self.displayable)
        self.changedPathCount = changedPathCount ?? changedPaths.count
        self.ignoredPaths = ignoredPaths.prefix(Self.maximumListedPaths).map(Self.displayable)
        self.ignoredPathCount = ignoredPathCount ?? ignoredPaths.count
        self.unsavedReferences = unsavedReferences.map(Self.displayable)
        self.inspectionProblems = inspectionProblems
    }

    /// Whether removal may lose work, or AgentBridge could not rule that out.
    public var mayLoseWork: Bool {
        changedPathCount > 0 || ignoredPathCount > 0 || !unsavedReferences.isEmpty || !inspectionProblems.isEmpty
    }

    /// File and ref names come from a workspace anything may have written, so
    /// control characters, which could rewrite a terminal or dialog, are shown
    /// as "?".
    private static func displayable(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return "?"
            default: return scalar
            }
        }))
    }
}

/// A reviewable description of the work allowed in one isolated change run.
/// Approval is stored separately on the session so callers cannot create an
/// already-approved plan by constructing this value themselves.
public struct ChangePlan: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let createdAt: Date
    public let title: String
    public let summary: String
    public let steps: [String]
    /// Whether the change run may see the repository's shared memory and handoffs.
    /// It may not by default: memory is written by earlier runs and lives in a folder
    /// that can be synced, so it reaches a run that edits files only when asked for.
    public let includesSharedMemory: Bool

    public init(
        id: UUID = UUID(),
        sessionID: UUID,
        createdAt: Date = Date(),
        title: String,
        summary: String,
        steps: [String],
        includesSharedMemory: Bool = false
    ) {
        self.id = id
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.title = title
        self.summary = summary
        self.steps = steps
        self.includesSharedMemory = includesSharedMemory
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionID, createdAt, title, summary, steps, includesSharedMemory
    }

    /// Plans saved before memory had to be chosen load without it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        sessionID = try container.decode(UUID.self, forKey: .sessionID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        title = try container.decode(String.self, forKey: .title)
        summary = try container.decode(String.self, forKey: .summary)
        steps = try container.decode([String].self, forKey: .steps)
        includesSharedMemory = try container.decodeIfPresent(Bool.self, forKey: .includesSharedMemory) ?? false
    }

    /// A stable token binds approval to this exact plan and session. A plan without
    /// memory keeps the digest it had before memory became a choice.
    public var reviewDigest: String {
        let fields = [id.uuidString.lowercased(), sessionID.uuidString.lowercased(), title, summary] + steps
            + (includesSharedMemory ? ["includes-shared-memory"] : [])
        let payload = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(payload.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// Normalizes the editable app fields with the same rules used when saving a
/// plan, then checks whether they still describe the saved plan being reviewed.
public struct ChangePlanDraft: Equatable, Sendable {
    public let title: String
    public let summary: String
    public let steps: [String]
    public let includesSharedMemory: Bool

    public init(title: String, summary: String, stepsText: String, includesSharedMemory: Bool = false) {
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        self.steps = stepsText
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.includesSharedMemory = includesSharedMemory
    }

    public func matches(_ plan: ChangePlan) -> Bool {
        title == plan.title && summary == plan.summary && steps == plan.steps
            && includesSharedMemory == plan.includesSharedMemory
    }
}

public enum ChangeFileStatus: String, Codable, Sendable {
    case modified
    case added
    case deleted
    case untracked
    case typeChanged
    case unknown
}

public struct ChangeFileDiff: Codable, Equatable, Sendable {
    public let path: String
    public let status: ChangeFileStatus
    public let patch: String
    public let isBinary: Bool
    /// `patch` is empty because it is too long to show. The change is still in
    /// `WorkspaceChangeDiff.patch`, which is what gets verified, exported and applied.
    public let isTooLargeToDisplay: Bool
    /// `patch` shows replacement characters for text that is not UTF-8. The original
    /// bytes are still in `WorkspaceChangeDiff.patch`.
    public let hasUndecodableText: Bool

    public init(
        path: String,
        status: ChangeFileStatus,
        patch: String,
        isBinary: Bool,
        isTooLargeToDisplay: Bool = false,
        hasUndecodableText: Bool = false
    ) {
        self.path = path
        self.status = status
        self.patch = patch
        self.isBinary = isBinary
        self.isTooLargeToDisplay = isTooLargeToDisplay
        self.hasUndecodableText = hasUndecodableText
    }
}

public struct WorkspaceChangeDiff: Equatable, Sendable {
    public let baseCommit: String
    public let files: [ChangeFileDiff]
    public let patch: Data
    /// Git-ignored paths in the workspace. They are not in the patch or the digest, so
    /// verification's checkout leaves them out and they do not reach the branch.
    public let ignoredPaths: [String]

    public init(baseCommit: String, files: [ChangeFileDiff], patch: Data, ignoredPaths: [String] = []) {
        self.baseCommit = baseCommit
        self.files = files
        self.patch = patch
        self.ignoredPaths = ignoredPaths
    }

    public var digest: String {
        SHA256.hash(data: patch).map { String(format: "%02x", $0) }.joined()
    }

    /// Files a reviewer cannot read in full from `ChangeFileDiff.patch`.
    public var partiallyShownFiles: [ChangeFileDiff] {
        files.filter { $0.isTooLargeToDisplay || $0.hasUndecodableText }
    }
}

public struct BranchApplyResult: Equatable, Sendable {
    public let branchName: String
    public let worktreePath: String
    public let changedFileCount: Int

    public init(branchName: String, worktreePath: String, changedFileCount: Int) {
        self.branchName = branchName
        self.worktreePath = worktreePath
        self.changedFileCount = changedFileCount
    }
}

public struct VerificationCommand: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let workingDirectoryPath: String

    public init(executablePath: String, arguments: [String], workingDirectoryPath: String) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.workingDirectoryPath = workingDirectoryPath
    }
}

public struct VerificationResult: Equatable, Sendable {
    public let command: VerificationCommand?
    public let exitCode: Int32?
    public let durationSeconds: Double
    public let standardOutput: String
    public let standardError: String
    public let wasCancelled: Bool
    public let timedOut: Bool
    public let workspaceChangedDuringVerification: Bool
    public let skippedReason: String?

    public init(
        command: VerificationCommand?,
        exitCode: Int32?,
        durationSeconds: Double,
        standardOutput: String,
        standardError: String,
        wasCancelled: Bool,
        timedOut: Bool,
        workspaceChangedDuringVerification: Bool = false,
        skippedReason: String? = nil
    ) {
        self.command = command
        self.exitCode = exitCode
        self.durationSeconds = durationSeconds
        self.standardOutput = OutputRedactor.redact(standardOutput)
        self.standardError = OutputRedactor.redact(standardError)
        self.wasCancelled = wasCancelled
        self.timedOut = timedOut
        self.workspaceChangedDuringVerification = workspaceChangedDuringVerification
        self.skippedReason = skippedReason
    }

    public var succeeded: Bool {
        command != nil && exitCode == 0 && !wasCancelled && !timedOut && !workspaceChangedDuringVerification && skippedReason == nil
    }
}

/// Tokens a provider reported for one run. Codex counts cached input inside its
/// input total and Claude does not, so `inputTokens` is always the uncached part.
public struct TokenUsage: Codable, Equatable, Sendable {
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var cacheWriteTokens: Int
    public var outputTokens: Int

    public init(inputTokens: Int = 0, cachedInputTokens: Int = 0, cacheWriteTokens: Int = 0, outputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.outputTokens = outputTokens
    }

    public static let zero = TokenUsage()

    public var totalTokens: Int { inputTokens + cachedInputTokens + cacheWriteTokens + outputTokens }

    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            cachedInputTokens: lhs.cachedInputTokens + rhs.cachedInputTokens,
            cacheWriteTokens: lhs.cacheWriteTokens + rhs.cacheWriteTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens
        )
    }

    /// A local model server reports no cache, and may leave either count out.
    init?(local usage: LocalModelUsage) {
        guard usage.inputTokens != nil || usage.outputTokens != nil else { return nil }
        self.init(inputTokens: usage.inputTokens ?? 0, outputTokens: usage.outputTokens ?? 0)
    }
}

public struct AuditEvent: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let sessionID: UUID
    public let kind: String
    public let message: String
    /// Set on `usage.tokens` events. Older events decode without it.
    public let tokenUsage: TokenUsage?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        sessionID: UUID,
        kind: String,
        message: String,
        tokenUsage: TokenUsage? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sessionID = sessionID
        self.kind = kind
        self.message = OutputRedactor.redact(message)
        self.tokenUsage = tokenUsage
    }
}

public struct ProviderOutput: Equatable, Sendable {
    public let text: String
    public let providerSessionID: String?
    public let actualCostUSD: Double?
    public let tokenUsage: TokenUsage?

    public init(text: String, providerSessionID: String?, actualCostUSD: Double? = nil, tokenUsage: TokenUsage? = nil) {
        self.text = OutputRedactor.redact(text)
        self.providerSessionID = providerSessionID
        self.actualCostUSD = actualCostUSD
        self.tokenUsage = tokenUsage
    }
}

public struct APIUsageRequest: Sendable {
    public let requestedBudgetUSD: Double
    public let explicitlyAuthorized: Bool
    public let apiKey: String

    public init(requestedBudgetUSD: Double, explicitlyAuthorized: Bool, apiKey: String) {
        self.requestedBudgetUSD = requestedBudgetUSD
        self.explicitlyAuthorized = explicitlyAuthorized
        self.apiKey = apiKey
    }
}

public enum AgentBridgeError: Error, LocalizedError, Equatable {
    case invalidInput(String)
    case missingExecutable(AgentProvider)
    case unsupportedAPIUsage
    case unauthenticated(AgentProvider, String)
    case unsupportedProviderOutput(AgentProvider)
    case providerFailed(AgentProvider, String)
    /// The run failed because the account's subscription usage limit is used up.
    case usageLimitReached(ProviderUsageLimit)
    case sessionNotFound(UUID)
    case sessionMismatch(String)
    case workspaceChanged
    case changePlanRequired
    case invalidChangePlan(String)
    case sourceBaseConflict(expected: String, actual: String)
    case verificationRequired
    case verificationCommandRejected(String)
    case processTimedOut
    case processCancelled
    case processLaunchFailed(String)
    case persistence(String)
    case git(String)
    case pullRequestStepFailed(PullRequestStep, String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let message): message
        case .missingExecutable(let provider): "Could not find \(provider.rawValue) CLI. Specify its executable path in Settings."
        case .unsupportedAPIUsage: "AgentBridge 0.5.0 does not support this paid API operation. No model service was called."
        case .unauthenticated(let provider, let reason): "\(provider.rawValue)  has no confirmed subscription sign-in: \(reason)"
        case .unsupportedProviderOutput(let provider): "\(provider.rawValue)  CLI returned an output format that could not be confirmed as successful."
        case .providerFailed(let provider, let reason): "\(provider.rawValue) run failed: \(reason)"
        case .usageLimitReached(let limit): "\(limit.provider.rawValue) run failed: the subscription usage limit was reached. The CLI reported: \(limit.detail)"
        case .sessionNotFound(let id): "Could not find session \(id.uuidString)."
        case .sessionMismatch(let message): message
        case .workspaceChanged: "The isolated workspace has changed. Create a new session to pin the new commit."
        case .changePlanRequired: "Review and approve the current work plan before starting isolated changes."
        case .invalidChangePlan(let message): "Invalid work plan: \(message)"
        case .sourceBaseConflict(let expected, let actual): "The source repository has changed, so this change cannot be applied. Session base: \(expected.prefix(12)); current source version: \(actual.prefix(12))."
        case .verificationRequired: "Complete workspace verification successfully before applying or accepting changes."
        case .verificationCommandRejected(let message): "Verification command rejected: \(message)"
        case .processTimedOut: "The run timed out and the child process was stopped."
        case .processCancelled: "The run was cancelled."
        case .processLaunchFailed(let message): "Could not launch the child process: \(message)"
        case .persistence(let message): "Could not save session data: \(message)"
        case .git(let message): "Could not create the isolated Git workspace: \(message)"
        case .pullRequestStepFailed(.commit, let reason): "The commit step failed: \(reason)"
        case .pullRequestStepFailed(.push, let reason): "The push step failed: \(reason)"
        case .pullRequestStepFailed(.pullRequest, let reason): "Opening the pull request failed: \(reason)"
        }
    }
}

extension AgentBridgeError {
    /// What taking a session's run lease reports when the lease is already held,
    /// by another process or by other work in this one.
    public static let sessionBusyMessage = "This session is already running in another window or terminal."

    /// The used-up subscription limit the run failed on, if that is why it failed.
    public var usageLimit: ProviderUsageLimit? {
        if case .usageLimitReached(let limit) = self { return limit }
        return nil
    }

    /// True when the error only says the session's run lease is held elsewhere.
    public var isSessionBusy: Bool { self == .sessionMismatch(Self.sessionBusyMessage) }
}

public enum RuntimePaths {
    public static func applicationSupportRoot(fileManager: FileManager = .default) throws -> URL {
        let base = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base.appendingPathComponent("AgentBridge", isDirectory: true)
    }
}
