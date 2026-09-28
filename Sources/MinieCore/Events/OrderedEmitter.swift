import Foundation
import Synchronization

/// Assigns per-session sequence numbers and delivers events to the sink strictly in sequence order,
/// propagating sink backpressure to the emitting caller.
final class OrderedEmitter: Sendable {
    private struct State: ~Copyable {
        var sequence: UInt64 = 0
        var tail: Task<Void, Never>?
    }

    let sessionID: SessionID
    let sink: any EventSink
    private let state = Mutex(State())

    init(sessionID: SessionID, sink: any EventSink) {
        self.sessionID = sessionID
        self.sink = sink
    }

    func emit(taskID: TaskID? = nil, toolInvocationID: ToolInvocationID? = nil, payload: EventPayload) async {
        let delivery = state.withLock { state -> Task<Void, Never> in
            state.sequence += 1
            let event = SessionEvent(sessionID: sessionID, sequence: state.sequence, taskID: taskID, toolInvocationID: toolInvocationID, payload: payload)
            let previous = state.tail
            let sink = self.sink
            let task = Task {
                await previous?.value
                await sink.send(event)
            }
            state.tail = task
            return task
        }
        await delivery.value
    }
}
