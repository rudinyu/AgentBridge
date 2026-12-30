import Foundation
import XCTest
@testable import AgentBridgeCore

/// The update check against a stand-in for GitHub. No request leaves this Mac.
final class UpdateCheckerTests: XCTestCase {
    private final class Stub: URLProtocol, @unchecked Sendable {
        enum Answer {
            case response(Int, [String: String], Data)
            case redirect(String)
            case failure(URLError.Code)
        }
        private static let lock = NSLock()
        nonisolated(unsafe) private static var answers: [Answer] = []
        nonisolated(unsafe) private static var seen: [URLRequest] = []

        static func reset(_ answers: [Answer]) { lock.withLock { self.answers = answers; seen = [] } }
        static var requests: [URLRequest] { lock.withLock { seen } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let answer: Answer? = Self.lock.withLock {
                Self.seen.append(request)
                return Self.answers.isEmpty ? nil : Self.answers.removeFirst()
            }
            let url = request.url!
            switch answer {
            case .response(let status, let headers, let data):
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case .redirect(let target):
                let response = HTTPURLResponse(url: url, statusCode: 301, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
                var next = request
                next.url = URL(string: target)
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
                // What the session shows when the redirect is refused.
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            case .failure(let code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case nil:
                client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            }
        }
    }

    private func release(_ tag: String = "v0.24.10", _ changes: [String: Any] = [:]) throws -> Stub.Answer {
        let body: [String: Any] = [
            "tag_name": tag, "html_url": "https://github.com/rudinyu/AgentBridge/releases/tag/\(tag)",
            "body": "## Fixed\r\n- A \u{1B}[1mbug\u{1B}[0m", "draft": false, "prerelease": false
        ].merging(changes) { $1 }
        return .response(200, [:], try JSONSerialization.data(withJSONObject: body))
    }

    private func check(_ answers: Stub.Answer..., current: String = "0.24.9") async throws -> UpdateCheckResult {
        Stub.reset(answers)
        return try await UpdateChecker(currentVersion: current) {
            let configuration = UpdateChecker.makeConfiguration()
            configuration.protocolClasses = [Stub.self]
            return configuration
        }.check()
    }

    private func assertFails(_ part: String, _ answer: Stub.Answer, line: UInt = #line) async {
        do {
            _ = try await check(answer)
            XCTFail("Nothing was thrown.", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(part), error.localizedDescription, line: line)
        }
    }

    func testVersionsAreComparedAsNumbers() throws {
        func version(_ text: String) throws -> ReleaseVersion { try XCTUnwrap(ReleaseVersion(text), text) }
        XCTAssertLessThan(try version("0.24.9"), try version("v0.24.10"))
        XCTAssertLessThan(try version("0.24.10"), try version("0.25"))
        XCTAssertLessThan(try version("9.9.9"), try version("10.0.0"))
        XCTAssertEqual(try version("v1.0"), try version("1.0.0"))
        for text in ["", "v", "vv1.0", "1..0", "1.0-beta.1", "1.0.0+5", "1.x", "-1.0", "1.0.0.0.0", "９.0", "99999999999.0", "release-1.0"] {
            XCTAssertNil(ReleaseVersion(text), text)
        }
        XCTAssertNotNil(ReleaseVersion(AppVersion.marketing))
    }

    func testANewerTheSameAndAnOlderRelease() async throws {
        let newer = try await check(try release())
        guard case .newerVersion(let found) = newer else { return XCTFail("\(newer)") }
        XCTAssertEqual(found.version, "0.24.10")
        XCTAssertEqual(found.notes, "## Fixed\n- A bug")
        XCTAssertEqual(found.pageURL.absoluteString, "https://github.com/rudinyu/AgentBridge/releases/tag/v0.24.10")

        guard case .upToDate = try await check(try release(), current: "0.24.10") else { return XCTFail() }
        guard case .aheadOfRelease = try await check(try release(), current: "0.25.0") else { return XCTFail() }
    }

    func testTheRequestSaysNothingAboutTheUser() async throws {
        _ = try await check(try release())
        XCTAssertEqual(Stub.requests.count, 1)
        let request = try XCTUnwrap(Stub.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/rudinyu/AgentBridge/releases/latest")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.allHTTPHeaderFields, ["Accept": "application/vnd.github+json", "User-Agent": "AgentBridge", "Accept-Language": "en"])
        XCTAssertNil(request.httpBody)
        let configuration = UpdateChecker.makeConfiguration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertLessThanOrEqual(configuration.timeoutIntervalForResource, 30)
    }

    func testDraftsAndPrereleasesAreNotOffered() async throws {
        await assertFails("no published release", try release("v9.0.0", ["draft": true]))
        await assertFails("no published release", try release("v9.0.0", ["prerelease": true]))
        await assertFails("could not be recognized", try release("v9.0.0-beta.1"))
        await assertFails("no published release", .response(404, [:], Data("{}".utf8)))
    }

    func testAnswersThatCannotBeUsed() async throws {
        await assertFails("could not be recognized", .response(200, [:], Data("<html>".utf8)))
        await assertFails("could not be recognized", .response(200, [:], Data(#"{"tag_name":5}"#.utf8)))
        await assertFails("too long", .response(200, [:], Data(count: UpdateChecker.maximumResponseBytes + 1)))
        await assertFails("limits how often", .response(403, ["X-RateLimit-Remaining": "0"], Data("{}".utf8)))
        await assertFails("limits how often", .response(429, [:], Data()))
        await assertFails("HTTP status 403", .response(403, [:], Data()))
        await assertFails("HTTP status 503", .response(503, [:], Data()))
        await assertFails("could not reach GitHub", .failure(.notConnectedToInternet))
        await assertFails("did not answer in time", .failure(.timedOut))
        await assertFails("a firewall app may be blocking AgentBridge", .failure(.timedOut))
    }

    func testOnlyThisProjectsReleasePageIsOpened() async throws {
        for page in ["https://evil.example/rudinyu/AgentBridge/releases/tag/v1", "http://github.com/rudinyu/AgentBridge/releases/tag/v1",
                     "https://github.com/other/AgentBridge/releases/tag/v1", "https://github.com@evil.example/rudinyu/AgentBridge/releases/tag/v1",
                     "https://github.com/rudinyu/AgentBridge/releases/../../../other/x", "https://github.com/rudinyu/AgentBridge/releases/%2e%2e/%2e%2e/x",
                     "https://github.com:8443/rudinyu/AgentBridge/releases/tag/v1", "file:///Applications"] {
            await assertFails("could not be recognized", try release("v9.0.0", ["html_url": page]))
        }
    }

    func testRedirectsStayWithinGitHub() async throws {
        let moved = try await check(.redirect("https://api.github.com/repositories/1/releases/latest"), try release())
        XCTAssertEqual(moved.release.version, "0.24.10")
        for target in ["https://evil.example/latest", "http://api.github.com/latest", "https://api.github.com.evil.example/latest"] {
            await assertFails("not followed", .redirect(target))
            XCTAssertEqual(Stub.requests.count, 1, "The other address is never asked.")
        }
    }

    func testLongNotesAreCut() async throws {
        let result = try await check(try release("v1.0.0", ["body": String(repeating: "字", count: 20_000)]))
        XCTAssertLessThanOrEqual(result.release.notes.utf8.count, UpdateChecker.maximumNotesBytes)
    }
}
