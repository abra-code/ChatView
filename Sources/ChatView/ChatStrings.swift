// Sources/ChatView/ChatStrings.swift
//
// The few string operations the core and the transports took from full Foundation, over the standard library alone,
// so they also build with FoundationEssentials. Each gives exactly the result of the Foundation call it is named after.
// Both work on Unicode scalars, as those calls do, and not on Characters: "\r\n" is one Character.

extension String {
    /// `trimmingCharacters(in: .whitespacesAndNewlines)`.
    package func trimmingWhitespaceAndNewlines() -> String {
        let scalars = unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.isTrimmed }),
              let last = scalars.lastIndex(where: { !$0.isTrimmed }) else {
            return ""
        }
        return String(scalars[first...last])
    }

    /// `replacingOccurrences(of:with:)` for a single scalar. As there, one that a combining mark follows stays:
    /// the two are one character to Foundation, and not the one searched for.
    func replacingScalar(_ target: Unicode.Scalar, with replacement: Unicode.Scalar) -> String {
        let scalars = unicodeScalars
        var result = String.UnicodeScalarView()
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            // The next scalar is looked up only on a match: its properties cost more than the copy.
            let replaces = scalar == target && !(index < scalars.endIndex && scalars[index].combinesWithPrevious)
            result.append(replaces ? replacement : scalar)
        }
        return String(result)
    }
}

private extension Unicode.Scalar {
    /// CharacterSet.whitespacesAndNewlines: Unicode's White_Space and the zero-width space.
    var isTrimmed: Bool {
        properties.isWhitespace || self == "\u{200B}"
    }

    /// What Foundation's search takes as part of the character before it. The standard library also calls some
    /// private-use scalars extending; Foundation does not.
    var combinesWithPrevious: Bool {
        let properties = self.properties
        return (properties.isGraphemeExtend && properties.generalCategory != .privateUse) || properties.isEmojiModifier
    }
}
