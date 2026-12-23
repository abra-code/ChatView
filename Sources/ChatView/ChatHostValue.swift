// Sources/ChatView/ChatHostValue.swift
//
// Reads the untyped values a host hands over: the config, content, append and lead channels, and the transport
// settings. The other core files read them only through here.
//
// Apple platforms use Foundation, whose values these often are there (NSNumber, NSNull, NSDictionary).
// FoundationEssentials has neither those nor JSONSerialization, so elsewhere ChatPlainHostValue reads plain
// Swift values, and JSON text with JSONDecoder.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

enum ChatHostValue {
    /// Decodes a value given as JSON text, as UTF-8 data, or as a dictionary. nil for anything else, and for what
    /// does not decode.
    static func decode<Value: Decodable>(_ type: Value.Type, from value: Any?) -> Value? {
        let data: Data?
        switch value {
        case let string as String:
            data = string.data(using: .utf8)
        case let raw as Data:
            data = raw
        case let object as [String: Any]:
            data = json(object)
        default:
            data = nil
        }
        guard let data else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// An object given in the same three shapes. From text, only `keys` are sure to be read; a dictionary comes
    /// back as it is.
    static func object(from value: Any?, keys: [String]) -> [String: Any]? {
        switch value {
        case let object as [String: Any]:
            return object
        case let string as String:
            return string.data(using: .utf8).flatMap { object(parsing: $0, keys: keys) }
        case let data as Data:
            return object(parsing: data, keys: keys)
        default:
            return nil
        }
    }

    #if canImport(Darwin)
    private static func json(_ object: [String: Any]) -> Data? {
        // For NaN, infinity, a Date or a key that is not a String, `data` raises an exception, which `try?` does not
        // catch, and the app would end.
        guard JSONSerialization.isValidJSONObject(object) else {
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: object)
    }

    private static func object(parsing data: Data, keys: [String]) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Any number or Bool, cut to a whole number.
    static func int(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    /// Any number or Bool.
    static func double(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    /// A Bool, or an NSNumber that is 0 or 1.
    static func flag(_ value: Any?) -> Bool? {
        value as? Bool
    }

    static func isNull(_ value: Any) -> Bool {
        value is NSNull
    }

    static func isEqual(_ first: [String: Any], _ second: [String: Any]) -> Bool {
        NSDictionary(dictionary: first).isEqual(to: second)
    }
    #else
    private static func json(_ object: [String: Any]) -> Data? {
        ChatPlainHostValue.json(object)
    }

    private static func object(parsing data: Data, keys: [String]) -> [String: Any]? {
        ChatPlainHostValue.object(parsing: data, keys: keys)
    }

    /// Any number or Bool, cut to a whole number.
    static func int(_ value: Any?) -> Int? {
        value.flatMap(ChatPlainHostValue.int)
    }

    /// Any number or Bool.
    static func double(_ value: Any?) -> Double? {
        value.flatMap(ChatPlainHostValue.double)
    }

    /// A Bool, or a number that is 0 or 1.
    static func flag(_ value: Any?) -> Bool? {
        value.flatMap(ChatPlainHostValue.flag)
    }

    static func isNull(_ value: Any) -> Bool {
        ChatPlainHostValue.isNull(value)
    }

    static func isEqual(_ first: [String: Any], _ second: [String: Any]) -> Bool {
        ChatPlainHostValue.isEqual(first, second)
    }
    #endif
}

/// The same over plain Swift values. Built on every platform, so the tests can compare it with Foundation.
///
/// It stands for one value of a JSON tree: Bool, any integer or floating-point type, a string, an array, a
/// dictionary with String keys, or a null. Encoding anything else fails, and so does NaN or infinity. Both reading
/// and writing fail past `maximumDepth`.
struct ChatPlainHostValue: Codable {
    /// How many arrays and dictionaries can be inside each other, the outermost included. Each takes up to 5 KB of
    /// stack, and a Windows main thread has 1 MB in all.
    static let maximumDepth = 64

    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    // MARK: JSON text

    static func json(_ object: [String: Any]) -> Data? {
        try? JSONEncoder().encode(ChatPlainHostValue(object))
    }

    /// The top-level object's `keys`, those that are there. Reading only those keeps a long transcript, whose other
    /// keys are decoded elsewhere, from being built a second time.
    static func object(parsing data: Data, keys: [String]) -> [String: Any]? {
        let decoder = JSONDecoder()
        decoder.userInfo[WantedFields.keys] = keys
        return (try? decoder.decode(WantedFields.self, from: data))?.values
    }

    private struct WantedFields: Decodable {
        static let keys = CodingUserInfoKey(rawValue: "keys")!
        var values: [String: Any] = [:]

        struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            for name in decoder.userInfo[Self.keys] as? [String] ?? [] {
                let key = Key(stringValue: name)
                if container.contains(key) {
                    values[name] = try container.decode(ChatPlainHostValue.self, forKey: key).value
                }
            }
        }
    }

    /// A whole number becomes an Int, 1.0 included, when it fits. A null becomes a nil Optional.
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = Optional<Any>.none as Any
        } else if let flag = try? container.decode(Bool.self) {
            value = flag
        } else if let number = try? container.decode(Int.self) {
            value = number
        } else if let number = try? container.decode(Double.self) {
            value = number
        } else if let text = try? container.decode(String.self) {
            value = text
        } else if decoder.codingPath.count >= Self.maximumDepth {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Nested too deep")
        } else if let items = try? container.decode([ChatPlainHostValue].self) {
            value = items.map(\.value)
        } else {
            value = try container.decode([String: ChatPlainHostValue].self).mapValues(\.value)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let text = value as? String {
            try container.encode(text)
        } else if let flag = value as? Bool {
            try container.encode(flag)
        } else if let number = value as? any BinaryInteger {
            if let exact = Int(exactly: number) {
                try container.encode(exact)
            } else {
                try container.encode(Double(number))
            }
        } else if let number = value as? any BinaryFloatingPoint {
            let double = Double(number)
            // A whole number in full, "70579789693178208" and not "7.057978969317821e+16", which reads as another Int.
            if let exact = Int(exactly: double), exact != 0 {
                try container.encode(exact)
            } else {
                try container.encode(double)
            }
        } else if let object = value as? [String: Any] {
            try checkDepth(encoder)
            try container.encode(object.mapValues(ChatPlainHostValue.init))
        } else if let items = value as? [Any] {
            try checkDepth(encoder)
            try container.encode(items.map(ChatPlainHostValue.init))
        } else if let text = value as? any StringProtocol {
            try container.encode(String(text))
        } else if Self.isNull(value) {
            try container.encodeNil()
        } else {
            throw EncodingError.invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: "Not a JSON value"))
        }
    }

    private func checkDepth(_ encoder: any Encoder) throws {
        guard encoder.codingPath.count < Self.maximumDepth else {
            throw EncodingError.invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: "Nested too deep"))
        }
    }

    // MARK: Values

    /// As NSNumber's intValue: a fraction is dropped, and a number too large gives the nearest Int.
    static func int(_ value: Any) -> Int? {
        if let flag = value as? Bool {
            return flag ? 1 : 0
        }
        if let number = value as? any BinaryInteger {
            return Int(truncatingIfNeeded: number)
        }
        guard let number = double(value) else {
            return nil
        }
        if number.isNaN {
            return 0
        }
        return Int(exactly: number.rounded(.towardZero)) ?? (number < 0 ? .min : .max)
    }

    static func double(_ value: Any) -> Double? {
        if let flag = value as? Bool {
            return flag ? 1 : 0
        }
        if let number = value as? any BinaryInteger {
            return Double(number)
        }
        if let number = value as? any BinaryFloatingPoint {
            return Double(number)
        }
        return nil
    }

    static func flag(_ value: Any) -> Bool? {
        switch double(value) {
        case 0:  return false
        case 1:  return true
        default: return nil
        }
    }

    /// A nil Optional, or a value that describes itself as "<null>". That is NSNull where the host links full
    /// Foundation, and ActionUI's own null, a type this library cannot name.
    static func isNull(_ value: Any) -> Bool {
        if value is String || value is [Any] || value is [String: Any] {
            return false
        }
        if let optional = value as? any OptionalValue {
            return optional.isNil
        }
        return String(describing: value) == "<null>"
    }

    /// As NSDictionary compares: numbers and Bools by their value, whatever their types, and strings scalar by scalar.
    static func isEqual(_ first: Any, _ second: Any) -> Bool {
        if let first = first as? [String: Any], let second = second as? [String: Any] {
            return first.count == second.count && first.allSatisfy { key, value in
                second[key].map { isEqual(value, $0) } ?? false
            }
        }
        if let first = first as? [Any], let second = second as? [Any] {
            return first.count == second.count && zip(first, second).allSatisfy { isEqual($0, $1) }
        }
        if let first = first as? String, let second = second as? String {
            return first.unicodeScalars.elementsEqual(second.unicodeScalars)
        }
        if let firstNumber = double(first), let secondNumber = double(second) {
            guard firstNumber == secondNumber || (firstNumber.isNaN && secondNumber.isNaN) else {
                return false
            }
            // Two integers past 2^53 can share a Double.
            let areIntegers = isInteger(first) && isInteger(second)
            return !areIntegers || int(first) == int(second)
        }
        if isNull(first) || isNull(second) {
            return isNull(first) && isNull(second)
        }
        guard let first = first as? AnyHashable, let second = second as? AnyHashable else {
            return false
        }
        return first == second
    }

    private static func isInteger(_ value: Any) -> Bool {
        value is Bool || value is any BinaryInteger
    }
}

private protocol OptionalValue {
    var isNil: Bool { get }
}

extension Optional: OptionalValue {
    /// Through any depth of wrapping, as Foundation bridges it: `Optional(Optional<Int>.none) as Any` is a null too.
    var isNil: Bool {
        guard let wrapped = self else {
            return true
        }
        return (wrapped as? any OptionalValue)?.isNil ?? false
    }
}
