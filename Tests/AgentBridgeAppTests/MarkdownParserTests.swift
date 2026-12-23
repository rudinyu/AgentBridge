import XCTest
@testable import AgentBridgeApp

final class MarkdownParserTests: XCTestCase {
    func testTypicalReplySplitsIntoBlocks() {
        let reply = """
        # Plan

        Here is **what** to do:
        second line stays in the paragraph.

        1. Build it
        2. Test it
           with a continuation
        - [x] done
        - [ ] todo

        > quoted
        > text

        ```swift
        let x = 1
        ```

        | Name | Value |
        |------|------:|
        | a | 1 |
        | b \\| c |

        ---
        """
        let blocks = MarkdownParser.parse(reply)
        XCTAssertEqual(blocks.count, 7)
        XCTAssertEqual(blocks[0], .heading(level: 1, text: "Plan"))
        XCTAssertEqual(blocks[1], .paragraph("Here is **what** to do:\nsecond line stays in the paragraph."))
        guard case let .list(numbered) = blocks[2] else { return XCTFail("expected a list") }
        XCTAssertEqual(numbered.map(\.marker), ["1.", "2.", "•", "•"])
        XCTAssertEqual(numbered[1].text, "Test it\nwith a continuation")
        XCTAssertEqual(numbered[2].checked, true)
        XCTAssertEqual(numbered[3].checked, false)
        XCTAssertEqual(numbered[3].text, "todo")
        XCTAssertEqual(blocks[3], .quote("quoted\ntext"))
        XCTAssertEqual(blocks[4], .code(language: "swift", code: "let x = 1"))
        XCTAssertEqual(blocks[5], .table(header: ["Name", "Value"], rows: [["a", "1"], ["b | c", ""]]))
        XCTAssertEqual(blocks[6], .rule)
    }

    func testUnclosedFenceKeepsTheRestAsCode() {
        XCTAssertEqual(
            MarkdownParser.parse("Intro\n```\nline 1\n# not a heading"),
            [.paragraph("Intro"), .code(language: nil, code: "line 1\n# not a heading")]
        )
    }

    func testPlainTextAndNonMarkdownSymbolsStayParagraphs() {
        XCTAssertEqual(MarkdownParser.parse("#hashtag and 3.14 and a|b"), [.paragraph("#hashtag and 3.14 and a|b")])
        XCTAssertEqual(MarkdownParser.parse(""), [])
        XCTAssertEqual(MarkdownParser.parse("中文段落\n\n第二段"), [.paragraph("中文段落"), .paragraph("第二段")])
    }

    func testNestedListDepth() {
        guard case let .list(items) = MarkdownParser.parse("- a\n  - b\n    - c").first else { return XCTFail("expected a list") }
        XCTAssertEqual(items.map(\.depth), [0, 1, 2])
    }

    func testHighlighterNeverChangesTheText() {
        let samples = [
            ("let s = \"a // not a comment\" // real comment\nreturn 0x1F", "swift"),
            ("# comment\ndef f(x): return 'x'", "python"),
            ("/* block\ncomment */ const a = `t`;", "js"),
            ("unterminated \"string", nil)
        ]
        for (code, language) in samples {
            let tokens = CodeHighlighter.tokens(code, language: language)
            XCTAssertEqual(tokens.map(\.text).joined(), code)
        }
        let tokens = CodeHighlighter.tokens("let s = \"a // b\" // c", language: "swift")
        XCTAssertEqual(tokens.first { $0.kind == .keyword }?.text, "let")
        XCTAssertEqual(tokens.first { $0.kind == .string }?.text, "\"a // b\"")
        XCTAssertEqual(tokens.first { $0.kind == .comment }?.text, "// c")
    }
}
