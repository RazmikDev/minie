import Foundation
import Testing

/// Actors meet only through messages (ADR-0012). Each actor's folder in `Sources/MinieActors` is its own: no other
/// actor's folder names its types or its prompts, and only the superclass asks the model. Everything actors share
/// lives in the shared folders (Messages, Calls) or at the top level.
@Suite struct ActorBoundaryTests {
    static let actors = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/MinieActors")
    static let actorFolders = ["Chat", "Thinker", "Worker", "ToolsSelector", "Extractor"]

    struct Source {
        var path: String
        var text: String
    }

    /// Every Swift file under `folder` (relative to `Sources/MinieActors`; empty for all of it).
    static func sources(in folder: String = "") throws -> [Source] {
        let base = folder.isEmpty ? actors : actors.appending(path: folder)
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return try files.filter { $0.pathExtension == "swift" }.map { url in
            Source(path: url.path.replacingOccurrences(of: actors.path + "/", with: ""), text: try String(contentsOf: url, encoding: .utf8))
        }
    }

    /// What a folder declares for others to use: its top-level types, and in its prompts the members and nested
    /// types written as `Prompts.<name>`.
    static func declarations(in sources: [Source]) -> (types: Set<String>, prompts: Set<String>) {
        var types = Set<String>(), prompts = Set<String>()
        let topLevel = /^(?:(?:public|final|fileprivate) )*(?:struct|enum|class|protocol|typealias|actor) (\w+)/.anchorsMatchLineEndings()
        let promptMember = /^    (?:static (?:func|let|var)|struct|enum) (\w+)/.anchorsMatchLineEndings()
        for source in sources {
            types.formUnion(source.text.matches(of: topLevel).map { String($0.output.1) })
            if source.path.hasSuffix("Prompts.swift") {
                prompts.formUnion(source.text.matches(of: promptMember).map { String($0.output.1) })
            }
        }
        return (types, prompts)
    }

    static func names(_ text: String, _ word: String) -> Bool {
        text.contains(try! Regex("\\b\(word)\\b"))
    }

    @Test func noActorNamesAnotherActorsTypesOrPrompts() throws {
        var offenders: [String] = []
        for folder in Self.actorFolders {
            let own = try Self.sources(in: folder)
            #expect(!own.isEmpty, "\(folder) has sources")
            for other in Self.actorFolders where other != folder {
                let (types, prompts) = Self.declarations(in: try Self.sources(in: other))
                for file in own {
                    offenders += types.filter { Self.names(file.text, $0) }.map { "\(file.path) names \(other)'s \($0)" }
                    offenders += prompts.filter { Self.names(file.text, "Prompts\\.\($0)") }.map { "\(file.path) uses \(other)'s Prompts.\($0)" }
                }
            }
        }
        #expect(offenders.isEmpty, "actors meet only through messages: \(offenders.sorted())")
    }

    @Test func onlyTheSuperclassAsksTheModel() throws {
        let offenders = try Self.sources().filter { $0.path != "LocalActor.swift" }
            .filter { $0.text.contains("context.generateText") || $0.text.contains("context.generateStructured") }
            .map(\.path)
        #expect(offenders.isEmpty, "only LocalActor calls the model: \(offenders)")
    }

    /// The rule above holds only if the scan sees each actor's declarations.
    @Test func theScanSeesEachActor() throws {
        for (folder, actor) in zip(Self.actorFolders, ["ChatActor", "ThinkerActor", "WorkerActor", "ToolsSelectorActor", "ExtractorActor"]) {
            #expect(Self.declarations(in: try Self.sources(in: folder)).types.contains(actor))
        }
        #expect(Self.declarations(in: try Self.sources(in: "Thinker")).prompts.contains("decide"))
    }
}
