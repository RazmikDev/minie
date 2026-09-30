import Foundation
import MinieCore
import MinieTools

/// Minie's tools as this session can use them, for `list_tools` (the model) and `minie tools` (the user).
///
/// Nothing here is a list kept by hand: the catalog walks every tool the model can call (`ActorTool.allCases`), in
/// the family the tool declares, and asks the tool's own implementations (`MinieTool`) for their declared risk and
/// their availability. A new tool shows up as soon as it is declared, with the status its risk gets in this
/// session: at once, after the user approves it, or not at all and why.
public struct ToolCatalog: Codable, Sendable, Hashable {
    public enum Availability: String, Codable, Sendable, Hashable {
        /// Runs without asking.
        case available
        /// Asks the user first, and this session can ask.
        case approval
        /// Some of its uses cannot happen in this session.
        case limited
        /// Cannot run in this session.
        case blocked
    }

    /// One tool as the model calls it, and how it runs in this session.
    public struct Entry: Codable, Sendable, Hashable {
        public var name: String
        public var call: String
        public var usage: String
        public var availability: Availability
        /// How it runs now, and why when it cannot.
        public var detail: String

        public init(name: String, call: String, usage: String, availability: Availability, detail: String) {
            self.name = name
            self.call = call
            self.usage = usage
            self.availability = availability
            self.detail = detail
        }
    }

    public struct Family: Codable, Sendable, Hashable {
        public var name: String
        public var purpose: String
        public var tools: [Entry]

        public init(name: String, purpose: String, tools: [Entry]) {
            self.name = name
            self.purpose = purpose
            self.tools = tools
        }

        /// The family's tools that run the same way, in declaration order, so the listing says it once for them.
        public var groups: [(tools: [String], availability: Availability, detail: String)] {
            var groups: [(tools: [String], availability: Availability, detail: String)] = []
            for entry in tools {
                if let index = groups.firstIndex(where: { $0.availability == entry.availability && $0.detail == entry.detail }) {
                    groups[index].tools.append(entry.name)
                } else {
                    groups.append(([entry.name], entry.availability, entry.detail))
                }
            }
            return groups
        }
    }

    public var families: [Family]

    public init(families: [Family]) {
        self.families = families
    }

    /// The catalog for `policy`. `sandbox` says whether read-only programs can run sandboxed without asking;
    /// `availability` asks one implementation whether it can run (tests pass their own).
    public static func current(
        policy: SessionPolicy,
        sandbox: Bool = CommandSandbox.isAvailable,
        availability: (any MinieTool) async -> CapabilityState = { await $0.availability() }
    ) async -> ToolCatalog {
        var families: [Family] = []
        for group in ToolGroup.allCases {
            var entries: [Entry] = []
            for tool in group.tools {
                var missing: String?
                for implementation in tool.implementations {
                    if case .unavailable(let reason) = await availability(implementation) { missing = reason; break }
                }
                let (state, detail) = missing.map { (.blocked, $0) } ?? status(of: tool, policy: policy, sandbox: sandbox)
                entries.append(Entry(name: tool.rawValue, call: tool.callSignature, usage: tool.usage, availability: state, detail: detail))
            }
            if !entries.isEmpty { families.append(Family(name: group.rawValue, purpose: group.purpose, tools: entries)) }
        }
        return ToolCatalog(families: families)
    }

    /// How a tool runs under `policy`, from the highest risk its implementations declare, by the rules the
    /// permission engine applies to that risk.
    static func status(of tool: ActorTool, policy: SessionPolicy, sandbox: Bool) -> (Availability, String) {
        let cannotAsk = "which this session cannot ask for (--non-interactive or no terminal)"
        switch tool.implementations.map(\.descriptor.maximumRisk).max() ?? .readOnly {
        case .readOnly:
            guard tool.takesPath else { return (.available, "runs at once") }
            return (.available, policy.interactive ? "reading outside the current folder asks first" : "reading outside the current folder needs approval, \(cannotAsk)")
        case .localMutation, .destructive:
            if policy.readOnly { return (.blocked, "--read-only forbids changes") }
            if !policy.interactive { return (.blocked, "each change needs approval, \(cannotAsk)") }
            return (.approval, "each change after the user approves it" + (tool.changesFiles ? ", and only when the user asks for one" : ""))
        case .external:
            if policy.offline { return (.blocked, "offline: network access needs --online") }
            if !policy.interactive { return (.blocked, "each site needs approval, \(cannotAsk)") }
            return (.approval, "each site after the user approves it")
        case .privileged:
            return privileged(policy: policy, sandbox: sandbox, cannotAsk: cannotAsk)
        }
    }

    /// Programs: read-only ones run at once in the sandbox; the rest ask first, and offline run without the network,
    /// unless the mode forbids them.
    private static func privileged(policy: SessionPolicy, sandbox: Bool, cannotAsk: String) -> (Availability, String) {
        guard sandbox else {
            let modes = [policy.offline ? "offline mode" : nil, policy.readOnly ? "--read-only" : nil].compactMap(\.self).joined(separator: " and ")
            if !modes.isEmpty { return (.blocked, "without sandbox-exec every program needs approval, which \(modes) forbids") }
            if !policy.interactive { return (.blocked, "without sandbox-exec every program needs approval, \(cannotAsk)") }
            return (.approval, "every program after the user approves it (sandbox-exec is missing)")
        }
        let readOnly = "read-only programs (ls, cat, grep, git status, git log, …) run at once in a sandbox without writes or network"
        if policy.readOnly { return (.limited, "\(readOnly); others are blocked by --read-only") }
        if !policy.interactive { return (.limited, "\(readOnly); others need approval, \(cannotAsk)") }
        return (.approval, "\(readOnly); others after the user approves them" + (policy.offline ? ", with the network denied (offline)" : ""))
    }

    /// Each family with what it is for, then its tools and how they run, as `list_tools` hands it to the model.
    public var text: String {
        "Minie's tools in this session, by family:\n" + families.map { family in
            "- \(family.name): \(family.purpose).\n" + family.groups.map { group in
                "  \(group.tools.joined(separator: ", ")): \(group.availability.label.lowercased()); \(group.detail)."
            }.joined(separator: "\n")
        }.joined(separator: "\n")
    }
}

extension ToolCatalog.Availability {
    public var label: String {
        switch self {
        case .available: "Available"
        case .approval: "Available with approval"
        case .limited: "Partly available"
        case .blocked: "Not available"
        }
    }
}
