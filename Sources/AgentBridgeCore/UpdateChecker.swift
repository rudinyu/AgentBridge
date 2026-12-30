import Foundation

/// A published release, as GitHub describes it.
public struct AppRelease: Equatable, Sendable {
    public let version: String
    /// The release notes as plain text, bounded. They are shown, never rendered.
    public let notes: String
    /// The release's page, on github.com in this project's repository.
    public let pageURL: URL
}

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(AppRelease)
    case newerVersion(AppRelease)
    /// This build is ahead of the newest release, as during development.
    case aheadOfRelease(AppRelease)

    public var release: AppRelease {
        switch self {
        case .upToDate(let release), .newerVersion(let release), .aheadOfRelease(let release): release
        }
    }
}

/// A release number such as `0.24.10`, compared part by part as numbers.
struct ReleaseVersion: Comparable {
    let parts: [Int]

    /// Takes a tag with or without `v`. A suffix such as `-beta.1` is refused:
    /// it is not a finished release.
    init?(_ text: String) {
        let digits = text.hasPrefix("v") ? text.dropFirst() : Substring(text)
        let fields = digits.split(separator: ".", omittingEmptySubsequences: false)
        let parts = fields.compactMap { field in
            (1...9).contains(field.utf8.count) && field.utf8.allSatisfy { (0x30...0x39).contains($0) } ? Int(field) : nil
        }
        guard (1...4).contains(fields.count), parts.count == fields.count else { return nil }
        self.parts = parts
    }

    private func part(_ index: Int) -> Int { index < parts.count ? parts[index] : 0 }

    static func == (left: Self, right: Self) -> Bool { !(left < right) && !(right < left) }

    static func < (left: Self, right: Self) -> Bool {
        for index in 0..<max(left.parts.count, right.parts.count) where left.part(index) != right.part(index) {
            return left.part(index) < right.part(index)
        }
        return false
    }
}

/// Asks GitHub once which release is the newest. Runs only when the user asks:
/// nothing checks in the background, and nothing is downloaded or installed.
/// The request has no token, no cookies and nothing about the user or this Mac.
public struct UpdateChecker: Sendable {
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/rudinyu/AgentBridge/releases/latest")!
    static let maximumResponseBytes = 1_048_576
    static let maximumNotesBytes = 20_000
    private static let releasePagePrefix = "/rudinyu/agentbridge/releases/"

    private let currentVersion: String
    private let configuration: @Sendable () -> URLSessionConfiguration

    public init() { self.init(currentVersion: AppVersion.marketing, configuration: { Self.makeConfiguration() }) }

    /// Tests answer through a `URLProtocol` in the configuration.
    init(currentVersion: String, configuration: @escaping @Sendable () -> URLSessionConfiguration) {
        self.currentVersion = currentVersion
        self.configuration = configuration
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    static func makeRequest() -> URLRequest {
        var request = URLRequest(url: latestReleaseURL)
        request.httpShouldHandleCookies = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // The system would put its own version, or the user's languages, here.
        request.setValue("AgentBridge", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }

    public func check() async throws -> UpdateCheckResult {
        let session = URLSession(configuration: configuration(), delegate: GitHubRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await Self.load(Self.makeRequest(), session: session)
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw AgentBridgeError.processCancelled }
            throw Self.connectionFailure(error)
        }
        return try result(data, response)
    }

    private static func load(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw unrecognizedAnswer }
        // Only a good answer is worth reading.
        guard response.statusCode == 200 else { return (Data(), response) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumResponseBytes else {
                throw AgentBridgeError.invalidInput("GitHub's answer is too long, so it was not read.")
            }
            data.append(byte)
        }
        return (data, response)
    }

    private struct Release: Decodable {
        let tagName: String
        let htmlURL: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name", htmlURL = "html_url", body, draft, prerelease
        }
    }

    private func result(_ data: Data, _ response: HTTPURLResponse) throws -> UpdateCheckResult {
        switch response.statusCode {
        case 200: break
        case 300..<400:
            throw AgentBridgeError.invalidInput("GitHub sent the request to another address, which was not followed.")
        case 404:
            throw Self.noRelease
        case 403, 429:
            guard response.statusCode == 429 || response.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0"
                || response.value(forHTTPHeaderField: "retry-after") != nil else { fallthrough }
            throw AgentBridgeError.invalidInput("GitHub limits how often it answers without a sign-in, and this network has used that up. Try again in about an hour.")
        default:
            throw AgentBridgeError.invalidInput("GitHub answered with HTTP status \(response.statusCode).")
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { throw Self.unrecognizedAnswer }
        // GitHub leaves these out of the latest release already.
        guard release.draft != true, release.prerelease != true else { throw Self.noRelease }
        guard let latest = ReleaseVersion(release.tagName), let current = ReleaseVersion(currentVersion),
              let page = Self.releasePage(release.htmlURL) else { throw Self.unrecognizedAnswer }
        let notes = CILogText.plain(release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let newest = AppRelease(
            version: latest.parts.map(String.init).joined(separator: "."),
            notes: DiffReviewRequestComposer.shortened(notes, bytes: Self.maximumNotesBytes),
            pageURL: page
        )
        if current < latest { return .newerVersion(newest) }
        return latest < current ? .aheadOfRelease(newest) : .upToDate(newest)
    }

    /// Only a release page of this project, because the user is sent there to download.
    static func releasePage(_ text: String) -> URL? {
        guard text.utf8.count <= 2_048, let components = URLComponents(string: text), components.scheme == "https",
              components.host?.lowercased() == "github.com", components.port == nil, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              // The encoded path, so that nothing hides an extra "..".
              components.percentEncodedPath.lowercased().hasPrefix(releasePagePrefix),
              !components.path.components(separatedBy: "/").contains("..") else { return nil }
        return components.url
    }

    private static var unrecognizedAnswer: AgentBridgeError {
        .invalidInput("GitHub's answer could not be recognized.")
    }

    private static var noRelease: AgentBridgeError {
        .invalidInput("GitHub has no published release of AgentBridge to compare with.")
    }

    private static func connectionFailure(_ error: URLError) -> AgentBridgeError {
        switch error.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed, .dataNotAllowed:
            .invalidInput("This Mac could not reach GitHub. Check the network connection, then try again.")
        case .timedOut:
            .invalidInput("GitHub did not answer in time. Try again later. If other apps can reach GitHub, a firewall app may be blocking AgentBridge.")
        default:
            .invalidInput("Could not connect to GitHub safely: \(error.localizedDescription)")
        }
    }
}

/// Follows a redirect only to GitHub itself, over https.
private final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let isGitHub = request.url?.scheme == "https" && ["api.github.com", "github.com"].contains(request.url?.host?.lowercased() ?? "")
            && request.url?.port == nil
        completionHandler(isGitHub ? request : nil)
    }
}
