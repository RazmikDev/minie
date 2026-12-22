import Foundation
import MinieCore
import Testing
@testable import MinieCLI

@Suite struct DecisionTreeTests {
    private let tree = DecisionTree(model: "test", online: false, readOnly: true)

    private func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    @Test func explicitOptInPreservesTheRequest() throws {
        #expect(try !ArgumentParser.parse([]).0.tree)
        let (options, command) = try ArgumentParser.parse(["--tree", "--model", "gpt-oss:120b", "Find files"])
        #expect(options.tree && options.ollamaModel == "gpt-oss:120b")
        guard case .request("Find files") = command else { Issue.record("Lost request"); return }
        guard case .chat = try ArgumentParser.parse(["--tree"]).1 else { Issue.record("Expected chat"); return }
        #expect(try ArgumentParser.parse(["--tree", "--format", "json"]).0.format == .json)
    }

    @Test func routeIsUnambiguousInMonochrome() {
        for selected in ["Reply", "Lookup", "Worker"] {
            let branch = plain(tree.branch(["Reply", "Lookup", "Worker"], selected: selected,
                                           reason: "A short reason", depth: 0, columns: 80))
            #expect(branch.filter { $0 == "▶" }.count == 1)
            #expect(branch.contains("▶  \(selected)  · A short reason"))
            #expect(branch.contains("╰─"))
        }
        let header = plain(tree.header())
        #expect(header.contains("test") && header.contains("offline") && header.contains("read-only"))
    }

    @Test func narrowColumnsAndUntrustedToolLabels() {
        let header = plain(tree.header(columns: 26))
        let footer = plain(tree.footer(ExitCodeTests().result(.completed), columns: 26))
        #expect(header.contains("read-only") && footer.contains("✓ completed"))
        for line in (header + "\n" + footer).split(separator: "\n") {
            #expect(line.count <= 26, "\(line)")
        }
        let branch = plain(tree.branch(["Reply", "Lookup", "Worker"], selected: "Worker",
                                       reason: "A very long reason with aVeryLongWordThatMustWrap", depth: 1, columns: 26))
        #expect(branch.split(separator: "\n").allSatisfy { $0.count <= 26 })
        let rows = DecisionTree.wrap("abc\n123\u{1b}[2J\r\u{7}", columns: 4)
        #expect(rows.joined() == "abc123[2J")
        #expect(rows.allSatisfy { $0.count <= 4 })
    }

    @Test func generationShowsQueueAndFailureWithoutExposingTheRawError() {
        let line = plain(tree.generation("think.file", queued: 0.3, seconds: 1.2, failure: "internal detail", depth: 1))
        #expect(line.contains("Classify file intent") && line.contains("queued 0.3 s"))
        #expect(line.contains("failed") && !line.contains("internal detail"))
    }
}
