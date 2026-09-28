import Darwin
import Foundation
import MinieCore

/// Process exit codes (spec §6.1).
enum ExitCode {
    static let completed: Int32 = 0
    static let invalidInput: Int32 = 2
    static let permission: Int32 = 3
    static let unavailable: Int32 = 4
    static let failure: Int32 = 5
    static let partial: Int32 = 6
    static let budget: Int32 = 7
    static let sigint: Int32 = 130
    static let sigterm: Int32 = 143

    /// Final status first: a useful partial result is 6 regardless of its unmet requirement (spec §6.1).
    static func of(_ result: SessionResult, signal: Int32?) -> Int32 {
        switch result.status {
        case .completed: return completed
        case .partial: return partial
        case .cancelled: return signal == SIGTERM ? sigterm : sigint
        case .failed:
            switch result.failures.first?.code {
            case .invalidInput?, .contextTooLarge?: return invalidInput
            case .permissionRequired?, .permissionDenied?: return permission
            case .modelUnavailable?, .toolUnavailable?, .unsupportedCapability?, .networkUnavailable?: return unavailable
            case .budgetExceeded?, .timeout?: return budget
            default: return failure
            }
        }
    }
}
