import AgentBridgeCore
import Foundation
import XCTest
@testable import AgentBridgeCLI

final class ImageOptionTests: XCTestCase {
    func testImageOptionsAreTakenOutWhereverTheyStand() throws {
        let parsed = try AgentBridgeCLI.separatingImageOptions(["run", "ID", "--image", "a.png", "--file", "x.txt", "--image", "my shot.jpg", "--preview"])
        XCTAssertEqual(parsed.arguments, ["run", "ID", "--file", "x.txt", "--preview"])
        XCTAssertEqual(parsed.imagePaths, ["a.png", "my shot.jpg"])
        let none = try AgentBridgeCLI.separatingImageOptions(["draft", "ID", "--json"])
        XCTAssertEqual(none.arguments, ["draft", "ID", "--json"])
        XCTAssertEqual(none.imagePaths, [])
    }

    func testAMissingValueOrTooManyImagesAreRefused() {
        XCTAssertThrowsError(try AgentBridgeCLI.separatingImageOptions(["ID", "--image"]))
        XCTAssertThrowsError(try AgentBridgeCLI.separatingImageOptions(["ID", "--image", "--json"]))
        let five = (1...5).flatMap { ["--image", "\($0).png"] }
        XCTAssertThrowsError(try AgentBridgeCLI.separatingImageOptions(["ID"] + five))
        XCTAssertNoThrow(try AgentBridgeCLI.separatingImageOptions(["ID"] + five.dropLast(2)))
    }

    func testImagesAreReadAndCheckedBeforeAnythingIsSent() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cli-images-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        let image = folder.appendingPathComponent("a.png")
        let text = folder.appendingPathComponent("note.png")
        let large = folder.appendingPathComponent("large.png")
        try png.write(to: image)
        try Data("plain text".utf8).write(to: text)
        try (png + Data(count: ChatImagePayload.maximumBytes)).write(to: large)
        XCTAssertEqual(try AgentBridgeCLI.readImages(at: [image.path]), [png])
        for path in [text.path, large.path, folder.path, folder.appendingPathComponent("missing.png").path] {
            XCTAssertThrowsError(try AgentBridgeCLI.readImages(at: [image.path, path])) {
                XCTAssertTrue($0.localizedDescription.contains(path), $0.localizedDescription)
            }
        }
    }
}
