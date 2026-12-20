import MinieCore

extension StructuredSchema {
    /// JSON Schema for Ollama's guided generation. Optional fields may be omitted.
    var ollamaSchema: JSONValue { .object(schemaFields) }

    private var schemaFields: [String: JSONValue] {
        var fields: [String: JSONValue]
        let description: String?
        switch self {
        case let .string(note, choices):
            fields = ["type": "string"]
            if let choices { fields["enum"] = .array(choices.map(JSONValue.string)) }
            description = note
        case let .integer(note, range):
            fields = ["type": "integer"]
            if let range {
                fields["minimum"] = .number(Double(range.lowerBound))
                fields["maximum"] = .number(Double(range.upperBound))
            }
            description = note
        case let .number(note):
            fields = ["type": "number"]
            description = note
        case let .boolean(note):
            fields = ["type": "boolean"]
            description = note
        case let .array(item, note, minimum, maximum):
            fields = ["type": "array", "items": item.ollamaSchema]
            if let minimum { fields["minItems"] = .number(Double(minimum)) }
            if let maximum { fields["maxItems"] = .number(Double(maximum)) }
            description = note
        case let .object(name, note, properties):
            var members: [String: JSONValue] = [:]
            for property in properties {
                var member = property.schema.schemaFields
                if let description = property.description { member["description"] = .string(description) }
                members[property.name] = .object(member)
            }
            fields = [
                "type": "object", "title": .string(name), "additionalProperties": false,
                "properties": .object(members),
                "required": .array(properties.filter { !$0.isOptional }.map { .string($0.name) }),
            ]
            description = note
        }
        if let description { fields["description"] = .string(description) }
        return fields
    }
}
