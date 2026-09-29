import Foundation
import MinieCore

/// The superclass of every actor, the roles that talk to the local model (ADR-0008, ADR-0012): the chat, the
/// thinker, the worker, the tools selector and the extractor. Each instance lives inside one dispatcher task, so
/// everything it does (model generations, tool calls, child actors) crosses the session's budget, permission,
/// concurrency and cancellation gates. Subclasses add their role's logic; this class owns the model interaction,
/// progress and delegation, and is the only place that asks the model.
///
/// An actor here is a role, not a Swift `actor`: it runs inside one task and is never shared across tasks.
/// `@unchecked Sendable` states that rule; subclasses may keep mutable working state (the worker's scratchpad).
class LocalActor: @unchecked Sendable {
    let context: TaskContext
    /// How the actor names itself in its progress lines ("Chat", "Thinker", "Worker", "Sub-worker").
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

    /// Guided generation decoded into `type`. Throws the model's failure (invalid structure, timeout, budget) or the
    /// decoding error; callers that only need to know whether the output is usable write `try?`, so a bad generation
    /// never becomes a made-up action.
    ///
    /// Each guided output type lives in the folder of the actor that asks for it, next to the schema that produces
    /// it. No actor reads the model's JSON by key: fields the model may omit take their defaults, and a malformed
    /// element in a list is dropped rather than discarding the whole answer (`LossyArray`).
    func generate<Output: Decodable>(_ request: ModelRequest, schema: StructuredSchema, as type: Output.Type) async throws -> Output {
        try await context.generateStructured(request, schema: schema).decode(type)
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

    /// Sends `request` to the actor that receives it, as a child task, and decodes its response. The request names
    /// its recipient and its response type, so a delegation cannot pair the wrong actor, input and output. The child
    /// has its own context and shares the session's counters; its warnings and sources come back in the `TaskResult`.
    func delegate<Request: ActorRequest>(_ request: Request, key: String, title: String) async throws -> (response: Request.Response?, result: TaskResult) {
        let result = try await context.runChild(TaskSpec(request, key: key, title: title))
        return (result.value?.decoded(Request.Response.self), result)
    }
}

/// An actor the dispatcher runs as a task: it receives one request and answers it. `ActorHandler` runs every actor
/// the same way, so an actor declares only its request, its name and how it answers.
protocol TaskActor: LocalActor {
    associatedtype Request: ActorRequest
    /// The actor's name in the trace and in its own progress lines.
    static var name: String { get }
    /// Whether the dispatcher may run the task again after a failure; idempotent unless the actor changes the Mac.
    static var retrySafety: RetrySafety { get }
    /// How the trace names this actor's task when the actor named `parent` started it.
    static func traceName(under parent: String?) -> ActorName
    /// The actor for one task, with the request it received.
    init(_ context: TaskContext, request: Request) async
    /// Answers the request.
    func run() async throws -> ActorOutcome<Request.Response>
}

extension TaskActor {
    /// The task kind the actor handles: the one its request is addressed to.
    static var kind: TaskKind { Request.recipient }

    static var retrySafety: RetrySafety { .idempotent }

    static func traceName(under parent: String?) -> ActorName {
        ActorName(name, fansOut: false)
    }
}

/// How the trace shows an actor's task: its name, and whether it runs as one of several siblings at once (then the
/// trace numbers them, "Extractor 2").
public struct ActorName: Hashable, Sendable {
    public var name: String
    public var fansOut: Bool

    public init(_ name: String, fansOut: Bool) {
        self.name = name
        self.fansOut = fansOut
    }
}
