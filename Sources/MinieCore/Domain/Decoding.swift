import Foundation

/// A type with a natural value to use when a wire message omits a field.
public protocol DefaultValue {
    static var defaultValue: Self { get }
}

extension Bool: DefaultValue { public static var defaultValue: Bool { false } }
extension String: DefaultValue { public static var defaultValue: String { "" } }
extension Int: DefaultValue { public static var defaultValue: Int { 0 } }
extension Array: DefaultValue { public static var defaultValue: [Element] { [] } }
extension Dictionary: DefaultValue { public static var defaultValue: [Key: Value] { [:] } }

/// A Codable field that takes its type's `defaultValue` when the key is absent, so messages gain fields without
/// breaking encodings written before the field existed and without hand-written decoders.
@propertyWrapper
public struct Default<Value: DefaultValue & Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: any Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode(Value.self)
    }

    public func encode(to encoder: any Encoder) throws {
        try wrappedValue.encode(to: encoder)
    }
}

extension KeyedDecodingContainer {
    /// Missing keys yield the default instead of throwing; present keys decode as usual.
    public func decode<Value>(_ type: Default<Value>.Type, forKey key: Key) throws -> Default<Value> {
        try decodeIfPresent(type, forKey: key) ?? Default(wrappedValue: Value.defaultValue)
    }
}

/// An array decoded element by element, dropping the elements that do not decode. For model output, where one
/// malformed item must not discard the rest of a structured answer.
public struct LossyArray<Element: Codable & Hashable & Sendable>: Codable, Hashable, Sendable, DefaultValue {
    public var elements: [Element]

    public init(_ elements: [Element] = []) {
        self.elements = elements
    }

    public static var defaultValue: LossyArray<Element> { LossyArray() }

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                // Consume the malformed element (any JSON decodes as a value) so the loop advances.
                _ = try container.decode(JSONValue.self)
            }
        }
        self.elements = elements
    }

    public func encode(to encoder: any Encoder) throws {
        try elements.encode(to: encoder)
    }
}
