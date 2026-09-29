import Foundation
import MinieCore

/// How the chat fits a prompt: one rule for every prompt that reads it.
enum ChatContext {
    /// Reserve 25 % of the window for output; what remains is the prompt budget.
    static func promptBudget(contextTokens: Int) -> Int { contextTokens * 3 / 4 }

    /// The newest turns whose `prompt` fits `budget`, oldest first. A full chat stays full: each new turn pushes the
    /// oldest out.
    static func recent(_ turns: [ChatTurn], fitting budget: Int, in prompt: ([ChatTurn]) -> ModelRequest) -> [ChatTurn] {
        // The turns' own estimate gets close; the prompt as built (labels, headings) decides.
        var kept = ArraySlice(tail(turns, fitting: budget - prompt([]).tokens))
        while !kept.isEmpty, prompt(Array(kept)).tokens > budget { kept.removeFirst() }
        return Array(kept)
    }

    /// The newest turns whose own tokens fit `tokens`.
    static func tail(_ turns: [ChatTurn], fitting tokens: Int) -> [ChatTurn] {
        var kept: [ChatTurn] = []
        var spent = 0
        for turn in turns.reversed() {
            spent += turn.tokens
            if spent > tokens { break }
            kept.append(turn)
        }
        return kept.reversed()
    }
}
