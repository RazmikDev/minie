import Foundation
import MinieCore

/// Worker (or the chat) → extractor: one large tool output and what the worker is looking for.
struct ExtractRequest: Codable, Sendable, Hashable {
    var goal: String
    /// Which call produced the text, e.g. `read_file(/path/Package.swift)`.
    var label: String
    /// Default source for facts (path or tool); line numbers are appended when the extractor gives them.
    var source: String
    var text: String
}

extension ExtractRequest: ActorRequest {
    typealias Response = Extract
    static var recipient: TaskKind { ActorKind.extractor }
}

/// Extractor → worker.
struct Extract: Codable, Sendable, Hashable {
    var relevant: Bool
    var facts: [Finding]

    static let maxFacts = 8
}
