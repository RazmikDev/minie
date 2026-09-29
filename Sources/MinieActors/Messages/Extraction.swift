import Foundation
import MinieCore

/// Worker → extraction subagent: one large tool output and what the worker is looking for.
public struct ExtractRequest: Codable, Sendable, Hashable {
    public var goal: String
    /// Which call produced the text, e.g. `read_file(/path/Package.swift)`.
    public var label: String
    /// Default source for facts (path or tool); line numbers are appended when the extractor gives them.
    public var source: String
    public var text: String
}

/// Extraction subagent → worker.
public struct Extract: Codable, Sendable, Hashable {
    public var relevant: Bool
    public var facts: [Finding]

    public static let maxFacts = 8
}
