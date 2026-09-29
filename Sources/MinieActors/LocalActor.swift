import Foundation
import MinieCore

/// The superclass of every actor, the roles that talk to the local model (ADR-0008): `ChatActor`, `ThinkerActor`,
/// `WorkerActor` and `ToolsSelectorActor`. Each instance lives inside one dispatcher task, so everything it does
/// (model generations, tool calls, child actors) crosses the session's budget, permission, concurrency and cancellation
/// gates. Subclasses add their role's logic; this class owns the model interaction and delegation mechanics.
///
/// `@unchecked Sendable`: an actor is created, used and dropped within its own task and never shared across
/// tasks; subclasses may keep mutable working state (the worker's scratchpad) under that rule.
class LocalActor: @unchecked Sendable {
    let context: TaskContext
    /// How the actor names itself in the progress log ("Chat", "Thinker", "Worker", "ToolsSelector").
    let role: String

    init(_ context: TaskContext, role: String) {
        self.context = context
        self.role = role
    }

    // MARK: Model

    /// The model's window in tokens.
    func contextTokens() async -> Int {
        await context.contextSize()
    }

    /// Free text; streamed to the user only for the answer itself.
    func generateText(_ request: ModelRequest, streamToUser: Bool = false) async throws -> String {
        try await context.generateText(request, streamToUser: streamToUser)
    }

    /// Guided generation decoded into `type`. Nil when the output cannot be used (invalid structure, budget
    /// ended); the caller decides the fallback, so a bad generation never becomes a made-up action.
    ///
    /// Each guided output type lives in the folder of the actor that asks for it, next to the schema that produces
    /// it. No actor reads the model's JSON by key: fields the model may omit take their defaults, and a malformed
    /// element in a list is dropped rather than discarding the whole answer (`LossyArray`).
    func generate<Output: Decodable>(_ request: ModelRequest, schema: StructuredSchema, as type: Output.Type) async -> Output? {
        guard let raw = try? await context.generateStructured(request, schema: schema) else { return nil }
        return try? raw.decode(type)
    }

    /// Whether `generations` more model calls fit while `reserve` remain for what must follow (a reply, a round).
    func affords(generations: Int, reserve: Int = 1) async -> Bool {
        await context.remainingBudget().generations - generations >= reserve
    }

    // MARK: Progress

    /// The actor's own step, labeled with its role ("Thinker: delegating to the worker").
    func announce(_ message: String) async {
        await context.progress("\(role): \(message)", kind: .actor)
    }

    /// Where control goes next, as this actor decided it ("Thinker → tools: list_directory(.)").
    func decided(_ message: String) async {
        await context.progress("\(role) → \(message)", kind: .decision)
    }

    /// The model's short, user-visible reasoning.
    func thought(_ text: String) async {
        guard !text.trimmed.isEmpty else { return }
        await context.progress(text.trimmed, kind: .thought)
    }

    // MARK: Delegation

    /// Runs another actor as a child task and decodes its typed result. The child has its own context and shares
    /// the session's counters; its warnings and sources come back in the `TaskResult`.
    func delegate<Output: Decodable>(_ kind: TaskKind, key: String, title: String, input: some Encodable, as type: Output.Type) async throws -> (output: Output?, result: TaskResult) {
        let result = try await context.runChild(TaskSpec(key: key, kind: kind, title: title, input: try JSONValue.encode(input)))
        return (result.value?.decoded(type), result)
    }
}
