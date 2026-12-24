// Sources/OpenAI/OpenAISecrets.swift
//
// Takes the API key, and what follows the "?" in the configured address, out of what a server says before it is
// shown. Some servers repeat the key they refuse, also as a JSON string or in an address, and some the address.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import ChatView

struct OpenAISecrets: Sendable {
    /// Unicode scalars, as a Character can join the end of a secret with what follows it.
    private typealias Text = [Unicode.Scalar]

    /// A shorter one is a word such as "none", which can be in any message.
    private static let shortestSecret = 8
    /// Fewer characters at the end of a text are the same in many keys ("sk-").
    private static let shortestBeginning = 4

    private let keyForms: [Text]
    private let allForms: [Text] // the longest first, so that a part is looked for after the whole

    init(apiKey: String, address: String) {
        func forms(_ secrets: [String]) -> [Text] {
            Set(secrets.filter { $0.unicodeScalars.count >= Self.shortestSecret }.flatMap(Self.writtenForms))
                .map { Array($0.unicodeScalars) }
                .sorted { $0.count > $1.count }
        }
        keyForms = forms([apiKey])
        allForms = forms([apiKey] + Self.partsOfQuery(address))
    }

    /// `text` with "..." for each secret. The end of a text can be the beginning of a secret that was cut there. That of
    /// the key is always taken out; that of a part of the address can be a common word, and goes only when the text is
    /// known to be cut.
    func removed(from text: String, isCut: Bool) -> String {
        var clean = Array(text.unicodeScalars)
        for form in allForms {
            clean = Self.replacing(form, in: clean)
        }
        // The longest beginning of any of them, as a shorter one of another can be the end of a longer one.
        var cut = 0
        for form in isCut ? allForms : keyForms {
            var length = min(form.count - 1, clean.count)
            while length >= Self.shortestBeginning, length > cut {
                if clean.suffix(length).elementsEqual(form.prefix(length)) {
                    cut = length
                }
                length -= 1
            }
        }
        if cut > 0 {
            clean.removeLast(cut)
            clean += "...".unicodeScalars
        }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: clean)
        return String(result)
    }

    private static func replacing(_ secret: Text, in text: Text) -> Text {
        var result = Text()
        var index = 0
        while index < text.count {
            if text[index] == secret[0], text[index...].starts(with: secret) {
                result += "...".unicodeScalars
                index += secret.count
            } else {
                result.append(text[index])
                index += 1
            }
        }
        return result
    }

    /// All that follows the "?", each part of it, and each value, as they are in the address and as they are read.
    private static func partsOfQuery(_ address: String) -> [String] {
        let withoutFragment = address.prefix { $0 != "#" }
        guard let mark = withoutFragment.firstIndex(of: "?") else {
            return []
        }
        let query = String(withoutFragment[withoutFragment.index(after: mark)...])
        let parts = query.split(separator: "&").map(String.init)
        let values = parts.map { part in
            part.firstIndex(of: "=").map { String(part[part.index(after: $0)...]) } ?? part
        }
        return [query] + parts + values + values.map(decoded)
    }

    /// A value of a query as it is read: "+" is a space, and "%2F" a "/".
    private static func decoded(_ value: String) -> String {
        let bytes = Array(value.utf8)
        var result: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
               let high = Character(Unicode.Scalar(bytes[index + 1])).hexDigitValue,
               let low = Character(Unicode.Scalar(bytes[index + 2])).hexDigitValue {
                result.append(UInt8(high * 16 + low))
                index += 3
            } else {
                result.append(bytes[index] == UInt8(ascii: "+") ? UInt8(ascii: " ") : bytes[index])
                index += 1
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// The ways a server can write it: as it is, in JSON, and in an address or a form, also with "%2f" for "%2F".
    private static func writtenForms(_ secret: String) -> [String] {
        let json = [ChatHostValue.JSONStyle.compact, .plainSlashes].compactMap { style in
            ChatHostValue.json([secret], style).map { String(String(decoding: $0, as: UTF8.self).dropFirst(2).dropLast(2)) }
        }
        let encoded = [false, true].flatMap { lowercase in
            [percentEncoded(secret, unreserved: "-_.!~*'()", space: "%20", lowercase: lowercase),
             percentEncoded(secret, unreserved: "-_.*", space: "+", lowercase: lowercase)]
        }
        return [secret] + json + encoded
    }

    private static func percentEncoded(_ text: String, unreserved: String, space: String, lowercase: Bool) -> String {
        text.utf8.map { byte in
            let character = Character(Unicode.Scalar(byte))
            if character == " " {
                return space
            }
            if character.isASCII, character.isLetter || character.isNumber || unreserved.contains(character) {
                return String(character)
            }
            let digits = String(byte, radix: 16, uppercase: !lowercase)
            return "%" + (digits.count == 1 ? "0" : "") + digits
        }.joined()
    }
}
