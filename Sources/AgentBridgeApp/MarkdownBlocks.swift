import Foundation

/// The block structure of a model reply, enough to lay it out like a chat
/// app: headings, paragraphs, lists, quotes, tables, rules and fenced code.
/// Inline styling (bold, italics, `code`, links) is left to `AttributedString`.
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case code(language: String?, code: String)
    case list(items: [MarkdownListItem])
    case quote(String)
    case table(header: [String], rows: [[String]])
    case rule
}

struct MarkdownListItem: Equatable {
    var marker: String
    var depth: Int
    var text: String
    /// `true`/`false` for a `- [x]`/`- [ ]` task item, otherwise `nil`.
    var checked: Bool?
}

enum MarkdownParser {
    static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flushParagraph() {
            let text = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { blocks.append(.paragraph(text)) }
            paragraph.removeAll()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let fence = fenceOpening(trimmed) {
                flushParagraph()
                var code: [String] = []
                index += 1
                // An unclosed fence (a reply still streaming, or cut off) runs to the end.
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(fence.marker), candidate.allSatisfy({ $0 == fence.marker.first }) {
                        index += 1
                        break
                    }
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(language: fence.language, code: code.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            if let heading = heading(trimmed) {
                flushParagraph()
                blocks.append(heading)
                index += 1
                continue
            }

            if isRule(trimmed) {
                flushParagraph()
                blocks.append(.rule)
                index += 1
                continue
            }

            if trimmed.contains("|"), index + 1 < lines.count, isTableSeparator(lines[index + 1]) {
                flushParagraph()
                let header = tableCells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let row = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !row.isEmpty, row.contains("|") else { break }
                    var cells = tableCells(row)
                    if cells.count < header.count { cells += Array(repeating: "", count: header.count - cells.count) }
                    rows.append(Array(cells.prefix(header.count)))
                    index += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoted: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    var content = candidate.dropFirst()
                    if content.first == " " { content = content.dropFirst() }
                    quoted.append(String(content))
                    index += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
                continue
            }

            if listItem(line) != nil {
                flushParagraph()
                var items: [MarkdownListItem] = []
                while index < lines.count {
                    let candidate = lines[index]
                    if let item = listItem(candidate) {
                        items.append(item)
                        index += 1
                        continue
                    }
                    let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                    // An indented line continues the item above it.
                    if !candidateTrimmed.isEmpty, candidate.first == " " || candidate.first == "\t", !items.isEmpty,
                       fenceOpening(candidateTrimmed) == nil {
                        items[items.count - 1].text += "\n" + candidateTrimmed
                        index += 1
                        continue
                    }
                    // A blank line between items keeps the list going.
                    if candidateTrimmed.isEmpty, index + 1 < lines.count, listItem(lines[index + 1]) != nil {
                        index += 1
                        continue
                    }
                    break
                }
                blocks.append(.list(items: items))
                continue
            }

            paragraph.append(line)
            index += 1
        }
        flushParagraph()
        return blocks
    }

    private static func fenceOpening(_ trimmed: String) -> (marker: String, language: String?)? {
        for character in ["`", "~"] {
            let run = trimmed.prefix { String($0) == character }
            guard run.count >= 3 else { continue }
            let info = trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
            if character == "`", info.contains("`") { return nil }
            let language = info.split(separator: " ").first.map(String.init)
            return (String(run), language?.isEmpty == false ? language : nil)
        }
        return nil
    }

    private static func heading(_ trimmed: String) -> MarkdownBlock? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        return .heading(level: hashes.count, text: text.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let cells = tableCells(line.trimmingCharacters(in: .whitespaces))
        guard !cells.isEmpty, line.contains("-") else { return false }
        return cells.allSatisfy { cell in
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            return !core.isEmpty && core.allSatisfy { $0 == "-" }
        }
    }

    private static func tableCells(_ row: String) -> [String] {
        var content = Substring(row)
        if content.hasPrefix("|") { content = content.dropFirst() }
        if content.hasSuffix("|") { content = content.dropLast() }
        var cells: [String] = []
        var current = ""
        var previous: Character?
        for character in content {
            if character == "|", previous != "\\" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells.map { $0.replacingOccurrences(of: "\\|", with: "|") }
    }

    static func listItem(_ line: String) -> MarkdownListItem? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        let width = indent.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let rest = line.dropFirst(indent.count)
        var marker: String?
        var body: Substring = ""
        if let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            marker = "•"
            body = rest.dropFirst(2)
        } else {
            let digits = rest.prefix { $0.isNumber }
            let afterDigits = rest.dropFirst(digits.count)
            if (1...9).contains(digits.count), let punctuation = afterDigits.first, ".)".contains(punctuation),
               afterDigits.dropFirst().first == " " {
                marker = "\(digits)."
                body = afterDigits.dropFirst(2)
            }
        }
        guard let marker else { return nil }
        var text = body.trimmingCharacters(in: .whitespaces)
        var checked: Bool?
        if text.hasPrefix("[ ] ") || text == "[ ]" {
            checked = false
            text = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        } else if text.lowercased().hasPrefix("[x] ") || text.lowercased() == "[x]" {
            checked = true
            text = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
        return MarkdownListItem(marker: marker, depth: min(width / 2, 6), text: text, checked: checked)
    }
}

/// A light, language-agnostic highlighter for code blocks: comments, strings,
/// numbers and common keywords. It never changes the text, only its colors.
enum CodeHighlighter {
    enum TokenKind: Equatable { case plain, keyword, string, comment, number }

