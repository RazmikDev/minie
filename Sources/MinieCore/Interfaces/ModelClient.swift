import Foundation

/// A bounded, fully resolved model request. References are resolved to content before this point (spec §13.1).
public struct ModelRequest: Hashable, Sendable {
    public var templateID: String
    public var templateVersion: Int
    public var instructions: String
    public var prompt: String
    public var maximumResponseTokens: Int?
    public var temperature: Double?

    public init(templateID: String, templateVersion: Int = 1, instructions: String, prompt: String, maximumResponseTokens: Int? = nil, temperature: Double? = nil) {
        self.templateID = templateID
        self.templateVersion = templateVersion
        self.instructions = instructions
        self.prompt = prompt
        self.maximumResponseTokens = maximumResponseTokens
        self.temperature = temperature
    }
}

/// Framework-neutral description of a structured output. `MinieModels` maps it to SDK schema types.
public indirect enum StructuredSchema: Hashable, Sendable {
    case string(description: String? = nil, choices: [String]? = nil)
    case integer(description: String? = nil, range: ClosedRange<Int>? = nil)
    case number(description: String? = nil)
    case boolean(description: String? = nil)
    case array(of: StructuredSchema, description: String? = nil, minItems: Int? = nil, maxItems: Int? = nil)
    case object(name: String, description: String? = nil, properties: [Property])

    public struct Property: Hashable, Sendable {
        public var name: String
        public var description: String?
        public var schema: StructuredSchema
        public var isOptional: Bool

        public init(_ name: String, _ schema: StructuredSchema, description: String? = nil, isOptional: Bool = false) {
            self.name = name
            self.description = description
            self.schema = schema
            self.isOptional = isOptional
        }
    }
}

public enum ModelStreamEvent: Hashable, Sendable {
    /// Cumulative text generated so far.
    case snapshot(String)
    case usage(inputTokens: Int, outputTokens: Int)
}

/// Tokens one generation took, as the model counted them: the prompt (instructions included) and the response.
public struct TokenUsage: Hashable, Sendable, Codable {
    public var input: Int
    public var output: Int

    public init(input: Int, output: Int) {
        self.input = input
        self.output = output
    }

    public var total: Int { input + output }
}

/// A finished text generation; `usage` is nil when the adapter reported no token counts.
public struct GeneratedText: Hashable, Sendable {
    public var text: String
    public var usage: TokenUsage?

    public init(text: String, usage: TokenUsage? = nil) {
        self.text = text
        self.usage = usage
    }
}

/// On-device model adapter contract. Implementations must be local-only (ADR-0001).
public protocol ModelClient: Sendable {
    func availability() async -> CapabilityState
    /// Context capacity in tokens for the current model.
    func contextSize() async -> Int
    /// Token count for text, where supported. Implementations may estimate.
    func tokenCount(_ text: String) async throws -> Int
    /// Streams cumulative snapshots. Must throw `CancellationError` if the consuming task was cancelled,
    /// rather than finishing normally with truncated text.
    func streamText(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, any Error>
    /// Guided generation into a framework-neutral schema.
    func generateStructured(_ request: ModelRequest, schema: StructuredSchema) async throws -> JSONValue
}
