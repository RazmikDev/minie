import Foundation
import MinieCore
import Testing
@testable import MinieModels

@Suite struct OllamaTests {
    @Test func remoteAliasesAreRefusedEvenWithLocalLookingNamesAndMetadata() {
        let data = Data(#"{"model_info":{"general.architecture":"test"},"remote_model":"test:cloud"}"#.utf8)
        #expect(throws: TaskFailure.self) { try OllamaModelClient.localWindow(for: "work:latest", metadata: data) }
    }

    @Test func honorsSmallerServerWindow() throws {
        let data = Data(#"{"model_info":{"general.architecture":"test","test.context_length":32768},"serving_context_length":2048}"#.utf8)
        #expect(try OllamaModelClient.localWindow(for: "work", metadata: data) == 2048)
    }

    @Test func guidedOutputPreservesToolChoicesAndOptionalArguments() {
        let schema = StructuredSchema.object(name: "Call", properties: [
            .init("tool", .string(choices: ["read", "list"]), description: "Which tool to run"),
            .init("limit", .integer(range: 1...3), isOptional: true),
        ])
        let expected: JSONValue = [
            "type": "object", "title": "Call", "additionalProperties": false, "required": ["tool"],
            "properties": [
                "tool": ["type": "string", "enum": ["read", "list"], "description": "Which tool to run"],
                "limit": ["type": "integer", "minimum": 1, "maximum": 3],
            ],
        ]
        #expect(schema.ollamaSchema == expected)
    }
}
