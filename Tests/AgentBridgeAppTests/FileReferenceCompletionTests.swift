import AgentBridgeCore
import AppKit
import XCTest
@testable import AgentBridgeApp

/// Finding the `@…` at the caret, searching files, and the keys the list takes
/// from the text field.
@MainActor
final class FileReferenceCompletionTests: XCTestCase {
    private func query(_ text: String) -> FileReferenceQuery? {
        // `|` marks the caret.
        let caret = (text as NSString).range(of: "|").location
        return FileReferenceQuery.atCaret(in: text.replacingOccurrences(of: "|", with: "") as NSString, selection: NSRange(location: caret, length: 0))
    }

    func testTheQueryIsWhatFollowsTheAtSignBeforeTheCaret() {
        XCTAssertEqual(query("See @|"), FileReferenceQuery(range: NSRange(location: 4, length: 1), text: ""))
        XCTAssertEqual(query("See @src/Ap| later"), FileReferenceQuery(range: NSRange(location: 4, length: 7), text: "src/Ap"))
        XCTAssertEqual(query("請看@說明|"), FileReferenceQuery(range: NSRange(location: 2, length: 3), text: "說明"))
        XCTAssertEqual(query("👋🏽 @a|"), FileReferenceQuery(range: NSRange(location: 5, length: 2), text: "a"))
        XCTAssertEqual(query("@image@2x|")?.text, "image@2x")
        XCTAssertEqual(query(#"@"my no|"#), FileReferenceQuery(range: NSRange(location: 0, length: 7), text: "my no"))
        for text in ["me@example|", "@a b|", "@a\n|", #"@"my notes.md"|"#, "|@a", "plain|", "|"] { XCTAssertNil(query(text), text) }
        XCTAssertNil(FileReferenceQuery.atCaret(in: "@abc", selection: NSRange(location: 1, length: 2)), "A selection is not a caret.")
        let long = "@a " + String(repeating: "字👋🏽", count: 2_000)
        XCTAssertNil(FileReferenceQuery.atCaret(in: long as NSString, selection: NSRange(location: (long as NSString).length, length: 0)))
    }

    func testNamesComeBeforeFoldersAndTheResultIsBounded() {
        let list = ProjectFileList(paths: ["app/readme.txt", "Sources/App.swift", "docs/MyApp.md", "a/App.swift", "README.md"])
        XCTAssertEqual(list.matches("app"), ["a/App.swift", "Sources/App.swift", "docs/MyApp.md", "app/readme.txt"])
        XCTAssertEqual(list.matches("READ"), ["README.md", "app/readme.txt"])
        XCTAssertEqual(list.matches("src"), [])
        XCTAssertEqual(list.matches("", limit: 2), ["app/readme.txt", "Sources/App.swift"])
        XCTAssertEqual(ProjectFileList(paths: ["cafe\u{301}.md"]).matches("CAFÉ"), ["cafe\u{301}.md"])
    }

    func testFiftyThousandFilesAreSearchedQuickly() {
        let list = ProjectFileList(paths: (0..<50_000).map { "Sources/Module\($0 % 200)/Folder/File\($0).swift" })
        let start = Date()
        for query in ["f", "file4", "module12", "nothing"] { XCTAssertLessThanOrEqual(list.matches(query).count, 8) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "Four searches in a debug build.")
    }

    // MARK: Keys

    @MainActor
    private final class Field {
        let view: AttachmentAwareTextView
        let completion = FileReferenceCompletion()
        let delegate: ComposerTextView.Coordinator
        var announced: [String] = []
        var submitted = 0

        init(paths: [String]) {
            view = AttachmentAwareTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
            view.isRichText = false
            completion.loadPaths = { paths }
            delegate = ComposerTextView.Coordinator(ComposerTextView(
                text: .constant(""), placeholder: "", isEditable: true, onImages: { _ in }, onSubmit: nil, completion: completion
            ))
            view.delegate = delegate
            view.completion = completion
            view.onSubmit = { [weak self] in self?.submitted += 1 }
            completion.announce = { [weak self] path, position, count in self?.announced.append("\(path) \(position)/\(count)") }
        }

        func type(_ text: String) async {
            view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            await completion.loading?.value
        }

        func press(_ keyCode: UInt16, _ characters: String = "", modifiers: NSEvent.ModifierFlags = []) {
            view.keyDown(with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
            )!)
        }
    }

    private static let up: UInt16 = 126, down: UInt16 = 125, enter: UInt16 = 36, tab: UInt16 = 48, escape: UInt16 = 53

    func testArrowsReturnAndTabPickAFileAndReturnSendsOtherwise() async {
        let field = Field(paths: ["a.md", "my notes.md", "z.txt"])
        await field.type("See @")
        XCTAssertEqual(field.completion.matches, ["a.md", "my notes.md", "z.txt"])
        field.press(Self.down)
        field.press(Self.enter, "\r")
        XCTAssertEqual(field.view.string, #"See @"my notes.md" "#)
        XCTAssertEqual(field.submitted, 0)
        XCTAssertFalse(field.completion.isOpen)
        XCTAssertEqual(field.announced.last, "my notes.md 2/3")

        await field.type("@z")
        XCTAssertEqual(field.completion.matches, ["z.txt"])
        field.press(Self.up)
        field.press(Self.tab, "\t")
        XCTAssertEqual(field.view.string, #"See @"my notes.md" @z.txt "#)
        field.press(Self.enter, "\r")
        XCTAssertEqual(field.submitted, 1, "With no list, Return belongs to the field.")
    }

    func testEscapeClosesTheListForThatReferenceOnly() async {
        let field = Field(paths: ["a.md"])
        await field.type("@")
        field.press(Self.escape, "\u{1B}")
        XCTAssertFalse(field.completion.isOpen)
        await field.type("a")
        XCTAssertFalse(field.completion.isOpen)
        field.press(Self.enter, "\r")
        XCTAssertEqual(field.submitted, 1)
        XCTAssertEqual(field.view.string, "@a")
        await field.type(" @")
        XCTAssertTrue(field.completion.isOpen)
    }

    func testUnfinishedInputMethodTextIsNotSearchedAndItsReturnPicksNothing() async {
        let field = Field(paths: ["說明.md"])
        await field.type("@")
        XCTAssertTrue(field.completion.isOpen)
        let end = NSRange(location: NSNotFound, length: 0)
        field.view.setMarkedText("ㄕㄨㄛ", selectedRange: NSRange(location: 3, length: 0), replacementRange: end)
        XCTAssertTrue(field.view.hasMarkedText())
        XCTAssertFalse(field.completion.isOpen)
        field.view.setMarkedText("說", selectedRange: NSRange(location: 1, length: 0), replacementRange: end)
        XCTAssertFalse(field.completion.isOpen)
        // Return confirms the candidate: it neither picks a file nor sends.
        field.press(Self.enter, "\r")
        XCTAssertFalse(field.view.string.contains("說明"))
        XCTAssertEqual(field.submitted, 0)

        field.view.string = ""
        await field.type("@")
        field.view.setMarkedText("說", selectedRange: NSRange(location: 1, length: 0), replacementRange: end)
        await field.type("說")
        XCTAssertFalse(field.view.hasMarkedText())
        XCTAssertEqual(field.view.string, "@說")
        XCTAssertEqual(field.completion.matches, ["說明.md"], "Confirmed text is searched for.")
    }

    func testKeysGoToTheInputMethodEvenIfTheListIsStillOpen() async {
        let field = Field(paths: ["a.md", "b.md"])
        await field.type("@")
        field.view.delegate = nil
        field.view.setMarkedText("ㄅ", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(field.completion.isOpen)
        field.press(Self.down)
        field.press(Self.enter, "\r")
        XCTAssertEqual(field.completion.selectedIndex, 0)
        XCTAssertFalse(field.view.string.contains(".md"))
    }

    func testChoosingWithTheMouseOrVoiceOverInsertsAndCanBeUndone() async {
        let field = Field(paths: ["a.md", "b.md"])
        field.view.allowsUndo = true
        await field.type("Read @b please")
        field.view.setSelectedRange(NSRange(location: 7, length: 0))
        await field.completion.loading?.value
        XCTAssertEqual(field.completion.matches, ["b.md"])
        field.completion.insert("b.md")
        XCTAssertEqual(field.view.string, "Read @b.md  please")
        XCTAssertEqual(field.view.selectedRange().location, 11)
        XCTAssertTrue(field.view.undoManager?.canUndo == true)
    }

    func testAListThatCannotBeReadSaysSoAndTypingGoesOn() async {
        let field = Field(paths: [])
        field.completion.loadPaths = { throw AgentBridgeError.invalidInput("No workspace.") }
        await field.type("@a")
        XCTAssertNotNil(field.completion.problem)
        field.press(Self.enter, "\r")
        XCTAssertEqual(field.submitted, 1)
        await field.type(" b")
        XCTAssertNil(field.completion.problem)
    }
}
