import Foundation

/// Authorization of tool invocations (spec §19): deterministic evaluation first, then at most one user prompt at
/// a time, whose answer may become a grant for the rest of the session.
extension Dispatcher {
    func authorize(_ request: PermissionRequest, sessionID: SessionID) async throws {
        guard let session = sessions[sessionID], !session.isCancelled else { throw CancellationError() }
        switch evaluate(request, in: session) {
        case .allow:
            return
        case .deny(let failure):
            throw failure
        case .ask:
            break
        }
        guard session.policy.interactive, let prompter = environment.prompter else {
            let reasons = request.effects.reasons
            var details = ["tool": request.toolName, "effects": request.effects.effects.names.joined(separator: ",")]
            if !reasons.isEmpty { details["reasons"] = reasons.joined(separator: "; ") }
            throw TaskFailure(
                .permissionRequired,
                "Approval required: \(request.summary)" + (reasons.isEmpty ? "" : " (\(reasons.joined(separator: "; ")))"),
                details: details
            )
        }
        // One prompt at a time. The slot is held until the grant is recorded, so a sibling that was waiting
        // re-evaluates against the new grant and is not asked again.
        try await approvalSlots.acquire()
        defer { approvalSlots.release() }
        if session.isCancelled || Task.isCancelled {
            throw CancellationError()
        }
        if case .allow = evaluate(request, in: session) {
            return
        }
        let (decision, expired) = try await prompt(prompter, request, in: session)
        try record(decision, expired: expired, for: request, in: session)
    }

    private func evaluate(_ request: PermissionRequest, in session: SessionState) -> PermissionEvaluation {
        engine.evaluate(request, policy: session.policy, grants: session.grants)
    }

    /// Asks the user, bounded by the approval timeout. A cancelled session denies and ends the caller's work.
    private func prompt(_ prompter: any PermissionPrompter, _ request: PermissionRequest, in session: SessionState) async throws -> (PermissionDecision, expired: Bool) {
        await session.emitter.emit(taskID: request.taskID, payload: .permissionRequested(request: request))

        var decision: PermissionDecision
        var expired = false
        do {
            decision = try await raceWithTimeout(clock: clock, timeout: session.policy.budget.approvalTimeout) {
                await prompter.decide(request)
            }
        } catch is OperationTimedOut {
            decision = .deny
            expired = true
        } catch {
            decision = .deny
        }
        let cancelled = Task.isCancelled || session.isCancelled
        if cancelled { decision = .deny }
        await session.emitter.emit(taskID: request.taskID, payload: .permissionResolved(requestID: request.id, decision: decision))
        if cancelled { throw CancellationError() }
        return (decision, expired)
    }

    /// Turns an approval into the grant its lifetime implies; a denial fails the invocation.
    private func record(_ decision: PermissionDecision, expired: Bool, for request: PermissionRequest, in session: SessionState) throws {
        switch decision {
        case .allow(let lifetime):
            guard request.allowedLifetimes.contains(lifetime) else {
                throw TaskFailure(.permissionDenied, "The selected grant lifetime is not allowed for this operation.")
            }
            switch lifetime {
            case .once:
                break
            case .session:
                session.grants.append(.covering(request, lifetime: .session))
            }
        case .deny:
            if expired {
                throw TaskFailure(.permissionDenied, "The approval request expired.", details: ["expired": "true"])
            }
            throw TaskFailure(.permissionDenied, "The request was declined: \(request.summary)")
        }
    }
}
