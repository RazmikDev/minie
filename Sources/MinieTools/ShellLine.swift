import Foundation

/// A shell command line split the way `/bin/sh` would split it, far enough to see which programs it runs and which
/// files it redirects to. Only plain commands joined by `|`, `&&`, `||`, `;` or newlines, with quoting, wildcards
/// and file redirections, are understood; any other shell feature is listed in `dynamicFeatures`, which makes the
/// line's effects unknown. Minie never builds a line from pieces: the line runs exactly as written (spec §15.3).
struct ShellLine {
    struct Word: Hashable {
        var text: String
        /// Contains an unquoted wildcard (`*`, `?`, `[`, `{`), so the shell expands it to paths.
        var globbed = false
    }

    struct Redirect: Hashable {
        enum Kind { case read, write }
        var kind: Kind
        var target: String
    }

    struct Command: Hashable {
        var words: [Word] = []
        var redirects: [Redirect] = []
    }

    var commands: [Command] = []
    /// Shell features found whose effect cannot be read off the text, in words ("variables", "subshells").
    var dynamicFeatures: [String] = []

    static func parse(_ line: String) -> ShellLine {
        var parser = Parser(Array(line))
        parser.run()
        var result = ShellLine(commands: parser.commands.filter { !$0.words.isEmpty || !$0.redirects.isEmpty })
        var seen = Set<String>()
        result.dynamicFeatures = parser.features.filter { seen.insert($0).inserted }
        // `NAME=value program`: an assignment in front of a program changes what it does (PATH, DYLD_…).
        if result.commands.contains(where: { command in
            command.words.first.map { !$0.globbed && $0.text.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil } ?? false
        }) {
            result.dynamicFeatures.append("environment assignments")
        }
        return result
    }

    private struct Parser {
        let characters: [Character]
        var index = 0
        var commands: [Command] = [Command()]
        var features: [String] = []
        var word = ""
        var inWord = false
        var globbed = false
        /// Set after a redirection operator: the next word is its target.
        var pendingRedirect: Redirect.Kind?

        init(_ characters: [Character]) {
            self.characters = characters
        }

        var current: Character? { index < characters.count ? characters[index] : nil }
        var next: Character? { index + 1 < characters.count ? characters[index + 1] : nil }

        mutating func run() {
            while let character = current {
                switch character {
                case " ", "\t":
                    endWord()
                    index += 1
                case "\n", ";":
                    if character == ";", next == ";" { features.append("case clauses") }
                    endCommand()
                    index += 1
                case "'":
                    inWord = true
                    index += 1
                    while let inner = current, inner != "'" {
                        word.append(inner)
                        index += 1
                    }
                    if current == nil { features.append("an unterminated quote") }
                    index += 1
                case "\"":
                    inWord = true
                    index += 1
                    while let inner = current, inner != "\"" {
                        if inner == "\\", let escaped = next, "$`\"\\\n".contains(escaped) {
                            word.append(escaped)
                            index += 2
                            continue
                        }
                        if inner == "$" || inner == "`" { features.append("variables or command substitution") }
                        word.append(inner)
                        index += 1
                    }
                    if current == nil { features.append("an unterminated quote") }
                    index += 1
                case "\\":
                    inWord = true
                    if let escaped = next {
                        if escaped != "\n" { word.append(escaped) }
                        index += 2
                    } else {
                        features.append("a trailing backslash")
                        index += 1
                    }
                case "$", "`":
                    features.append("variables or command substitution")
                    word.append(character)
                    inWord = true
                    index += 1
                case "|":
                    if next == "&" { features.append("pipes of both output streams") }
                    endCommand()
                    index += next == "|" ? 2 : 1
                case "&":
                    if next == "&" {
                        endCommand()
                        index += 2
                    } else if next == ">" {
                        // `&>file`: both streams to a file.
                        endWord()
                        index += 2
                        if current == ">" { index += 1 }
                        pendingRedirect = .write
                    } else {
                        features.append("background jobs")
                        endCommand()
                        index += 1
                    }
                case "(", ")":
                    features.append("subshells")
                    endWord()
                    index += 1
                case "<":
                    if next == "<" || next == "(" || next == "&" || next == ">" {
                        features.append(next == "<" ? "here-documents" : "process substitution or descriptor redirection")
                        index += 2
                        continue
                    }
                    dropDescriptorNumber()
                    index += 1
                    pendingRedirect = .read
                case ">":
                    if next == "(" {
                        features.append("process substitution")
                        index += 2
                        continue
                    }
                    dropDescriptorNumber()
                    index += 1
                    if current == ">" || current == "|" { index += 1 }
                    if current == "&" {
                        // `2>&1`, `>&2`, `>&-`: duplicating a descriptor writes no file.
                        index += 1
                        var target = "&"
                        while let digit = current, digit.isNumber || digit == "-" {
                            target.append(digit)
                            index += 1
                        }
                        if target == "&" { pendingRedirect = .write } else { commands[commands.count - 1].redirects.append(Redirect(kind: .write, target: target)) }
                        continue
                    }
                    pendingRedirect = .write
                case "#" where !inWord:
                    features.append("comments")
                    index = characters.count
                case "*", "?", "[", "{", "}":
                    if (character == "{" || character == "}") && !inWord && (next == nil || next == " " || next == "\t" || next == ";" || next == "\n") {
                        features.append("command groups")
                    }
                    globbed = true
                    inWord = true
                    word.append(character)
                    index += 1
                default:
                    inWord = true
                    word.append(character)
                    index += 1
                }
            }
            endCommand()
            if pendingRedirect != nil { features.append("a redirection without a target") }
        }

        /// `2>` and `1<`: the number before the operator is a descriptor, not a word.
        mutating func dropDescriptorNumber() {
            if inWord, !word.isEmpty, word.allSatisfy(\.isNumber), !globbed {
                word = ""
                inWord = false
            } else {
                endWord()
            }
        }

        mutating func endWord() {
            guard inWord else { return }
            if let kind = pendingRedirect {
                if globbed { features.append("wildcards in a redirection") }
                commands[commands.count - 1].redirects.append(Redirect(kind: kind, target: word))
                pendingRedirect = nil
            } else {
                commands[commands.count - 1].words.append(Word(text: word, globbed: globbed))
            }
            word = ""
            inWord = false
            globbed = false
        }

        mutating func endCommand() {
            endWord()
            if pendingRedirect != nil {
                features.append("a redirection without a target")
                pendingRedirect = nil
            }
            commands.append(Command())
        }
    }
}