    struct Token: Equatable {
        var kind: TokenKind
        var text: String
    }

    static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "guard", "return", "for", "while", "in", "switch", "case", "default",
        "break", "continue", "struct", "class", "enum", "protocol", "extension", "import", "public", "private",
        "static", "self", "true", "false", "nil", "null", "none", "None", "True", "False", "def", "async", "await",
        "try", "catch", "throw", "throws", "const", "function", "new", "this", "export", "from", "type", "interface",
        "fn", "pub", "mut", "impl", "use", "match", "package", "go", "defer", "elif", "pass", "lambda", "with", "as",
        "do", "then", "fi", "esac", "echo", "yield", "final", "override", "init", "where", "is", "not", "and", "or",
        "int", "string", "bool", "void", "SELECT", "FROM", "WHERE", "INSERT", "UPDATE", "DELETE", "JOIN", "ORDER", "BY"
    ]

    /// Languages whose comments start with `#` rather than `//`.
    static let hashCommentLanguages: Set<String> = [
        "python", "py", "sh", "bash", "zsh", "shell", "ruby", "rb", "yaml", "yml", "toml", "perl", "r", "make", "makefile",
        "dockerfile", "ini", "conf", "properties"
    ]

    static let maximumHighlightedCharacters = 40_000

    static func tokens(_ code: String, language: String?) -> [Token] {
        guard code.count <= maximumHighlightedCharacters else { return [Token(kind: .plain, text: code)] }
        let hashComments = language.map { hashCommentLanguages.contains($0.lowercased()) } ?? false
        let characters = Array(code)
        var tokens: [Token] = []
        var plain = ""
        var index = 0

        func emit(_ kind: TokenKind, _ text: String) {
            if !plain.isEmpty {
                tokens.append(Token(kind: .plain, text: plain))
                plain = ""
            }
            tokens.append(Token(kind: kind, text: text))
        }

        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if (character == "/" && next == "/") || (hashComments && character == "#") || (character == "-" && next == "-" && language?.lowercased() == "sql") {
                var end = index
                while end < characters.count, characters[end] != "\n" { end += 1 }
                emit(.comment, String(characters[index..<end]))
                index = end
            } else if character == "/" && next == "*" {
                var end = index + 2
                while end + 1 < characters.count, !(characters[end] == "*" && characters[end + 1] == "/") { end += 1 }
                end = min(end + 2, characters.count)
                emit(.comment, String(characters[index..<end]))
                index = end
            } else if character == "\"" || character == "'" || character == "`" {
                var end = index + 1
                while end < characters.count, characters[end] != character {
                    if characters[end] == "\\" { end += 1 }
                    if end < characters.count, characters[end] == "\n", character != "`" { break }
                    end += 1
                }
                end = min(end + 1, characters.count)
                emit(.string, String(characters[index..<end]))
                index = end
            } else if character.isNumber, plain.last.map({ !($0.isLetter || $0 == "_") }) ?? true {
                var end = index
                while end < characters.count, characters[end].isHexDigit || characters[end] == "." || characters[end] == "_" || characters[end] == "x" {
                    end += 1
                }
                emit(.number, String(characters[index..<end]))
                index = end
            } else if character.isLetter || character == "_" {
                var end = index
                while end < characters.count, characters[end].isLetter || characters[end].isNumber || characters[end] == "_" { end += 1 }
                let word = String(characters[index..<end])
                if keywords.contains(word) { emit(.keyword, word) } else { plain += word }
                index = end
            } else {
                plain.append(character)
                index += 1
            }
        }
        if !plain.isEmpty { tokens.append(Token(kind: .plain, text: plain)) }
        return tokens
    }
}
