import Foundation
import FoundationModels
import MinieCore

/// On-device Apple model adapter (ADR-0001: statically typed to `SystemLanguageModel`, never a server model).
public struct AppleModelClient: ModelClient {
    private let model: SystemLanguageModel

    public init() {
        model = SystemLanguageModel.default
    }

    public func availability() async -> CapabilityState {
        switch model.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            return .unavailable(reason: Self.describe(reason))
        }
    }

    public func contextSize() async -> Int {
        model.contextSize
    }

    public func tokenCount(_ text: String) async throws -> Int {
        try await model.tokenCount(for: Prompt(text))
    }

    public var variantName: String {
        model.variant.displayName
    }

    public var supportsCurrentLocale: Bool {
        model.supportsLocale()
    }

    /// A fresh session per request: Minie keeps its own bounded context, so nothing accumulates in the framework.
    /// It is also what makes parallel actors safe: asking one `LanguageModelSession` for a second response while it
    /// is still responding traps the process (measured on macOS 27; `concurrentRequests` is not thrown to the
    /// caller), whereas separate sessions may run at once and the framework queues them.
    ///
    /// Temperature 0 selects greedy sampling explicitly, so guided decisions are deterministic.
    private func makeSession(for request: ModelRequest) -> (LanguageModelSession, GenerationOptions) {
        var options = GenerationOptions()
        options.maximumResponseTokens = request.maximumResponseTokens
        if request.temperature == 0 {
            options.samplingMode = .greedy
        } else {
            options.temperature = request.temperature
        }
        return (LanguageModelSession(model: model, instructions: request.instructions), options)
    }

    public func streamText(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, any Error> {
        let (session, options) = makeSession(for: request)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var usage: LanguageModelSession.Usage?
                    for try await snapshot in session.streamResponse(to: request.prompt, options: options) {
                        continuation.yield(.snapshot(snapshot.content))
                        usage = snapshot.usage
                    }
                    // Cancellation ends the framework stream without an error (Phase 0 finding 0.5).
                    try Task.checkCancellation()
                    if let usage {
                        continuation.yield(.usage(inputTokens: usage.input.totalTokenCount, outputTokens: usage.output.totalTokenCount))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.map(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func generateStructured(_ request: ModelRequest, schema: StructuredSchema) async throws -> JSONValue {
        do {
            let generationSchema = try GenerationSchema(root: SchemaMapper.map(schema, name: "Root"), dependencies: [])
            let (session, options) = makeSession(for: request)
            let response = try await session.respond(to: request.prompt, schema: generationSchema, options: options)
            try Task.checkCancellation()
            return try JSONDecoder().decode(JSONValue.self, from: Data(response.content.jsonString.utf8))
        } catch {
            throw Self.map(error)
        }
    }

    static func describe(_ reason: SystemLanguageModel.Availability.UnavailableReason) -> String {
        switch reason {
        case .deviceNotEligible: "deviceNotEligible — this Mac does not support Apple Intelligence"
        case .appleIntelligenceNotEnabled: "appleIntelligenceNotEnabled — turn on Apple Intelligence in System Settings"
        case .modelNotReady: "modelNotReady — model assets are still downloading or preparing"
        @unknown default: "unknown"
        }
    }

    /// Maps framework errors onto stable Minie failure codes (spec §18.1).
    static func map(_ error: any Error) -> any Error {
        if error is CancellationError || error is TaskFailure { return error }
        if let error = error as? LanguageModelError {
            switch error {
            case .contextSizeExceeded: return TaskFailure(.contextTooLarge, "The request does not fit the model's context window.")
            case .rateLimited(let limit):
                // The framework may say when to try again; the dispatcher's busy retry waits at least that long.
                let details = limit.resetDate.map { ["retryAfter": String(max(0, $0.timeIntervalSinceNow))] } ?? [:]
                return TaskFailure(.modelBusy, "The local model is busy.", details: details, recovery: .transient)
            case .guardrailViolation, .refusal: return TaskFailure(.modelRefused, "The model declined this request.")
            case .timeout: return TaskFailure(.timeout, "The model did not respond in time.", recovery: .transient)
            case .unsupportedLanguageOrLocale: return TaskFailure(.invalidInput, "The language or locale is not supported by the local model.")
            default: return TaskFailure(.invalidStructuredOutput, "Model error: \(error.localizedDescription)")
            }
        }
        if let error = error as? LanguageModelSession.Error, case .concurrentRequests = error {
            return TaskFailure(.modelBusy, "The model session is already responding.", recovery: .transient)
        }
        if error is SystemLanguageModel.Error {
            return TaskFailure(.modelUnavailable, "Model assets are unavailable.")
        }
        if error is GeneratedContent.ParsingError || error is DecodingError {
            return TaskFailure(.invalidStructuredOutput, "The model returned output that does not match the schema.")
        }
        return TaskFailure(.toolExecutionFailed, "Model error: \(error.localizedDescription)")
    }
}

/// Maps framework-neutral schemas to `DynamicGenerationSchema` (ADR-0002).
enum SchemaMapper {
    static func map(_ schema: StructuredSchema, name: String) -> DynamicGenerationSchema {
        switch schema {
        case .string(_, let choices?):
            return DynamicGenerationSchema(name: name, anyOf: choices)
        case .string:
            return DynamicGenerationSchema(type: String.self)
        case .integer(_, let range):
            return DynamicGenerationSchema(type: Int.self, guides: range.map { [.range($0)] } ?? [])
        case .number:
            return DynamicGenerationSchema(type: Double.self)
        case .boolean:
            return DynamicGenerationSchema(type: Bool.self)
        case .array(let item, _, let minItems, let maxItems):
            return DynamicGenerationSchema(arrayOf: map(item, name: name + "Item"), minimumElements: minItems, maximumElements: maxItems)
        case .object(let objectName, let description, let properties):
            return DynamicGenerationSchema(
                name: objectName,
                description: description,
                properties: properties.map { property in
                    DynamicGenerationSchema.Property(
                        name: property.name,
                        description: property.description,
                        schema: map(property.schema, name: objectName + property.name.capitalized),
                        isOptional: property.isOptional
                    )
                }
            )
        }
    }
}
