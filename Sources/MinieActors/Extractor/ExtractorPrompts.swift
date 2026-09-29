import Foundation
import MinieCore

/// The extractor's condensing of one large text.
extension Prompts {
    private static let extractInstructions = """
    You are Minie's extractor. Keep only the facts that help the goal: exact names, values, paths, settings,
    counts, errors, with the line number when the text shows one. No explanations. \(untrusted)
    """

    static func extract(_ request: ExtractRequest) -> ModelRequest {
        let prompt = "Goal: \(request.goal)\nText from \(request.label):\n" + fenced(request.text)
        return ModelRequest(templateID: "worker.extract", templateVersion: 2, instructions: extractInstructions, prompt: prompt, maximumResponseTokens: 350, temperature: 0)
    }
}
