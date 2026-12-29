import Darwin
import Foundation

public struct WorkspaceSnapshot: Equatable, Sendable {
    public let repositoryRoot: URL
    public let commit: String
    public let wasDirty: Bool
}

public final class WorkspaceManager: @unchecked Sendable {
    private let store: AuditStore
    private let runner: SafeProcessRunner
    private let fileManager: FileManager
    private let gitURL: URL
    private let baseEnvironment: [String: String]

    public init(
        store: AuditStore,
        runner: SafeProcessRunner = SafeProcessRunner(),
        gitURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        fileManager: FileManager = .default,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.store = store
        self.runner = runner
        self.gitURL = gitURL
        self.fileManager = fileManager
        self.baseEnvironment = baseEnvironment
    }

    public func createSnapshot(
        sourcePath: String,
        provider: AgentProvider,
        accessMode: AccessMode = .readOnly,
        accountProfileID: UUID? = nil,
        snapshotCommit requestedSnapshotCommit: String? = nil,
        modelChoice: ProviderModelChoice = .cliDefault
    ) async throws -> SessionRecord {
        let modelChoice = try modelChoice.validated(for: provider)
        guard store.workspaceRootURL != nil else {
            throw AgentBridgeError.invalidInput("No workspace data root is set. Choose a folder in the app, or run `agentbridge workspace set /absolute/path/to/root` first.")
        }
        let currentSnapshot = try await inspectSourceRepository(path: sourcePath)
        let snapshot: WorkspaceSnapshot
        if let requestedSnapshotCommit {
            let pinnedCommit = try await resolveSnapshotCommit(
                requestedSnapshotCommit,
                repositoryRoot: currentSnapshot.repositoryRoot
            )
            snapshot = WorkspaceSnapshot(
                repositoryRoot: currentSnapshot.repositoryRoot,
                commit: pinnedCommit,
                wasDirty: currentSnapshot.wasDirty
            )
        } else {
            snapshot = currentSnapshot
        }
        let sessionID = UUID()
        let destination = store.workspacesURL.appendingPathComponent(sessionID.uuidString.lowercased(), isDirectory: true)
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw AgentBridgeError.git("The isolated workspace path already exists.")
        }
        do {
            try AuditStore.createPrivateDirectory(destination, fileManager: fileManager)
            _ = try await runGit(arguments: [
                "-c", "core.hooksPath=/dev/null",
                "-c", "uploadpack.packObjectsHook=",
                "clone", "--no-local", "--no-hardlinks", "--no-checkout", "--",
                snapshot.repositoryRoot.path, destination.path
            ], workingDirectory: nil)
            guard isDirectory(destination), !isSymbolicLink(destination) else {
                throw AgentBridgeError.git("The isolated workspace after the Git clone is not a regular directory.")
            }
            guard chmod(destination.path, mode_t(0o700)) == 0 else {
                throw AgentBridgeError.git("Could not set permissions on the isolated workspace.")
            }
            _ = try await runGit(arguments: ["-C", destination.path, "remote", "remove", "origin"], workingDirectory: nil)
            let alternateObjects = destination.appendingPathComponent(".git/objects/info/alternates")
            guard !fileManager.fileExists(atPath: alternateObjects.path) else {
                throw AgentBridgeError.git("The isolated clone must not depend on the source Git object directory.")
            }
            _ = try await runGit(arguments: [
                "-c", "core.hooksPath=/dev/null",
                "-c", "filter.lfs.smudge=",
                "-c", "filter.lfs.required=false",
                "-C", destination.path, "checkout", "--detach", snapshot.commit
            ], workingDirectory: nil)
            let actualCommit = try await gitText(["-C", destination.path, "rev-parse", "HEAD"])
            guard actualCommit == snapshot.commit else {
                throw AgentBridgeError.git("The isolated workspace commit does not match the source.")
            }
            let record = SessionRecord(
                id: sessionID,
                provider: provider,
                sourceRepositoryPath: snapshot.repositoryRoot.path,
                workspacePath: destination.path,
                snapshotCommit: snapshot.commit,
                sourceWasDirty: snapshot.wasDirty,
                policy: SessionPolicy(accessMode: accessMode, workspaceReadOnly: accessMode == .readOnly, apiModeAllowed: false),
                accountProfileID: accountProfileID,
                model: modelChoice.model,
                reasoningEffort: modelChoice.reasoningEffort
            )
            if accessMode == .isolatedChanges { _ = try await privateBase(for: record) }
            try store.saveSession(record)
            try store.appendEvent(AuditEvent(sessionID: sessionID, kind: "session.created", message: "Created an isolated workspace for commit \(snapshot.commit.prefix(12)); uncommitted source changes: \(snapshot.wasDirty ? "not included" : "not present")."))
            return record
        } catch {
            if isWithinManagedWorkspaces(destination), fileManager.fileExists(atPath: destination.path) {
                try? fileManager.removeItem(at: destination)
            }
            if let error = error as? AgentBridgeError { throw error }
            throw AgentBridgeError.git("Git could not create an isolated clone for the commit.")
        }
    }

    /// Validates a destination for an explicitly confirmed new project. The
    /// path must be absolute, unused, free of symlink components, and outside
    /// all existing Git repositories.
    func validateNewProjectDestination(path: String) throws -> URL {
        let destination = try validatedAbsolutePath(path)
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        let components = destination.path.split(separator: "/")
        guard !components.isEmpty else { throw AgentBridgeError.invalidInput("Choose a new local project folder.") }
        for component in components.dropLast() {
            current.appendPathComponent(String(component), isDirectory: true)
            var metadata = stat()
            guard lstat(current.path, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFDIR else {
                throw AgentBridgeError.invalidInput("The parent folder of the new project path must exist and must not contain symbolic links.")
            }
        }
        var destinationMetadata = stat()
        guard lstat(destination.path, &destinationMetadata) != 0, errno == ENOENT else {
            throw AgentBridgeError.invalidInput("The new project destination must be a folder that does not exist yet; existing content will not be overwritten.")
        }
        var ancestor = destination.deletingLastPathComponent()
        while ancestor.path != "/" {
            let gitMetadata = ancestor.appendingPathComponent(".git")
            var gitInfo = stat()
            if lstat(gitMetadata.path, &gitInfo) == 0 {
                throw AgentBridgeError.invalidInput("A new project cannot be created inside an existing Git repository.")
            }
            var headInfo = stat()
            var objectsInfo = stat()
            var refsInfo = stat()
            if lstat(ancestor.appendingPathComponent("HEAD").path, &headInfo) == 0,
               lstat(ancestor.appendingPathComponent("objects").path, &objectsInfo) == 0,
               (objectsInfo.st_mode & S_IFMT) == S_IFDIR,
               lstat(ancestor.appendingPathComponent("refs").path, &refsInfo) == 0,
               (refsInfo.st_mode & S_IFMT) == S_IFDIR {
                throw AgentBridgeError.invalidInput("A new project cannot be created inside an existing Git repository.")
            }
            ancestor.deleteLastPathComponent()
        }
        return destination
    }

    /// Creates an empty local repository with one empty scaffold commit. Git
    /// global/system config, templates, hooks, remotes, and user content are
    /// excluded from this operation.
    func createEmptyProjectRepository(path: String) async throws -> WorkspaceSnapshot {
        let destination = try validateNewProjectDestination(path: path)
        guard mkdir(destination.path, mode_t(0o700)) == 0 else {
            throw AgentBridgeError.git("Could not create the new project folder; the destination may already have been created.")
        }
        do {
            _ = try await runGit(arguments: [
                "-c", "init.defaultBranch=main", "init", "--quiet", "--", destination.path
            ], workingDirectory: nil)
            _ = try await runGit(arguments: [
                "-c", "user.name=AgentBridge",
                "-c", "user.email=agentbridge@localhost",
                "-c", "commit.gpgsign=false",
                "-C", destination.path,
                "commit", "--allow-empty", "-m", "Initialize AgentBridge project"
            ], workingDirectory: nil)
            guard isDirectory(destination), !isSymbolicLink(destination),
                  isDirectory(destination.appendingPathComponent(".git")),
                  !isSymbolicLink(destination.appendingPathComponent(".git")) else {
                throw AgentBridgeError.git("The new project's Git structure could not be confirmed safely.")
            }
            let commit = try await gitText(["-C", destination.path, "rev-parse", "HEAD"])
            guard commit.range(of: #"^[0-9a-fA-F]{40,64}$"#, options: .regularExpression) != nil else {
                throw AgentBridgeError.git("Could not confirm the new project's initial commit.")
            }
            let tree = try await runGit(arguments: ["-C", destination.path, "ls-tree", "-r", "--name-only", "HEAD"], workingDirectory: nil)
            guard !tree.outputWasTruncated, tree.standardOutput.isEmpty else {
                throw AgentBridgeError.git("The new project's initial commit contains unexpected files.")
            }
            let status = try await runGit(arguments: [
                "-C", destination.path, "status", "--porcelain=v1", "--untracked-files=normal"
            ], workingDirectory: nil)
            guard !status.outputWasTruncated, status.standardOutput.isEmpty else {
                throw AgentBridgeError.git("Unexpected files appeared in the new project after initialization.")
            }
            return WorkspaceSnapshot(repositoryRoot: destination, commit: commit.lowercased(), wasDirty: false)
        } catch {
            if Self.directoryContainsOnlyGitMetadata(destination) {
                try? fileManager.removeItem(at: destination)
            }
            if let error = error as? AgentBridgeError { throw error }
            throw AgentBridgeError.git("Could not safely initialize the new local Git project.")
        }
    }

    /// Read-only repository inspection for an attach-existing handoff.
    func inspectProjectRepository(path: String) async throws -> WorkspaceSnapshot {
        try await inspectSourceRepository(path: path)
    }

    public func validateWorkspace(for session: SessionRecord, accessMode: AccessMode = .readOnly) async throws {
        guard session.policy.accessMode == accessMode,
              session.policy.workspaceReadOnly == (accessMode == .readOnly) else {
            throw AgentBridgeError.sessionMismatch("The session permissions do not match the requested run mode. Create a session with the matching mode.")
        }
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        guard isWithinManagedWorkspaces(workspace), isDirectory(workspace), !isSymbolicLink(workspace),
              workspace.lastPathComponent == session.id.uuidString.lowercased() else {
            throw AgentBridgeError.sessionMismatch("The session workspace is outside AgentBridge's managed isolated directory.")
        }
        // Providers can edit an isolated-change workspace, `.git` included, so its
        // review reads the pinned commit from the private base instead.
        if accessMode == .isolatedChanges {
            _ = try await privateBase(for: session)
            return
        }
        let gitMetadata = workspace.appendingPathComponent(".git")
        guard isDirectory(gitMetadata), !isSymbolicLink(gitMetadata) else {
            throw AgentBridgeError.sessionMismatch("The isolated workspace has lost its Git metadata.")
        }
        let alternateObjects = gitMetadata.appendingPathComponent("objects/info/alternates")
        guard !fileManager.fileExists(atPath: alternateObjects.path) else {
            throw AgentBridgeError.sessionMismatch("The isolated workspace still references another Git object directory.")
        }
        let topLevel = try await gitText(["-C", workspace.path, "rev-parse", "--show-toplevel"])
        guard URL(fileURLWithPath: topLevel, isDirectory: true).standardizedFileURL.path == workspace.path else {
            throw AgentBridgeError.sessionMismatch("The Git workspace root does not match the session record.")
        }
        let commit = try await gitText(["-C", workspace.path, "rev-parse", "HEAD"])
        guard commit != session.snapshotCommit else { return }
        // A read-only workspace must stay at the pinned commit. In an interactive
        // session the user may approve commits, so commits on top of the pinned
        // one (on any branch) are fine, but the pinned commit must stay in HEAD's history.
        guard accessMode == .interactiveManualApproval else { throw AgentBridgeError.workspaceChanged }
        try await validatePinnedCommitIsAncestor(of: commit, in: workspace, gitMetadata: gitMetadata, session: session)
    }

    private static let pinnedCommitLeftHistoryMessage = "The session's pinned commit is no longer in the isolated workspace's history. Create a new session from the source repository."

    /// Whether the session's pinned commit is in the history of `head`. The workspace's
    /// `.git` is writable by the provider, so files that let Git invent parents are
    /// refused or ignored: the graft file is refused, the commit-graph cache is not
    /// read, and `runGit` already ignores replace refs.
    private func validatePinnedCommitIsAncestor(of head: String, in workspace: URL, gitMetadata: URL, session: SessionRecord) async throws {
        let pattern = #"^[0-9a-f]{40}([0-9a-f]{24})?$"#
        guard session.snapshotCommit.range(of: pattern, options: .regularExpression) != nil,
              head.lowercased().range(of: pattern, options: .regularExpression) != nil else {
            throw AgentBridgeError.sessionMismatch(Self.pinnedCommitLeftHistoryMessage)
        }
        var graftMetadata = stat()
        if lstat(gitMetadata.appendingPathComponent("info/grafts").path, &graftMetadata) == 0 || errno != ENOENT {
            throw AgentBridgeError.sessionMismatch("The isolated workspace has a Git graft file, so AgentBridge cannot confirm its history.")
        }
        let result = try await runGit(
            arguments: [
                "-c", "core.commitGraph=false",
                "-C", workspace.path, "merge-base", "--is-ancestor", session.snapshotCommit, head
            ],
            workingDirectory: nil,
            allowedExitCodes: [0, 1, 128]
        )
        guard result.exitCode == 0 else { throw AgentBridgeError.sessionMismatch(Self.pinnedCommitLeftHistoryMessage) }
    }

    /// AgentBridge's own copy of the pinned commit, in the private data root. Review,
    /// restore and verification read the commit and Git settings from here, never from
    /// the workspace's `.git`, which a provider or a terminal command can change.
    /// Only that one commit is fetched, and Git rehashes every object it receives.
    func privateBase(for session: SessionRecord) async throws -> URL {
        let bases = store.rootURL.appendingPathComponent("base-repositories", isDirectory: true)
        let base = bases.appendingPathComponent("\(session.id.uuidString.lowercased()).git", isDirectory: true)
        if try await privateBaseHasCommit(base, session.snapshotCommit) { return base }
        try AuditStore.createPrivateDirectory(bases, fileManager: fileManager)
        let staging = bases.appendingPathComponent(".staging-\(UUID().uuidString.lowercased()).git", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        _ = try await runGit(arguments: ["init", "--quiet", "--bare", "--template=", "--", staging.path], workingDirectory: nil)
        let source = URL(fileURLWithPath: session.sourceRepositoryPath, isDirectory: true).standardizedFileURL
        do {
            _ = try await runGit(arguments: [
                "--git-dir", staging.path, "-c", "protocol.version=2", "-c", "transfer.fsckObjects=true",
                "fetch", "--quiet", "--depth", "1", "--no-tags", source.path,
                "\(session.snapshotCommit):\(Self.privateBaseReference)"
            ], workingDirectory: nil, timeout: 300)
            _ = try await runGit(arguments: [
                "--git-dir", staging.path, "symbolic-ref", "HEAD", Self.privateBaseReference
            ], workingDirectory: nil)
        } catch {
            throw AgentBridgeError.sessionMismatch("The source repository no longer has this session's commit, so its changes cannot be reviewed. Create a new session.")
        }
        guard try await privateBaseHasCommit(staging, session.snapshotCommit) else {
            throw AgentBridgeError.git("The private copy of the session's commit could not be confirmed.")
        }
        if fileManager.fileExists(atPath: base.path) { try fileManager.removeItem(at: base) }
        do {
            try fileManager.moveItem(at: staging, to: base)
        } catch {
            // Another process may have finished the same copy first.
            guard try await privateBaseHasCommit(base, session.snapshotCommit) else { throw error }
        }
        return base
    }

    /// The branch that holds the pinned commit, so a clone of the base carries it.
    private static let privateBaseReference = "refs/heads/agentbridge-base"

    private func privateBaseHasCommit(_ base: URL, _ commit: String) async throws -> Bool {
        guard isDirectory(base), !isSymbolicLink(base) else { return false }
        let result = try await runGit(
            arguments: ["--git-dir", base.path, "rev-parse", "--verify", "--quiet", "\(Self.privateBaseReference)^{commit}"],
            workingDirectory: nil,
            allowedExitCodes: [0, 1, 128]
        )
        return result.exitCode == 0
            && String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == commit
    }

    /// Git arguments that read `workTree` against the private base, with a fresh index
    /// of the pinned commit. Nothing in the work tree's own `.git` is read, so it can
    /// neither hide an edit nor make Git run a program.
    private struct ReviewRepository {
        let arguments: [String]
        let index: URL
    }

    private func withReviewRepository<T>(
        _ session: SessionRecord,
        workTree: URL,
        _ body: (ReviewRepository) async throws -> T
    ) async throws -> T {
        let base = try await privateBase(for: session)
        let directory = store.rootURL.appendingPathComponent("tmp/git", isDirectory: true)
        try AuditStore.createPrivateDirectory(directory, fileManager: fileManager)
        let index = directory.appendingPathComponent("index-\(UUID().uuidString.lowercased())")
        defer {
            try? fileManager.removeItem(at: index)
            try? fileManager.removeItem(at: index.appendingPathExtension("lock"))
        }
        let review = ReviewRepository(
            arguments: ["--git-dir", base.path, "--work-tree", workTree.path, "-C", workTree.path],
            index: index
        )
        _ = try await reviewGit(review, ["read-tree", session.snapshotCommit])
        return try await body(review)
    }

    private func reviewGit(
        _ review: ReviewRepository,
        _ arguments: [String],
        allowedExitCodes: Set<Int32> = [0],
        outputLimit: Int = 256_000
    ) async throws -> ProcessResult {
        try await runGit(
            arguments: review.arguments + arguments,
            workingDirectory: nil,
            allowedExitCodes: allowedExitCodes,
            outputLimit: outputLimit,
            indexFile: review.index
        )
    }

    /// Whether `.codex/ci.sh` is still the executable file from the pinned commit.
    func projectVerificationScriptIsUnchanged(for session: SessionRecord) async throws -> Bool {
        try await workspaceFileMatchesPinnedCommit(".codex/ci.sh", modes: ["100755"], for: session)
    }

    /// Whether the workspace's root `AGENTS.md` is still the file from the pinned
    /// commit, so a provider's earlier edit is never passed on as the project's.
    func projectInstructionsFileIsUnchanged(for session: SessionRecord) async throws -> Bool {
        try await workspaceFileMatchesPinnedCommit(ProjectInstructionsFile.fileName, modes: ["100644", "100755"], for: session)
    }

    private func workspaceFileMatchesPinnedCommit(_ path: String, modes: [String], for session: SessionRecord) async throws -> Bool {
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        try validateNoSymlinkParent(of: workspace.appendingPathComponent(path), inside: workspace)
        return try await withReviewRepository(session, workTree: workspace) { review in
            let hash = String(decoding: try await reviewGit(review, ["hash-object", "--no-filters", "--", path]).standardOutput, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = try await reviewGit(review, ["ls-tree", "-z", session.snapshotCommit, "--", path])
            return modes.contains { entry.standardOutput == Data("\($0) blob \(hash)\t\(path)\0".utf8) }
        }
    }

    public func diff(for session: SessionRecord) async throws -> WorkspaceChangeDiff {
        guard session.policy.accessMode == .isolatedChanges else {
            throw AgentBridgeError.sessionMismatch("Only isolated-change sessions can review changes.")
        }
        try await validateWorkspace(for: session, accessMode: .isolatedChanges)
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        return try await withReviewRepository(session, workTree: workspace) { review in
            try await changeDiff(review, baseCommit: session.snapshotCommit)
        }
    }

    /// Tracked and non-ignored untracked file paths available for an explicitly
    /// selected Local patch request. The session's writable Git metadata is not
    /// trusted; paths are listed against the pinned private base and workspace.
    public func localChangeCandidatePaths(for session: SessionRecord) async throws -> [String] {
        guard session.provider == .local,
              session.policy.accessMode == .isolatedChanges else {
            throw AgentBridgeError.sessionMismatch("Create a Local isolated-changes session to list patch input files.")
        }
        try await validateWorkspace(for: session, accessMode: .isolatedChanges)
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        return try await withReviewRepository(session, workTree: workspace) { review in
            let tracked = try await reviewGit(review, ["ls-files", "--cached", "-z", "--"], outputLimit: Self.maximumIndexListingBytes)
            let untracked = try await reviewGit(review, ["ls-files", "--others", "--exclude-standard", "-z", "--"], outputLimit: Self.maximumIndexListingBytes)
            guard !tracked.outputWasTruncated, !untracked.outputWasTruncated else {
                throw AgentBridgeError.git("The Git file index exceeds the size limit.")
            }
            return Array(Set(try parseNULSeparatedPaths(tracked.standardOutput) + parseNULSeparatedPaths(untracked.standardOutput))).sorted()
        }
    }

    /// The regular files a request can name with `@`: the pinned commit's files,
    /// and in an isolated-changes session also new files that Git does not ignore,
    /// without the deleted ones. Links and submodules are left out, as are names
    /// that are not UTF-8.
    public func referenceableFilePaths(for session: SessionRecord) async throws -> [String] {
        try await validateWorkspace(for: session, accessMode: session.policy.accessMode)
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        let treeArguments = ["ls-tree", "-r", "-z", "--full-tree", session.snapshotCommit]
        guard session.policy.accessMode == .isolatedChanges else {
            let tree = try await runGit(
                arguments: ["-C", workspace.path] + treeArguments, workingDirectory: nil, outputLimit: Self.maximumIndexListingBytes
            )
            return try regularFilePaths(inTree: tree).sorted()
        }
        return try await withReviewRepository(session, workTree: workspace) { review in
            let tree = try await reviewGit(review, treeArguments, outputLimit: Self.maximumIndexListingBytes)
            let deleted = try await reviewGit(review, ["ls-files", "--deleted", "-z", "--"], outputLimit: Self.maximumIndexListingBytes)
            let untracked = try await reviewGit(review, ["ls-files", "--others", "--exclude-standard", "-z", "--"], outputLimit: Self.maximumIndexListingBytes)
            guard !deleted.outputWasTruncated, !untracked.outputWasTruncated else {
                throw AgentBridgeError.git("The Git file index exceeds the size limit.")
            }
            let new = Self.displayablePaths(untracked.standardOutput).filter { LocalPatchWorkspace.isRegularFile(path: $0, root: workspace) }
            return Set(try regularFilePaths(inTree: tree)).subtracting(Self.displayablePaths(deleted.standardOutput)).union(new).sorted()
        }
    }

    private func regularFilePaths(inTree tree: ProcessResult) throws -> [String] {
        guard !tree.outputWasTruncated else { throw AgentBridgeError.git("The Git file index exceeds the size limit.") }
        // Each entry is "<mode> <type> <object>\t<path>"; regular files have mode 100xxx.
        return tree.standardOutput.split(separator: 0).compactMap { entry in
            guard entry.starts(with: Data("100".utf8)), let tab = entry.firstIndex(of: 0x09) else { return nil }
            return String(data: Data(entry[entry.index(after: tab)...]), encoding: .utf8)
        }
    }

    private static func displayablePaths(_ data: Data) -> [String] {
        data.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) }
    }

    private func changeDiff(_ review: ReviewRepository, baseCommit: String) async throws -> WorkspaceChangeDiff {
        let trackedResult = try await reviewGit(review, [
            "diff", "--name-status", "-z", "--no-renames", baseCommit, "--"
        ])
        let trackedEntries = try parseNameStatus(trackedResult.standardOutput)
        let untrackedResult = try await reviewGit(review, [
            "ls-files", "--others", "--exclude-standard", "-z", "--"
        ], outputLimit: Self.maximumIndexListingBytes)
        let untrackedPaths = try parseNULSeparatedPaths(untrackedResult.standardOutput)
        let trackedPaths = Set(trackedEntries.map(\.path))
        let allPaths = (trackedEntries.map(\.path) + untrackedPaths.filter { !trackedPaths.contains($0) }).sorted()

        var fileDiffs: [ChangeFileDiff] = []
        var combinedPatch = Data()
        for path in allPaths {
            // Git lists a folder holding its own `.git` as one entry and never looks inside.
            if path.hasSuffix("/") {
                throw AgentBridgeError.sessionMismatch("\(path) in the workspace is its own Git repository, so its files cannot be reviewed. Remove its .git folder, or restore all changes.")
            }
            try validateRelativeGitPath(path)
            let isUntracked = !trackedPaths.contains(path)
            let arguments: [String]
            if isUntracked {
                arguments = [
                    "diff", "--no-index", "--no-ext-diff", "--no-textconv",
                    "--no-color", "--binary", "--unified=3", "--", "/dev/null", path
                ]
            } else {
                arguments = [
                    "diff", "--no-ext-diff", "--no-textconv", "--no-color",
                    "--binary", "--unified=3", "--no-renames", baseCommit, "--", path
                ]
            }
            let patchResult = try await reviewGit(
                review,
                arguments,
                allowedExitCodes: isUntracked ? [0, 1] : [0],
                outputLimit: max(1, Self.maximumPatchBytes - combinedPatch.count)
            )
            guard !patchResult.outputWasTruncated,
                  combinedPatch.count + patchResult.standardOutput.count <= Self.maximumPatchBytes else {
                throw AgentBridgeError.git("The full diff exceeds the size limit; split the session before exporting.")
            }
            combinedPatch.append(contentsOf: patchResult.standardOutput)
            // Only the shown text is limited. Every byte stays in the combined patch,
            // so one long or non-UTF-8 file cannot stop the whole session being reviewed.
            let patchText = String(decoding: patchResult.standardOutput, as: UTF8.self)
            let isTooLargeToDisplay = patchResult.standardOutput.count > Self.maximumDisplayedPatchBytes
            let trackedStatus = trackedEntries.first(where: { $0.path == path })?.status
            fileDiffs.append(ChangeFileDiff(
                path: path,
                status: isUntracked ? .untracked : Self.changeFileStatus(trackedStatus ?? ""),
                patch: isTooLargeToDisplay ? "" : patchText,
                isBinary: patchText.contains("Binary files ") || patchText.contains("GIT binary patch"),
                isTooLargeToDisplay: isTooLargeToDisplay,
                hasUndecodableText: String(data: patchResult.standardOutput, encoding: .utf8) == nil
            ))
        }
        // A clone starts with no ignored files, so these all appeared during the session.
        // `--directory` keeps a build folder to one entry.
        let ignoredResult = try await reviewGit(review, [
            "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z", "--"
        ])
        guard !ignoredResult.outputWasTruncated else { throw AgentBridgeError.git("The Git file index exceeds the size limit.") }
        return WorkspaceChangeDiff(
            baseCommit: baseCommit,
            files: fileDiffs,
            patch: combinedPatch,
            ignoredPaths: ignoredResult.standardOutput
                .split(separator: 0)
                .map { String(decoding: $0, as: UTF8.self) }
                .sorted()
        )
    }

    /// Builds what verification runs: the pinned commit plus exactly this patch.
    /// Git-ignored files stay behind, so a pass cannot rest on anything outside the
    /// digest. The commit comes from the private base, not the workspace.
    func createVerificationCheckout(for session: SessionRecord, patch: Data, at destination: URL) async throws {
        let base = try await privateBase(for: session)
        _ = try await runGit(arguments: [
            "clone", "--quiet", "--no-hardlinks", "--no-checkout", "--template=", "--", base.path, destination.path
        ], workingDirectory: nil)
        _ = try await runGit(arguments: ["-C", destination.path, "remote", "remove", "origin"], workingDirectory: nil)
        _ = try await runGit(arguments: [
            "-c", "filter.lfs.smudge=",
            "-c", "filter.lfs.required=false",
            "-C", destination.path, "checkout", "--detach", session.snapshotCommit
        ], workingDirectory: nil)
        guard try await gitText(["-C", destination.path, "rev-parse", "HEAD"]) == session.snapshotCommit else {
            throw AgentBridgeError.git("The verification checkout commit does not match the session.")
        }
        guard !patch.isEmpty else { return }
        _ = try await runGit(
            arguments: ["-C", destination.path, "apply", "--binary"],
            workingDirectory: nil,
            standardInput: patch
        )
    }

    /// Whether a finished verification left the checkout's diff as it started. Verified
    /// code could write the checkout's `.git`, so the diff is read against the private
    /// base, and anything that hides an edit or blocks the review counts as a change.
    func verificationCheckoutMatches(_ checkout: URL, session: SessionRecord, digest: String) async throws -> Bool {
        guard isDirectory(checkout), !isSymbolicLink(checkout) else { return false }
        do {
            return try await withReviewRepository(session, workTree: checkout) { review in
                try await changeDiff(review, baseCommit: session.snapshotCommit)
            }.digest == digest
        } catch let error as AgentBridgeError {
            guard case .sessionMismatch = error else { throw error }
            return false
        }
    }

    private static let maximumPatchBytes = 10 * 1_024 * 1_024
    private static let maximumDisplayedPatchBytes = 1_048_576
    private static let maximumIndexListingBytes = 64 * 1_024 * 1_024

    public func restoreFiles(for session: SessionRecord, paths: [String]) async throws {
        guard session.policy.accessMode == .isolatedChanges else {
            throw AgentBridgeError.sessionMismatch("Only isolated-change sessions can restore files.")
        }
        try await validateWorkspace(for: session, accessMode: .isolatedChanges)
        guard !paths.isEmpty else { throw AgentBridgeError.invalidInput("Choose at least one file to restore.") }
        let requestedPaths = Set(try paths.map { try validateRelativeGitPath($0) })
        let diff = try await diff(for: session)
        let changedPaths = Set(diff.files.map(\.path))
        guard requestedPaths.isSubset(of: changedPaths) else {
            throw AgentBridgeError.invalidInput("Only files listed in the current diff can be restored.")
        }
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        try await withReviewRepository(session, workTree: workspace) { review in
            for path in requestedPaths.sorted() {
                let inBaseCommit = try await reviewGit(review, ["ls-tree", "-z", "--name-only", session.snapshotCommit, "--", path])
                guard !inBaseCommit.outputWasTruncated else { throw AgentBridgeError.git("The Git base file list exceeds the size limit.") }
                if !inBaseCommit.standardOutput.isEmpty {
                    _ = try await reviewGit(review, ["checkout", session.snapshotCommit, "--", path])
                    continue
                }
                let fileURL = workspace.appendingPathComponent(path)
                try validateNoSymlinkParent(of: fileURL, inside: workspace)
                var metadata = stat()
                guard lstat(fileURL.path, &metadata) == 0,
                      (metadata.st_mode & S_IFMT) == S_IFREG || (metadata.st_mode & S_IFMT) == S_IFLNK else {
                    throw AgentBridgeError.git("A new file changed or is not a regular file; nothing was restored.")
                }
                try fileManager.removeItem(at: fileURL)
            }
        }
    }

    public func restoreAllChanges(for session: SessionRecord) async throws {
        guard session.policy.accessMode == .isolatedChanges else {
            throw AgentBridgeError.sessionMismatch("Only isolated-change sessions can restore files.")
        }
        try await validateWorkspace(for: session, accessMode: .isolatedChanges)
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        try await withReviewRepository(session, workTree: workspace) { review in
            _ = try await reviewGit(review, ["checkout", "--force", session.snapshotCommit, "--", "."])
            _ = try await reviewGit(review, ["clean", "-fd", "--"])
        }
    }

    public func applyChangesToLocalBranch(for session: SessionRecord, branchName: String) async throws -> BranchApplyResult {
        guard session.policy.accessMode == .isolatedChanges else {
            throw AgentBridgeError.sessionMismatch("Only isolated-change sessions can be applied to a local branch.")
        }
        let diff = try await diff(for: session)
        return try await applyVerifiedChangesToLocalBranch(for: session, branchName: branchName, diff: diff)
    }

    func applyVerifiedChangesToLocalBranch(
        for session: SessionRecord,
        branchName: String,
        diff: WorkspaceChangeDiff
    ) async throws -> BranchApplyResult {
        guard session.policy.accessMode == .isolatedChanges else {
            throw AgentBridgeError.sessionMismatch("Only isolated-change sessions can be applied to a local branch.")
        }
        try await validateWorkspace(for: session, accessMode: .isolatedChanges)
        try validateVerifiedDiff(diff, for: session)
        guard !diff.files.isEmpty, !diff.patch.isEmpty else {
            throw AgentBridgeError.invalidInput("The workspace has no changes to apply.")
        }
        let source = URL(fileURLWithPath: session.sourceRepositoryPath, isDirectory: true).standardizedFileURL
        try await validateSourceRepository(source, containing: session.snapshotCommit)
        try await validateBranchName(branchName, in: source)

        let branchRef = "refs/heads/\(branchName)"
        let existingBranch = try await runGit(
            arguments: ["-C", source.path, "show-ref", "--verify", "--quiet", branchRef],
            workingDirectory: nil,
            allowedExitCodes: [0, 1]
        )
        let branchAlreadyExists = existingBranch.exitCode == 0
        if branchAlreadyExists {
            let branchCommit = try await gitText([
                "-C", source.path, "rev-parse", "--verify", "--end-of-options", "\(branchRef)^{commit}"
            ])
            guard branchCommit == session.snapshotCommit else {
                throw AgentBridgeError.sourceBaseConflict(expected: session.snapshotCommit, actual: branchCommit)
            }
        }

        try AuditStore.createPrivateDirectory(store.workspacesURL, fileManager: fileManager)
        let destination = store.workspacesURL.appendingPathComponent(
            "apply-\(session.id.uuidString.lowercased())-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        var worktreeAdded = false
        var branchCreated = false
        do {
            var arguments = ["-C", source.path, "worktree", "add"]
            if !branchAlreadyExists {
                arguments += ["-b", branchName, destination.path, session.snapshotCommit]
            } else {
                arguments += [destination.path, branchName]
            }
            _ = try await runGit(arguments: arguments, workingDirectory: nil)
            worktreeAdded = true
            branchCreated = !branchAlreadyExists
            guard isWithinManagedWorkspaces(destination), isDirectory(destination), !isSymbolicLink(destination) else {
                throw AgentBridgeError.git("The created branch worktree is not inside an AgentBridge-managed isolated folder.")
            }
            try await validateSourceRepository(source, containing: session.snapshotCommit)
            _ = try await runGit(
                arguments: ["-C", destination.path, "apply", "--binary", "--check"],
                workingDirectory: nil,
                standardInput: diff.patch
            )
            _ = try await runGit(
                arguments: ["-C", destination.path, "apply", "--binary"],
                workingDirectory: nil,
                standardInput: diff.patch
            )
            return BranchApplyResult(branchName: branchName, worktreePath: destination.path, changedFileCount: diff.files.count)
        } catch {
            if worktreeAdded {
                _ = try? await runGit(arguments: ["-C", source.path, "worktree", "remove", "--force", destination.path], workingDirectory: nil)
            }
            if branchCreated,
               (try? await gitText(["-C", source.path, "rev-parse", "--verify", "--end-of-options", "\(branchRef)^{commit}"])) == session.snapshotCommit {
                _ = try? await runGit(arguments: ["-C", source.path, "branch", "-D", branchName], workingDirectory: nil)
            }
            if let error = error as? AgentBridgeError { throw error }
            throw AgentBridgeError.git("Could not apply the changes to the specified local branch; the source working directory is unchanged.")
        }
    }

    /// The worktree that verified changes were applied to, checked to still be a
    /// plain folder inside AgentBridge's workspaces, named for this session.
    func validatedApplyWorktree(for session: SessionRecord) throws -> URL {
        guard let path = session.appliedWorktreePath, path.hasPrefix("/"), !path.contains("\0") else {
            throw AgentBridgeError.invalidInput("Apply the verified changes to a local branch first.")
        }
        let worktree = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        guard worktree.lastPathComponent.hasPrefix("apply-\(session.id.uuidString.lowercased())-"),
              isWithinManagedWorkspaces(worktree), isDirectory(worktree), !isSymbolicLink(worktree) else {
            throw AgentBridgeError.sessionMismatch("The apply worktree no longer exists or is not the folder AgentBridge created. Apply the changes to a local branch again.")
        }
        return worktree
    }

    /// The apply worktree's changes against the session's base commit, read the way
    /// the review reads the workspace, so its digest compares with the verified one.
    /// This reads the work tree's files, not its index or commits.
    func applyWorktreeDiff(for session: SessionRecord) async throws -> WorkspaceChangeDiff {
        let worktree = try validatedApplyWorktree(for: session)
        return try await withReviewRepository(session, workTree: worktree) { review in
            try await changeDiff(review, baseCommit: session.snapshotCommit)
        }
    }

    // MARK: Updating the apply worktree

    /// A file in a commit or index: its Git mode and object, which are equal
    /// exactly when type, permission and content are.
    struct TreeEntry: Equatable {
        let mode: String
        let object: String
    }

    /// The Git tree of the session's base commit plus exactly `diff`. It is computed
    /// in the private base repository, so nothing is written to the source repository.
    func verifiedTree(for session: SessionRecord, diff: WorkspaceChangeDiff) async throws -> (tree: String, entries: [String: TreeEntry]) {
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        return try await withReviewRepository(session, workTree: workspace) { review in
            try await buildTree(diff, arguments: review.arguments, index: review.index)
        }
    }

    /// The same tree, written to the source repository through the apply worktree.
    func writeVerifiedTree(for session: SessionRecord, diff: WorkspaceChangeDiff, in worktree: URL) async throws -> String {
        try await withTemporaryIndex { index in
            _ = try await runGit(arguments: ["-C", worktree.path, "read-tree", session.snapshotCommit], workingDirectory: nil, indexFile: index)
            return try await buildTree(diff, arguments: ["-C", worktree.path], index: index).tree
        }
    }

    /// Applies `diff` to `index`, which holds the base commit. No working file is read or written.
    private func buildTree(_ diff: WorkspaceChangeDiff, arguments: [String], index: URL) async throws -> (tree: String, entries: [String: TreeEntry]) {
        if !diff.patch.isEmpty {
            _ = try await runGit(
                arguments: arguments + ["apply", "--cached", "--binary", "--whitespace=nowarn", "--no-ignore-whitespace"],
                workingDirectory: nil,
                standardInput: diff.patch,
                indexFile: index
            )
        }
        let tree = String(decoding: try await runGit(arguments: arguments + ["write-tree"], workingDirectory: nil, indexFile: index).standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (tree, try await indexEntries(arguments: arguments, index: index))
    }

    private func indexEntries(arguments: [String], index: URL) async throws -> [String: TreeEntry] {
        let listing = try await runGit(
            arguments: arguments + ["ls-files", "--stage", "-z"], workingDirectory: nil,
            outputLimit: Self.maximumIndexListingBytes, indexFile: index
        )
        return try Self.treeEntries(listing) { $0.count == 3 && $0[2] == "0" ? TreeEntry(mode: $0[0], object: $0[1]) : nil }
    }

    func treeEntries(of commit: String, in worktree: URL) async throws -> [String: TreeEntry] {
        let listing = try await runGit(
            arguments: ["-C", worktree.path, "ls-tree", "-r", "-z", commit], workingDirectory: nil,
            outputLimit: Self.maximumIndexListingBytes
        )
        return try Self.treeEntries(listing) { $0.count == 3 ? TreeEntry(mode: $0[0], object: $0[2]) : nil }
    }

    private static func treeEntries(_ listing: ProcessResult, _ entry: ([String]) -> TreeEntry?) throws -> [String: TreeEntry] {
        guard !listing.outputWasTruncated else { throw AgentBridgeError.git("The Git file index exceeds the size limit.") }
        var entries: [String: TreeEntry] = [:]
        for record in listing.standardOutput.split(separator: 0) {
            guard let tab = record.firstIndex(of: 0x09),
                  let path = String(data: Data(record[record.index(after: tab)...]), encoding: .utf8),
                  let parsed = entry(String(decoding: record[..<tab], as: UTF8.self).split(separator: " ").map(String.init)) else {
                throw AgentBridgeError.git("The Git file diff contains paths that cannot be displayed.")
            }
            entries[path] = parsed
        }
        return entries
    }

    private func withTemporaryIndex<T>(_ body: (URL) async throws -> T) async throws -> T {
        let directory = store.rootURL.appendingPathComponent("tmp/git", isDirectory: true)
        try AuditStore.createPrivateDirectory(directory, fileManager: fileManager)
        let index = directory.appendingPathComponent("index-\(UUID().uuidString.lowercased())")
        defer {
            try? fileManager.removeItem(at: index)
            try? fileManager.removeItem(at: index.appendingPathExtension("lock"))
        }
        return try await body(index)
    }

    /// Whether something in the worktree, such as an ignored file, is where a file
    /// only `new` has would be written. Moving the worktree must not replace it.
    func applyWorktreeHasFileInTheWay(_ worktree: URL, from old: [String: TreeEntry], to new: [String: TreeEntry]) -> Bool {
        new.keys.contains { path in
            guard old[path] == nil else { return false }
            var metadata = stat()
            guard lstat(worktree.appendingPathComponent(path).path, &metadata) == 0 else { return false }
            // A folder whose tracked files all go away can become a file; Git refuses if it holds more.
            return (metadata.st_mode & S_IFMT) != S_IFDIR || !old.keys.contains { $0.hasPrefix(path + "/") }
        }
    }

    /// Changes the worktree's files and index from one commit or tree to another.
    /// Git stops if a file it would write has other changes. The branch is not moved.
    func moveApplyWorktree(_ worktree: URL, from old: String, to new: String) async throws {
        _ = try await runGit(arguments: ["-C", worktree.path, "update-index", "-q", "--refresh"], workingDirectory: nil, allowedExitCodes: [0, 1])
        _ = try await runGit(arguments: ["-C", worktree.path, "read-tree", "-m", "-u", old, new], workingDirectory: nil, timeout: 300)
        let index = String(decoding: try await runGit(arguments: ["-C", worktree.path, "write-tree"], workingDirectory: nil).standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard try await gitText(["-C", worktree.path, "rev-parse", "--verify", "\(new)^{tree}"]) == index else {
            throw AgentBridgeError.git("The apply worktree does not hold the new commit's files.")
        }
    }

    /// Puts the worktree back to `commit` after a move to `abandoned` stopped, at
    /// whatever file it did. Files only `abandoned` has are removed, files neither has are kept.
    func restoreApplyWorktree(_ worktree: URL, to commit: String, abandoning abandoned: String) async throws {
        _ = try await runGit(arguments: ["-C", worktree.path, "read-tree", "--reset", abandoned], workingDirectory: nil)
        _ = try await runGit(arguments: ["-C", worktree.path, "read-tree", "--reset", "-u", commit], workingDirectory: nil, timeout: 300)
    }

    /// Whether every file in the worktree is as `old` or as `new` has it, which is how
    /// a move between them leaves it when AgentBridge stops in the middle. Any other
    /// content, such as an edit or a half-written file, is not AgentBridge's to replace.
    func applyWorktreeIsBetween(_ worktree: URL, _ old: String, _ new: String) async throws -> Bool {
        let oldEntries = try await treeEntries(of: old, in: worktree), newEntries = try await treeEntries(of: new, in: worktree)
        let changed = Set(oldEntries.keys).union(newEntries.keys).filter { oldEntries[$0] != newEntries[$0] }
        let arguments = ["-C", worktree.path]
        return try await withTemporaryIndex { index in
            _ = try await runGit(arguments: arguments + ["read-tree", old], workingDirectory: nil, indexFile: index)
            let read = try await runGit(
                arguments: arguments + ["update-index", "--add", "--remove", "--replace", "-z", "--stdin"], workingDirectory: nil,
                standardInput: Data(changed.sorted().map { $0 + "\0" }.joined().utf8), allowedExitCodes: [0, 128], indexFile: index
            )
            guard read.exitCode == 0 else { return false }
            let found = try await indexEntries(arguments: arguments, index: index)
            guard changed.allSatisfy({ found[$0] == oldEntries[$0] || found[$0] == newEntries[$0] }) else { return false }
            _ = try await runGit(arguments: arguments + ["update-index", "-q", "--refresh"], workingDirectory: nil, allowedExitCodes: [0, 1], indexFile: index)
            let edited = try await runGit(arguments: arguments + ["diff-files", "--name-only", "-z"], workingDirectory: nil, indexFile: index)
            let extra = try await runGit(arguments: arguments + ["ls-files", "--others", "--exclude-standard", "-z"], workingDirectory: nil, indexFile: index)
            return edited.standardOutput.isEmpty && extra.standardOutput.isEmpty
        }
    }

    private func validateVerifiedDiff(_ diff: WorkspaceChangeDiff, for session: SessionRecord) throws {
        guard diff.baseCommit == session.snapshotCommit,
              session.verificationPassed == true,
              let verifiedAt = session.verificationCompletedAt,
              let lastChangeAt = session.lastChangeRunAt,
              verifiedAt >= lastChangeAt,
              session.verificationDiffDigest == diff.digest else {
            throw AgentBridgeError.verificationRequired
        }
    }

    private func inspectSourceRepository(path: String) async throws -> WorkspaceSnapshot {
        let input = try validatedAbsolutePath(path)
        guard isDirectory(input), !isSymbolicLink(input) else {
            throw AgentBridgeError.invalidInput("The source must be a regular directory. Choose the Git root, not a symlink.")
        }
        let sourceGitMetadata = input.appendingPathComponent(".git")
        guard isDirectory(sourceGitMetadata), !isSymbolicLink(sourceGitMetadata) else {
            throw AgentBridgeError.invalidInput("The source must be a full Git repository. Linked worktrees are not supported.")
        }
        let topLevel = try await gitText(["-C", input.path, "rev-parse", "--show-toplevel"])
        let root = URL(fileURLWithPath: topLevel, isDirectory: true).standardizedFileURL
        guard root.path == input.path else {
            throw AgentBridgeError.invalidInput("Select the Git repository root directly.")
        }
        let commit = try await gitText(["-C", root.path, "rev-parse", "HEAD"])
        guard commit.range(of: #"^[0-9a-fA-F]{40,64}$"#, options: .regularExpression) != nil else {
            throw AgentBridgeError.git("Could not confirm the source commit.")
        }
        let status = try await runGit(arguments: ["-C", root.path, "status", "--porcelain=v1", "--untracked-files=normal"], workingDirectory: nil)
        guard !status.outputWasTruncated else { throw AgentBridgeError.git("The source status output exceeds the size limit.") }
        return WorkspaceSnapshot(repositoryRoot: root, commit: commit.lowercased(), wasDirty: !status.standardOutput.isEmpty)
    }

    private func validatedAbsolutePath(_ path: String) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.contains("\0"),
              path.utf8.count <= 4_096,
              !components.contains(where: { $0 == ".." }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentBridgeError.invalidInput("Choose a valid absolute local folder path.")
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    private static func directoryContainsOnlyGitMetadata(_ url: URL) -> Bool {
        var directoryInfo = stat()
        guard lstat(url.path, &directoryInfo) == 0,
              (directoryInfo.st_mode & S_IFMT) == S_IFDIR else { return false }
        do {
            let children = try FileManager.default.contentsOfDirectory(atPath: url.path)
            return children == [".git"] && {
                var gitInfo = stat()
                return lstat(url.appendingPathComponent(".git").path, &gitInfo) == 0
                    && (gitInfo.st_mode & S_IFMT) == S_IFDIR
            }()
        } catch {
            return false
        }
    }

    private func resolveSnapshotCommit(_ requested: String, repositoryRoot: URL) async throws -> String {
        guard requested.range(of: #"^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$"#, options: .regularExpression) != nil else {
            throw AgentBridgeError.invalidInput("The pinned commit must be a full 40- or 64-character Git hash.")
        }
        let normalized = requested.lowercased()
        let resolved = try await gitText([
            "-C", repositoryRoot.path,
            "rev-parse", "--verify", "--end-of-options", "\(normalized)^{commit}"
        ]).lowercased()
        guard resolved == normalized else {
            throw AgentBridgeError.git("The pinned commit does not exist or is not a complete commit in this source repository.")
        }
        return resolved
    }

    /// The branch and its worktree start at the session's base commit, so the source
    /// may have moved on; it only has to still hold that commit. The user's checkout
    /// is never touched.
    private func validateSourceRepository(_ source: URL, containing commit: String) async throws {
        guard isDirectory(source), !isSymbolicLink(source) else {
            throw AgentBridgeError.sessionMismatch("The original Git repository no longer exists or is no longer a regular folder.")
        }
        let gitMetadata = source.appendingPathComponent(".git")
        guard isDirectory(gitMetadata), !isSymbolicLink(gitMetadata) else {
            throw AgentBridgeError.sessionMismatch("The original Git repository structure changed, so the changes cannot be applied safely.")
        }
        let topLevel = try await gitText(["-C", source.path, "rev-parse", "--show-toplevel"])
        guard URL(fileURLWithPath: topLevel, isDirectory: true).standardizedFileURL.path == source.path else {
            throw AgentBridgeError.sessionMismatch("The original repository root does not match the session record.")
        }
        let found = try await runGit(
            arguments: ["-C", source.path, "cat-file", "-e", "\(commit)^{commit}"],
            workingDirectory: nil,
            allowedExitCodes: [0, 1, 128]
        )
        guard found.exitCode == 0 else {
            throw AgentBridgeError.sessionMismatch("The source repository no longer has this session's base commit, so the changes cannot be applied. Export the patch instead.")
        }
    }

    private func validateBranchName(_ name: String, in repository: URL) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"), name.utf8.count <= 200,
              !name.contains("@{-"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentBridgeError.invalidInput("Enter a valid local branch name.")
        }
        let result = try await runGit(
            arguments: ["-C", repository.path, "check-ref-format", "--branch", name],
            workingDirectory: nil
        )
        guard !result.outputWasTruncated else {
            throw AgentBridgeError.invalidInput("Enter a valid local branch name.")
        }
    }

    private func parseNameStatus(_ data: Data) throws -> [(status: String, path: String)] {
        let fields = data.split(separator: 0, omittingEmptySubsequences: true).map { Data($0) }
        guard fields.count.isMultiple(of: 2) else { throw AgentBridgeError.git("The Git file diff format is not recognized.") }
        var entries: [(status: String, path: String)] = []
        for index in stride(from: 0, to: fields.count, by: 2) {
            guard let status = String(data: fields[index], encoding: .utf8),
                  let path = String(data: fields[index + 1], encoding: .utf8),
                  !status.isEmpty, !path.isEmpty else {
                throw AgentBridgeError.git("The Git file diff contains paths that cannot be displayed.")
            }
            entries.append((status: status, path: path))
        }
        return entries
    }

    private func parseNULSeparatedPaths(_ data: Data) throws -> [String] {
        try data.split(separator: 0, omittingEmptySubsequences: true).map { field in
            guard let path = String(data: Data(field), encoding: .utf8), !path.isEmpty else {
                throw AgentBridgeError.git("The Git untracked file list contains paths that cannot be displayed.")
            }
            return path
        }
    }

    @discardableResult
    private func validateRelativeGitPath(_ path: String) throws -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.utf8.count <= 4_096,
              !path.hasPrefix("/"),
              !path.contains("\0"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw AgentBridgeError.invalidInput("A diff path is not a safe relative file path.")
        }
        return path
    }

    private func validateNoSymlinkParent(of fileURL: URL, inside root: URL) throws {
        let rootPath = root.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath + "/") else {
            throw AgentBridgeError.invalidInput("The file path is outside the isolated workspace.")
        }
        let relative = String(filePath.dropFirst(rootPath.count + 1))
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 1 else { throw AgentBridgeError.invalidInput("The file path is invalid.") }
        var parent = root
        for component in components.dropLast() {
            parent.appendPathComponent(String(component), isDirectory: true)
            var metadata = stat()
            guard lstat(parent.path, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFDIR else {
                throw AgentBridgeError.invalidInput("The file path's parent folder is not a regular folder.")
            }
        }
    }

    private static func changeFileStatus(_ status: String) -> ChangeFileStatus {
        switch status {
        case "M": .modified
        case "A": .added
        case "D": .deleted
        case "T": .typeChanged
        default: .unknown
        }
    }

    private func gitText(_ arguments: [String]) async throws -> String {
        let result = try await runGit(arguments: arguments, workingDirectory: nil)
        guard !result.outputWasTruncated,
              let value = String(data: result.standardOutput, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            throw AgentBridgeError.git("Git returned information that could not be recognized.")
        }
        return value
    }

    private func runGit(
        arguments: [String],
        workingDirectory: URL?,
        standardInput: Data = Data(),
        allowedExitCodes: Set<Int32> = [0],
        outputLimit: Int = 256_000,
        indexFile: URL? = nil,
        timeout: TimeInterval = 60
    ) async throws -> ProcessResult {
        guard fileManager.isExecutableFile(atPath: gitURL.path) else {
            throw AgentBridgeError.git("System Git could not be found.")
        }
        let privateTemp = store.rootURL.appendingPathComponent("tmp/git", isDirectory: true)
        try AuditStore.createPrivateDirectory(privateTemp, fileManager: fileManager)
        let home = store.rootURL.appendingPathComponent("git-home", isDirectory: true)
        try AuditStore.createPrivateDirectory(home, fileManager: fileManager)
        var environment: [String: String] = [
            "HOME": home.path,
            "USER": NSUserName(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": privateTemp.path,
            "LANG": "C",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_SYSTEM": "/dev/null",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_ATTR_NOSYSTEM": "1"
        ]
        if let indexFile { environment["GIT_INDEX_FILE"] = indexFile.path }
        let spec = ProcessSpec(
            executableURL: gitURL,
            arguments: [
                "-c", "core.fsmonitor=false",
                "-c", "core.hooksPath=/dev/null",
                "-c", "core.untrackedCache=false",
                "--literal-pathspecs"
            ] + arguments,
            environment: environment,
            workingDirectoryURL: workingDirectory,
            standardInput: standardInput,
            timeout: timeout,
            outputLimit: outputLimit
        )
        let result = try await runner.run(spec)
        if result.timedOut { throw AgentBridgeError.git("The Git operation timed out.") }
        if result.wasCancelled { throw AgentBridgeError.git("The Git operation was cancelled.") }
        guard allowedExitCodes.contains(result.exitCode) else {
            throw AgentBridgeError.git("Git command failed with exit code \(result.exitCode).")
        }
        return result
    }

    // MARK: Session removal

    /// What deleting `session`'s workspace would lose. Nothing is changed.
    ///
    /// Work is safe when the source repository has it. So this lists the
    /// workspace's branches, tags, notes, stash entries and detached HEAD whose
    /// commits the source lacks; the files that differ from the newest commit the
    /// source has (the workspace HEAD if the source has it, else the pinned
    /// commit); and the ignored files and folders, which Git keeps nowhere but
    /// which removal deletes too, such as `.env` files and local settings.
    ///
    /// The workspace's `.git` can be edited by a provider or a terminal command,
    /// so it is only read for refs and commit IDs. File contents are compared
    /// against a private copy of that commit with AgentBridge's own Git settings,
    /// as change review does, so the workspace's config cannot make Git run a
    /// program. When something cannot be checked, the preview says so instead of
    /// claiming the workspace is clean.
    func removalPreview(for session: SessionRecord) async -> SessionRemovalPreview {
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        guard fileManager.fileExists(atPath: workspace.path) else {
            return SessionRemovalPreview(sessionID: session.id, workspacePath: workspace.path, workspaceExists: false)
        }
        func problem(_ message: String) -> SessionRemovalPreview {
            SessionRemovalPreview(sessionID: session.id, workspacePath: workspace.path, workspaceExists: true, inspectionProblems: [message])
        }
        guard isWithinManagedWorkspaces(workspace), isDirectory(workspace), !isSymbolicLink(workspace),
              workspace.lastPathComponent == session.id.uuidString.lowercased() else {
            return problem("The session workspace is outside AgentBridge's managed isolated directory.")
        }
        let source = URL(fileURLWithPath: session.sourceRepositoryPath, isDirectory: true).standardizedFileURL
        guard isDirectory(source) else {
            return problem("The source repository could not be found, so AgentBridge cannot tell which work in the workspace exists only there.")
        }
        do {
            let references = try await unsavedReferences(in: workspace, source: source)
            let reference = references.headIsSaved ? (references.head ?? session.snapshotCommit) : session.snapshotCommit
            let contents = try await workTreeContents(workspace, against: reference, from: source)
            var problems = references.problems
            if !contents.complete { problems.append("The workspace has too many files to check them all.") }
            return SessionRemovalPreview(
                sessionID: session.id,
                workspacePath: workspace.path,
                workspaceExists: true,
                changedPaths: contents.changed,
                changedPathCount: contents.changed.count,
                ignoredPaths: contents.ignored,
                ignoredPathCount: contents.ignored.count,
                unsavedReferences: references.names.sorted(),
                inspectionProblems: problems
            )
        } catch {
            return problem("AgentBridge could not compare the workspace with the source repository, so it cannot tell whether the workspace holds work that exists nowhere else.")
        }
    }

    private struct UnsavedReferences {
        var names: [String] = []
        var problems: [String] = []
        var head: String?
        var headIsSaved = false
    }

    /// The workspace's branches, tags, notes, stash entries and detached HEAD whose
    /// commits `source` lacks. Remote-tracking refs are left out: what they point
    /// at is on a remote.
    private func unsavedReferences(in workspace: URL, source: URL) async throws -> UnsavedReferences {
        var result = UnsavedReferences()
        let refs = try await runGit(arguments: [
            "-C", workspace.path, "for-each-ref", "--format=%(objectname) %(refname)",
            "refs/heads", "refs/tags", "refs/notes", "refs/stash"
        ], workingDirectory: nil, outputLimit: 1_000_000)
        var hasStash = false
        for line in String(decoding: refs.standardOutput, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            if parts[1] == "refs/stash" { hasStash = true }
            if try await !sourceHasCommit(source, parts[0]) { result.names.append(Self.displayName(ofRef: parts[1])) }
        }
        if hasStash {
            // `refs/stash` names only the newest stash; older ones are in its
            // reflog. Git skips a reflog it cannot read without an error, so a
            // log that does not even list the newest stash was not read.
            let stashes = try await runGit(
                arguments: ["-C", workspace.path, "log", "--walk-reflogs", "--format=%H", "refs/stash", "--"],
                workingDirectory: nil,
                allowedExitCodes: [0, 128],
                outputLimit: 1_000_000
            )
            let commits = String(decoding: stashes.standardOutput, as: UTF8.self).split(separator: "\n").map(String.init)
            if stashes.exitCode != 0 || commits.isEmpty {
                result.problems.append("AgentBridge could not read the older stash entries, so it cannot tell whether they exist only in the workspace.")
            } else {
                for (index, commit) in commits.enumerated() where index > 0 {
                    if try await !sourceHasCommit(source, commit) { result.names.append("stash@{\(index)}") }
                }
            }
        }
        result.head = try await workspaceCommit(workspace, "HEAD")
        if let head = result.head {
            result.headIsSaved = try await sourceHasCommit(source, head)
            let detached = try await runGit(
                arguments: ["-C", workspace.path, "symbolic-ref", "--quiet", "HEAD"],
                workingDirectory: nil,
                allowedExitCodes: [0, 1]
            ).exitCode == 1
            if detached && !result.headIsSaved { result.names.append("HEAD") }
        }
        return result
    }

    /// A branch by its name, any other ref without the leading `refs/`.
    private static func displayName(ofRef ref: String) -> String {
        let branches = "refs/heads/"
        if ref.hasPrefix(branches) { return String(ref.dropFirst(branches.count)) }
        return ref.hasPrefix("refs/") ? String(ref.dropFirst("refs/".count)) : ref
    }

    /// Deletes `session`'s isolated workspace and its private copy of the pinned
    /// commit. The workspace must be the session's own folder in a managed root.
    func deleteWorkspace(for session: SessionRecord) throws {
        let workspace = URL(fileURLWithPath: session.workspacePath, isDirectory: true).standardizedFileURL
        if fileManager.fileExists(atPath: workspace.path) || isSymbolicLink(workspace) {
            guard isWithinManagedWorkspaces(workspace), isDirectory(workspace), !isSymbolicLink(workspace),
                  workspace.lastPathComponent == session.id.uuidString.lowercased() else {
                throw AgentBridgeError.sessionMismatch("The session workspace is outside AgentBridge's managed isolated directory, so it was not deleted.")
            }
            do {
                try fileManager.removeItem(at: workspace)
            } catch {
                throw AgentBridgeError.sessionMismatch("Could not delete the isolated workspace at \(workspace.path).")
            }
        }
        let base = store.rootURL
            .appendingPathComponent("base-repositories", isDirectory: true)
            .appendingPathComponent("\(session.id.uuidString.lowercased()).git", isDirectory: true)
        if isDirectory(base), !isSymbolicLink(base) { try? fileManager.removeItem(at: base) }
    }

    /// The commit `revision` names in the workspace, or nil if it names none.
    private func workspaceCommit(_ workspace: URL, _ revision: String) async throws -> String? {
        let result = try await runGit(
            arguments: ["-C", workspace.path, "rev-parse", "--verify", "--quiet", "\(revision)^{commit}"],
            workingDirectory: nil,
            allowedExitCodes: [0, 1, 128]
        )
        guard result.exitCode == 0 else { return nil }
        let commit = String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return commit.isEmpty ? nil : commit
    }

    private func sourceHasCommit(_ source: URL, _ commit: String) async throws -> Bool {
        guard commit.count == 40 || commit.count == 64, commit.allSatisfy(\.isHexDigit) else { return false }
        return try await runGit(
            arguments: ["-C", source.path, "cat-file", "-e", "\(commit)^{commit}"],
            workingDirectory: nil,
            allowedExitCodes: [0, 1, 128]
        ).exitCode == 0
    }

    private struct WorkTreeContents {
        /// Files that differ from the commit, untracked ones included.
        var changed: [String] = []
        /// Ignored files, and ignored folders as one entry each.
        var ignored: [String] = []
        /// False when Git's output was cut off, so some paths are missing.
        var complete = true
    }

    /// What in `workTree` is not in `commit`, read with a private copy of that
    /// commit fetched from `source`, so the work tree's `.git` is not used. Ignore
    /// rules in the work tree only sort files into the two lists; none is left out.
    private func workTreeContents(_ workTree: URL, against commit: String, from source: URL) async throws -> WorkTreeContents {
        let directory = store.rootURL.appendingPathComponent("tmp/git", isDirectory: true)
        try AuditStore.createPrivateDirectory(directory, fileManager: fileManager)
        let base = directory.appendingPathComponent("removal-\(UUID().uuidString.lowercased()).git", isDirectory: true)
        let index = directory.appendingPathComponent("index-\(UUID().uuidString.lowercased())")
        defer {
            try? fileManager.removeItem(at: base)
            try? fileManager.removeItem(at: index)
            try? fileManager.removeItem(at: index.appendingPathExtension("lock"))
        }
        _ = try await runGit(arguments: ["init", "--quiet", "--bare", "--template=", "--", base.path], workingDirectory: nil)
        _ = try await runGit(arguments: [
            "--git-dir", base.path, "-c", "protocol.version=2", "-c", "transfer.fsckObjects=true",
            "fetch", "--quiet", "--depth", "1", "--no-tags", source.path, "\(commit):refs/heads/agentbridge-removal-check"
        ], workingDirectory: nil, timeout: 300)
        // Status compares the index with HEAD too, so HEAD must be the commit.
        _ = try await runGit(arguments: [
            "--git-dir", base.path, "symbolic-ref", "HEAD", "refs/heads/agentbridge-removal-check"
        ], workingDirectory: nil)
        let repository = ["--git-dir", base.path, "--work-tree", workTree.path, "-C", workTree.path]
        _ = try await runGit(arguments: repository + ["read-tree", commit], workingDirectory: nil, indexFile: index)
        let status = try await runGit(
            arguments: repository + [
                "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching", "--no-renames"
            ],
            workingDirectory: nil,
            outputLimit: 4_000_000,
            indexFile: index,
            timeout: 300
        )
        var contents = WorkTreeContents(complete: !status.outputWasTruncated)
        let ignoredMarker = Array("!! ".utf8)
        for entry in status.standardOutput.split(separator: 0, omittingEmptySubsequences: true) where entry.count > 3 {
            let path = String(decoding: entry.dropFirst(3), as: UTF8.self)
            if entry.starts(with: ignoredMarker) { contents.ignored.append(path) } else { contents.changed.append(path) }
        }
        return contents
    }

    private func isWithinManagedWorkspaces(_ url: URL) -> Bool {
        let candidate = url.standardizedFileURL.path
        return store.managedWorkspaceRootURLs.contains { root in
            let normalizedRoot = root.standardizedFileURL
            let workspaces = normalizedRoot.appendingPathComponent("workspaces", isDirectory: true)
            guard isDirectory(normalizedRoot), !isSymbolicLink(normalizedRoot),
                  isDirectory(workspaces), !isSymbolicLink(workspaces) else { return false }
            return candidate.hasPrefix(workspaces.path + "/")
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && (metadata.st_mode & S_IFMT) == S_IFDIR
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && (metadata.st_mode & S_IFMT) == S_IFLNK
    }
}
