import AgentBridgeCore
import Foundation
import XCTest
@testable import AgentBridgeCLI

final class VersionAndIssueTests: XCTestCase {
    func testOnlyTheOptionAsksForUpdates() async throws {
        struct Asked: Error {}
        try await AgentBridgeCLI.versionCommand([]) { throw Asked() }
        do {
            try await AgentBridgeCLI.versionCommand(["--check-updates"]) { throw Asked() }
            XCTFail("Nothing was asked.")
        } catch is Asked {}
        for arguments in [["--check"], ["--check-updates", "now"]] {
            do {
                try await AgentBridgeCLI.versionCommand(arguments) { throw Asked() }
                XCTFail("Nothing was thrown.")
            } catch AgentBridgeError.invalidInput {}
        }
    }
}
