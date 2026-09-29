import Foundation

/// Authorization of tool invocations (spec §19): deterministic evaluation first, then at most one user prompt at
/// a time, whose answer may become a session or persistent grant.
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
        await beginPermissionWait(request, in: session)
        do {
            try await approvalSlots.acquire(priority: session.tasks[request.taskID]?.priority ?? .interactive)
        } catch {
            await endPermissionWait(request, in: session)
            throw CancellationError()
        }
        defer { approvalSlots.release() }
        if session.isCancelled || Task.isCancelled {
            await endPermissionWait(request, in: session)
            throw CancellationError()
        }
        if case .allow = evaluate(request, in: session) {
            await endPermissionWait(request, in: session)
            return
        }
        let (decision, expired) = try await prompt(prompter, request, in: session)
        try record(decision, expired: expired, for: request, in: session)
    }

    private func evaluate(_ request: PermissionRequest, in session: SessionState) -> PermissionEvaluation {
        let persistent = (try? environment.grantStore?.persistentGrants()) ?? []
        return engine.evaluate(request, policy: session.policy, grants: session.grants + persistent)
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
        await endPermissionWait(request, in: session)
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
            case .persistent:
                let grant = PermissionGrant.covering(request, lifetime: .persistent)
                session.grants.append(grant)
                try? environment.grantStore?.saveGrant(grant)
            }
        case .deny:
            if expired {
                throw TaskFailure(.permissionDenied, "The approval request expired.", details: ["expired": "true"])
            }
            throw TaskFailure(.permissionDenied, "The request was declined: \(request.summary)")
        }
    }

    private func beginPermissionWait(_ request: PermissionRequest, in session: SessionState) async {
        let first = session.deadline.beginPermissionWait(for: request.taskID)
        if first, session.tasks[request.taskID]?.state == .running {
            await transition(request.taskID, to: .waitingForPermission(request.id), in: session)
        } else {
            updateDeadlineClock(session)
        }
    }

    private func endPermissionWait(_ request: PermissionRequest, in session: SessionState) async {
        let last = session.deadline.endPermissionWait(for: request.taskID)
        if last, case .waitingForPermission? = session.tasks[request.taskID]?.state {
            await transition(request.taskID, to: .running, in: session)
        } else {
            updateDeadlineClock(session)
        }
    }
}
