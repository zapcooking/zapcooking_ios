import Foundation

/// A JSON value of any shape. Meal plans are edited at this level, not decoded
/// into fixed structs, so a field another app added survives a load and save.
nonisolated enum MealPlanJSON: Equatable, Codable {
    typealias Object = [String: MealPlanJSON]

    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([MealPlanJSON])
    case object(Object)

    /// Integers are tried before doubles so a large id isn't rounded.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(UInt64.self) {
            self = .uint(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MealPlanJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode(Object.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .uint(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    static func parse(_ text: String) throws -> MealPlanJSON {
        try JSONDecoder().decode(MealPlanJSON.self, from: Data(text.utf8))
    }

    func serialized() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    var objectValue: Object? {
        if case .object(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// Any JSON number as a double; nil for everything else, strings included.
    var numberValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .uint(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    /// A number as whole unix seconds. Saturates instead of trapping, because
    /// this reads whatever another app wrote.
    var secondsValue: Int? {
        switch self {
        case .int(let value): return Int(value)
        case .uint: return Int.max
        case .double(let value):
            if let whole = Int(exactly: value.rounded(.down)) { return whole }
            return value > 0 ? Int.max : Int.min
        default: return nil
        }
    }
}
