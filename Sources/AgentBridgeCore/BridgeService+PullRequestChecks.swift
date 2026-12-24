import Foundation

/// Reads the CI results of the pull request a session opened, through the user's
/// own `gh` and only when asked. Nothing is polled, run, sent to a model or
/// pushed, and no log text is stored or put in an audit event.
extension BridgeService {
    public static let maximumPullRequestChecks = 100
    /// Leaves room for the user's own words in a change request.
    public static let defaultCheckLogExcerptBytes = 5_000
    /// The runner keeps the start of longer output, and a log says what failed
    /// near its end, so this is far above what a failed step usually prints.
    private static let maximumCheckLogBytes = 16 * 1_048_576

    private struct ViewedPullRequest: Decodable {
        struct Check: Decodable {}
        let state: String
        let headRefOid: String
        let statusCheckRollup: [Check]?
    }

    private struct ListedCheck: Decodable {
        let name: String?
        let workflow: String?
        let bucket: String?
        let state: String?
        let link: String?
        let event: String?
    }

    public func pullRequestChecks(
        sessionID: UUID,
        cancellation: CancellationFlag = CancellationFlag()
    ) async throws -> PullRequestChecksReport {
        let (session, url, repository) = try openedPullRequest(sessionID)
        let gh = try await requireGitHubCLI(host: repository.host)
        let view = try await runPublishingProcess(
            gh, ["pr", "view", url, "--json", "state,headRefOid,statusCheckRollup"],
            workingDirectory: nil, timeout: 60, cancellation: cancellation
        )
        guard let pullRequest = try? JSONDecoder().decode(ViewedPullRequest.self, from: view.standardOutput),
              Self.captures(#"([0-9a-fA-F]{40,64})"#, inWhole: pullRequest.headRefOid) != nil else {
            throw Self.unrecognizedGitHubCLIOutput
        }
        // `gh pr checks` fails with only an error text when there are no checks.
        let listed = pullRequest.statusCheckRollup?.isEmpty == false
            ? try await listedChecks(gh: gh, url: url, cancellation: cancellation)
            : []
        let checks = Self.checks(listed, repository: repository)
        let head = pullRequest.headRefOid.lowercased()
        return PullRequestChecksReport(
            url: url,
            state: PullRequestState(rawValue: pullRequest.state.uppercased()) ?? .unknown,
            headCommit: head,
            headIsPushedCommit: head == session.appliedCommit?.lowercased(),
            checks: Array(checks.prefix(Self.maximumPullRequestChecks)),
            totalCheckCount: checks.count,
            summary: PullRequestChecksSummary(checks.map(\.bucket)),
            readAt: Date()
        )
    }

    /// An excerpt of what a failed check's failed steps printed, for a GitHub
    /// Actions job of the pull request's own repository.
    public func pullRequestCheckLog(
        sessionID: UUID,
        check: PullRequestCheck,
        maximumExcerptBytes: Int = BridgeService.defaultCheckLogExcerptBytes,
        cancellation: CancellationFlag = CancellationFlag()
    ) async throws -> PullRequestCheckLog {
        let (_, _, repository) = try openedPullRequest(sessionID)
        guard check.bucket == .fail || check.bucket == .cancel,
              let job = check.link.flatMap({ Self.actionsJob(link: $0, repository: repository) }) else {
            throw AgentBridgeError.invalidInput("The log of this check is not available here. Open the check in the browser.")
        }
        let gh = try await requireGitHubCLI(host: repository.host)
        let result = try await runPublishingProcess(
            gh, ["run", "view", "--job", job, "--log-failed", "--repo", "\(repository.host)/\(repository.owner)/\(repository.name)"],
            workingDirectory: nil, timeout: 180, outputLimit: Self.maximumCheckLogBytes, cancellation: cancellation
        )
        let log = Self.checkLog(result.standardOutput, wasTruncated: result.outputWasTruncated, maximumBytes: maximumExcerptBytes)
        guard !log.excerpt.isEmpty else {
            throw AgentBridgeError.invalidInput("GitHub has no output from a failed step of this check. Open the check in the browser.")
        }
        return log
    }

    /// Redacts the whole log before anything is cut, because half a secret would
    /// no longer look like one.
    static func checkLog(_ output: Data, wasTruncated: Bool, maximumBytes: Int) -> PullRequestCheckLog {
        // The last line may be cut, and with it a secret.
        let complete = wasTruncated ? output.lastIndex(of: 0x0A).map { output.prefix(through: $0) } ?? Data() : output
        let text = CILogText.withoutPrefixes(CILogText.plain(String(decoding: complete, as: UTF8.self)))
        let safe = OutputRedactor.redact(withoutURLCredentials(in: text))
        let excerpt = CILogText.excerpt(of: safe, maximumBytes: maximumBytes)
        return PullRequestCheckLog(excerpt: excerpt.text, leftOutLineCount: excerpt.leftOutLineCount, endIsMissing: wasTruncated)
    }

