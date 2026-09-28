import Foundation

/// Exactly one submitted user request (spec §9).
public struct SessionRequest: Hashable, Sendable, Codable {
    public var text: String
    public var rootKind: TaskKind
    public var input: JSONValue
    public var interface: InterfaceKind
    public var workingDirectory: String?
    public var conversationID: ConversationID?

    public init(
        text: String,
        rootKind: TaskKind,
        input: JSONValue = .null,
        interface: InterfaceKind,
        workingDirectory: String? = nil,
        conversationID: ConversationID? = nil
    ) {
        self.text = text
        self.rootKind = rootKind
        self.input = input
        self.interface = interface
        self.workingDirectory = workingDirectory
        self.conversationID = conversationID
    }
}

/// The single terminal result of a session (spec §10.2).
public struct SessionResult: Hashable, Sendable, Codable {
    public static let schemaVersion = 1

    public var schemaVersion: Int = SessionResult.schemaVersion
    public var sessionID: SessionID
    public var conversationID: ConversationID?
    public var status: CompletionStatus
    public var output: ResultValue?
    public var sources: [SourceReference]
    public var artifacts: [ArtifactID]
    public var warnings: [TaskWarning]
    public var failures: [TaskFailure]
    public var missingCapabilities: [Capability]
    public var effects: [EffectRecord]
    public var usage: BudgetUsage
    /// The final result of every task in the session, for diagnostics.
    public var taskCount: Int

    public init(sessionID: SessionID, conversationID: ConversationID?, root: TaskResult, usage: BudgetUsage, taskCount: Int, extraWarnings: [TaskWarning] = [], extraEffects: [EffectRecord] = []) {
        self.sessionID = sessionID
        self.conversationID = conversationID
        self.status = root.status
        self.output = root.value
        self.sources = root.sources
        self.artifacts = root.artifacts
        self.warnings = root.warnings + extraWarnings
        self.failures = root.failures
        self.missingCapabilities = root.missingCapabilities
        self.effects = Self.merge(root.effects, extraEffects)
        self.usage = usage
        self.taskCount = taskCount
    }

    static func merge(_ a: [EffectRecord], _ b: [EffectRecord]) -> [EffectRecord] {
        var seen = Set<UUID>()
        return (a + b).filter { seen.insert($0.id).inserted }
    }
}
