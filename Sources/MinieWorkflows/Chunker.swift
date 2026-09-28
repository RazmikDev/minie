import Foundation

/// Splits long text on line boundaries into bounded chunks that remember their line range (spec §13).
enum Chunker {
    struct Chunk {
        var text: String
        var lines: ClosedRange<Int>
    }

    /// Chunks of at most `maxBytes` (a single overlong line is hard-split).
    static func split(_ text: String, maxBytes: Int, firstLine: Int) -> [Chunk] {
        var chunks: [Chunk] = []
        var current: [Substring] = []
        var bytes = 0
        var start = firstLine
        var lineNumber = firstLine
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let cost = line.utf8.count + 1
            if bytes + cost > maxBytes, !current.isEmpty {
                chunks.append(Chunk(text: current.joined(separator: "\n"), lines: start ... lineNumber - 1))
                current = []
                bytes = 0
                start = lineNumber
            }
            current.append(line.utf8.count > maxBytes ? line.prefix(maxBytes / 2) : line)
            bytes += min(cost, maxBytes)
            lineNumber += 1
        }
        if !current.isEmpty {
            chunks.append(Chunk(text: current.joined(separator: "\n"), lines: start ... max(start, lineNumber - 1)))
        }
        return chunks
    }
}