    // MARK: Reading

    /// Needs only the recorded URL, so it also works after the apply worktree is gone.
    private func openedPullRequest(_ sessionID: UUID) throws -> (session: SessionRecord, url: String, repository: GitHubRepository) {
        let session = try loadSession(sessionID)
        try requireIsolatedChangesSession(session)
        guard let url = session.pullRequestURL else {
            throw AgentBridgeError.invalidInput("This session has not opened a pull request.")
        }
        guard let parts = Self.captures(Self.pullRequestURLPattern, inWhole: url) else {
            throw AgentBridgeError.invalidInput("The recorded pull request address is not valid.")
        }
        return (session, url, GitHubRepository(host: parts[0].lowercased(), owner: parts[1], name: parts[2]))
    }

    /// `gh pr checks` leaves out runs a newer one replaced, which the pull
    /// request's own list keeps. Some versions exit with 1 for failed and 8 for
    /// pending checks although they printed the list.
    private func listedChecks(gh: URL, url: String, cancellation: CancellationFlag) async throws -> [ListedCheck] {
        let result = try await runPublishingProcess(
            gh, ["pr", "checks", url, "--json", "name,workflow,bucket,state,link,event"],
            workingDirectory: nil, timeout: 60, allowedExitCodes: [0, 1, 8], cancellation: cancellation
        )
        if let checks = try? JSONDecoder().decode([ListedCheck].self, from: result.standardOutput) { return checks }
        throw result.exitCode == 0 ? Self.unrecognizedGitHubCLIOutput : Self.publishingFailure(of: gh, result)
    }

    private static var unrecognizedGitHubCLIOutput: AgentBridgeError {
        .invalidInput("The GitHub CLI returned information that could not be recognized.")
    }

    private static func checks(_ listed: [ListedCheck], repository: GitHubRepository) -> [PullRequestCheck] {
        let order = PullRequestCheckBucket.allCases
        return listed.map { raw in
            let bucket = raw.bucket.flatMap(PullRequestCheckBucket.init(rawValue:)) ?? .unknown
            let link = raw.link.flatMap(webAddress)
            let name = CILogText.singleLine(raw.name ?? "")
            return PullRequestCheck(
                name: name.isEmpty ? "?" : name,
                workflow: CILogText.singleLine(raw.workflow ?? ""),
                event: CILogText.singleLine(raw.event ?? ""),
                bucket: bucket,
                state: CILogText.singleLine(raw.state ?? ""),
                link: link,
                offersLog: (bucket == .fail || bucket == .cancel) && link.flatMap { actionsJob(link: $0, repository: repository) } != nil
            )
        }
        .enumerated()
        .sorted {
            let left = $0.element, right = $1.element
            return (order.firstIndex(of: left.bucket)!, left.workflow, left.name, $0.offset)
                < (order.firstIndex(of: right.bucket)!, right.workflow, right.name, $1.offset)
        }
        .map(\.element)
    }

    /// Only plain https addresses, without a user name that could pose as the host.
    private static func webAddress(_ text: String) -> String? {
        guard text.utf8.count <= 2_048, captures(#"(https://[!-~]+)"#, inWhole: text) != nil,
              let components = URLComponents(string: text), components.host?.isEmpty == false,
              components.user == nil, components.password == nil else { return nil }
        return text
    }

    /// The job number in a GitHub Actions job address of exactly this repository.
    static func actionsJob(link: String, repository: GitHubRepository) -> String? {
        let pattern = #"https://([A-Za-z0-9.\-]+(?::[0-9]+)?)/([A-Za-z0-9._\-]+)/([A-Za-z0-9._\-]+)/actions/runs/[0-9]+/job/([0-9]{1,20})(?:[?#][!-~]*)?"#
        guard let parts = captures(pattern, inWhole: link),
              zip(parts, [repository.host, repository.owner, repository.name]).allSatisfy({ $0.lowercased() == $1.lowercased() }) else { return nil }
        return parts[3]
    }

    /// The groups of a match that covers all of `text`.
    private static func captures(_ pattern: String, inWhole text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: #"\A(?:"# + pattern + #")\z"#),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }
}
